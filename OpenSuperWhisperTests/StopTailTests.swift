import AVFoundation
import XCTest
@testable import OpenSuperWhisper

// Intent: the plan's faster-stop part. The 250 ms stop tail is skipped when
// the speech detector shows silence at key release; anything uncertain keeps
// it, and a stop is never slower than it was with the tail.

/// A decider whose verdict a test chooses. With no verdict it answers only
/// after `lateDelay`, after the tail has already ended.
final class ScriptedStopTailDecider: StopTailDeciding {
    private let lock = NSLock()
    private let answer: StopTailVerdict?
    private let lateDelay: TimeInterval
    private var seen: [StopTailAudio] = []
    private var prepares = 0

    init(answer: StopTailVerdict?, lateDelay: TimeInterval = 1) {
        self.answer = answer
        self.lateDelay = lateDelay
    }

    var audios: [StopTailAudio] { lock.withLock { seen } }
    var prepareCount: Int { lock.withLock { prepares } }

    func prepare() { lock.withLock { prepares += 1 } }

    func verdict(for audio: StopTailAudio) async -> StopTailVerdict {
        lock.withLock { seen.append(audio) }
        if let answer { return answer }
        try? await Task.sleep(nanoseconds: UInt64(lateDelay * 1_000_000_000))
        return .skip
    }
}

/// The recorder's stop with a decider: the tail ends at the earlier of its
/// timer and a verdict to skip it, and the capture closes exactly once.
@MainActor
final class StopTailRecorderTests: XCTestCase {
    private var directory: URL!
    private var hardware: ScriptedRecordingHardware!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-stoptail-\(UUID())")
        hardware = ScriptedRecordingHardware()
        UserDefaults.standard.removeObject(forKey: "reduceBackgroundAudio")
        UserDefaults.standard.removeObject(forKey: "playSoundOnRecordStart")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func record(seconds: Double, with recorder: AudioRecorder,
                        adaptive: Bool = true) async throws -> (UUID, ScriptedCapture) {
        let id = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: id, adaptiveStopTail: adaptive))
        let deadline = Date().addingTimeInterval(5)
        while hardware.captures.isEmpty || !recorder.isRecording, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let capture = try XCTUnwrap(hardware.captures.first)
        capture.feed(seconds: seconds)
        return (id, capture)
    }

    func testASkipVerdictEndsTheStopBeforeTheTail() async throws {
        let decider = ScriptedStopTailDecider(answer: .skip)
        let recorder = AudioRecorder(hardware: hardware, temporaryDirectory: directory, stopTail: 5, stopTailDecider: decider)
        let (id, capture) = try await record(seconds: 2, with: recorder)
        XCTAssertEqual(decider.prepareCount, 1, "The detector loads when the microphone opens")

        let started = ContinuousClock.now
        let url = await recorder.stopRecording(sessionID: id)
        let elapsed = started.duration(to: .now)

        XCTAssertNotNil(url)
        XCTAssertLessThan(elapsed, .seconds(2), "Ended by the verdict, not the 5 s tail")
        XCTAssertEqual(capture.finishCount, 1)
        let audio = try XCTUnwrap(decider.audios.first)
        XCTAssertEqual(audio.totalSeconds, 2, accuracy: 0.001, "It read all 2 s that were on disk")
        XCTAssertEqual(audio.samples.count, Int(StopTailRule.analyzedSeconds * 16_000), "Only the last 1.5 s")
        XCTAssertEqual(audio.unwrittenSeconds, 0, accuracy: 0.001, "The scripted capture writes everything at once")
    }

    /// Audio the microphone delivered before release but had not written is
    /// waited for, so the decision judges the audio up to the release.
    func testTheDecisionWaitsForAudioDeliveredBeforeReleaseToReachTheFile() async throws {
        let decider = ScriptedStopTailDecider(answer: .skip)
        let recorder = AudioRecorder(hardware: hardware, temporaryDirectory: directory, stopTail: 5, stopTailDecider: decider)
        let (id, capture) = try await record(seconds: 2, with: recorder)
        capture.hold(seconds: 0.1)

        async let url = recorder.stopRecording(sessionID: id)
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertTrue(decider.audios.isEmpty, "Nothing is judged while 100 ms before the release is unwritten")
        capture.feed(seconds: 0.1)
        let stopped = await url

        XCTAssertNotNil(stopped)
        let audio = try XCTUnwrap(decider.audios.first)
        XCTAssertEqual(audio.totalSeconds, 2.1, accuracy: 0.001, "It judged the audio once it reached the release")
        XCTAssertEqual(audio.releaseSeconds, 2.1, accuracy: 0.001)
    }

    /// Meetings and voice input to the filter assistant start without the
    /// adaptive tail: the decider is never asked and the whole tail runs.
    func testARecordingWithoutTheAdaptiveTailKeepsTheWholeTail() async throws {
        let decider = ScriptedStopTailDecider(answer: .skip)
        let recorder = AudioRecorder(hardware: hardware, temporaryDirectory: directory, stopTail: 0.4, stopTailDecider: decider)
        let (id, capture) = try await record(seconds: 2, with: recorder, adaptive: false)

        let started = ContinuousClock.now
        let url = await recorder.stopRecording(sessionID: id)
        let elapsed = started.duration(to: .now)

        XCTAssertNotNil(url)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(400))
        XCTAssertEqual(decider.prepareCount, 0)
        XCTAssertTrue(decider.audios.isEmpty)
        XCTAssertEqual(capture.finishCount, 1)
    }

    func testAKeepVerdictWaitsForTheWholeTail() async throws {
        let decider = ScriptedStopTailDecider(answer: .keep(.speech))
        let recorder = AudioRecorder(hardware: hardware, temporaryDirectory: directory, stopTail: 0.4, stopTailDecider: decider)
        let (id, capture) = try await record(seconds: 2, with: recorder)

        let started = ContinuousClock.now
        let url = await recorder.stopRecording(sessionID: id)
        let elapsed = started.duration(to: .now)

        XCTAssertNotNil(url)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(400))
        XCTAssertEqual(capture.finishCount, 1)
    }

    /// A detector slower than the tail never makes the stop slower, and its
    /// late skip does not close the capture a second time.
    func testALateVerdictNeitherDelaysTheStopNorClosesTwice() async throws {
        let decider = ScriptedStopTailDecider(answer: nil, lateDelay: 0.5)
        let recorder = AudioRecorder(hardware: hardware, temporaryDirectory: directory, stopTail: 0.1, stopTailDecider: decider)
        let (id, capture) = try await record(seconds: 2, with: recorder)

        let started = ContinuousClock.now
        let url = await recorder.stopRecording(sessionID: id)
        let elapsed = started.duration(to: .now)

        XCTAssertNotNil(url)
        XCTAssertLessThan(elapsed, .milliseconds(450), "The 0.1 s tail ended it, not the 0.5 s verdict")
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertEqual(capture.finishCount, 1)
    }
}

/// The rule on its own inputs, with no detector.
final class StopTailRuleTests: XCTestCase {
    private func audio(seconds: Double, unwritten: Double, level: Float = 0) -> StopTailAudio {
        StopTailAudio(samples: [Float](repeating: level, count: Int(seconds * 16_000)), totalSeconds: 10,
                      releaseSeconds: 10 + unwritten)
    }

    func testMoreThan30MillisecondsUnwrittenBeforeTheReleaseKeepsTheTail() {
        XCTAssertEqual(StopTailRule.verdict(for: audio(seconds: 1.5, unwritten: 0.05), speech: []), .keep(.unwritten))
        XCTAssertEqual(StopTailRule.verdict(for: audio(seconds: 1.5, unwritten: 0.02), speech: []), .skip)
    }

    /// A sound in the last few milliseconds, shorter than one 20 ms frame,
    /// is judged too.
    func testASoundInTheLastPartialFrameKeepsTheTail() {
        var samples = [Float](repeating: 0.001, count: 24_000 + 100)
        for index in (samples.count - 100)..<samples.count { samples[index] = 0.3 }
        let audio = StopTailAudio(samples: samples, totalSeconds: 10, releaseSeconds: 10)
        XCTAssertEqual(StopTailRule.verdict(for: audio, speech: []), .keep(.speech))
    }

    func testLessThanHalfASecondOnDiskKeepsTheTail() {
        XCTAssertEqual(StopTailRule.verdict(for: audio(seconds: 0.4, unwritten: 0), speech: []), .keep(.tooShort))
    }

    func testSpeechEndingLessThan300MillisecondsBeforeTheEndKeepsTheTail() {
        let speech = [SpeechInterval(start: 0.2, end: 1.25)]
        XCTAssertEqual(StopTailRule.verdict(for: audio(seconds: 1.5, unwritten: 0), speech: speech), .keep(.speech))
        let earlier = [SpeechInterval(start: 0.2, end: 1.15)]
        XCTAssertEqual(StopTailRule.verdict(for: audio(seconds: 1.5, unwritten: 0), speech: earlier), .skip)
    }
}

/// The real bundled Silero detector on real speech, `jfk.wav`.
final class SileroStopTailTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    private func jfk() async throws -> [Float] {
        let samples = try await WhisperEngine().convertAudioToPCM(fileURL: Self.root.appendingPathComponent("jfk.wav"))
        return try XCTUnwrap(samples)
    }

    private func verdict(_ samples: ArraySlice<Float>) async -> StopTailVerdict {
        let window = samples.suffix(Int(StopTailRule.analyzedSeconds * 16_000))
        let audio = StopTailAudio(samples: Array(window), totalSeconds: Double(samples.count) / 16_000,
                                  releaseSeconds: Double(samples.count) / 16_000)
        return await SileroStopTailDecider().verdict(for: audio)
    }

    private func at(_ seconds: Double) -> Int { Int(seconds * 16_000) }

    /// Released mid-word, in "fellow Americans" (jfk.wav, speech from about
    /// 0.3 s to 2.0 s).
    func testAReleaseMidWordKeepsTheTail() async throws {
        let samples = try await jfk()
        let verdict = await verdict(samples[0..<at(1.6)])
        XCTAssertEqual(verdict, .keep(.speech))
    }

    /// Released in the pause after "Americans," which the speaker holds
    /// from about 2.1 s to 3.25 s, before "ask not" (jfk.wav).
    func testAReleaseInAPauseSkipsTheTail() async throws {
        let samples = try await jfk()
        let verdict = await verdict(samples[0..<at(3.1)])
        XCTAssertEqual(verdict, .skip)
    }

    /// The same pause with the start of the next words, "ask not", spoken
    /// 14 dB softer in its last 200 ms: a soft word keeps the tail. At 14 dB
    /// down the word is still about 14 dB above this clip's background
    /// noise; 26 dB down it sits within 2 dB of the noise, where no speech
    /// is left to keep.
    func testASoftWordAtTheEndOfAPauseKeepsTheTail() async throws {
        let samples = try await jfk()
        var released = Array(samples[0..<at(3.1)])
        let soft = samples[at(3.3)..<at(3.5)].map { $0 * 0.2 }
        released.replaceSubrange((released.count - soft.count)..<released.count, with: soft)
        let verdict = await verdict(released[...])
        XCTAssertEqual(verdict, .keep(.speech))
    }
}

/// A provider that returns the words it was given; only its identity matters here.
private final class EchoCleanupProvider: TranscriptCleanupProviding {
    let providerID: CleanupProviderID

    init(_ providerID: CleanupProviderID) {
        self.providerID = providerID
    }

    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        CleanupProviderResult(text: transcript, inputTokens: 1, outputTokens: 1, modelID: "echo")
    }
}

/// The key-down warm request: where it goes, what it carries, and when.
final class CleanupConnectionWarmerTests: XCTestCase {
    override func setUp() {
        ProviderFixtureProtocol.reset()
    }

    override func tearDown() {
        ProviderFixtureProtocol.reset()
    }

    func testEachRemoteProviderIsWarmedAtTheHostCleanupSendsToAndNothingElse() {
        let prefs = AppPreferences.shared
        let saved = (prefs.bedrockRegion, prefs.ollamaBaseURL, prefs.azureOpenAIEndpoint, prefs.openAICompatibleBaseURL)
        defer {
            prefs.bedrockRegion = saved.0
            prefs.ollamaBaseURL = saved.1
            prefs.azureOpenAIEndpoint = saved.2
            prefs.openAICompatibleBaseURL = saved.3
        }
        prefs.bedrockRegion = "us-west-2"
        prefs.ollamaBaseURL = "http://localhost:11434"
        prefs.azureOpenAIEndpoint = "https://contoso.openai.azure.com"
        prefs.openAICompatibleBaseURL = "https://cleanup.example.com:8443/v1"

        XCTAssertEqual(CleanupConnectionWarmer.origin(for: .bedrock, preferences: prefs)?.absoluteString,
                       "https://bedrock-runtime.us-west-2.amazonaws.com/")
        XCTAssertEqual(CleanupConnectionWarmer.origin(for: .anthropic, preferences: prefs)?.absoluteString, "https://api.anthropic.com/")
        XCTAssertEqual(CleanupConnectionWarmer.origin(for: .openAI, preferences: prefs)?.absoluteString, "https://api.openai.com/")
        XCTAssertEqual(CleanupConnectionWarmer.origin(for: .azureOpenAI, preferences: prefs)?.absoluteString,
                       "https://contoso.openai.azure.com/")
        XCTAssertEqual(CleanupConnectionWarmer.origin(for: .openAICompatible, preferences: prefs)?.absoluteString,
                       "https://cleanup.example.com:8443/")
        XCTAssertNil(CleanupConnectionWarmer.origin(for: .ollama, preferences: prefs), "A server on this Mac has nothing to warm")

        // Addresses cleanup itself refuses are not warmed either.
        prefs.azureOpenAIEndpoint = "https://contoso.openai.azure.com/openai/deployments/x?api-version=1"
        XCTAssertNil(CleanupConnectionWarmer.origin(for: .azureOpenAI, preferences: prefs))
        prefs.openAICompatibleBaseURL = "http://cleanup.example.com/v1"
        XCTAssertNil(CleanupConnectionWarmer.origin(for: .openAICompatible, preferences: prefs), "Remote plain HTTP is refused by cleanup")
        prefs.openAICompatibleBaseURL = "https://127.0.0.1:8443/v1"
        XCTAssertNil(CleanupConnectionWarmer.origin(for: .openAICompatible, preferences: prefs), "HTTPS on this Mac is not warmed")
        prefs.bedrockRegion = "us-east-1/../evil"
        XCTAssertNil(CleanupConnectionWarmer.origin(for: .bedrock, preferences: prefs))
    }

    func testTheWarmRequestIsAHeadWithNoKeyCookieOrBody() {
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 404, body: "") }
        let done = expectation(description: "warm request finished")
        CleanupConnectionWarmer.warm(URL(string: "https://bedrock-runtime.us-east-1.amazonaws.com/")!,
                                     on: ProviderFixtureProtocol.session()) { done.fulfill() }
        wait(for: [done], timeout: 5)

        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 1)
        let sent = ProviderFixtureProtocol.requests[0]
        XCTAssertEqual(sent.request.httpMethod, "HEAD")
        XCTAssertEqual(sent.request.url?.absoluteString, "https://bedrock-runtime.us-east-1.amazonaws.com/")
        XCTAssertNil(sent.request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(sent.request.value(forHTTPHeaderField: "x-api-key"))
        XCTAssertFalse(sent.request.httpShouldHandleCookies)
        XCTAssertTrue(sent.body.isEmpty)
    }

    func testTheWarmRequestFollowsNoRedirect() {
        ProviderFixtureProtocol.handler = { request, _ in
            request.url?.host == "api.anthropic.com" ? .redirect(to: "https://elsewhere.example.com/") : .http(status: 200, body: "")
        }
        let done = expectation(description: "warm request finished")
        CleanupConnectionWarmer.warm(URL(string: "https://api.anthropic.com/")!, on: ProviderFixtureProtocol.session()) { done.fulfill() }
        wait(for: [done], timeout: 5)

        XCTAssertEqual(ProviderFixtureProtocol.requests.map { $0.request.url?.host }, ["api.anthropic.com"])
    }

    /// Repeated presses while one warm-up hangs send no second request, so
    /// warm-ups never take both of a provider session's connections.
    func testAWarmUpStillOnItsWayIsNotSentAgain() {
        ProviderFixtureProtocol.handler = { _, _ in .hang }
        let origin = URL(string: "https://warm-\(UUID().uuidString.lowercased()).example.com/")!
        let session = ProviderFixtureProtocol.session()
        CleanupConnectionWarmer.warm(origin, on: session)
        CleanupConnectionWarmer.warm(origin, on: session)
        CleanupConnectionWarmer.warm(origin, on: session)
        let settled = expectation(description: "requests had time to start")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { settled.fulfill() }
        wait(for: [settled], timeout: 2)

        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 1)
        session.invalidateAndCancel()
    }

    /// A warm-up needs a provider the latest cleanup reached with a key and
    /// budget, cleanup on for the app, and an unspent Bedrock budget.
    func testTheConnectionIsWarmedOnlyForACleanupThatWouldReachTheProvider() async {
        var enabled = true
        var rule: TargetAppRule?
        var resolve: () throws -> any TranscriptCleanupProviding = { throw CleanupProviderError.missingCredential("Bedrock") }
        var budget: BedrockBudgetStatus?
        let warmed = Locked<[CleanupProviderID]>([])
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { enabled },
            providerResolver: { try resolve() },
            vocabularyProvider: { [] }, appRuleProvider: { _ in rule }, bedrockBudgetProvider: { budget },
            filterProvider: { .builtIn(.everyday) }, failureRecorder: { _ in },
            connectionWarmer: { id in warmed.mutate { $0.append(id) } }
        )
        func press() async {
            pipeline.warmConnectionIfRequested(targetBundleID: "com.example.notes")
            try? await Task.sleep(nanoseconds: 200_000_000)
        }

        await press()
        XCTAssertEqual(warmed.value, [], "No cleanup has reached a provider yet")
        _ = await pipeline.finalize("No key saved yet.")
        await press()
        XCTAssertEqual(warmed.value, [], "The latest cleanup found no key")

        resolve = { EchoCleanupProvider(.bedrock) }
        _ = await pipeline.finalize("Now with a key.")
        await press()
        XCTAssertEqual(warmed.value, [.bedrock])

        budget = BedrockBudgetStatus(spentUSD: 0.25, limitUSD: 0.25)
        await press()
        XCTAssertEqual(warmed.value, [.bedrock], "A spent Bedrock budget sends nothing")
        budget = nil

        enabled = false
        await press()
        XCTAssertEqual(warmed.value, [.bedrock], "Cleanup off: nothing is sent")
        enabled = true
        rule = TargetAppRule(bundleID: "com.example.notes", appName: "Notes", cleanupBehavior: .disabled)
        await press()
        XCTAssertEqual(warmed.value, [.bedrock], "The app's rule turns cleanup off: nothing is sent")
    }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    var value: Value { lock.withLock { stored } }

    func mutate(_ change: (inout Value) -> Void) {
        lock.withLock { change(&stored) }
    }
}
