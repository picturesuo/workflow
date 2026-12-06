import AVFoundation
import CoreAudio
import GRDB
import XCTest
@testable import OpenSuperWhisper

/// Opt-in benchmark for the stop-tail decision (the plan's faster-stop part:
/// no last-word loss, and stop-to-text measured before and after). It skips
/// unless `WF_BENCH_CORPUS` names a folder of 16 kHz WAV files, and uses the
/// cached Parakeet v3 model and the bundled Silero detector. No microphone,
/// playback, provider, pasteboard or keystroke is used.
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

    private func fixtures() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: corpus, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "wav" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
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

    /// Words as the scorer compares them: lowercase letters, digits and apostrophes.
    static func words(_ text: String) -> [String] {
        text.lowercased()
            .split { !($0.isLetter || $0.isNumber || $0 == "'") }
            .map(String.init)
    }

    /// Stretches of speech in the whole file, joining gaps under 0.25 s, as
    /// the phrases a speaker would release the key after.
    private static func phrases(in samples: [Float]) async throws -> [SpeechInterval] {
        let detection = try await SileroSpeechDetector().detectSpeech(inSamples: samples)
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

    // MARK: Last words

    private struct ReleaseRow: Encodable {
        let fixture: String
        let phrase: Int
        /// finished: nothing is said again before the tail would end;
        /// onset: the next phrase begins around the release.
        let kind: String
        let offset: Double
        let release: Double
        /// Verdict for each modeled unwritten lag, keyed by milliseconds.
        let verdicts: [String: String]
        let tailText: String
        let skipText: String
        let identical: Bool
        let lastWordKept: Bool
    }

    /// Releases the key at offsets around every phrase end and next-phrase
    /// start. The decision sees the audio up to the release minus a modeled
    /// unwritten lag; a skipped release keeps the audio up to the release,
    /// a kept one 250 ms more. Each skipped release is recognized both ways.
    func testSkippedTailsKeepEveryLastWord() async throws {
        let environment = ProcessInfo.processInfo.environment
        let lags = (environment["WF_BENCH_LAGS"] ?? "0,0.1,0.2").split(separator: ",").compactMap { Double($0) }
        let endOffsets = [-0.1, 0, 0.1, 0.2, 0.35]
        let onsetOffsets = [-0.1, 0, 0.1]
        let tail = AudioRecorder.stopTailDuration
        let rate = 16_000.0
        let engine = try await engine()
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
            return try await engine.transcribeAudio(url: url, settings: Settings())
        }

        var finishedLosses = 0
        for file in try fixtures() {
            let samples = try AudioConverter().resampleAudioFile(file)
            let duration = Double(samples.count) / rate
            let phrases = try await Self.phrases(in: samples)
            var points: [(phrase: Int, kind: String, offset: Double, release: Double)] = []
            for (index, phrase) in phrases.enumerated() {
                let next = index + 1 < phrases.count ? phrases[index + 1].start : .infinity
                for offset in endOffsets {
                    let release = phrase.end + offset
                    guard release + tail <= duration, next > release + tail else { continue }
                    points.append((index, "finished", offset, release))
                }
                if next.isFinite {
                    for offset in onsetOffsets where next + offset + tail <= duration {
                        points.append((index, "onset", offset, next + offset))
                    }
                }
            }
            for point in points {
                var verdicts: [String: String] = [:]
                for lag in lags {
                    let seen = Int(((point.release - lag) * rate).rounded())
                    let start = max(0, seen - Int(StopTailRule.analyzedSeconds * rate))
                    let audio = StopTailAudio(samples: Array(samples[start..<max(start, seen)]),
                                              totalSeconds: Double(seen) / rate, unwrittenSeconds: lag)
                    verdicts[String(Int((lag * 1000).rounded()))] = await decider.verdict(for: audio).code
                }
                guard verdicts.values.contains("skipped") else {
                    try Self.write(ReleaseRow(fixture: file.deletingPathExtension().lastPathComponent, phrase: point.phrase,
                                              kind: point.kind, offset: point.offset, release: point.release, verdicts: verdicts,
                                              tailText: "", skipText: "", identical: true, lastWordKept: true), to: handle)
                    continue
                }
                // At least 4 s of context, starting in a pause, at most 14 s.
                let tailEnd = point.release + tail
                let contextStart = phrases.last { $0.start <= tailEnd - 4 }?.start ?? 0
                let windowStart = max(0, contextStart - 0.2, tailEnd - 14)
                let from = Int(windowStart * rate)
                let tailText = try await recognize(samples[from..<min(samples.count, Int(tailEnd * rate))])
                let skipText = try await recognize(samples[from..<Int(point.release * rate)])
                let tailWords = Self.words(tailText)
                let skipWords = Self.words(skipText)
                let kept = tailWords.last == nil || tailWords.last == skipWords.last
                if !kept, point.kind == "finished" { finishedLosses += 1 }
                try Self.write(ReleaseRow(fixture: file.deletingPathExtension().lastPathComponent, phrase: point.phrase,
                                          kind: point.kind, offset: point.offset, release: point.release, verdicts: verdicts,
                                          tailText: tailText, skipText: skipText, identical: tailWords == skipWords,
                                          lastWordKept: kept), to: handle)
            }
        }
        XCTAssertEqual(finishedLosses, 0, "A skipped tail lost the last word of a finished phrase")
    }

    // MARK: Stop timing

    private struct TimingRow: Encodable {
        let fixture: String
        let iteration: Int
        /// before: no decider, the fixed tail; after: the Silero decider.
        let build: String
        /// pause: released 0.5 s after the last phrase; speech: released inside it.
        let release: String
        let stopSeconds: Double
        let stopToTextSeconds: Double
        let text: String
    }

    /// The real recorder stopping a capture that writes real speech at real
    /// time, then the real dictation finish with cleanup off.
    func testStopTimingWithAndWithoutTheDecider() async throws {
        let iterations = Int(ProcessInfo.processInfo.environment["WF_BENCH_ITERATIONS"] ?? "") ?? 3
        let engine = try await engine()
        let service = TranscriptionService(engine: engine)
        let store = try RecordingStore(
            database: DatabaseQueue(),
            recordingsDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowStopBench-\(UUID().uuidString)"),
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { false }, providerResolver: { throw CleanupProviderError.missingCredential("none") },
            vocabularyProvider: { [] }, appRuleProvider: { _ in nil }, bedrockBudgetProvider: { nil },
            filterProvider: { .builtIn(.everyday) }, failureRecorder: { _ in }
        )
        let gate = LatestDictationGate()
        let handle = try output("stoptiming")
        defer { try? handle.close() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowStopTiming-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        for iteration in 0..<iterations {
            for file in try fixtures() {
                let samples = try AudioConverter().resampleAudioFile(file)
                guard let last = try await Self.phrases(in: samples).last else { continue }
                let duration = Double(samples.count) / 16_000
                var releases: [(String, Double)] = [("speech", max(0.5, last.end - 0.4))]
                if last.end + 0.5 + 0.05 <= duration { releases.append(("pause", last.end + 0.5)) }
                for (release, at) in releases {
                    for build in ["before", "after"] {
                        let hardware = StreamingRecordingHardware(samples: samples)
                        let recorder = AudioRecorder(hardware: hardware, temporaryDirectory: directory,
                                                     stopTailDecider: build == "after" ? SileroStopTailDecider() : nil)
                        let id = UUID()
                        XCTAssertTrue(recorder.startRecording(sessionID: id))
                        let opened = Date().addingTimeInterval(5)
                        while hardware.startedAt == nil, Date() < opened { try await Task.sleep(nanoseconds: 2_000_000) }
                        let started = try XCTUnwrap(hardware.startedAt)
                        try await Task.sleep(until: started + .milliseconds(Int(at * 1000)), clock: .continuous)
                        let released = ContinuousClock.now
                        let url = await recorder.stopRecording(sessionID: id)
                        let stopSeconds = Self.seconds(released.duration(to: .now))
                        var delivered: (String, ContinuousClock.Instant)?
                        if let url {
                            let viewModel = IndicatorViewModel(
                                latestDictationGate: gate, transcriptionService: service, recordingStore: store,
                                cleanupPipeline: pipeline, delivery: { text in
                                    delivered = (text, .now)
                                    return .pasteSent
                                }
                            )
                            await viewModel.finishDictation(audioAt: url, generation: gate.begin(), recordingStartedAt: Date(),
                                                            stoppedAt: released)
                            viewModel.cleanup()
                        }
                        let end = delivered?.1 ?? .now
                        try Self.write(TimingRow(fixture: file.deletingPathExtension().lastPathComponent, iteration: iteration,
                                                 build: build, release: release, stopSeconds: stopSeconds,
                                                 stopToTextSeconds: Self.seconds(released.duration(to: end)),
                                                 text: delivered?.0 ?? ""), to: handle)
                    }
                }
            }
        }
    }
}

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
