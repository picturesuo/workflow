import AVFoundation
import XCTest
@testable import OpenSuperWhisper

/// Opt-in check of the adaptive stop tail with the real microphone, in the
/// test host, whose launch skips credential migration and the adoption of
/// leftover recordings. It skips unless `WF_LIVE_MIC` is set. The speech is
/// the repository's public `jfk.wav`, played through the speakers while the
/// real recorder captures it on both capture paths (the standard recorder,
/// and voice processing); recordings go to a scratch folder deleted at the
/// end. It needs only microphone access for the test host.
@MainActor
final class LiveMicrophoneStopTailTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    private struct Row: Encodable {
        let path: String
        /// finished: released after the sentence ended; onset: released 40 ms
        /// after speech began, while that audio is still in the capture's buffers.
        let release: String
        let verdict: String
        let unwrittenMilliseconds: Int
        let stopMilliseconds: Double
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

    func testAdaptiveTailWithTheRealMicrophoneOnBothCapturePaths() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["WF_LIVE_MIC"] != nil else { throw XCTSkip("Set TEST_RUNNER_WF_LIVE_MIC") }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        try XCTSkipUnless(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, "The test host has no microphone access")

        let speech = Self.root.appendingPathComponent("jfk.wav")
        let samples = try await StopTailBenchmarkTests.load(speech)
        let detection = try await SileroSpeechDetector().detectSpeech(inSamples: samples)
        let onset = try XCTUnwrap(detection.intervals.first?.start)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowLiveMic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }
        let saved = AppPreferences.shared.reduceBackgroundAudio
        addTeardownBlock { await MainActor.run { AppPreferences.shared.reduceBackgroundAudio = saved } }

        let engine = FluidAudioEngine()
        try await engine.initialize()
        var rows: [Row] = []
        for path in ["standard", "voiceProcessing"] {
            AppPreferences.shared.reduceBackgroundAudio = path == "voiceProcessing"
            for release in ["finished", "onset"] {
                let decider = Observing()
                let recorder = AudioRecorder(hardware: LiveRecordingHardware(), temporaryDirectory: scratch, stopTailDecider: decider)
                let id = UUID()
                XCTAssertTrue(recorder.startRecording(sessionID: id, adaptiveStopTail: true))
                let opened = Date().addingTimeInterval(5)
                while !recorder.isRecording, Date() < opened { try await Task.sleep(nanoseconds: 10_000_000) }
                XCTAssertTrue(recorder.isRecording, "\(path): the microphone opened")
                try await Task.sleep(nanoseconds: 500_000_000)
                let player = try AVAudioPlayer(contentsOf: speech)
                player.play()
                let played = ContinuousClock.now
                let at = release == "finished" ? player.duration + 0.6 : onset + 0.04
                try await Task.sleep(until: played + .milliseconds(Int(at * 1_000)), clock: .continuous)
                let released = ContinuousClock.now
                let url = await recorder.stopRecording(sessionID: id)
                let stopped = released.duration(to: .now)
                let stopMilliseconds = Double(stopped.components.seconds) * 1_000 + Double(stopped.components.attoseconds) / 1e15
                player.stop()
                var text = ""
                if let url { text = try await engine.transcribeAudio(url: url, settings: Settings()) }
                let judged = decider.last
                rows.append(Row(path: path, release: release, verdict: judged?.1.code ?? "none",
                                unwrittenMilliseconds: judged.map { Int(($0.0.unwrittenSeconds * 1_000).rounded()) } ?? -1,
                                stopMilliseconds: stopMilliseconds, text: text))
                if release == "onset" {
                    XCTAssertNotEqual(judged?.1, .skip, "\(path): a release just after speech began kept the tail")
                    XCTAssertGreaterThanOrEqual(stopMilliseconds, AudioRecorder.stopTailDuration * 1_000 - 5)
                }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let lines = try rows.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
        lines.forEach { print("livemic \($0)") }
        if let out = environment["WF_BENCH_OUT"] {
            try (lines.joined(separator: "\n") + "\n").write(to: URL(fileURLWithPath: out).appendingPathComponent("livemic.jsonl"),
                                                             atomically: true, encoding: .utf8)
        }
    }
}
