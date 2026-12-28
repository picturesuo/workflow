import Foundation
import GRDB
import XCTest
@testable import OpenSuperWhisper

// Cleanup that survives one provider hiccup: one second try on 429, 5xx and
// a dropped connection inside the same deadline, a failed part that keeps the other
// parts cleaned, Ollama's keep_alive, and the outcome History keeps. Replies
// are in-process stand-ins and keys are placeholders, so these prove what
// WorkFlow sends, waits for and records, not how a real provider behaves.

/// Placeholder keys, assembled at runtime so no key-shaped literal is in source.
private enum RetryKeys {
    static let bedrock = ["bedrock", "retry", "fixture"].joined(separator: "-")
    static let other = ["retry", "fixture", "key"].joined(separator: "-")
}

/// A successful reply in the shape each provider sends.
private enum RetryReplies {
    static func cleaned(_ provider: CleanupProviderID, _ text: String) -> String {
        switch provider {
        case .bedrock:
            encode([
                "output": ["message": ["role": "assistant", "content": [["text": text]]]],
                "stopReason": "end_turn",
                "usage": ["inputTokens": 30, "outputTokens": 6, "totalTokens": 36]
            ])
        case .anthropic, .claudePlan:
            ProviderFixtureReplies.anthropicText(text)
        case .ollama:
            encode([
                "message": ["role": "assistant", "content": text],
                "done": true, "done_reason": "stop", "prompt_eval_count": 30, "eval_count": 6
            ])
        default:
            ProviderFixtureReplies.openAI(text)
        }
    }

    static func failure(_ provider: CleanupProviderID, status: Int) -> String {
        switch provider {
        case .bedrock: encode(["message": "fixture failure"])
        case .anthropic, .claudePlan:
            ProviderFixtureReplies.anthropicError("fixture failure", type: status == 429 ? "rate_limit_error" : "api_error")
        default:
            ProviderFixtureReplies.openAIError("fixture failure", type: "server_error", code: nil)
        }
    }

    private static func encode(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }
}

/// Every pay-per-use and key-based provider, built by the production factory
/// and sent through the production pipeline.
@MainActor
final class CleanupRetryTransportTests: ProviderPressureCase {
    private let providers: [CleanupProviderID] = [.bedrock, .openAI, .anthropic, .claudePlan, .azureOpenAI, .openAICompatible, .ollama]
    private let spoken = "remind the team that the launch moved to tuesday"
    private let written = "Remind the team that the launch moved to tuesday."

    override var environment: CleanupProviderFactory.Environment {
        let session = session!
        return CleanupProviderFactory.Environment(
            loadBedrockKey: { RetryKeys.bedrock },
            loadCleanupKey: { SavedCleanupKey(value: RetryKeys.other, server: CleanupProviderFactory.server(for: $0)) },
            session: session
        )
    }

    /// Goal: "a 429 then success yields cleaned text", for every provider,
    /// and the same for a 5xx.
    func testOneRateLimitOrServerErrorThenSuccessIsCleaned() async {
        for provider in providers {
            for status in [429, 503] {
                PressureProviderProtocol.reset()
                failures = []
                select(provider)
                let written = written
                PressureProviderProtocol.handler = { _ in
                    PressureProviderProtocol.sent.count == 1
                        ? .http(status: status, body: RetryReplies.failure(provider, status: status))
                        : .http(status: 200, body: RetryReplies.cleaned(provider, written))
                }
                let outcome = await makePipeline().finalize(spoken)
                let label = "\(provider) \(status)"
                XCTAssertEqual(outcome.text, written, label)
                XCTAssertEqual(outcome.source, provider.outcomeSource, label)
                XCTAssertEqual(PressureProviderProtocol.sent.count, 2, "\(label): one retry")
                XCTAssertEqual(outcome.disposition, CleanupDisposition(chunks: 1, failedChunks: 0, retries: 1, reason: nil), label)
                XCTAssertEqual(failures, [nil], label)
            }
        }
    }

    /// A rejected key fails every try the same way, so it is not retried.
    func testRejectedRequestIsNotRetried() async {
        for provider in providers {
            PressureProviderProtocol.reset()
            failures = []
            select(provider)
            PressureProviderProtocol.handler = { _ in .http(status: 401, body: RetryReplies.failure(provider, status: 401)) }
            let outcome = await makePipeline().finalize(spoken)
            XCTAssertEqual(outcome.text, spoken, "\(provider)")
            XCTAssertEqual(outcome.source, .rawFallback, "\(provider)")
            XCTAssertEqual(PressureProviderProtocol.sent.count, 1, "\(provider)")
            XCTAssertEqual(outcome.disposition, CleanupDisposition(chunks: 1, failedChunks: 1, retries: 0, reason: .rejected), "\(provider)")
            XCTAssertEqual(failures, [TranscriptCleanupPipeline.safeFailureMessage], "\(provider)")
        }
    }

    /// Two failures in a row keep the original words and say why.
    func testSecondFailureKeepsTheOriginalAndRecordsWhy() async {
        for provider in providers {
            PressureProviderProtocol.reset()
            select(provider)
            PressureProviderProtocol.handler = { _ in .http(status: 429, body: RetryReplies.failure(provider, status: 429)) }
            let outcome = await makePipeline().finalize(spoken)
            XCTAssertEqual(outcome.text, spoken, "\(provider)")
            XCTAssertEqual(outcome.source, .rawFallback, "\(provider)")
            XCTAssertEqual(PressureProviderProtocol.sent.count, 2, "\(provider)")
            XCTAssertEqual(outcome.disposition, CleanupDisposition(chunks: 1, failedChunks: 1, retries: 1, reason: .rateLimited), "\(provider)")
        }
    }

    // Intent of the next four: a dictation is not pasted raw because its
    // first reply was unusable, "with no retry"; it is asked for again once.
    private let refusable = "do not move the launch to tuesday"
    private let negationLost = "Move the launch to Tuesday."
    private let negationKept = "Do not move the launch to Tuesday."

    /// The replies in order, then a 500 for any request beyond them.
    private func answer(_ provider: CleanupProviderID, _ replies: [PressureProviderProtocol.Reply]) {
        PressureProviderProtocol.reset()
        select(provider)
        PressureProviderProtocol.handler = { _ in
            let index = PressureProviderProtocol.sent.count - 1
            return index < replies.count ? replies[index] : .http(status: 500, body: "{}")
        }
    }

    func testAnUnusableReplyIsAskedForAgainInOtherWords() async {
        for provider in providers {
            answer(provider, [
                .http(status: 200, body: RetryReplies.cleaned(provider, negationLost)),
                .http(status: 200, body: RetryReplies.cleaned(provider, negationKept)),
            ])
            let outcome = await makePipeline().finalize(refusable)
            XCTAssertEqual(outcome.text, negationKept, "\(provider)")
            XCTAssertEqual(outcome.source, provider.outcomeSource, "\(provider)")
            XCTAssertEqual(outcome.disposition, CleanupDisposition(chunks: 1, failedChunks: 0, retries: 1, reason: nil), "\(provider)")
            let sent = PressureProviderProtocol.sent
            XCTAssertEqual(sent.map(\.transcript), [refusable, refusable], "\(provider)")
            XCTAssertEqual(sent.map { $0.text.contains("first rewrite of this transcript was refused") }, [false, true], "\(provider)")
        }
    }

    func testASecondUnusableReplyKeepsTheWordsAsSpoken() async {
        for provider in providers {
            answer(provider, Array(repeating: .http(status: 200, body: RetryReplies.cleaned(provider, negationLost)), count: 3))
            let outcome = await makePipeline().finalize(refusable)
            XCTAssertEqual(outcome.text, refusable, "\(provider)")
            XCTAssertEqual(PressureProviderProtocol.sent.count, 2, "\(provider)")
            XCTAssertEqual(outcome.disposition, CleanupDisposition(chunks: 1, failedChunks: 1, retries: 1, reason: .unusableReply), "\(provider)")
        }
    }

    /// One second try per part, whichever failure spends it.
    func testAPartNeverGetsAThirdTry() async {
        for provider in providers {
            let busy = PressureProviderProtocol.Reply.http(status: 429, body: RetryReplies.failure(provider, status: 429))
            let unusable = PressureProviderProtocol.Reply.http(status: 200, body: RetryReplies.cleaned(provider, negationLost))
            let good = PressureProviderProtocol.Reply.http(status: 200, body: RetryReplies.cleaned(provider, negationKept))
            for (name, replies) in [("busy first", [busy, unusable, good]), ("unusable first", [unusable, busy, good])] {
                answer(provider, replies)
                let outcome = await makePipeline().finalize(refusable)
                XCTAssertEqual(outcome.text, refusable, "\(provider) \(name)")
                XCTAssertEqual(PressureProviderProtocol.sent.count, 2, "\(provider) \(name)")
                XCTAssertEqual(outcome.disposition, CleanupDisposition(chunks: 1, failedChunks: 1, retries: 1, reason: .unusableReply), "\(provider) \(name)")
            }
        }
    }

    /// The first reply takes 1 s of the provider's 3 s timeout, and the
    /// second try stalls. It ends at that same timeout, where one with a
    /// timeout of its own would end after about 4 s, and it still reads as
    /// an unusable reply rather than a timeout.
    func testAStalledSecondTryEndsAtTheProvidersTimeout() async {
        answerLate(after: 1, timeout: 3, then: .hang)
        let started = Date()
        let outcome = await makePipeline().finalize(refusable)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(PressureProviderProtocol.sent.count, 2)
        XCTAssertGreaterThan(elapsed, 2.9)
        XCTAssertLessThan(elapsed, 3.6)
        XCTAssertEqual(outcome.text, refusable)
        XCTAssertEqual(outcome.disposition?.reason, .unusableReply)
    }

    /// An unusable reply that arrives with under 0.5 s of the timeout left
    /// is not asked for again.
    func testALateUnusableReplyIsNotAskedForAgain() async {
        answerLate(after: 1.6, timeout: 2, then: .http(status: 200, body: RetryReplies.cleaned(.bedrock, negationKept)))
        let outcome = await makePipeline().finalize(refusable)
        XCTAssertEqual(PressureProviderProtocol.sent.count, 1)
        XCTAssertEqual(outcome.text, refusable)
        XCTAssertEqual(outcome.disposition, CleanupDisposition(chunks: 1, failedChunks: 1, retries: 0, reason: .unusableReply))
    }

    /// Holds an unusable first reply for `delay`, then gives `second`.
    private func answerLate(after delay: TimeInterval, timeout: TimeInterval, then second: PressureProviderProtocol.Reply) {
        PressureProviderProtocol.reset()
        select(.bedrock, timeout: timeout)
        let first = RetryReplies.cleaned(.bedrock, negationLost)
        PressureProviderProtocol.handler = { _ in
            guard PressureProviderProtocol.sent.count == 1 else { return second }
            Thread.sleep(forTimeInterval: delay)
            return .http(status: 200, body: first)
        }
    }
}

/// The ChatGPT plan streams its reply and reports a failed status as an
/// error, so its retry reads the error.
final class ChatGPTPlanRetryTests: XCTestCase {
    private var session: URLSession!
    private var defaults: UserDefaults!
    private var suite: String!
    private var saved: [String: Any?] = [:]
    private let preferenceKeys = ["cleanupProviderID", "chatGPTPlanModelID"]

    override func setUp() {
        ProviderFixtureProtocol.reset()
        session = ProviderFixtureProtocol.session()
        suite = testSuiteName("ChatGPTPlanRetryTests")
        defaults = UserDefaults(suiteName: suite)
        for key in preferenceKeys { saved[key] = UserDefaults.standard.object(forKey: key) }
        AppPreferences.shared.cleanupProviderID = CleanupProviderID.chatGPTPlan.rawValue
        AppPreferences.shared.chatGPTPlanModelID = "gpt-6-mini"
        AppPreferences.shared.chatGPTPlanReasoningEffort = OpenAIReasoningEffort.none.rawValue
        AppPreferences.shared.chatGPTPlanTimeoutSeconds = 5
    }

    override func tearDown() {
        AppPreferences.shared.fixed = FixedSettings()
        for key in preferenceKeys {
            if let value = saved[key] ?? nil { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        session.invalidateAndCancel()
        ProviderFixtureProtocol.reset()
        defaults.removePersistentDomain(forName: suite)
    }

    private func pipeline() -> TranscriptCleanupPipeline {
        let now = Date()
        let account = ChatGPTPlanStandIn.account(
            store: InMemoryChatGPTPlanSessionStore(ChatGPTPlanStandIn.session(expiresAt: now.addingTimeInterval(3600))),
            defaults: defaults, session: session, now: { now }
        )
        let environment = CleanupProviderFactory.Environment(
            loadBedrockKey: { nil }, loadCleanupKey: { _ in nil }, session: session, chatGPTPlan: account
        )
        return TranscriptCleanupPipeline(
            isEnabled: { true },
            providerResolver: { try CleanupProviderFactory.makeSelected(environment: environment) },
            vocabularyProvider: { [] },
            bedrockBudgetProvider: { nil },
            filterProvider: { .builtIn(.everyday) },
            failureRecorder: { _ in }
        )
    }

    func testOneRateLimitOrServerErrorThenSuccessIsCleaned() async {
        let written = "Send the report to Dana by Friday."
        let failures: [(String, ProviderFixtureProtocol.Reply)] = [
            ("429", .http(status: 429, body: #"{"error":{"type":"rate_limit_error","code":"rate_limit_exceeded","message":"x"}}"#)),
            ("500", .http(status: 500, body: #"{"detail":"Internal error"}"#)),
            ("usage unavailable", ChatGPTPlanTransportTests.planError("subscription_sharing_usage_unavailable", status: 503)),
        ]
        for (name, failure) in failures {
            ProviderFixtureProtocol.reset()
            ProviderFixtureProtocol.handler = { _, _ in
                ProviderFixtureProtocol.requests.count == 1
                    ? failure
                    : .http(status: 200, body: ChatGPTPlanTransportTests.stream(written), headers: ["Content-Type": "text/event-stream"])
            }
            let outcome = await pipeline().finalize("um send the report to dana by friday")
            XCTAssertEqual(outcome.text, written, name)
            XCTAssertEqual(outcome.source, .chatGPTPlan, name)
            XCTAssertEqual(ProviderFixtureProtocol.requests.count, 2, name)
            XCTAssertEqual(outcome.disposition?.retries, 1, name)
        }
    }

    /// Its first reply lost the "not", so it is asked for again.
    func testAnUnusableReplyIsAskedForAgain() async {
        let written = "Do not move the launch to Tuesday."
        ProviderFixtureProtocol.handler = { _, _ in
            let reply = ProviderFixtureProtocol.requests.count == 1 ? "Move the launch to Tuesday." : written
            return .http(status: 200, body: ChatGPTPlanTransportTests.stream(reply), headers: ["Content-Type": "text/event-stream"])
        }
        let outcome = await pipeline().finalize("do not move the launch to tuesday")
        XCTAssertEqual(outcome.text, written)
        XCTAssertEqual(outcome.source, .chatGPTPlan)
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 2)
        XCTAssertEqual(outcome.disposition, CleanupDisposition(chunks: 1, failedChunks: 0, retries: 1, reason: nil))
    }

    /// The plan's own used-up code arrives with 429 but is not retried.
    func testUsedUpAllowanceIsNotRetried() async {
        ProviderFixtureProtocol.handler = { _, _ in
            ChatGPTPlanTransportTests.planError("subscription_sharing_usage_limit_exceeded", status: 429)
        }
        let outcome = await pipeline().finalize("um send the report to dana by friday")
        XCTAssertEqual(outcome.source, .rawFallback)
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 1)
        XCTAssertEqual(outcome.disposition?.reason, .usageLimit)
    }
}

/// Goal: "a retry never exceeds the deadline".
final class CleanupRetryDeadlineTests: XCTestCase {
    private var session: URLSession!
    private let url = URL(string: "https://retry-fixture.example/v1/chat/completions")!

    override func setUp() {
        ProviderFixtureProtocol.reset()
        session = ProviderFixtureProtocol.session()
    }

    override func tearDown() {
        session.invalidateAndCancel()
        ProviderFixtureProtocol.reset()
    }

    private func send(seconds: TimeInterval) async throws -> (CleanupHTTPResponse, TimeInterval) {
        let started = Date()
        let reply = try await CleanupRetry.data(for: URLRequest(url: url), session: session, seconds: seconds)
        return (reply, Date().timeIntervalSince(started))
    }

    private func status(_ reply: CleanupHTTPResponse) -> Int? {
        (reply.response as? HTTPURLResponse)?.statusCode
    }

    /// A retry whose second try stalls is cut off at the first try's
    /// deadline, not one deadline later: about 3 s, where a second try with
    /// a deadline of its own would end after about 4.1 s. The 1 s stall
    /// leaves 1.2 s of slack for a slow runner before the retry no longer
    /// fits its wait and 0.5 s minimum attempt.
    func testStalledRetryEndsAtTheOriginalDeadline() async {
        ProviderFixtureProtocol.handler = { _, _ in
            guard ProviderFixtureProtocol.requests.count == 1 else { return .hang }
            Thread.sleep(forTimeInterval: 1)
            return .http(status: 503, body: "{}")
        }
        let started = Date()
        do {
            _ = try await CleanupRetry.data(for: URLRequest(url: url), session: session, seconds: 3)
            XCTFail("A stalled retry must time out")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 2)
        XCTAssertLessThan(elapsed, 3.6, "The whole call stays inside the 3 s deadline")
        XCTAssertGreaterThan(elapsed, 2.9)
    }

    /// A failure that arrives late leaves too little of the deadline for a
    /// second try, so none is sent.
    func testLateFailureIsNotRetried() async throws {
        ProviderFixtureProtocol.handler = { _, _ in
            Thread.sleep(forTimeInterval: 1.7)
            return .http(status: 503, body: "{}")
        }
        let (reply, elapsed) = try await send(seconds: 2)
        XCTAssertEqual(status(reply), 503)
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 1)
        XCTAssertLessThan(elapsed, 3)
    }

    /// A Retry-After longer than what is left is not waited for.
    func testRetryAfterPastTheDeadlineIsNotWaitedFor() async throws {
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 429, body: "{}", headers: ["Retry-After": "5"]) }
        let (reply, elapsed) = try await send(seconds: 2)
        XCTAssertEqual(status(reply), 429)
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 1)
        XCTAssertLessThan(elapsed, 2, "Waiting 5 s would end after the deadline")
    }

    /// A Retry-After that fits is waited for before the second try.
    func testRetryAfterThatFitsIsWaitedFor() async throws {
        ProviderFixtureProtocol.handler = { _, _ in
            ProviderFixtureProtocol.requests.count == 1
                ? .http(status: 429, body: "{}", headers: ["Retry-After": "1"])
                : .http(status: 200, body: "{}")
        }
        let (reply, elapsed) = try await send(seconds: 3)
        XCTAssertEqual(status(reply), 200)
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 2)
        XCTAssertGreaterThanOrEqual(elapsed, 1)
        XCTAssertLessThan(elapsed, 3)
    }

    /// A request that used its whole deadline is not tried again.
    func testTimeoutUsingTheWholeDeadlineIsNotRetried() async {
        ProviderFixtureProtocol.handler = { _, _ in .hang }
        let started = Date()
        do {
            _ = try await send(seconds: 1)
            XCTFail("A hung request must time out")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 1)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.8)
    }

    /// A dropped connection is transient; a missing network is not, and a
    /// timeout has used the deadline.
    func testOnlyTransientNetworkFailuresAreRetried() {
        XCTAssertFalse(CleanupRetry.isTransient(URLError(.timedOut)))
        XCTAssertTrue(CleanupRetry.isTransient(URLError(.networkConnectionLost)))
        XCTAssertFalse(CleanupRetry.isTransient(URLError(.notConnectedToInternet)))
        XCTAssertFalse(CleanupRetry.isTransient(URLError(.cannotFindHost)))
        XCTAssertEqual([400, 401, 404, 408, 429, 500, 503, 529].filter(CleanupRetry.isRetryable(statusCode:)), [429, 500, 503, 529])
    }
}

/// Answers each part as the test says, and cleans by upper-casing, so a
/// cleaned part is told apart from a raw one.
private final class PartProvider: TranscriptCleanupProviding, @unchecked Sendable {
    let providerID: CleanupProviderID = .bedrock
    var partCharacterLimit = TranscriptChunker.defaultCharacterLimit
    private let lock = NSLock()
    private var sent: [String] = []
    private var waiting = 0
    private var mostWaiting = 0
    private let answer: @Sendable (PartProvider, String) async throws -> Void

    init(answer: @escaping @Sendable (PartProvider, String) async throws -> Void) {
        self.answer = answer
    }

    /// Fails the parts whose text it is given.
    convenience init(failing: Set<String>, error: Error) {
        self.init { _, part in
            if failing.contains(part) { throw error }
        }
    }

    var calls: [String] { lock.withLock { sent } }
    var mostAtOnce: Int { lock.withLock { mostWaiting } }

    /// Returns once `condition` holds, or fails the test after 5 seconds.
    func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<1_000 where !condition() {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(condition(), "The other parts never got that far")
    }

    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        lock.withLock {
            sent.append(transcript)
            waiting += 1
            mostWaiting = max(mostWaiting, waiting)
        }
        defer { lock.withLock { waiting -= 1 } }
        try await answer(self, transcript)
        return CleanupProviderResult(text: transcript.uppercased(), inputTokens: 10, outputTokens: 10, modelID: "fixture-model")
    }
}

/// Goal: a long dictation goes out in parts side by side, and a part that
/// fails leaves the others cleaned.
final class CleanupChunkFallbackTests: XCTestCase {
    /// Ordinary words that are sent as this many parts.
    private func source(parts: Int, line: UInt = #line) -> (text: String, chunks: [TranscriptChunk]) {
        let length = TranscriptChunker.defaultCharacterLimit * (2 * parts - 1) / 2
        var text = "word0"
        var number = 1
        while text.count < length {
            text += " word\(number)"
            number += 1
        }
        let chunks = TranscriptChunker.chunks(text)
        XCTAssertEqual(chunks.count, parts, "The fixture's parts", line: line)
        return (text, chunks)
    }

    /// The text with the parts at `raw` as spoken and the others cleaned.
    private func text(_ chunks: [TranscriptChunk], raw: Set<Int>) -> String {
        chunks.enumerated().map { index, chunk in
            (raw.contains(index) ? chunk.text : chunk.text.uppercased()) + chunk.separatorAfter
        }.joined()
    }

    private func pipeline(_ provider: PartProvider, failures: @escaping (String?) -> Void = { _ in }) -> TranscriptCleanupPipeline {
        TranscriptCleanupPipeline(
            isEnabled: { true },
            providerResolver: { provider },
            vocabularyProvider: { [] },
            bedrockBudgetProvider: { nil },
            filterProvider: { .builtIn(.everyday) },
            autoConfigProvider: { nil },
            failureRecorder: failures
        )
    }

    func testFailingMiddleChunkLeavesTheOthersCleaned() async throws {
        let (source, chunks) = source(parts: 3)
        let provider = PartProvider(
            failing: [chunks[1].text],
            error: BedrockCleanupError.requestFailed(statusCode: 503, message: "x")
        )
        var recorded: [String?] = []
        let outcome = await pipeline(provider, failures: { recorded.append($0) }).finalize(source)

        XCTAssertEqual(outcome.text, text(chunks, raw: [1]))
        XCTAssertEqual(outcome.source, .bedrock)
        XCTAssertEqual(Set(provider.calls), Set(chunks.map(\.text)))
        XCTAssertEqual(outcome.disposition, CleanupDisposition(chunks: 3, failedChunks: 1, retries: 0, reason: .serverError))
        XCTAssertEqual(outcome.disposition?.result, .partlyCleaned)
        XCTAssertEqual(outcome.inputTokens, 20, "Only the parts that came back are counted")
        XCTAssertEqual(recorded, [TranscriptCleanupPipeline.partialFailureMessage])
    }

    /// Up to eight parts are on their way at once, and the text keeps the
    /// spoken order although the last part answers first.
    func testPartsGoOutSideBySideAndComeBackInOrder() async {
        let (source, chunks) = source(parts: 10)
        let provider = PartProvider { provider, part in
            try await provider.waitUntil { provider.calls.count >= 8 }
            let index = chunks.firstIndex { $0.text == part }!
            try await Task.sleep(nanoseconds: UInt64(chunks.count - index) * 20_000_000)
        }
        let outcome = await pipeline(provider).finalize(source)

        XCTAssertEqual(outcome.text, text(chunks, raw: []))
        XCTAssertEqual(outcome.disposition, CleanupDisposition(chunks: 10, failedChunks: 0, retries: 0, reason: nil))
        XCTAssertEqual(provider.mostAtOnce, 8)
        XCTAssertEqual(provider.calls.count, 10)
    }

    /// Claude Haiku 5.5 is sent longer parts than any other model, and the
    /// pipeline cuts by the limit its provider gives.
    func testTheModelSetsThePartSize() async {
        func limit(_ model: String) -> Int {
            AnthropicCleanupService(modelID: model, apiKey: "synthetic", timeout: 1).partCharacterLimit
        }
        XCTAssertEqual(limit("claude-haiku-5-5"), 900)
        XCTAssertEqual(limit("claude-sonnet-5-6"), 600)
        func earlyLimit(_ model: String) -> Int {
            AnthropicCleanupService(modelID: model, apiKey: "synthetic", timeout: 1).earlyPartCharacterLimit
        }
        XCTAssertEqual(earlyLimit("claude-haiku-5-5"), 1200)
        XCTAssertEqual(earlyLimit("claude-sonnet-5-6"), 600)

        let (source, _) = source(parts: 4)
        let provider = PartProvider(failing: [], error: URLError(.unknown))
        provider.partCharacterLimit = 900
        let outcome = await pipeline(provider).finalize(source)

        XCTAssertEqual(outcome.text, source.uppercased())
        XCTAssertEqual(Set(provider.calls), Set(TranscriptChunker.chunks(source, characterLimit: 900).map(\.text)))
        XCTAssertEqual(provider.calls.count, 3)
    }

    /// The second part's first reply is refused while the first part's
    /// second try is already on its way, and it still gets its own.
    func testEveryPartGetsItsOwnSecondTry() async {
        let (source, chunks) = source(parts: 3)
        let provider = PartProvider { provider, part in
            guard !CleanupRetry.isSecondTry else { return }
            if part == chunks[1].text {
                try await provider.waitUntil { provider.calls.filter { $0 == chunks[0].text }.count == 2 }
            }
            if part != chunks[2].text { throw CleanupGuardError.unsafeRewrite }
        }
        let outcome = await pipeline(provider).finalize(source)

        XCTAssertEqual(outcome.text, text(chunks, raw: []))
        XCTAssertEqual(outcome.disposition, CleanupDisposition(chunks: 3, failedChunks: 0, retries: 2, reason: nil))
    }

    /// Parts already on their way keep their replies when another part runs
    /// out of time.
    func testLatePartKeepsOnlyItsOwnWords() async {
        let (source, chunks) = source(parts: 4)
        let provider = PartProvider { _, part in
            if part == chunks[0].text { throw URLError(.timedOut) }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let outcome = await pipeline(provider).finalize(source)

        XCTAssertEqual(outcome.text, text(chunks, raw: [0]))
        XCTAssertEqual(outcome.source, .bedrock)
        XCTAssertEqual(outcome.disposition, CleanupDisposition(chunks: 4, failedChunks: 1, retries: 0, reason: .timedOut))
    }

    /// A failure that would fail every part, or one that used a whole
    /// timeout, sends no part that was still waiting its turn.
    func testRejectedKeyAndTimeoutStopSendingTheRest() async {
        let (source, chunks) = source(parts: 10)
        for (error, reason) in [
            (OpenAIChatCleanupError.requestFailed(statusCode: 401, message: "x") as Error, CleanupFailureReason.rejected),
            (URLError(.timedOut), .timedOut),
        ] {
            let provider = PartProvider(failing: Set(chunks.map(\.text)), error: error)
            let outcome = await pipeline(provider).finalize(source)

            XCTAssertEqual(provider.calls.count, 8)
            XCTAssertEqual(outcome.text, source)
            XCTAssertEqual(outcome.source, .rawFallback)
            XCTAssertEqual(outcome.disposition, CleanupDisposition(chunks: 10, failedChunks: 10, retries: 0, reason: reason))
        }
    }

    /// Cancelling ends the parts on their way and sends no other.
    func testCancelledDictationSendsNoOtherPart() async throws {
        let (source, _) = source(parts: 10)
        let provider = PartProvider { _, _ in try await Task.sleep(nanoseconds: 60_000_000_000) }
        let pipeline = pipeline(provider)
        let cleanup = Task { await pipeline.finalize(source) }
        try await provider.waitUntil { provider.calls.count == 8 }
        cleanup.cancel()
        let outcome = await cleanup.value

        XCTAssertEqual(provider.calls.count, 8)
        XCTAssertEqual(outcome.text, source)
        XCTAssertEqual(outcome.disposition, CleanupDisposition(chunks: 10, failedChunks: 10, retries: 0, reason: .other))
    }

    /// Nothing is sent without a key; the outcome says cleanup wasn't set up.
    func testMissingKeyRecordsNotSetUp() async {
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { true },
            providerResolver: { throw CleanupProviderError.missingCredential("Bedrock") },
            vocabularyProvider: { [] },
            bedrockBudgetProvider: { nil },
            autoConfigProvider: { nil },
            failureRecorder: { _ in }
        )
        let outcome = await pipeline.finalize("send the report")
        XCTAssertEqual(outcome.source, .rawFallback)
        XCTAssertEqual(outcome.disposition, CleanupDisposition(chunks: 1, failedChunks: 1, retries: 0, reason: .notSetUp))
    }
}

/// Goal: "send keep_alive on Ollama requests with a sensible default".
final class OllamaKeepAliveTests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        ProviderFixtureProtocol.reset()
        session = ProviderFixtureProtocol.session()
    }

    override func tearDown() {
        session.invalidateAndCancel()
        ProviderFixtureProtocol.reset()
    }

    func testOllamaKeepsTheModelLoadedForHalfAnHour() async throws {
        ProviderFixtureProtocol.handler = { _, _ in
            .http(status: 200, body: RetryReplies.cleaned(.ollama, "Send the report."))
        }
        let service = OpenAIChatCleanupService(
            providerID: .ollama, baseURL: "http://localhost:11434", modelID: "llama3.2:3b",
            apiKey: nil, timeout: 5, session: session
        )
        _ = try await service.clean(transcript: "send the report", systemPrompt: "s")
        let body = ProviderFixtureProtocol.json(try XCTUnwrap(ProviderFixtureProtocol.requests.first).body)
        XCTAssertEqual(body["keep_alive"] as? String, "30m")
    }

    /// Other OpenAI-shaped servers may refuse a field they do not know.
    func testCompatibleServersGetNoKeepAlive() async throws {
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 200, body: ProviderFixtureReplies.openAI("Send the report.")) }
        let service = OpenAIChatCleanupService(
            providerID: .openAICompatible, baseURL: "http://localhost:1234/v1", modelID: "local-model",
            apiKey: nil, timeout: 5, session: session
        )
        _ = try await service.clean(transcript: "send the report", systemPrompt: "s")
        let body = ProviderFixtureProtocol.json(try XCTUnwrap(ProviderFixtureProtocol.requests.first).body)
        XCTAssertNil(body["keep_alive"])
    }
}

/// Goal: the outcome is recorded "where History and the perf notes can read
/// it, never the words".
@MainActor
final class CleanupDispositionHistoryTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("CleanupDispositionHistoryTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func store(_ database: DatabaseQueue) throws -> RecordingStore {
        try RecordingStore(
            database: database, recordingsDirectory: folder,
            temporaryRecordingsDirectory: folder,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
    }

    private func row(_ id: UUID, timestamp: Date) -> Recording {
        Recording(
            id: id, timestamp: timestamp, fileName: "\(id.uuidString).wav", transcription: "",
            duration: 1, status: .pending, progress: 0, sourceFileURL: nil, cleanupRequested: true
        )
    }

    /// A dictation saved by the queue and one saved directly both keep their
    /// outcome on disk, readable after reopening, with no words in it; the
    /// fallback-rate query in the perf notes counts them.
    func testOutcomeIsKeptOnDiskAndCounted() async throws {
        let path = folder.appendingPathComponent("history.sqlite").path
        let partly = CleanupDisposition(chunks: 3, failedChunks: 1, retries: 1, reason: .serverError)
        let raw = CleanupDisposition(chunks: 1, failedChunks: 1, retries: 1, reason: .rateLimited)
        let cleaned = CleanupDisposition(chunks: 1, failedChunks: 0, retries: 0, reason: nil)
        let queued = UUID(), direct = UUID(), plain = UUID()
        do {
            let store = try store(try DatabaseQueue(path: path))
            try await store.addRecordingSync(row(queued, timestamp: Date()))
            await store.completeRecording(queued, transcription: "Secret words here.", cleanup: TranscriptCleanupOutcome(
                text: "Secret words here.", source: .bedrock, inputTokens: 1, outputTokens: 1, modelID: "m", disposition: partly
            ))
            var saved = row(direct, timestamp: Date())
            saved.status = .completed
            saved.cleanupSource = .rawFallback
            saved.cleanupDisposition = raw
            try await store.addRecordingSync(saved)
            var full = row(plain, timestamp: Date())
            full.status = .completed
            full.cleanupSource = .openAI
            full.cleanupDisposition = cleaned
            try await store.addRecordingSync(full)
        }

        let reopened = try DatabaseQueue(path: path)
        let rows = try await store(reopened).fetchRecordings(limit: 10, offset: 0)
        XCTAssertEqual(rows.first { $0.id == queued }?.cleanupDisposition, partly)
        XCTAssertEqual(rows.first { $0.id == direct }?.cleanupDisposition, raw)
        let stored = try await reopened.read { db in
            try String.fetchAll(db, sql: "SELECT cleanupDisposition FROM recordings WHERE cleanupDisposition IS NOT NULL")
        }
        XCTAssertEqual(stored.count, 3)
        for json in stored { XCTAssertFalse(json.contains("Secret"), "The outcome holds no words") }

        // The first query in docs/perf/cleanup-fallback.md, as written there.
        let counts = try await reopened.read { db in
            try Row.fetchAll(db, sql: """
                SELECT json_extract(cleanupDisposition, '$.result') AS result, COUNT(*) AS dictations
                FROM recordings
                WHERE cleanupDisposition IS NOT NULL
                GROUP BY result ORDER BY result
                """).map { "\($0["result"] as String): \($0["dictations"] as Int)" }
        }
        XCTAssertEqual(counts, ["cleaned: 1", "original_kept: 1", "partly_cleaned: 1"])
    }

    /// History says a dictation was only partly cleaned, and why.
    func testHistoryNamesAPartlyCleanedDictation() {
        var recording = row(UUID(), timestamp: Date())
        recording.status = .completed
        recording.cleanupSource = .bedrock
        recording.cleanupDisposition = CleanupDisposition(chunks: 3, failedChunks: 1, retries: 1, reason: .serverError)
        let facts = DictationFacts(recording: recording)
        XCTAssertEqual(facts.warningChip, "Partly cleaned")
        XCTAssertTrue(facts.cleanupBadgeHelp.hasSuffix(" 1 part of 3 kept the words as spoken because the provider had a server error."),
                      facts.cleanupBadgeHelp)

        recording.cleanupDisposition = CleanupDisposition(chunks: 1, failedChunks: 0, retries: 0, reason: nil)
        XCTAssertNil(DictationFacts(recording: recording).warningChip)
    }
}
