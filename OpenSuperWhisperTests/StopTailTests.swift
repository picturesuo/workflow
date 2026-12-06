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

    private func record(seconds: Double, with recorder: AudioRecorder) async throws -> (UUID, ScriptedCapture) {
        let id = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: id))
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
        StopTailAudio(samples: [Float](repeating: level, count: Int(seconds * 16_000)), totalSeconds: 10, unwrittenSeconds: unwritten)
    }

    func testMoreThan200MillisecondsOfUnwrittenAudioKeepsTheTail() {
        XCTAssertEqual(StopTailRule.verdict(for: audio(seconds: 1.5, unwritten: 0.25), speech: []), .keep(.unwritten))
        XCTAssertEqual(StopTailRule.verdict(for: audio(seconds: 1.5, unwritten: 0.2), speech: []), .skip)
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
        try XCTUnwrap(try await WhisperEngine().convertAudioToPCM(fileURL: Self.root.appendingPathComponent("jfk.wav")))
    }

    private func verdict(_ samples: ArraySlice<Float>) async -> StopTailVerdict {
        let window = samples.suffix(Int(StopTailRule.analyzedSeconds * 16_000))
        let audio = StopTailAudio(samples: Array(window), totalSeconds: Double(samples.count) / 16_000, unwrittenSeconds: 0)
        return await SileroStopTailDecider().verdict(for: audio)
    }

    private func at(_ seconds: Double) -> Int { Int(seconds * 16_000) }

    /// Released mid-word, in "Americans" (jfk.wav, about 3.0 s).
    func testAReleaseMidWordKeepsTheTail() async throws {
        let samples = try await jfk()
        let verdict = await verdict(samples[0..<at(3.0)])
        XCTAssertEqual(verdict, .keep(.speech))
    }

    /// Released in the pause after "Americans," which the speaker holds
    /// from about 3.3 s to 4.3 s (jfk.wav).
    func testAReleaseInAPauseSkipsTheTail() async throws {
        let samples = try await jfk()
        let verdict = await verdict(samples[0..<at(4.1)])
        XCTAssertEqual(verdict, .skip)
    }

    /// The same pause with the start of the next words spoken 26 dB softer
    /// in its last 200 ms: a soft word keeps the tail.
    func testASoftWordAtTheEndOfAPauseKeepsTheTail() async throws {
        let samples = try await jfk()
        var released = Array(samples[0..<at(4.1)])
        let soft = samples[at(4.3)..<at(4.5)].map { $0 * 0.05 }
        released.replaceSubrange((released.count - soft.count)..<released.count, with: soft)
        let verdict = await verdict(released[...])
        XCTAssertEqual(verdict, .keep(.speech))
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

    func testEachRemoteProviderIsWarmedAtItsCleanupOriginAndLocalServersAreNot() {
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
        prefs.azureOpenAIEndpoint = "https://contoso.openai.azure.com/openai/deployments/x?api-version=1"
        prefs.openAICompatibleBaseURL = "http://cleanup.example.com/v1"

        XCTAssertEqual(CleanupConnectionWarmer.origin(for: .bedrock, preferences: prefs)?.absoluteString,
                       "https://bedrock-runtime.us-west-2.amazonaws.com/")
        XCTAssertEqual(CleanupConnectionWarmer.origin(for: .anthropic, preferences: prefs)?.absoluteString, "https://api.anthropic.com/")
        XCTAssertEqual(CleanupConnectionWarmer.origin(for: .openAI, preferences: prefs)?.absoluteString, "https://api.openai.com/")
        XCTAssertEqual(CleanupConnectionWarmer.origin(for: .azureOpenAI, preferences: prefs)?.absoluteString,
                       "https://contoso.openai.azure.com/")
        XCTAssertNil(CleanupConnectionWarmer.origin(for: .ollama, preferences: prefs), "A server on this Mac has nothing to warm")
        XCTAssertNil(CleanupConnectionWarmer.origin(for: .openAICompatible, preferences: prefs), "Remote plain HTTP is refused by cleanup")
        prefs.bedrockRegion = "us-east-1/../evil"
        XCTAssertNil(CleanupConnectionWarmer.origin(for: .bedrock, preferences: prefs))
    }

    func testTheWarmRequestIsAHeadWithNoKeyOrBody() {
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
        XCTAssertTrue(sent.body.isEmpty)
    }

    func testTheConnectionIsWarmedOnlyForADictationThatWouldBeCleanedUp() {
        var enabled = false
        var rule: TargetAppRule?
        var warms = 0
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { enabled },
            providerResolver: { throw CleanupProviderError.missingCredential("none") },
            vocabularyProvider: { [] }, appRuleProvider: { _ in rule }, bedrockBudgetProvider: { nil },
            filterProvider: { .builtIn(.everyday) }, failureRecorder: { _ in },
            connectionWarmer: { warms += 1 }
        )
        pipeline.warmConnectionIfRequested(targetBundleID: "com.example.notes")
        XCTAssertEqual(warms, 0, "Cleanup off: nothing is sent")
        enabled = true
        pipeline.warmConnectionIfRequested(targetBundleID: "com.example.notes")
        XCTAssertEqual(warms, 1)
        rule = TargetAppRule(bundleID: "com.example.notes", appName: "Notes", cleanupBehavior: .disabled)
        pipeline.warmConnectionIfRequested(targetBundleID: "com.example.notes")
        XCTAssertEqual(warms, 1, "The app's rule turns cleanup off: nothing is sent")
    }
}
