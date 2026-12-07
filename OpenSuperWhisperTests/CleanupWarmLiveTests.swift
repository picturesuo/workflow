import XCTest
@testable import OpenSuperWhisper

/// Opt-in live check of the key-down warm-up against the real providers
/// (the plan's faster-stop part: the cleanup connection opens at key down).
/// It skips unless `WF_LIVE_WARM` names a mode. Every request carries no key
/// and no transcript, so providers refuse it unbilled; one mode runs per test
/// process, so each starts with no open connection.
///
/// Modes, with `WF_LIVE_WARM_PROVIDER` (bedrock, anthropic or openAI) and
/// `WF_LIVE_WARM_GAP` (seconds of recording between key down and the request):
/// - warm: the dictation start hook, then the cleanup request after the gap
/// - cold: the same request after the gap with no warm-up
/// - offline: the hook toward a host that does not resolve, then the request
/// - stalled: the hook toward an address that never answers, then the request
final class CleanupWarmLiveTests: XCTestCase {
    private struct Row: Encodable {
        let mode: String
        let provider: String
        let gapSeconds: Double
        let hookMilliseconds: Double
        let status: Int
        let reusedConnection: Bool
        let connectMilliseconds: Double?
        let tlsMilliseconds: Double?
        let firstByteMilliseconds: Double
        let warmRequestsSent: Int
    }

    private final class Metrics: NSObject, URLSessionTaskDelegate {
        var collected: URLSessionTaskMetrics?
        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            collected = metrics
        }
    }

    /// The cleanup request's own route for each provider, as cleanup sends it.
    private static func cleanupRoute(_ provider: CleanupProviderID) throws -> URL {
        switch provider {
        case .bedrock:
            return try XCTUnwrap(BedrockCleanupService.converseURL(BedrockCleanupConfiguration()))
        case .anthropic:
            return AnthropicCleanupService.endpoint
        case .openAI:
            return try OpenAIChatCleanupService.endpointURL(providerID: .openAI, baseURL: OpenAIChatCleanupService.openAIBaseURL)
        default:
            throw XCTSkip("Only bedrock, anthropic and openAI are measured")
        }
    }

    private static func milliseconds(_ start: Date?, _ end: Date?) -> Double? {
        guard let start, let end else { return nil }
        return end.timeIntervalSince(start) * 1_000
    }

    func testFirstCleanupRequestAfterARecording() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let mode = environment["WF_LIVE_WARM"] else { throw XCTSkip("Set TEST_RUNNER_WF_LIVE_WARM") }
        let provider = try XCTUnwrap(CleanupProviderID(rawValue: environment["WF_LIVE_WARM_PROVIDER"] ?? ""))
        let gap = Double(environment["WF_LIVE_WARM_GAP"] ?? "") ?? 3
        let route = try Self.cleanupRoute(provider)
        let prefs = AppPreferences.shared
        let saved = (prefs.cleanupProviderID, prefs.bedrockRegion, prefs.bedrockModelID, prefs.openAICompatibleBaseURL)
        defer {
            prefs.cleanupProviderID = saved.0
            prefs.bedrockRegion = saved.1
            prefs.bedrockModelID = saved.2
            prefs.openAICompatibleBaseURL = saved.3
        }
        prefs.bedrockRegion = BedrockCleanupConfiguration.defaultRegion
        prefs.bedrockModelID = BedrockCleanupConfiguration.defaultModelID

        // The hook warms the provider the latest cleanup reached; a stand-in
        // provider marks it ready without a key or a request.
        let warmed: CleanupProviderID
        switch mode {
        case "offline":
            warmed = .openAICompatible
            prefs.openAICompatibleBaseURL = "https://workflow-warm-check.invalid/v1"
        case "stalled":
            warmed = .openAICompatible
            prefs.openAICompatibleBaseURL = "https://10.255.255.1/v1"
        default:
            warmed = provider
        }
        prefs.cleanupProviderID = warmed.rawValue
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { true }, providerResolver: { ReadyProvider(providerID: warmed) },
            vocabularyProvider: { [] }, appRuleProvider: { _ in nil }, bedrockBudgetProvider: { nil },
            filterProvider: { .builtIn(.everyday) }, failureRecorder: { _ in },
            connectionWarmer: CleanupConnectionWarmer.warmIfSelected
        )
        _ = await pipeline.finalize("Ready.")

        var hookMilliseconds = 0.0
        var presses = 0
        if mode != "cold" {
            let pressed = Date()
            for _ in 0..<(mode == "stalled" ? 3 : 1) {
                pipeline.warmConnectionIfRequested(targetBundleID: nil)
                presses += 1
            }
            hookMilliseconds = Date().timeIntervalSince(pressed) * 1_000
        }
        try await Task.sleep(nanoseconds: UInt64(gap * 1_000_000_000))

        var request = URLRequest(url: route, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{}".utf8)
        let metrics = Metrics()
        let session = CleanupConnectionWarmer.session(for: provider)
        let started = Date()
        let (_, response) = try await session.data(for: request, delegate: metrics)
        let firstByte = Date().timeIntervalSince(started) * 1_000
        let transaction = try XCTUnwrap(metrics.collected?.transactionMetrics.last)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        XCTAssertTrue((400..<500).contains(status), "An unauthenticated request is refused, unbilled")

        let row = Row(
            mode: mode, provider: provider.rawValue, gapSeconds: gap, hookMilliseconds: hookMilliseconds, status: status,
            reusedConnection: transaction.isReusedConnection,
            connectMilliseconds: Self.milliseconds(transaction.connectStartDate, transaction.connectEndDate),
            tlsMilliseconds: Self.milliseconds(transaction.secureConnectionStartDate, transaction.secureConnectionEndDate),
            firstByteMilliseconds: Self.milliseconds(transaction.fetchStartDate, transaction.responseStartDate) ?? firstByte,
            warmRequestsSent: presses
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let line = String(decoding: try encoder.encode(row), as: UTF8.self)
        print("warmlive \(line)")
        if let out = environment["WF_BENCH_OUT"] {
            let url = URL(fileURLWithPath: out).appendingPathComponent("warmlive.jsonl")
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: url)
            handle.seekToEndOfFile()
            handle.write(Data((line + "\n").utf8))
            try handle.close()
        }
        XCTAssertLessThan(hookMilliseconds, 20, "The dictation start hook never waits for the network")
    }
}

private struct ReadyProvider: TranscriptCleanupProviding {
    let providerID: CleanupProviderID

    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        CleanupProviderResult(text: transcript, inputTokens: 1, outputTokens: 1, modelID: "ready")
    }
}
