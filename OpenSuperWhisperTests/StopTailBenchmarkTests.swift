import AVFoundation
import CoreAudio
import FluidAudio
import GRDB
import XCTest
@testable import OpenSuperWhisper

/// Opt-in benchmark for the stop-tail decision (the plan's faster-stop part:
/// no last-word loss, and stop-to-text measured before and after). It skips
/// unless `WF_BENCH_CORPUS` names a folder of 16 kHz WAV files, and uses the
/// cached Parakeet v3 model and the bundled Silero detector. No microphone,
/// playback, provider, pasteboard or keystroke is used.
///
/// The timing test also compiles against the default branch, with
/// `-D WF_BEFORE`, so its "before" rows come from the code as it was there.
@MainActor
final class StopTailBenchmarkTests: XCTestCase {
    private var corpus: URL!
    private var outFolder: URL!
    private var label = "run"

    override func setUpWithError() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["WF_BENCH_CORPUS"] else { throw XCTSkip("Set TEST_RUNNER_WF_BENCH_CORPUS") }
        corpus = URL(fileURLWithPath: path)
        outFolder = URL(fileURLWithPath: environment["WF_BENCH_OUT"] ?? path)
        label = environment["WF_BENCH_LABEL"] ?? "run"
    }

    /// The WAV files in `folder`, which must number `WF_BENCH_EXPECT_FIXTURES`,
    /// so a missing or emptied corpus fails instead of passing on nothing.
    private func fixtures(in folder: URL) throws -> [URL] {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "wav" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let expected = try XCTUnwrap(Int(ProcessInfo.processInfo.environment["WF_BENCH_EXPECT_FIXTURES"] ?? ""),
                                     "Set TEST_RUNNER_WF_BENCH_EXPECT_FIXTURES to the corpus's WAV count")
        XCTAssertEqual(files.count, expected, "WAV files in \(folder.lastPathComponent)")
        return files
    }

    private func engine() async throws -> FluidAudioEngine {
        let modelDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models/parakeet-tdt-0.6b-v3")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: modelDirectory.path), "Cached Parakeet v3 is required")
        AppPreferences.shared.selectedEngine = "fluidaudio"
        AppPreferences.shared.fluidAudioModelVersion = "v3"
        AppPreferences.shared.whisperLanguage = "en"
        let engine = FluidAudioEngine()
        try await engine.initialize()
        return engine
    }

    private func output(_ name: String) throws -> FileHandle {
        let url = outFolder.appendingPathComponent("\(name)-\(label).jsonl")
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: url)
        handle.seekToEndOfFile()
        return handle
    }

    private static func write<T: Encodable>(_ row: T, to handle: FileHandle) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(row)
        data.append(0x0A)
        handle.write(data)
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// The file as 16 kHz mono samples, decoded as recognition decodes it.
    static func load(_ url: URL) async throws -> [Float] {
        let samples = try await WhisperEngine().convertAudioToPCM(fileURL: url)
        return try XCTUnwrap(samples)
    }

    /// Words as the scorer compares them: lowercase letters, digits and apostrophes.
    static func words(_ text: String) -> [String] {
        text.lowercased()
            .split { !($0.isLetter || $0.isNumber || $0 == "'") }
            .map(String.init)
    }

    /// Stretches of speech in the whole file, joining gaps under 0.25 s, as
    /// the phrases a speaker would release the key after.
    private static func phrases(in file: URL) async throws -> [SpeechInterval] {
        let detection = try await SileroSpeechDetector().detectSpeech(in: file)
        var merged: [SpeechInterval] = []
        for interval in detection.intervals.sorted(by: { $0.start < $1.start }) {
            if let last = merged.last, interval.start - last.end < 0.25 {
                merged[merged.count - 1] = SpeechInterval(start: last.start, end: max(last.end, interval.end))
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    /// The utterances of a gapped LibriSpeech dictation, found from the runs
    /// of exact digital silence its builder put between them
    /// (`Scripts/dictation-benchmark/make-librispeech-long.py`), so they do
    /// not depend on the speech detector under test. Empty for other files.
    static func utterances(in samples: [Float]) -> [SpeechInterval] {
        let rate = 16_000.0
        let gap = Int(0.39 * rate)
        var spans: [SpeechInterval] = []
        var start = 0
        var zeros = 0
        for (index, sample) in samples.enumerated() {
            if sample == 0 {
                zeros += 1
                continue
            }
            if zeros >= gap, index - zeros > start {
                spans.append(SpeechInterval(start: Double(start) / rate, end: Double(index - zeros) / rate))
                start = index
            } else if zeros >= gap {
                start = index
            }
            zeros = 0
        }
        guard !spans.isEmpty else { return [] }
        spans.append(SpeechInterval(start: Double(start) / rate, end: Double(samples.count - zeros) / rate))
        return spans
    }

    private static func writeWAV(_ samples: ArraySlice<Float>, to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM), AVSampleRateKey: 16_000.0, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(max(samples.count, 1)))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress { buffer.floatChannelData![0].update(from: base, count: samples.count) }
        }
        try file.write(from: buffer)
    }

#if !WF_BEFORE
    // MARK: Last words

    private struct ReleaseRow: Encodable {
        let fixture: String
        /// clean; quiet-noise: the same file with steady noise 30 dB below
        /// its speech; edge-noise: 25 dB below, the noisiest room in which
        /// the detector still decides; noise: 10 dB below, a room noisy
        /// enough that the decision keeps the tail.
        let arm: String
        /// finished: after a phrase, nothing said again before the tail ends;
        /// onset: as the next phrase begins; speaking: inside an utterance,
        /// marked from the corpus's construction, not by the detector.
        let kind: String
        let release: Double
        let verdict: String
        /// Words the tail-cut recognition placed at or after the release, less
        /// the unseen allowance: speech after the release, which no decision
        /// limited to audio before it can keep.
        let wordsAfterRelease: Int
        /// The reference: the cut with the 250 ms tail, ended for an onset
        /// at the next phrase's start.
        let tailText: String
        let skipText: String
        let lastWordKept: Bool
        /// How far the clean file's last 40 ms before the audio the decision
        /// saw stands above the quietest tenth of the 0.3 s before it.
        let edgeRiseDecibels: Float
        /// The last word changed and audible speech reached the decision's
        /// audio: a cut word.
        let lost: Bool
    }

    /// LibriSpeech pauses vary up to about 8 dB between 20 ms frames above
    /// their quietest tenth; a word begun before the edge rises further.
    private static let audibleRiseDecibels: Float = 10

    private static func edgeRiseDecibels(_ samples: [Float], endingAt end: Int) -> Float {
        let frame = 320
        let start = max(0, end - 15 * frame)
        let energies = stride(from: start, to: end - frame + 1, by: frame).map { index in
            samples[index..<(index + frame)].reduce(Float(0)) { $0 + $1 * $1 } / Float(frame)
        }
        // Too little audio to judge counts as audible. Energies are floored
        // so digital silence gives a finite rise, which JSON can hold.
        guard energies.count > 2 else { return .greatestFiniteMagnitude }
        let floor = max(energies.sorted()[energies.count / 10], 1e-10)
        return 10 * log10f(max(energies.suffix(2).max() ?? 0, 1e-10) / floor)
    }

    /// Word start times, in seconds from the start of `samples`, from a
    /// Parakeet v3 recognition of its last 14 s, which fits the model's
    /// single window.
    private static func wordStarts(_ samples: ArraySlice<Float>, manager: AsrManager) async throws -> [TimeInterval] {
        let window = Int(14 * 16_000.0)
        let start = max(samples.startIndex, samples.endIndex - window)
        var piece = Array(samples[start..<samples.endIndex])
        let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: 16_000)
        if piece.count < minimum { piece += [Float](repeating: 0, count: minimum - piece.count) }
        var state = try TdtDecoderState(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(piece, decoderState: &state, language: Language(rawValue: "en"))
        let offset = Double(start - samples.startIndex) / 16_000
        return buildWordTimings(from: result.tokenTimings ?? []).map { offset + $0.startTime }
    }

    /// Releases the key at offsets around every phrase end and next-phrase
    /// start, and inside each LibriSpeech utterance, on each file as recorded
    /// and with steady noise at three levels. The decision sees the audio up to 479 samples
    /// before each release, just inside the 30 ms the rule lets go unseen. Each skipped release
    /// is recognized from the start of the recording through the production
    /// transcription path twice: cut where the decision's audio ended, and
    /// with the 250 ms tail, which for an onset ends where the next phrase
    /// begins. A loss is a skip whose last word differs from that
    /// reference's last word begun before the release, as Parakeet's word
    /// timings place it, where the clean file's last 40 ms before the
    /// decision's audio ended rose audibly: Parakeet times some words up to
    /// 180 ms before speech begins, and a recognition of trailing silence can
    /// respell a word, so a changed word with no audible rise there is speech
    /// after the decision's audio, counted apart. Onsets released after
    /// speech began more than 30 ms earlier must keep the tail.
    func testSkippedTailsKeepEveryLastWord() async throws {
        let endOffsets = [-0.1, 0, 0.1, 0.2, 0.35]
        let onsetOffsets = [-0.1, 0, 0.1]
        let tail = AudioRecorder.stopTailDuration
        let unseen = StopTailRule.maximumUnwrittenSeconds
        let rate = 16_000.0
        let unseenSamples = Int((unseen * rate).rounded()) - 1
        let service = TranscriptionService(engine: try await engine())
        let timingManager = AsrManager(config: .default, models: try await AsrModels.downloadAndLoad(version: .v3))
        let decider = SileroStopTailDecider()
        let handle = try output("stoptail")
        defer { try? handle.close() }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowStopTail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        func recognize(_ samples: ArraySlice<Float>) async throws -> String {
            let url = scratch.appendingPathComponent(UUID().uuidString + ".wav")
            try Self.writeWAV(samples, to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            return try await service.transcribeAudio(url: url, settings: Settings())
        }

        struct Count { var releases = 0, skips = 0, losses = 0, changedAfterSeen = 0, missedOnsets = 0, unwritten = 0 }
        // A shard runs some arms of some files, so a run too long for one
        // machine can be split; its coverage is then judged over all shards'
        // rows, while every loss, missed onset and unwritten keep still fails it.
        let environment = ProcessInfo.processInfo.environment
        let armNames = environment["WF_BENCH_ARMS"].map { $0.split(separator: ",").map(String.init) }
        let arms = Self.noiseArms.filter { armNames?.contains($0.0) ?? true }
        XCTAssertEqual(arms.count, armNames?.count ?? Self.noiseArms.count, "Every named arm exists")
        let shard = environment["WF_BENCH_SHARD"] == "1"

        var counts: [String: Count] = [:]
        for file in try fixtures(in: corpus) {
            let clean = try await Self.load(file)
            let duration = Double(clean.count) / rate
            // Marks come from the clean file, so the noise arm is judged
            // against the same phrases.
            let phrases = try await Self.phrases(in: file)
            var points: [(kind: String, release: Double, speechBegan: Double?)] = []
            for (index, phrase) in phrases.enumerated() {
                let next = index + 1 < phrases.count ? phrases[index + 1].start : .infinity
                for offset in endOffsets {
                    let release = phrase.end + offset
                    guard release + tail <= duration, next > release + tail else { continue }
                    points.append(("finished", release, nil))
                }
                if next.isFinite {
                    for offset in onsetOffsets where next + offset + tail <= duration {
                        points.append(("onset", next + offset, next))
                    }
                }
            }
            for utterance in Self.utterances(in: clean) {
                for share in [0.3, 0.5, 0.7] {
                    points.append(("speaking", utterance.start + share * (utterance.end - utterance.start), nil))
                }
            }
            for (arm, speechToNoise, _) in arms {
                let samples = speechToNoise.map { StopTailNoise.mix(clean, speechToNoiseDecibels: $0) } ?? clean
                for point in points {
                    // Whole samples: 479 unseen, 62 µs inside the 30 ms limit,
                    // so rounding never pushes a release over it.
                    let released = Int((point.release * rate).rounded())
                    let seen = released - unseenSamples
                    let start = max(0, seen - Int(StopTailRule.analyzedSeconds * rate))
                    let audio = StopTailAudio(samples: Array(samples[start..<seen]), totalSeconds: Double(seen) / rate,
                                              releaseSeconds: Double(released) / rate)
                    let verdict = await decider.verdict(for: audio)
                    let key = "\(arm) \(point.kind)"
                    counts[key, default: Count()].releases += 1
                    if verdict == .keep(.unwritten) { counts[key]!.unwritten += 1 }
                    var row = ReleaseRow(fixture: file.deletingPathExtension().lastPathComponent, arm: arm, kind: point.kind,
                                         release: point.release, verdict: verdict.code, wordsAfterRelease: 0,
                                         tailText: "", skipText: "", lastWordKept: true, edgeRiseDecibels: 0, lost: false)
                    if verdict == .skip {
                        counts[key]!.skips += 1
                        if let began = point.speechBegan, point.release - began > unseen {
                            counts[key]!.missedOnsets += 1
                        }
                        // The next phrase's first syllables in the tail come
                        // back as a word Parakeet times before the release, so
                        // an onset's reference stops at the phrase's mark:
                        // speech from there on began after the release.
                        let referenceEnd = min(point.release + tail,
                                               point.speechBegan.map { max($0, Double(seen) / rate) } ?? .infinity)
                        let tailCut = samples[0..<min(samples.count, Int((referenceEnd * rate).rounded()))]
                        let tailText = try await recognize(tailCut)
                        let skipText = try await recognize(samples[0..<seen])
                        let after = try await Self.wordStarts(tailCut, manager: timingManager)
                            .filter { $0 >= point.release - unseen }.count
                        let tailWords = Self.words(tailText)
                        let expected = tailWords.dropLast(min(after, tailWords.count)).last
                        let kept = expected == nil || Self.words(skipText).last == expected
                        let rise = Self.edgeRiseDecibels(clean, endingAt: seen)
                        let lost = !kept && rise > Self.audibleRiseDecibels
                        if lost { counts[key]!.losses += 1 } else if !kept { counts[key]!.changedAfterSeen += 1 }
                        row = ReleaseRow(fixture: row.fixture, arm: arm, kind: point.kind, release: point.release,
                                         verdict: verdict.code, wordsAfterRelease: after, tailText: tailText,
                                         skipText: skipText, lastWordKept: kept, edgeRiseDecibels: rise, lost: lost)
                    }
                    try Self.write(row, to: handle)
                }
            }
        }
        for (arm, _, mustSkip) in arms {
            for kind in ["finished", "onset", "speaking"] {
                let count = counts["\(arm) \(kind)"] ?? Count()
                print("stoptail \(arm) \(kind): releases=\(count.releases) skips=\(count.skips) losses=\(count.losses) changedAfterSeen=\(count.changedAfterSeen) missedOnsets=\(count.missedOnsets) unwritten=\(count.unwritten)")
                XCTAssertEqual(count.unwritten, 0, "Every \(arm) \(kind) release reached the detector")
                if !shard { XCTAssertGreaterThan(count.releases, 0, "No \(arm) \(kind) releases were tried") }
                XCTAssertEqual(count.losses, 0, "A skipped tail changed the last word begun before a \(arm) \(kind) release")
                XCTAssertEqual(count.missedOnsets, 0, "A \(arm) release after speech began skipped the tail")
            }
            if mustSkip, !shard {
                XCTAssertGreaterThan(counts["\(arm) finished"]?.skips ?? 0, 0, "No \(arm) finished release skipped the tail")
            }
        }
    }

    /// Each arm's steady noise below the speech, in dB (nil is the file as
    /// recorded), and whether some finished release must skip the tail.
    private static let noiseArms: [(String, Float?, Bool)] = [("clean", nil, true), ("quiet-noise", 30, true),
                                                          ("edge-noise", 25, false), ("noise", 10, false)]
#endif

    // MARK: Stop timing

    private struct TimingRow: Encodable {
        let fixture: String
        let iteration: Int
        /// before: the default branch's fixed tail; adaptive: this change;
        /// stalled: this change with a detector that never answers.
        let arm: String
        /// pause: released 0.5 s after the last phrase; speech: released inside it.
        let release: String
        let stopSeconds: Double
        let stopToTextSeconds: Double
        let text: String
    }

#if WF_BEFORE
    private static let arms = ["before"]
#else
    private static let arms = ["adaptive", "stalled"]
#endif

    private func recorder(_ arm: String, hardware: RecordingHardware, directory: URL) -> AudioRecorder {
#if WF_BEFORE
        AudioRecorder(hardware: hardware, temporaryDirectory: directory)
#else
        AudioRecorder(hardware: hardware, temporaryDirectory: directory,
                      stopTailDecider: arm == "stalled" ? StalledStopTailDecider() : SileroStopTailDecider())
#endif
    }

    private func start(_ recorder: AudioRecorder, sessionID: UUID, started: @escaping (URL) -> Void) -> Bool {
#if WF_BEFORE
        recorder.startRecording(sessionID: sessionID, started: started)
#else
        recorder.startRecording(sessionID: sessionID, adaptiveStopTail: true, started: started)
#endif
    }

    /// The real recorder capturing real speech at real time with live
    /// recognition from capture start, as a hotkey dictation runs, stopped
    /// and finished through the real dictation path with cleanup off. Run it
    /// in a default-branch build and in this change's build, interleaved.
    func testStopToText() async throws {
        let environment = ProcessInfo.processInfo.environment
        let iteration = Int(environment["WF_BENCH_ITERATION"] ?? "") ?? 0
        let engine = try await engine()
        let service = TranscriptionService(engine: engine)
        // Rows are this run's own in-memory database; deleting them takes
        // their audio out of the shared test recordings folder too.
        let store = try RecordingStore(
            database: DatabaseQueue(), recordingsDirectory: Recording.recordingsDirectory,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        addTeardownBlock { try? await store.deleteAllRecordingsSync() }
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { false }, providerResolver: { throw CleanupProviderError.missingCredential("none") },
            vocabularyProvider: { [] }, appRuleProvider: { _ in nil }, bedrockBudgetProvider: { nil },
            filterProvider: { .builtIn(.everyday) }, failureRecorder: { _ in }
        )
        let gate = LatestDictationGate()
        let handle = try output("stoptiming")
        defer { try? handle.close() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowStopTiming-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        var classes: Set<String> = []
        for file in try fixtures(in: corpus) {
            let samples = try await Self.load(file)
            let phrases = try await Self.phrases(in: file)
            let last = try XCTUnwrap(phrases.last, "\(file.lastPathComponent) has no speech")
            let duration = Double(samples.count) / 16_000
            var releases: [(String, Double)] = [("speech", max(0.5, last.end - 0.4))]
            if last.end + 0.5 + 0.05 <= duration { releases.append(("pause", last.end + 0.5)) }
            for (release, at) in releases {
                for arm in Self.arms {
                    let hardware = StreamingRecordingHardware(samples: samples)
                    let recorder = recorder(arm, hardware: hardware, directory: directory)
                    let id = UUID()
                    var live: LiveTranscription?
                    XCTAssertTrue(start(recorder, sessionID: id) { url in
                        live = service.beginLiveTranscription(audioAt: url, settings: Settings())
                    })
                    let opened = Date().addingTimeInterval(5)
                    while hardware.startedAt == nil, Date() < opened { try await Task.sleep(nanoseconds: 2_000_000) }
                    let started = try XCTUnwrap(hardware.startedAt)
                    try await Task.sleep(until: started + .milliseconds(Int(at * 1000)), clock: .continuous)
                    let released = ContinuousClock.now
                    let stopped = await recorder.stopRecording(sessionID: id)
                    let stopSeconds = Self.seconds(released.duration(to: .now))
                    let url = try XCTUnwrap(stopped, "\(file.lastPathComponent) \(release) \(arm): no recording")
                    var delivered: (text: String, at: ContinuousClock.Instant)?
                    let viewModel = IndicatorViewModel(
                        latestDictationGate: gate, transcriptionService: service, recordingStore: store,
                        cleanupPipeline: pipeline, delivery: { text in
                            delivered = (text, .now)
                            return .pasteSent
                        }
                    )
                    await viewModel.finishDictation(audioAt: url, generation: gate.begin(), recordingStartedAt: Date(),
                                                    stoppedAt: released, live: live)
                    viewModel.cleanup()
                    try await store.deleteAllRecordingsSync()
                    let text = try XCTUnwrap(delivered, "\(file.lastPathComponent) \(release) \(arm): no text delivered")
                    XCTAssertFalse(text.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    classes.insert(release)
                    if arm == "stalled" {
                        XCTAssertLessThan(stopSeconds, AudioRecorder.stopTailDuration + 0.15,
                                          "\(file.lastPathComponent) \(release): a detector that never answers still stops at the tail")
                    }
                    try Self.write(TimingRow(fixture: file.deletingPathExtension().lastPathComponent, iteration: iteration,
                                             arm: arm, release: release, stopSeconds: stopSeconds,
                                             stopToTextSeconds: Self.seconds(released.duration(to: text.at)),
                                             text: text.text), to: handle)
                }
            }
        }
        XCTAssertEqual(classes, ["speech", "pause"], "Both release classes were timed")
    }
}

#if !WF_BEFORE
/// A detector that never answers within the tail, as one stuck behind a
/// busy machine would.
final class StalledStopTailDecider: StopTailDeciding {
    func prepare() {}

    func verdict(for audio: StopTailAudio) async -> StopTailVerdict {
        try? await Task.sleep(nanoseconds: 10_000_000_000)
        return .skip
    }
}
#endif

/// A microphone that delivers a fixed recording at real time in 100 ms
/// buffers, like AVAudioRecorder writing behind the device. Its clock runs
/// from the moment it opened, so unwritten audio is up to one buffer.
final class StreamingRecordingHardware: RecordingHardware {
    private let samples: [Float]
    private let lock = NSLock()
    private var opened: ContinuousClock.Instant?

    init(samples: [Float]) {
        self.samples = samples
    }

    var startedAt: ContinuousClock.Instant? { lock.withLock { opened } }

    func activeMicrophone() -> MicrophoneService.AudioDevice? {
        .init(id: "streaming-microphone", name: "Streaming Microphone", manufacturer: nil, isBuiltIn: true)
    }
    func activeMicrophoneRequiresConnection() -> Bool { false }
    func inputChannelCount(for device: MicrophoneService.AudioDevice) -> Int { 1 }
    func deviceID(for device: MicrophoneService.AudioDevice) -> AudioDeviceID? { nil }
    func defaultInputDevice() -> AudioDeviceID? { nil }
    func setDefaultInputDevice(_ deviceID: AudioDeviceID) -> Bool { false }
    func playStartSound() {}
    func makeVoiceEngine() -> VoiceCaptureEngine { ScriptedVoiceEngine() }
    func startPlayback(of url: URL, onFinished: @escaping () -> Void) throws -> RecordingPlayback {
        ScriptedPlayback(url: url, onFinished: onFinished)
    }

    func startStandardCapture(at url: URL, channels: Int, onEnded: @escaping () -> Void) throws -> RecordingCapture {
        let capture = try StreamingCapture(url: url, samples: samples)
        lock.withLock { opened = capture.start }
        return capture
    }
}

final class StreamingCapture: RecordingCapture {
    let start = ContinuousClock.now
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var written = 0
    private let samples: [Float]
    private var thread: Thread?

    init(url: URL, samples: [Float]) throws {
        self.samples = samples
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM), AVSampleRateKey: 16_000.0, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false
        ]
        file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let thread = Thread { [weak self] in self?.run() }
        self.thread = thread
        thread.start()
    }

    private func run() {
        let block = 1_600
        var index = 0
        while true {
            let due = start + .milliseconds((index + 1) * 100)
            let wait = ContinuousClock.now.duration(to: due)
            if wait > .zero { Thread.sleep(forTimeInterval: Double(wait.components.attoseconds) / 1e18 + Double(wait.components.seconds)) }
            let open: Bool = lock.withLock {
                guard let file else { return false }
                let from = min(index * block, samples.count)
                let to = min(from + block, samples.count)
                guard to > from,
                      let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(to - from))
                else { return to > from }
                buffer.frameLength = AVAudioFrameCount(to - from)
                samples[from..<to].withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: to - from) }
                try? file.write(from: buffer)
                written = to
                return true
            }
            if !open { return }
            index += 1
        }
    }

    func finish() -> TimeInterval {
        lock.withLock {
            // What the device delivered up to now, including the part of a
            // buffer still on its way, as AVAudioRecorder flushes on stop.
            let due = min(samples.count, Int(Self.seconds(start.duration(to: .now)) * 16_000))
            if due > written, let file,
               let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(due - written)) {
                buffer.frameLength = AVAudioFrameCount(due - written)
                samples[written..<due].withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: due - written) }
                try? file.write(from: buffer)
                written = due
            }
            file = nil
            return Double(written) / 16_000
        }
    }

    func currentLevel() -> CGFloat { 0 }

    func receivedSeconds() -> TimeInterval {
        min(Self.seconds(start.duration(to: .now)), Double(samples.count) / 16_000)
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
