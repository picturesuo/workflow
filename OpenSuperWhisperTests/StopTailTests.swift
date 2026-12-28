import AVFoundation
import Network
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
    private var judging: (() -> Void)?

    init(answer: StopTailVerdict?, lateDelay: TimeInterval = 1) {
        self.answer = answer
        self.lateDelay = lateDelay
    }

    var audios: [StopTailAudio] { lock.withLock { seen } }
    var prepareCount: Int { lock.withLock { prepares } }

    func prepare() { lock.withLock { prepares += 1 } }

    /// Runs after the audio is read and before the verdict, as a capture
    /// that goes on writing while the detector works.
    func whileJudging(_ action: @escaping () -> Void) { lock.withLock { judging = action } }

    func verdict(for audio: StopTailAudio) async -> StopTailVerdict {
        let action = lock.withLock { seen.append(audio); return judging }
        action?()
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

    /// A skipped tail is replaced by the last 0.25 s of the audio the
    /// decision judged, repeated, so the recognizer reads the recording's end
    /// as it would the room after it (digital silence instead lost a
    /// sentence's last words on public LibriSpeech in a noisy room); a kept
    /// tail is the microphone's own audio and gets none. The capture writes
    /// 0.03 s more while the decision judges, so the file's end is not the
    /// judged end: the 220 Hz tone repeats every 0.05 s, and 0.03 s puts the
    /// two ends at different phases.
    func testASkippedTailEndsTheRecordingWithTheJudgedEndRepeated() async throws {
        for (answer, padded) in [(StopTailVerdict.skip, true), (.keep(.speech), false)] {
            hardware = ScriptedRecordingHardware()
            let decider = ScriptedStopTailDecider(answer: answer)
            let recorder = AudioRecorder(hardware: hardware, temporaryDirectory: directory, stopTail: 0.25, stopTailDecider: decider)
            let (id, capture) = try await record(seconds: 2, with: recorder)
            decider.whileJudging { capture.feed(seconds: 0.03) }
            let stopped = await recorder.stopRecording(sessionID: id)
            let url = try XCTUnwrap(stopped)

            let file = try AVAudioFile(forReading: url)
            XCTAssertEqual(file.length, padded ? 36_480 : 32_480, "\(answer.code): 2.03 s of tone, then 0.25 s more only when skipped")
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            XCTAssertGreaterThan(samples[31_480..<32_480].map(abs).max() ?? 0, 0.1, "\(answer.code): the tone is untouched")
            if padded {
                let judged = try XCTUnwrap(decider.audios.first).samples.suffix(4_000)
                XCTAssertNotEqual(Array(samples[28_480..<32_480]), Array(judged), "The file's own end differs from the judged end")
                XCTAssertEqual(Array(samples[32_480...]), Array(judged), "The added end is the judged audio's last 0.25 s, sample for sample")
            }
        }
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

    /// Meetings start without the adaptive tail: the decider is never asked
    /// and the whole tail runs.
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
    private let quiet = [Float](repeating: 0.02, count: 46)

    /// A word for the first 0.3 s, then a quiet room 40 dB below it.
    private func audio(seconds: Double, unwritten: Double) -> StopTailAudio {
        let count = Int(seconds * 16_000)
        let samples = (0..<count).map { $0 < 4_800 ? Float(0.3) : 0.003 }
        return StopTailAudio(samples: samples, totalSeconds: 10, releaseSeconds: 10 + unwritten)
    }

    func testMoreThan30MillisecondsUnwrittenBeforeTheReleaseKeepsTheTail() {
        XCTAssertEqual(StopTailRule.verdict(for: audio(seconds: 1.5, unwritten: 0.05), probabilities: quiet), .keep(.unwritten))
        XCTAssertEqual(StopTailRule.verdict(for: audio(seconds: 1.5, unwritten: 0.02), probabilities: quiet), .skip)
    }

    /// A sound in the last few milliseconds, shorter than one 20 ms frame,
    /// is judged too.
    func testASoundInTheLastPartialFrameKeepsTheTail() {
        var samples = [Float](repeating: 0.001, count: 24_000 + 100)
        for index in (samples.count - 100)..<samples.count { samples[index] = 0.3 }
        let audio = StopTailAudio(samples: samples, totalSeconds: 10, releaseSeconds: 10)
        XCTAssertEqual(StopTailRule.verdict(for: audio, probabilities: quiet), .keep(.speech))
    }

    /// Loudness vouches for a quiet end only where speech stood at least
    /// 24 dB above the room's floor for 100 ms: with the word only 20 dB
    /// above it, even beside a 20 ms click 30 dB above it, or with no word
    /// in the 1.5 s at all, the tail is kept whatever the detector says.
    /// Silero's probabilities for a word begun in noise fall on either side
    /// of its limit from one Mac to another.
    func testANoisyRoomKeepsTheTail() {
        func audio(wordAboveFloorDecibels: Float?, clickAboveFloorDecibels: Float? = nil) -> StopTailAudio {
            let floor: Float = 0.003
            let word = wordAboveFloorDecibels.map { floor * powf(10, $0 / 20) } ?? floor
            let click = clickAboveFloorDecibels.map { floor * powf(10, $0 / 20) }
            let samples = (0..<24_000).map { index -> Float in
                if let click, (8_000..<8_320).contains(index) { return click }
                return index < 4_800 ? word : floor
            }
            return StopTailAudio(samples: samples, totalSeconds: 10, releaseSeconds: 10)
        }
        XCTAssertEqual(StopTailRule.verdict(for: audio(wordAboveFloorDecibels: 20), probabilities: quiet), .keep(.noisy))
        XCTAssertEqual(StopTailRule.verdict(for: audio(wordAboveFloorDecibels: 20, clickAboveFloorDecibels: 30), probabilities: quiet),
                       .keep(.noisy))
        XCTAssertEqual(StopTailRule.verdict(for: audio(wordAboveFloorDecibels: nil), probabilities: quiet), .keep(.noisy))
        XCTAssertEqual(StopTailRule.verdict(for: audio(wordAboveFloorDecibels: 26), probabilities: quiet), .skip)
    }

    func testLessThanHalfASecondOnDiskKeepsTheTail() {
        XCTAssertEqual(StopTailRule.verdict(for: audio(seconds: 0.4, unwritten: 0), probabilities: quiet), .keep(.tooShort))
    }

    /// The last 0.3 s is ten 32 ms windows. Speech in any of them keeps the
    /// tail, however briefly; speech only before them does not.
    func testASpeechWindowInTheLast300MillisecondsKeepsTheTail() {
        var lastWindow = quiet
        lastWindow[lastWindow.count - 1] = 0.6
        XCTAssertEqual(StopTailRule.verdict(afterProbabilities: lastWindow), .keep(.speech))
        var tenthFromEnd = quiet
        tenthFromEnd[tenthFromEnd.count - 10] = 0.36
        XCTAssertEqual(StopTailRule.verdict(afterProbabilities: tenthFromEnd), .keep(.speech))
        var eleventhFromEnd = quiet
        eleventhFromEnd[eleventhFromEnd.count - 11] = 0.99
        XCTAssertEqual(StopTailRule.verdict(afterProbabilities: eleventhFromEnd), .skip)
    }

    /// The detector judges whole 512-sample windows ending on the last sample.
    func testTheDetectorSeesWholeWindowsEndingAtTheRelease() {
        let samples = (0..<24_100).map(Float.init)
        let input = StopTailRule.detectorInput(samples)
        XCTAssertEqual(input.count, 24_064, "47 windows of 512")
        XCTAssertEqual(input.last, 24_099)
    }
}

/// The real bundled Silero detector on real speech, `jfk.wav`: speech from
/// about 0.3 s to 2.0 s ("And so my fellow Americans"), a pause to about
/// 3.25 s, then "ask not".
final class SileroStopTailTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    private func jfk() async throws -> [Float] {
        let samples = try await SpeechAudioReader.samples(of: Self.root.appendingPathComponent("jfk.wav"))
        return try XCTUnwrap(samples)
    }

    private func window(_ samples: ArraySlice<Float>) -> [Float] {
        Array(samples.suffix(Int(StopTailRule.analyzedSeconds * 16_000)))
    }

    /// The whole decision, detector and loudness, on audio ending at the release.
    private func verdict(_ samples: ArraySlice<Float>) async -> StopTailVerdict {
        let audio = StopTailAudio(samples: window(samples), totalSeconds: Double(samples.count) / 16_000,
                                  releaseSeconds: Double(samples.count) / 16_000)
        return await SileroStopTailDecider().verdict(for: audio)
    }

    /// The detector's verdict alone, without the loudness check, so a test
    /// shows what the detector hears.
    private func detectorVerdict(_ samples: ArraySlice<Float>) async throws -> StopTailVerdict {
        let input = StopTailRule.detectorInput(window(samples))
        let probabilities = try await SileroSpeechDetector().speechProbabilities(inSamples: input)
        return StopTailRule.verdict(afterProbabilities: probabilities)
    }

    private func at(_ seconds: Double) -> Int { Int(seconds * 16_000) }

    /// Released mid-word, in "fellow Americans".
    func testAReleaseMidWordKeepsTheTail() async throws {
        let samples = try await jfk()
        let verdict = await verdict(samples[0..<at(1.6)])
        XCTAssertEqual(verdict, .keep(.speech))
    }

    /// Released in the pause after "Americans".
    func testAReleaseInAPauseSkipsTheTail() async throws {
        let samples = try await jfk()
        let verdict = await verdict(samples[0..<at(3.1)])
        XCTAssertEqual(verdict, .skip)
    }

    /// Released 150 ms into "ask", a word begun too recently for
    /// the segments' 250 ms minimum speech length: the detector alone keeps
    /// the tail.
    func testAWordBegunJustBeforeTheReleaseKeepsTheTail() async throws {
        let samples = try await jfk()
        let verdict = try await detectorVerdict(samples[0..<at(3.4)])
        XCTAssertEqual(verdict, .keep(.speech))
    }

    /// The pause, ending in the first 200 ms of "ask" spoken softer. 6 dB
    /// down the detector alone keeps the tail (its highest probability there
    /// was 0.39); 10 and 14 dB down only the loudness check hears it. 20 dB
    /// down, about 8 dB above this clip's noise, neither does, and the
    /// recognizer is not checked at that level here.
    func testASoftWordAtTheEndOfAPauseKeepsTheTail() async throws {
        let samples = try await jfk()
        func released(downDecibels: Float) -> ArraySlice<Float> {
            var released = Array(samples[0..<at(3.1)])
            let gain = powf(10, -downDecibels / 20)
            let soft = samples[at(3.25)..<at(3.45)].map { $0 * gain }
            released.replaceSubrange((released.count - soft.count)..<released.count, with: soft)
            return released[...]
        }
        let whole = await verdict(released(downDecibels: 14))
        XCTAssertEqual(whole, .keep(.speech))
        let detector = try await detectorVerdict(released(downDecibels: 6))
        XCTAssertEqual(detector, .keep(.speech))
    }

    /// The pause, ending in the first 60 ms of "ask" spoken 10 dB softer,
    /// with noise 30 dB below the speech: a word begun just before the
    /// release, as one on the public benchmark was cut there. Its end is
    /// under the quiet margin, so the loudness check keeps the tail only
    /// because the end rises above the pause, whatever the detector says.
    func testAWordRisingOutOfAPauseKeepsTheTailWithoutTheDetector() async throws {
        let samples = try await jfk()
        var released = Array(samples[0..<at(3.1)])
        let gain = powf(10, -10 / Float(20))
        let onset = samples[at(3.25)..<(at(3.25) + 960)].map { $0 * gain }
        released.replaceSubrange((released.count - onset.count)..<released.count, with: onset)
        let noisy = StopTailNoise.mix(released, speechToNoiseDecibels: 30)
        let audio = StopTailAudio(samples: window(noisy[...]), totalSeconds: Double(noisy.count) / 16_000,
                                  releaseSeconds: Double(noisy.count) / 16_000)
        XCTAssertEqual(StopTailRule.keepBeforeDetection(for: audio), .keep(.speech))
    }

    /// With steady noise 10 dB below the speech, "ask" begun 150 ms before
    /// the release is about 12 dB above the noise, and Silero's probabilities
    /// for it fell on either side of its limit on two Macs. The whole
    /// decision keeps the tail there, and in the pause before it too. With
    /// noise 30 dB below, the pause still skips it.
    func testInANoisyRoomTheTailIsKept() async throws {
        let jfk = try await jfk()
        let noisy = StopTailNoise.mix(jfk, speechToNoiseDecibels: 10)
        let inWord = await verdict(noisy[0..<at(3.4)])
        XCTAssertNotEqual(inWord, .skip)
        let inPause = await verdict(noisy[0..<at(3.1)])
        XCTAssertEqual(inPause, .keep(.noisy))
        let quietRoom = StopTailNoise.mix(jfk, speechToNoiseDecibels: 30)
        let inQuietPause = await verdict(quietRoom[0..<at(3.1)])
        XCTAssertEqual(inQuietPause, .skip)
    }
}

/// Repeatable steady noise for testing the stop decision in a noisy room.
enum StopTailNoise {
    /// `samples` with white noise added `speechToNoiseDecibels` below the
    /// power of its speech (20 ms frames within 20 dB of the loudest), from a
    /// fixed seed so every run hears the same noise.
    static func mix(_ samples: [Float], speechToNoiseDecibels: Float) -> [Float] {
        let frames = stride(from: 0, to: samples.count - 319, by: 320).map { start in
            samples[start..<(start + 320)].reduce(0) { $0 + $1 * $1 } / 320
        }
        let loudest = frames.max() ?? 0
        let speech = frames.filter { $0 >= loudest / 100 }
        let speechPower = speech.isEmpty ? 0 : speech.reduce(0, +) / Float(speech.count)
        let noiseRMS = sqrtf(speechPower / powf(10, speechToNoiseDecibels / 10))
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func uniform() -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (Float(state >> 40) + 0.5) / Float(1 << 24)
        }
        return samples.map { sample in
            // Box-Muller: a normal draw from two uniform ones.
            let normal = sqrtf(-2 * logf(uniform())) * cosf(2 * .pi * uniform())
            return sample + noiseRMS * normal
        }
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

    /// A dictation start warms the selected provider only once its key has
    /// brought back a cleaned part, remembered across launches, and never
    /// loads a key itself. It sends nothing with cleanup off or past
    /// Bedrock's monthly stop; a server on this Mac has no origin to warm,
    /// which `testEachRemoteProviderIsWarmedAtTheHostCleanupSendsToAndNothingElse` owns.
    func testADictationStartWarmsOnlyAProviderWhoseKeyHasWorked() async {
        var enabled = true
        var selected = CleanupProviderID.anthropic
        var resolve: () throws -> any TranscriptCleanupProviding = { throw CleanupProviderError.missingCredential("Anthropic") }
        var budget: BedrockBudgetStatus?
        let saved = Locked<CleanupProviderID?>(nil)
        let warmed = Locked<[CleanupProviderID]>([])
        var resolving = false
        func launch() -> TranscriptCleanupPipeline {
            TranscriptCleanupPipeline(
                isEnabled: { enabled },
                providerResolver: {
                    XCTAssertTrue(resolving, "A warm-up must not resolve the provider, which loads its key")
                    return try resolve()
                },
                vocabularyProvider: { [] }, bedrockBudgetProvider: { budget },
                filterProvider: { .builtIn(.everyday) }, failureRecorder: { _ in },
                selectedProviderID: { selected },
                workingKeyProvider: { saved.value },
                recordWorkingKey: { id in saved.mutate { $0 = id } },
                connectionWarmer: { id in warmed.mutate { $0.append(id) } }
            )
        }
        func press(_ pipeline: TranscriptCleanupPipeline) async {
            pipeline.warmConnectionIfRequested()
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        func clean(_ pipeline: TranscriptCleanupPipeline, _ words: String) async {
            resolving = true
            _ = await pipeline.finalize(words)
            resolving = false
        }

        var pipeline = launch()
        await press(pipeline)
        XCTAssertEqual(warmed.value, [], "No key has worked on this Mac yet")
        await clean(pipeline, "No key saved yet.")
        await press(pipeline)
        XCTAssertEqual(warmed.value, [], "The cleanup found no key")

        resolve = { EchoCleanupProvider(.anthropic) }
        await clean(pipeline, "Now with a key.")
        pipeline = launch()
        await press(pipeline)
        XCTAssertEqual(warmed.value, [.anthropic], "The first dictation after a relaunch is warmed")

        selected = .bedrock
        await press(pipeline)
        XCTAssertEqual(warmed.value, [.anthropic], "A newly chosen provider waits for its key to work")
        resolve = { EchoCleanupProvider(.bedrock) }
        await clean(pipeline, "Bedrock with a key.")
        budget = BedrockBudgetStatus(spentUSD: 0.25, limitUSD: 0.25)
        await press(pipeline)
        XCTAssertEqual(warmed.value, [.anthropic], "A spent Bedrock budget sends nothing")
        budget = nil
        await press(pipeline)
        XCTAssertEqual(warmed.value, [.anthropic, .bedrock])

        enabled = false
        await press(pipeline)
        XCTAssertEqual(warmed.value, [.anthropic, .bedrock], "Cleanup off: nothing is sent")
        enabled = true

        resolve = { throw CleanupProviderError.missingCredential("Bedrock") }
        await clean(pipeline, "The key was removed.")
        await press(pipeline)
        XCTAssertEqual(warmed.value, [.anthropic, .bedrock], "Once the key is gone, nothing is sent")
    }

    /// The provider whose key worked is kept in WorkFlow's real settings, so a
    /// later launch, another process, reads it back and warms its first
    /// dictation; a cleanup that finds no key clears it.
    func testTheProviderWhoseKeyWorkedIsSavedForTheNextLaunch() async throws {
        let before = AppPreferences.shared.cleanupProviderWithWorkingKey
        defer { AppPreferences.shared.cleanupProviderWithWorkingKey = before }
        AppPreferences.shared.cleanupProviderWithWorkingKey = nil
        var resolve: () throws -> any TranscriptCleanupProviding = { EchoCleanupProvider(.anthropic) }
        let warmed = Locked<[CleanupProviderID]>([])
        func launch() -> TranscriptCleanupPipeline {
            TranscriptCleanupPipeline(
                isEnabled: { true }, providerResolver: { try resolve() },
                vocabularyProvider: { [] }, bedrockBudgetProvider: { nil },
                filterProvider: { .builtIn(.everyday) }, failureRecorder: { _ in },
                selectedProviderID: { .anthropic },
                workingKeyProvider: TranscriptCleanupPipeline.savedWorkingKey,
                recordWorkingKey: TranscriptCleanupPipeline.saveWorkingKey,
                connectionWarmer: { id in warmed.mutate { $0.append(id) } }
            )
        }
        func readInAnotherProcess() throws -> String? {
            let defaults = Process()
            defaults.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
            defaults.arguments = ["read", try XCTUnwrap(Bundle.main.bundleIdentifier), "cleanupProviderWithWorkingKey"]
            let output = Pipe()
            defaults.standardOutput = output
            defaults.standardError = Pipe()
            try defaults.run()
            defaults.waitUntilExit()
            guard defaults.terminationStatus == 0 else { return nil }
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        _ = await launch().finalize("A key that works.")
        XCTAssertEqual(try readInAnotherProcess(), CleanupProviderID.anthropic.rawValue)
        launch().warmConnectionIfRequested()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(warmed.value, [.anthropic], "The next launch warms its first dictation")

        resolve = { throw CleanupProviderError.missingCredential("Anthropic") }
        _ = await launch().finalize("The key was removed.")
        XCTAssertNil(try readInAnotherProcess(), "A cleanup with no key clears the saved provider")
    }

    /// A warm-up that never finishes its TLS handshake does not hold up the
    /// cleanup request sent after it to the same address on the same
    /// provider session. The stand-in server on this Mac stalls the first
    /// connection and closes every later one at once, so cleanup fails within
    /// milliseconds unless its request waits behind the stalled warm-up,
    /// which would take the warm-up's 5 s timeout.
    func testAStalledWarmUpDoesNotDelayTheCleanupRequestBehindIt() async throws {
        let server = try StallingServer()
        defer { server.stop() }
        let base = "https://127.0.0.1:\(server.port)/v1"
        let service = OpenAIChatCleanupService(providerID: .openAICompatible, baseURL: base, modelID: "stand-in",
                                               apiKey: "placeholder", timeout: 15)

        CleanupConnectionWarmer.warm(try XCTUnwrap(URL(string: "https://127.0.0.1:\(server.port)/")),
                                     on: .cleanup)
        try await server.waitForConnections(1)
        let started = ContinuousClock.now
        _ = try? await service.clean(transcript: "A stand-in dictation.", systemPrompt: "Return the text.")
        let elapsed = started.duration(to: .now)

        XCTAssertGreaterThanOrEqual(server.connections, 2, "The cleanup request opened a connection of its own")
        XCTAssertLessThan(elapsed, .seconds(2), "The cleanup request did not wait for the stalled warm-up")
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

/// A TCP server on this Mac that holds its first connection open without
/// answering, so a TLS handshake there never ends, and closes each later
/// connection as soon as it arrives.
private final class StallingServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "stalling-server")
    private let lock = NSLock()
    private var accepted: [NWConnection] = []

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            let first = self.lock.withLock { () -> Bool in
                self.accepted.append(connection)
                return self.accepted.count == 1
            }
            connection.start(queue: self.queue)
            if !first { connection.forceCancel() }
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else { throw URLError(.cannotConnectToHost) }
    }

    var port: UInt16 { listener.port?.rawValue ?? 0 }
    var connections: Int { lock.withLock { accepted.count } }

    func waitForConnections(_ count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while connections < count {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func stop() {
        listener.cancel()
        lock.withLock { accepted.forEach { $0.forceCancel() } }
    }
}
