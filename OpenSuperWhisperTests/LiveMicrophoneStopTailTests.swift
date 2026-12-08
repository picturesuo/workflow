import AVFoundation
import KeyboardShortcuts
import XCTest
@testable import OpenSuperWhisper

/// Opt-in check of the adaptive stop tail with the real microphone, in the
/// test host, whose launch skips credential migration and the adoption of
/// leftover recordings. It needs microphone access for the test host, and
/// keeps its recordings in a scratch folder deleted at the end. Set
/// `WF_LIVE_MIC` to a mode:
/// - played: plays the repository's `jfk.wav` aloud through the speakers and
///   records it on the standard capture path. Voice processing removes what
///   the Mac plays, so this mode cannot test that path.
/// - dictate: a person dictates on both capture paths. A spoken prompt names
///   each sentence; the person holds Option-backtick, says it, and lets go,
///   so the key's own sound lands in the recording as it does in WorkFlow.
///   Quit WorkFlow first, since it listens for the same keys.
/// Every release is judged afterwards against the finished recording: where
/// the detector hears speech in it, and where the release falls in it.
@MainActor
final class LiveMicrophoneStopTailTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    private struct Row: Encodable {
        let path: String
        /// finished: the speech had ended at least 0.3 s before the release;
        /// speaking: speech was under way 30 ms before it; between: neither.
        let release: String
        let verdict: String
        /// Audio the microphone had delivered by the release but the file
        /// lacked when the decision read it.
        let unwrittenMilliseconds: Int
        /// Where the release falls in the finished file (its length less the
        /// stop's duration, and less the 0.25 s that ends a skipped one)
        /// less where the capture reported it: positive when the capture's
        /// count ran behind the file.
        let reportLagMilliseconds: Int
        let stopMilliseconds: Double
        /// From the end of the speech before the release to the release, in
        /// the finished file. The rule keeps the tail by design when this is
        /// under about 0.33 s, since it needs 0.3 s of quiet before the audio
        /// it sees.
        let lastWordToReleaseMilliseconds: Int
        let expectedLastWord: String
        let text: String
    }

    /// Passes verdicts through and keeps them, with the audio they judged.
    private final class Observing: StopTailDeciding {
        private let inner = SileroStopTailDecider()
        private let lock = NSLock()
        private var seen: [(StopTailAudio, StopTailVerdict)] = []

        var last: (StopTailAudio, StopTailVerdict)? { lock.withLock { seen.last } }

        func prepare() { inner.prepare() }

        func verdict(for audio: StopTailAudio) async -> StopTailVerdict {
            let verdict = await inner.verdict(for: audio)
            lock.withLock { seen.append((audio, verdict)) }
            return verdict
        }
    }

    private static let sentences = [
        "Please send the report to the whole team by Friday.",
        "The meeting moved to the small room on the third floor.",
        "Remember to water the plants before you leave.",
    ]

    private var engine: FluidAudioEngine!
    private var scratch: URL!
    private var rowsFile: URL?

    /// What a take showed: the decision's verdict, or why it must be taken
    /// again without judging the change.
    private enum Outcome: Equatable {
        case judged(StopTailVerdict)
        case retake(String)
    }

    /// Printed and saved as each take ends, so a run that stops early keeps them.
    private func record(_ row: Row) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let line = String(decoding: try encoder.encode(row), as: UTF8.self)
        print("livemic \(line)")
        guard let rowsFile else { return }
        if !FileManager.default.fileExists(atPath: rowsFile.path) { FileManager.default.createFile(atPath: rowsFile.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: rowsFile)
        defer { try? handle.close() }
        handle.seekToEndOfFile()
        handle.write(Data((line + "\n").utf8))
    }

    func testAdaptiveTailWithTheRealMicrophone() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let mode = environment["WF_LIVE_MIC"] else { throw XCTSkip("Set TEST_RUNNER_WF_LIVE_MIC to played or dictate") }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        try XCTSkipUnless(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, "The test host has no microphone access")

        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowLiveMic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        addTeardownBlock { [scratch] in try? FileManager.default.removeItem(at: scratch!) }
        let saved = AppPreferences.shared.reduceBackgroundAudio
        addTeardownBlock { await MainActor.run { AppPreferences.shared.reduceBackgroundAudio = saved } }
        engine = FluidAudioEngine()
        try await engine.initialize()
        rowsFile = environment["WF_BENCH_OUT"].map { URL(fileURLWithPath: $0).appendingPathComponent("livemic-\(mode).jsonl") }

        switch mode {
        case "played": try await played()
        case "dictate": try await dictate()
        default: XCTFail("WF_LIVE_MIC is played or dictate")
        }
    }

    /// `jfk.wav` played aloud on the standard path: released well after it
    /// ends, and at four points around the start of its speech, of which the
    /// last two, 0.1 s and 0.2 s in, are meant to land in speech.
    private func played() async throws {
        AppPreferences.shared.reduceBackgroundAudio = false
        let speech = Self.root.appendingPathComponent("jfk.wav")
        let detected = try await SileroSpeechDetector().detectSpeech(in: speech)
        let onset = try XCTUnwrap(detected.intervals.first?.start)
        for at in [nil, 0.0, 0.05, 0.1, 0.2] as [Double?] {
            let player = try AVAudioPlayer(contentsOf: speech)
            let outcome = try await take(path: "standard", expectedLastWord: at == nil ? "country" : "", meantInSpeech: (at ?? 0) >= 0.1) {
                try await Task.sleep(nanoseconds: 500_000_000)
                player.play()
                let played = ContinuousClock.now
                try await Task.sleep(until: played + .milliseconds(Int((at.map { onset + $0 } ?? player.duration + 0.6) * 1_000)),
                                     clock: .continuous)
            } after: {
                player.stop()
            }
            if case .retake(let why) = outcome { XCTFail("standard: played take at \(at.map { "\($0) s" } ?? "the end"): \(why)") }
        }
    }

    /// Skipped finished takes each path must show.
    private static let skippedTakes = 3

    /// A person dictates sentences on both paths, releasing the key after
    /// each, until the path has `skippedTakes` skipped ones, then once before
    /// the last word ends. A quick release keeps the tail by design, so after
    /// a kept take the prompt asks for a short pause first.
    private func dictate() async throws {
        let name = KeyboardShortcuts.Name("liveMicStopTailTest", default: .init(.backtick, modifiers: .option))
        defer { KeyboardShortcuts.disable(name) }
        let pressed = AsyncStream<Bool>.makeStream()
        KeyboardShortcuts.onKeyDown(for: name) { pressed.continuation.yield(true) }
        KeyboardShortcuts.onKeyUp(for: name) { pressed.continuation.yield(false) }
        var keys = pressed.stream.makeAsyncIterator()
        let voice = AVSpeechSynthesizer()

        for path in ["standard", "voiceProcessing"] {
            AppPreferences.shared.reduceBackgroundAudio = path == "voiceProcessing"
            var skipped = 0
            var finished = 0
            var pause = false
            func prompt(_ words: String) async throws {
                voice.speak(AVSpeechUtterance(string: words))
                while voice.isSpeaking { try await Task.sleep(nanoseconds: 50_000_000) }
                while await keys.next() != true {}
            }
            var again = false
            var attempts = 0
            while skipped < Self.skippedTakes, finished < 3 * Self.skippedTakes, attempts < 5 * Self.skippedTakes {
                attempts += 1
                let sentence = Self.sentences[finished % Self.sentences.count]
                let lead = again ? "Once more. " : ""
                try await prompt(pause ? "\(lead)Hold Option backtick, say: \(sentence) Wait a moment, then let go."
                                       : "\(lead)Hold Option backtick, say: \(sentence) Then let go.")
                let outcome = try await take(path: path, expectedLastWord: StopTailBenchmarkTests.words(sentence).last ?? "") {
                    while await keys.next() != false {}
                } after: {}
                guard case .judged(let verdict) = outcome else { again = true; continue }
                again = false
                finished += 1
                if verdict == .skip { skipped += 1 }
                pause = verdict != .skip
            }
            XCTAssertGreaterThanOrEqual(skipped, Self.skippedTakes, "\(path): finished takes skipped the tail")
            var judged = false
            for attempt in 0..<4 where !judged {
                try await prompt("\(attempt > 0 ? "Once more. " : "")This time, let go while you are still saying the last word of: \(Self.sentences[0])")
                let outcome = try await take(path: path, expectedLastWord: "", meantInSpeech: true) {
                    while await keys.next() != false {}
                } after: {}
                if case .judged = outcome { judged = true }
            }
            XCTAssertTrue(judged, "\(path): a release while speaking was recorded")
        }
    }

    /// Records from now until `release` returns, stops, and judges the
    /// release against the finished recording. Only a skip can lose a word,
    /// so only a skip fails the change: a take `meantInSpeech` that skipped,
    /// or a take with `expectedLastWord` that skipped and lost it. A take
    /// with `expectedLastWord` may keep the tail, as the rule does for a
    /// quick release or a sound at the release. A take too short to keep,
    /// with no speech, kept with other last words than the sentence's, or
    /// meant to land in speech but released after it, is taken again: the
    /// tail was kept as before this change, so the take says nothing about it.
    private func take(path: String, expectedLastWord: String, meantInSpeech: Bool = false,
                      release: () async throws -> Void, after: () -> Void) async throws -> Outcome {
        let decider = Observing()
        let recorder = AudioRecorder(hardware: LiveRecordingHardware(), temporaryDirectory: scratch, stopTailDecider: decider)
        let id = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: id, adaptiveStopTail: true))
        let opened = Date().addingTimeInterval(5)
        while !recorder.isRecording, Date() < opened { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(recorder.isRecording, "\(path): the microphone opened")
        try await release()
        let released = ContinuousClock.now
        let url = await recorder.stopRecording(sessionID: id)
        let stopped = released.duration(to: .now)
        after()
        let stopSeconds = Double(stopped.components.seconds) + Double(stopped.components.attoseconds) / 1e18
        guard let recording = url else {
            print("livemic retake \(path): the take was too short to keep")
            try await Task.sleep(nanoseconds: 500_000_000)
            return .retake("too short to keep")
        }
        let judged = try XCTUnwrap(decider.last, "\(path): the decision ran")

        let file = try AVAudioFile(forReading: recording)
        let length = Double(file.length) / 16_000
        // The recorder ends a skipped recording with the last 0.25 s of the
        // audio the decision judged, repeated; the microphone's audio ends
        // before it.
        let padding = judged.1 == .skip ? AudioRecorder.stopTailDuration : 0
        if padding > 0 {
            let count = Int(padding * 16_000)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)))
            file.framePosition = file.length - AVAudioFramePosition(count)
            try file.read(into: buffer, frameCount: AVAudioFrameCount(count))
            let end = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            XCTAssertEqual(end.count, count, "\(path): the skipped recording holds its added end")
            XCTAssertEqual(Array(end), Array(judged.0.samples.suffix(count)), "\(path): a skipped recording ends with the judged audio's last 0.25 s repeated")
        }
        let releaseInFile = length - padding - stopSeconds
        let speech = try await SileroSpeechDetector().detectSpeech(in: recording).intervals
        guard !speech.isEmpty else {
            print("livemic retake \(path): no speech in the take")
            try await Task.sleep(nanoseconds: 500_000_000)
            return .retake("no speech")
        }
        let lastEnd = speech.filter { $0.start < releaseInFile }.map(\.end).max() ?? 0
        let speaking = try await Self.speechAt(releaseInFile, in: recording)
        let kind = speaking ? "speaking" : lastEnd <= releaseInFile - StopTailRule.requiredSilenceSeconds ? "finished" : "between"
        let text = try await engine.transcribeAudio(url: recording, settings: Settings())
        let lag = releaseInFile - judged.0.releaseSeconds
        try record(Row(path: path, release: kind, verdict: judged.1.code,
                        unwrittenMilliseconds: Int((judged.0.unwrittenSeconds * 1_000).rounded()),
                        reportLagMilliseconds: Int((lag * 1_000).rounded()),
                        stopMilliseconds: stopSeconds * 1_000,
                        lastWordToReleaseMilliseconds: Int(((releaseInFile - lastEnd) * 1_000).rounded()),
                        expectedLastWord: expectedLastWord, text: text))

        XCTAssertLessThan(lag, StopTailRule.maximumUnwrittenSeconds,
                          "\(path): the capture's count of delivered audio did not run behind the file")
        try await Task.sleep(nanoseconds: 500_000_000)
        if meantInSpeech {
            // A skip here is a failure whatever the recording shows: once
            // skipped, the recording ends at the release, so the detector
            // can no longer tell a cut word from a late release.
            if judged.1 == .skip {
                XCTFail("\(path): a release meant to land in speech skipped the tail; a word may be cut: \"\(text)\"")
            } else if !speaking {
                print("livemic retake \(path): the release meant to land in speech came \(Int((releaseInFile - lastEnd) * 1_000)) ms after it")
                return .retake("released after the speech")
            }
        } else if speaking {
            XCTAssertNotEqual(judged.1, .skip, "\(path): a release while speaking kept the tail")
        }
        if !expectedLastWord.isEmpty {
            let kept = StopTailBenchmarkTests.words(text).last == expectedLastWord
            if judged.1 == .skip {
                XCTAssertEqual(kind, "finished", "\(path): a skipped release came after the speech ended")
                XCTAssertLessThan(stopSeconds, AudioRecorder.stopTailDuration)
                XCTAssertTrue(kept, "\(path): a skipped tail kept the last word \"\(expectedLastWord)\": \"\(text)\"")
            } else if !kept {
                print("livemic retake \(path): the kept take ends otherwise than the sentence: \"\(text)\"")
                return .retake("other last words")
            }
        }
        return .judged(judged.1)
    }

    /// Whether Silero, with no minimum speech length, hears speech in any
    /// 32 ms window of the finished recording within the 0.3 s before
    /// `release`, the stretch the decision judges.
    private static func speechAt(_ release: TimeInterval, in recording: URL) async throws -> Bool {
        let samples = try await StopTailBenchmarkTests.load(recording)
        let window = SileroSpeechDetector.windowSamples
        let probabilities = try await SileroSpeechDetector().speechProbabilities(inSamples: samples)
        let last = min(probabilities.count, Int(release * 16_000) / window)
        let first = max(0, last - StopTailRule.trailingWindows)
        return probabilities[first..<last].contains { $0 >= StopTailRule.speechProbabilityLimit }
    }
}
