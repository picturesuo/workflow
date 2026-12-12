import AVFoundation
import CoreAudio
import KeyboardShortcuts
import XCTest
@testable import OpenSuperWhisper

/// Opt-in check, with the real microphone, of the approved plan's
/// meeting-alongside part: "a 2-minute meeting with two dictations, both
/// kept", and a meeting started while a dictation records. Set
/// `TEST_RUNNER_WF_LIVE_MEETING=1`. It plays the repository's `jfk.wav`
/// aloud through this Mac's built-in speakers for the microphone to hear, needs microphone
/// access for the test host, and keeps its recordings in a scratch folder
/// deleted at the end; set `WF_BENCH_OUT` to keep a transcript of the run.
///
/// The test host never starts `ShortcutManager`, and this test switches
/// every dictation trigger off before it records, so it never answers a
/// key press. Dictations start and stop through the same recorder calls the
/// shortcut's capsule makes, driven in code.
@MainActor
final class LiveMeetingAlongsideTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    private var scratch: URL!
    private var engine: FluidAudioEngine!
    private var log: [String] = []

    func testDictationsBesideAMeetingWithTheRealMicrophone() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["WF_LIVE_MEETING"] != nil else { throw XCTSkip("Set TEST_RUNNER_WF_LIVE_MEETING=1") }
        switchOffEveryTrigger()
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        try XCTSkipUnless(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, "The test host has no microphone access")

        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowLiveMeeting-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        addTeardownBlock { [scratch] in try? FileManager.default.removeItem(at: scratch!) }
        let savedReduction = AppPreferences.shared.reduceBackgroundAudio
        addTeardownBlock { await MainActor.run { AppPreferences.shared.reduceBackgroundAudio = savedReduction } }
        AppPreferences.shared.reduceBackgroundAudio = false
        engine = FluidAudioEngine()
        try await engine.initialize()

        let speech = Self.root.appendingPathComponent("jfk.wav")
        let control = try await engine.transcribeAudio(url: speech, settings: Settings())
        note("control, the clip itself: \(control)")
        let player = try BuiltInSpeakers(playing: speech)
        defer { player.stop() }

        try await twoDictationsInATwoMinuteMeeting(player: player)
        try await aMeetingStartedDuringADictation(player: player)

        if let out = environment["WF_BENCH_OUT"] {
            try (log.joined(separator: "\n") + "\n").write(
                to: URL(fileURLWithPath: out).appendingPathComponent("live-meeting-alongside.log"), atomically: true, encoding: .utf8)
        }
    }

    // MARK: Scenarios

    /// A 2-minute meeting with two dictations, each spoken (played) while
    /// the meeting records. Both dictations and the meeting are kept, the
    /// meeting records through each dictation's stop, and its transcript
    /// holds the dictated speech.
    private func twoDictationsInATwoMinuteMeeting(player: BuiltInSpeakers) async throws {
        let recorder = AudioRecorder(hardware: LiveRecordingHardware(), temporaryDirectory: scratch,
                                     stopTailDecider: SileroStopTailDecider())
        var saved: [URL] = []
        let meeting = MeetingSessionController(recorder: recorder) { url, _, _ in saved.append(url) }
        let began = ContinuousClock.now
        XCTAssertTrue(meeting.start(title: "Live meeting", cleanupRequested: false))
        try await waitUntil("the meeting to record") { meeting.startedAt != nil }
        note("meeting started")

        var dictations: [URL] = []
        for take in 1...2 {
            try await Task.sleep(for: .seconds(take == 1 ? 15 : 30))
            let id = UUID()
            XCTAssertTrue(recorder.startRecording(sessionID: id, adaptiveStopTail: true), "Take \(take): the shortcut's recording starts")
            try await waitUntil("take \(take) to record") { recorder.isRecording }
            try player.playFromStart()
            try await Task.sleep(for: .seconds(12))
            player.pause()
            try await Task.sleep(for: .milliseconds(600))
            let url = await recorder.stopRecording(sessionID: id)
            let dictation = try XCTUnwrap(url, "Take \(take): the dictation is kept")
            dictations.append(dictation)
            XCTAssertEqual(meeting.state, .recording(title: "Live meeting"), "Take \(take): the meeting keeps recording after the dictation stops")
            XCTAssertTrue(recorder.isMeetingRecording, "Take \(take): the meeting's capture is still open")
            let text = try await engine.transcribeAudio(url: dictation, settings: Settings())
            let length = try seconds(of: dictation)
            let loudest = try peak(of: dictation)
            note("dictation \(take): \(String(format: "%.2f", length)) s, peak \(loudest), meeting state \(meeting.state): \(text)")
            XCTAssertTrue(text.lowercased().contains("country"), "Take \(take) heard the played speech: \(text)")
        }

        let remaining = Duration.seconds(120) - began.duration(to: .now)
        if remaining > .zero { try await Task.sleep(for: remaining) }
        let wall = Self.seconds(began.duration(to: .now))
        await meeting.stop()
        XCTAssertEqual(meeting.state, .idle)
        XCTAssertNil(meeting.issue)
        let meetingFile = try XCTUnwrap(saved.first, "The meeting is kept")
        let length = try seconds(of: meetingFile)
        let text = try await engine.transcribeAudio(url: meetingFile, settings: Settings())
        let loudest = try peak(of: meetingFile)
        note("meeting: peak \(loudest), \(String(format: "%.2f", length)) s of \(String(format: "%.2f", wall)) s wall: \(text)")
        XCTAssertGreaterThan(length, wall - 3, "The meeting kept the whole time, the dictated stretches included")
        let mentions = text.lowercased().components(separatedBy: "country").count - 1
        XCTAssertGreaterThanOrEqual(mentions, 2, "The meeting's transcript holds both dictated stretches: \(text)")
        for file in dictations + [meetingFile] { try? FileManager.default.removeItem(at: file) }
    }

    /// A dictation records first; a meeting starts beside it and is stopped
    /// while the dictation still records. Both are kept.
    private func aMeetingStartedDuringADictation(player: BuiltInSpeakers) async throws {
        let recorder = AudioRecorder(hardware: LiveRecordingHardware(), temporaryDirectory: scratch)
        var saved: [URL] = []
        let meeting = MeetingSessionController(recorder: recorder) { url, _, _ in saved.append(url) }
        let id = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: id, adaptiveStopTail: true))
        try await waitUntil("the dictation to record") { recorder.isRecording }
        try player.playFromStart()
        try await Task.sleep(for: .seconds(2))
        XCTAssertTrue(meeting.start(title: "Started mid-dictation", cleanupRequested: false), "The meeting starts beside the dictation")
        try await waitUntil("the meeting to record") { meeting.startedAt != nil }
        try await Task.sleep(for: .seconds(6))
        await meeting.stop()
        XCTAssertTrue(recorder.isRecording, "Stopping the meeting leaves the dictation recording")
        try await Task.sleep(for: .seconds(4))
        player.pause()
        try await Task.sleep(for: .milliseconds(600))
        let url = await recorder.stopRecording(sessionID: id)
        let dictation = try XCTUnwrap(url, "The dictation is kept")
        let meetingFile = try XCTUnwrap(saved.first, "The meeting is kept")
        let dictationText = try await engine.transcribeAudio(url: dictation, settings: Settings())
        let meetingLength = try seconds(of: meetingFile)
        let dictationLength = try seconds(of: dictation)
        let meetingPeak = try peak(of: meetingFile)
        let dictationPeak = try peak(of: dictation)
        note("mid-dictation meeting: \(String(format: "%.2f", meetingLength)) s, peak \(meetingPeak); dictation peak \(dictationPeak), \(String(format: "%.2f", dictationLength)) s: \(dictationText)")
        XCTAssertGreaterThan(meetingLength, 5)
        XCTAssertGreaterThan(dictationLength, 11)
        XCTAssertTrue(dictationText.lowercased().contains("country"), "The dictation heard the played speech: \(dictationText)")
    }

    // MARK: Helpers

    /// No key press reaches this test host: the single-key, mouse and
    /// key-combination triggers and Escape are all off before it records.
    private func switchOffEveryTrigger() {
        AppPreferences.shared.modifierOnlyHotkey = "none"
        AppPreferences.shared.secondaryModifierOnlyHotkey = "none"
        AppPreferences.shared.mouseButtonHotkey = "none"
        KeyboardShortcuts.disable(.toggleRecord, .escape)
        ModifierKeyMonitor.shared.stop()
        MouseButtonMonitor.shared.stop()
    }

    private func note(_ line: String) {
        print("livemeeting \(line)")
        log.append(line)
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), "Timed out waiting for \(what)")
    }

    private func seconds(of url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        return Double(file.length) / file.fileFormat.sampleRate
    }

    /// The loudest sample, so a silent recording reads apart from a
    /// transcription that heard nothing.
    private func peak(of url: URL) throws -> String {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        var peaks: [String] = []
        if let channels = buffer.floatChannelData {
            for channel in 0..<Int(buffer.format.channelCount) {
                var loudest: Float = 0
                for frame in 0..<Int(buffer.frameLength) { loudest = max(loudest, abs(channels[channel][frame])) }
                peaks.append(String(format: "%.3f", loudest))
            }
        }
        return "\(peaks.joined(separator: "/")) at \(Int(file.fileFormat.sampleRate)) Hz, \(file.fileFormat.channelCount) ch"
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

/// Plays a clip on this Mac's built-in speakers whatever the system output
/// is: on headphones the built-in microphone would hear nothing, and the
/// sound would reach whoever wears them.
@MainActor
private final class BuiltInSpeakers {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let buffer: AVAudioPCMBuffer

    init(playing url: URL) throws {
        let file = try AVAudioFile(forReading: url)
        buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        var device = try XCTUnwrap(Self.builtInOutput(), "This Mac has built-in speakers")
        let unit = try XCTUnwrap(engine.outputNode.audioUnit)
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &device, UInt32(MemoryLayout<AudioDeviceID>.size))
        XCTAssertEqual(status, noErr, "The clip plays on the built-in speakers")
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: buffer.format)
        try engine.start()
    }

    func playFromStart() throws {
        node.stop()
        node.scheduleBuffer(buffer, at: nil, options: .loops)
        node.play()
    }

    func pause() { node.pause() }

    func stop() {
        node.stop()
        engine.stop()
    }

    private static func builtInOutput() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return nil }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr else { return nil }
        return devices.first { device in
            var transport: UInt32 = 0
            var transportSize = UInt32(MemoryLayout<UInt32>.size)
            var transportAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(device, &transportAddress, 0, nil, &transportSize, &transport) == noErr,
                  transport == kAudioDeviceTransportTypeBuiltIn else { return false }
            var streamsAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                            mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            var streamsSize: UInt32 = 0
            return AudioObjectGetPropertyDataSize(device, &streamsAddress, 0, nil, &streamsSize) == noErr && streamsSize > 0
        }
    }
}
