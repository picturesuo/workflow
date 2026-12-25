import AppKit
import Accelerate
import AVFoundation
import Combine
import CoreAudio
import XCTest
@testable import OpenSuperWhisper

// MARK: - Scripted hardware

/// A capture that writes a real recording file, in the recorder's own
/// settings, only when a test feeds it audio.
final class ScriptedCapture: RecordingCapture {
    let url: URL
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var frames = 0
    private var held = 0.0
    private var finishes = 0
    private var diedUnfinished = false
    private var readings = 0
    private let onEnded: () -> Void
    private let log: (String) -> Void

    init(url: URL, channels: Int, onEnded: @escaping () -> Void, log: @escaping (String) -> Void) throws {
        self.url = url
        self.onEnded = onEnded
        self.log = log
        var settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false
        ]
        if channels > 2 {
            // AVAudioFormat has no default layout above two channels.
            let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels))!
            settings[AVChannelLayoutKey] = Data(bytes: layout.layout, count: MemoryLayout<AudioChannelLayout>.size)
        }
        file = try AVAudioFile(forWriting: url, settings: settings)
    }

    /// How many times the recorder closed this capture.
    var finishCount: Int { lock.withLock { finishes } }

    /// How many times the recorder asked how loud the microphone is.
    var levelReadings: Int { lock.withLock { readings } }

    /// Seconds of a quiet tone, as a microphone would deliver them. Audio
    /// fed after the capture closed goes nowhere.
    func feed(seconds: Double) {
        lock.withLock {
            guard let file else { return }
            let count = Int(seconds * 16_000)
            guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)) else { return }
            buffer.frameLength = AVAudioFrameCount(count)
            for channel in 0..<Int(file.processingFormat.channelCount) {
                let samples = buffer.floatChannelData![channel]
                for index in 0..<count {
                    samples[index] = 0.2 * sinf(2 * .pi * 220 * Float(frames + index) / 16_000)
                }
            }
            try? file.write(from: buffer)
            frames += count
            held = max(0, held - seconds)
        }
    }

    /// `samples`, 16 kHz, as a microphone would deliver them, on every
    /// channel, or only on `onlyChannel` with the others at zero. Audio fed
    /// after the capture closed goes nowhere.
    func feed(samples: [Float], onlyChannel: Int? = nil) {
        lock.withLock {
            guard let file, !samples.isEmpty,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            for channel in 0..<Int(file.processingFormat.channelCount) {
                guard onlyChannel == nil || channel == onlyChannel else {
                    buffer.floatChannelData![channel].update(repeating: 0, count: samples.count)
                    continue
                }
                samples.withUnsafeBufferPointer { source in
                    buffer.floatChannelData![channel].update(from: source.baseAddress!, count: samples.count)
                }
            }
            try? file.write(from: buffer)
            frames += samples.count
            held = max(0, held - Double(samples.count) / 16_000)
        }
    }

    /// Seconds the microphone delivered that are not in the file yet, as
    /// AVAudioRecorder holds audio before writing it; feeding writes them.
    func hold(seconds: Double) {
        lock.withLock { held = seconds }
    }

    /// The device went away: the recorder is told, as AVAudioRecorder's
    /// delegate tells it.
    func endOnItsOwn() {
        onEnded()
    }

    /// The recorder died on a disk with no room: every sample is on disk
    /// behind a header that declares none, as AVAudioRecorder leaves a file
    /// it never closed, and the file takes no more writes, so the header
    /// cannot be finished either. The recorder is told, and `finish` then
    /// answers what the real capture's `finish` does for such a file.
    func dieWithAnUnfinishedHeader() throws {
        try lock.withLock {
            file = nil
            var bytes = [UInt8](try Data(contentsOf: url))
            var offset = 12
            while offset + 8 <= bytes.count, !bytes[offset..<offset + 4].elementsEqual(Array("data".utf8)) {
                let size = (0..<4).reduce(0) { $0 | Int(bytes[offset + 4 + $1]) << (8 * $1) }
                offset += 8 + size + size % 2
            }
            for index in 0..<4 {
                bytes[4 + index] = UInt8(truncatingIfNeeded: UInt32(offset) >> (8 * index))
                bytes[offset + 4 + index] = 0
            }
            try Data(bytes).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
            diedUnfinished = true
        }
        onEnded()
    }

    func finish() -> TimeInterval {
        let seconds: TimeInterval = lock.withLock {
            finishes += 1
            file = nil
            return diedUnfinished ? StandardCapture.salvagedDuration(of: url) : Double(frames) / 16_000
        }
        log("finish \(url.lastPathComponent)")
        return seconds
    }

    func currentLevel() -> CGFloat {
        lock.withLock { readings += 1 }
        return 0.5
    }

    func receivedSeconds() -> TimeInterval { lock.withLock { Double(frames) / 16_000 + held } }
}

final class ScriptedPlayback: RecordingPlayback {
    private let lock = NSLock()
    private var stops = 0
    let url: URL
    private let onFinished: () -> Void

    init(url: URL, onFinished: @escaping () -> Void) {
        self.url = url
        self.onFinished = onFinished
    }

    var stopCount: Int { lock.withLock { stops } }

    func stop() {
        lock.withLock { stops += 1 }
    }

    /// The recording played to its end.
    func finishPlaying() {
        onFinished()
    }
}

/// A voice-processing engine that never touches audio hardware.
final class ScriptedVoiceEngine: VoiceCaptureEngine {
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
    private var tap: ((AVAudioPCMBuffer) -> Void)?
    var enableError: Error?
    var startError: Error?
    var isRunning = false
    var onConfigurationChange: (() -> Void)?

    func enableVoiceProcessing() throws {
        if let enableError { throw enableError }
    }

    var inputFormat: AVAudioFormat { format }

    func installTap(format: AVAudioFormat, block: @escaping (AVAudioPCMBuffer) -> Void) {
        tap = block
    }

    func removeTap() {
        tap = nil
    }

    func start() throws {
        if let startError { throw startError }
        isRunning = true
    }

    func stop() {
        isRunning = false
    }

    func deliver(seconds: Double) {
        let count = AVAudioFrameCount(seconds * format.sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else { return }
        buffer.frameLength = count
        let samples = buffer.floatChannelData![0]
        for index in 0..<Int(count) {
            samples[index] = 0.2 * sinf(2 * .pi * 220 * Float(index) / Float(format.sampleRate))
        }
        tap?(buffer)
    }

    /// The hardware changed under the engine, which stops it.
    func changeHardware() {
        isRunning = false
        onConfigurationChange?()
    }
}

/// The Mac's audio hardware, scripted: one microphone, a system default
/// input, and captures and playbacks that only tests drive.
final class ScriptedRecordingHardware: RecordingHardware {
    static let microphoneID: AudioDeviceID = 42
    static let originalDefaultInput: AudioDeviceID = 7

    private let lock = NSLock()
    private var log: [String] = []
    private var openedCaptures: [ScriptedCapture] = []
    private var startedPlaybacks: [ScriptedPlayback] = []
    private var pendingVoiceEngines: [ScriptedVoiceEngine] = []
    private var microphone: MicrophoneService.AudioDevice? =
        .init(id: "scripted-microphone", name: "Scripted Microphone", manufacturer: nil, isBuiltIn: true)
    private var needsConnection = false
    private var channels = 1
    private var defaultInput: AudioDeviceID? = ScriptedRecordingHardware.originalDefaultInput
    private var captureFailure: Error?
    private var openSeconds: TimeInterval = 0
    private var freeDiskSpace: Int64?

    // MARK: What a test sets

    func removeMicrophone() { lock.withLock { microphone = nil } }
    func requireConnection(_ value: Bool = true) { lock.withLock { needsConnection = value } }
    func setChannels(_ value: Int) { lock.withLock { channels = value } }
    func failStandardCapture(with error: Error?) { lock.withLock { captureFailure = error } }
    /// How long the microphone takes to open.
    func setOpenDuration(_ seconds: TimeInterval) { lock.withLock { openSeconds = seconds } }
    func provide(_ engine: ScriptedVoiceEngine) { lock.withLock { pendingVoiceEngines.append(engine) } }
    /// Someone else changed the Mac's default input.
    func userChoseDefaultInput(_ deviceID: AudioDeviceID) { lock.withLock { defaultInput = deviceID } }
    /// Bytes the disk has free; nil reads the folder's real volume.
    func setFreeDiskSpace(_ bytes: Int64?) { lock.withLock { freeDiskSpace = bytes } }

    // MARK: What a test reads

    var events: [String] { lock.withLock { log } }
    var captures: [ScriptedCapture] { lock.withLock { openedCaptures } }
    /// The capture writing to `url`, once its microphone has opened.
    func capture(writingTo url: URL) -> ScriptedCapture? { lock.withLock { openedCaptures.first { $0.url == url } } }
    var playbacks: [ScriptedPlayback] { lock.withLock { startedPlaybacks } }
    var currentDefaultInput: AudioDeviceID? { lock.withLock { defaultInput } }

    private func record(_ event: String) {
        lock.withLock { log.append(event) }
    }

    // MARK: RecordingHardware

    func activeMicrophone() -> MicrophoneService.AudioDevice? { lock.withLock { microphone } }
    func activeMicrophoneRequiresConnection() -> Bool { lock.withLock { needsConnection } }
    func inputChannelCount(for device: MicrophoneService.AudioDevice) -> Int { lock.withLock { channels } }
    func deviceID(for device: MicrophoneService.AudioDevice) -> AudioDeviceID? { Self.microphoneID }
    func defaultInputDevice() -> AudioDeviceID? { lock.withLock { defaultInput } }

    func setDefaultInputDevice(_ deviceID: AudioDeviceID) -> Bool {
        lock.withLock {
            defaultInput = deviceID
            log.append("setDefaultInput \(deviceID)")
        }
        return true
    }

    func playStartSound() {
        record("playStartSound")
    }

    func startStandardCapture(at url: URL, channels: Int, onEnded: @escaping () -> Void) throws -> RecordingCapture {
        let (failure, seconds) = lock.withLock { (captureFailure, openSeconds) }
        if seconds > 0 { Thread.sleep(forTimeInterval: seconds) }
        if let failure {
            record("standardCaptureFailed")
            throw failure
        }
        let capture = try ScriptedCapture(url: url, channels: channels, onEnded: onEnded) { [weak self] in self?.record($0) }
        lock.withLock {
            openedCaptures.append(capture)
            log.append("startStandardCapture \(channels)ch \(url.lastPathComponent)")
        }
        return capture
    }

    func makeVoiceEngine() -> VoiceCaptureEngine {
        record("makeVoiceEngine")
        return lock.withLock { pendingVoiceEngines.isEmpty ? ScriptedVoiceEngine() : pendingVoiceEngines.removeFirst() }
    }

    func startPlayback(of url: URL, onFinished: @escaping () -> Void) throws -> RecordingPlayback {
        let playback = ScriptedPlayback(url: url, onFinished: onFinished)
        lock.withLock {
            startedPlaybacks.append(playback)
            log.append("startPlayback \(url.lastPathComponent)")
        }
        return playback
    }

    func hasFreeDiskSpace(_ bytes: Int64, at folder: URL) -> Bool {
        guard let free = lock.withLock({ freeDiskSpace }) else {
            return LiveRecordingHardware.volumeHasFreeSpace(bytes, at: folder)
        }
        return free >= bytes
    }
}

/// A small real volume a test can fill up: a disk image, mounted where the
/// Finder does not show it.
final class ScratchVolume {
    let root: URL
    private let folder: URL

    /// `beforeMounting` is handed `root` while it is still an empty folder on
    /// the startup disk.
    init(megabytes: Int = 24, beforeMounting: (URL) throws -> Void = { _ in }) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-volume-\(UUID().uuidString)")
        root = folder.appendingPathComponent("volume")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let image = folder.appendingPathComponent("volume.dmg")
        try Self.hdiutil(["create", "-quiet", "-size", "\(megabytes)m", "-fs", "APFS", "-volname", "WorkFlowTest", image.path])
        try beforeMounting(root)
        try Self.hdiutil(["attach", "-quiet", "-nobrowse", "-mountpoint", root.path, image.path])
    }

    /// Bytes macOS says the volume has free.
    var freeBytes: Int64 {
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: root.path)
        return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value ?? -1
    }

    /// Writes into the volume until it takes no more, and returns the file
    /// that holds what was written.
    @discardableResult
    func fill() throws -> URL {
        let filler = root.appendingPathComponent("filler-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: filler.path, contents: nil)
        let handle = try FileHandle(forWritingTo: filler)
        defer { try? handle.close() }
        var chunk = Data(count: 1 << 16)
        while chunk.count >= 512 {
            do {
                try handle.write(contentsOf: chunk)
            } catch {
                chunk = Data(count: chunk.count / 2)
            }
        }
        return filler
    }

    /// Unmounts the volume, which every file on it must be closed for, and
    /// removes its image.
    func eject() {
        try? Self.hdiutil(["detach", "-quiet", root.path])
        try? FileManager.default.removeItem(at: folder)
    }

    private static func hdiutil(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "hdiutil \(arguments[0]) failed"])
        }
    }
}

/// A small deterministic generator, so a failing sequence can be replayed.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// The real watch, which also says how far into the recording it has read.
class ObservedSilenceWatch: LongSilenceWatch {
    private let lock = NSLock()
    private var read: TimeInterval = 0
    private var unread = 0

    private var secondsRead: TimeInterval { lock.withLock { read } }
    var unreadableChecks: Int { lock.withLock { unread } }

    /// Whether it has read `seconds` of audio, short of what `AVAudioFile`
    /// may hold back until the next write, up to a second.
    func hasRead(_ seconds: TimeInterval) -> Bool { secondsRead >= seconds - 1.1 }

    override func reading(of url: URL, lastSeconds seconds: TimeInterval) async -> Reading? {
        let reading = await findSpeech(in: url, lastSeconds: seconds)
        lock.withLock {
            if let reading { read = reading.totalSeconds } else { unread += 1 }
        }
        return reading
    }

    func findSpeech(in url: URL, lastSeconds seconds: TimeInterval) async -> Reading? {
        await super.reading(of: url, lastSeconds: seconds)
    }
}

/// Reads an hour of audio as the real watch does, but takes any loud sound
/// for speech: the real detector needs minutes for an hour in a debug build,
/// and `RecorderLifecycleTests` runs it on shorter silences.
final class LoudnessSilenceWatch: ObservedSilenceWatch {
    override func findSpeech(in url: URL, lastSeconds seconds: TimeInterval) async -> Reading? {
        guard let end = try? GrowingWAVReader.trailingMix(of: url, seconds: seconds) else { return nil }
        let step = 1_600
        let loud = stride(from: 0, to: end.samples.count, by: step).reversed().first { start in
            vDSP.maximumMagnitude(end.samples[start..<min(start + step, end.samples.count)]) > 0.05
        }
        return Reading(totalSeconds: end.totalSeconds, lastSpeechEnd: loud.map {
            end.totalSeconds - Double(end.samples.count - $0 - step) / 16_000
        })
    }
}

/// A quiet room, as `SpeakingEfficiencyTests` measures it, not digital silence.
func quietRoom(seconds: Int) -> [Float] {
    var generator = SeededGenerator(state: 1)
    return (0..<(seconds * 16_000)).map { _ in Float.random(in: -0.01...0.01, using: &generator) }
}

// MARK: - The recorder

/// The real `AudioRecorder` on scripted hardware: what it asks of the
/// hardware, what it publishes, and what it leaves on disk, across starts,
/// stops, cancels, a capture that dies on its own, and overlapping sessions.
/// Nothing opens a microphone or plays a sound, so this proves the recorder's
/// own lifecycle, not how AVAudioRecorder or a real device behaves.
@MainActor
final class RecorderLifecycleTests: XCTestCase {
    private var directory: URL!
    private var hardware: ScriptedRecordingHardware!
    private var recorder: AudioRecorder!
    private var cancellables = Set<AnyCancellable>()
    private var stoppedCaptures: [UUID] = []
    private var savedPreferences: [String: Any?] = [:]
    private var volume: ScratchVolume?

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-recorder-\(UUID())")
        for key in ["reduceBackgroundAudio", "playSoundOnRecordStart"] {
            savedPreferences[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
        hardware = ScriptedRecordingHardware()
        makeRecorder()
    }

    override func tearDown() async throws {
        cancellables.removeAll()
        recorder = nil
        BackgroundAudioReductionMonitor.shared.status = .notUsed
        for (key, value) in savedPreferences {
            if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        try? FileManager.default.removeItem(at: directory)
        volume?.eject()
        volume = nil
    }

    private func makeRecorder(
        stopTail: TimeInterval = 0.05,
        silenceWatch: LongSilenceWatch? = nil,
        minimumFreeSpace: Int64 = AudioRecorder.minimumFreeDiskSpace,
        meetingSilenceWatch: LongSilenceWatch? = nil,
        screenLock: Notification.Name = AudioRecorder.screenIsLockedNotification
    ) {
        cancellables.removeAll()
        stoppedCaptures = []
        recorder = AudioRecorder(
            hardware: hardware, temporaryDirectory: directory, stopTail: stopTail,
            silenceWatch: silenceWatch, minimumFreeSpace: minimumFreeSpace, meetingSilenceWatch: meetingSilenceWatch,
            screenLockNotification: screenLock
        )
        recorder.captureStopped
            .sink { [weak self] id in self?.stoppedCaptures.append(id) }
            .store(in: &cancellables)
    }

    // MARK: Helpers

    private func wait(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(condition(), "Timed out waiting for \(what)", file: file, line: line)
    }

    /// Lets the recorder's queue and the main queue run what is pending.
    private func settle() async {
        for _ in 0..<12 { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    /// Starts a recording and waits until its microphone is open.
    private func startLive(purpose: RecordingPurpose = .dictation) async -> (id: UUID, capture: ScriptedCapture) {
        let id = UUID()
        let before = hardware.captures.count
        XCTAssertTrue(recorder.startRecording(sessionID: id, purpose: purpose))
        await wait("the microphone to open") { hardware.captures.count == before + 1 }
        await wait("the recorder to publish recording") {
            purpose == .meeting ? recorder.isMeetingRecording : recorder.isRecording
        }
        return (id, hardware.captures[before])
    }

    private func recordingFiles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    private func seconds(of url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        return Double(file.length) / file.fileFormat.sampleRate
    }

    // MARK: Start and stop

    func testARecordingStartsOnTheChosenMicrophoneAndStopsWithItsAudio() async throws {
        let id = UUID()
        var completions: [String?] = []
        var startedURLs: [URL] = []
        XCTAssertTrue(recorder.startRecording(
            sessionID: id,
            completion: { completions.append($0) },
            started: { startedURLs.append($0) }
        ))
        XCTAssertTrue(recorder.ownsRecordingSession(id), "Owned before the microphone opens")
        await wait("the recorder to publish recording") { recorder.isRecording }

        XCTAssertEqual(completions.count, 1)
        XCTAssertNil(completions.first ?? "missing")
        XCTAssertEqual(startedURLs.count, 1)
        let capture = try XCTUnwrap(hardware.captures.first)
        XCTAssertEqual(startedURLs.first, capture.url)
        XCTAssertEqual(hardware.currentDefaultInput, ScriptedRecordingHardware.microphoneID,
                       "The chosen microphone is the Mac's input while it records")
        XCTAssertFalse(hardware.events.contains("playStartSound"), "The start sound is off by default")
        XCTAssertFalse(recorder.isConnecting)

        capture.feed(seconds: 1)
        let stopped = await recorder.stopRecording(sessionID: id)
        let url = try XCTUnwrap(stopped)
        XCTAssertEqual(url, capture.url)
        XCTAssertEqual(try seconds(of: url), 1, accuracy: 0.01)
        XCTAssertEqual(capture.finishCount, 1)
        XCTAssertFalse(recorder.ownsRecordingSession(id))
        await wait("the recorder to publish idle") { !recorder.isRecording }
        XCTAssertEqual(hardware.currentDefaultInput, ScriptedRecordingHardware.originalDefaultInput,
                       "The Mac's input goes back when the recording ends")
        XCTAssertEqual(hardware.events.filter { $0.hasPrefix("setDefaultInput") },
                       ["setDefaultInput 42", "setDefaultInput 7"])
        XCTAssertTrue(stoppedCaptures.isEmpty, "A recording its owner stopped is not one that stopped on its own")
    }

    func testEveryInputChannelOfTheMicrophoneIsRecorded() async throws {
        hardware.setChannels(3)
        let (id, capture) = await startLive()
        capture.feed(seconds: 1)
        let stopped = await recorder.stopRecording(sessionID: id)
        let url = try XCTUnwrap(stopped)
        XCTAssertEqual(try AVAudioFile(forReading: url).fileFormat.channelCount, 3)
        XCTAssertTrue(hardware.events.contains { $0.hasPrefix("startStandardCapture 3ch") })
    }

    func testARecordingTooShortToUseIsDiscarded() async {
        let (id, capture) = await startLive()
        capture.feed(seconds: 0.1)
        let stopped = await recorder.stopRecording(sessionID: id)
        XCTAssertNil(stopped)
        XCTAssertEqual(recordingFiles(), [], "Nothing is left for launch recovery to bring back")
        XCTAssertEqual(capture.finishCount, 1)
    }

    func testTheStartSoundPlaysOnlyWhenItIsSwitchedOn() async {
        UserDefaults.standard.set(true, forKey: "playSoundOnRecordStart")
        let (id, _) = await startLive()
        XCTAssertEqual(hardware.events.filter { $0 == "playStartSound" }.count, 1)
        recorder.cancelRecording(sessionID: id)
        await settle()
    }

    func testAMicrophoneThatNeedsConnectingShowsConnectingUntilAudioArrives() async {
        hardware.requireConnection()
        let id = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: id))
        await wait("the recorder to publish connecting") { recorder.isConnecting }
        XCTAssertFalse(recorder.isRecording, "Not recording until the microphone delivers audio")
        await wait("the microphone to open") { hardware.captures.count == 1 }
        let capture = hardware.captures[0]

        await settle()
        XCTAssertTrue(recorder.isConnecting, "Still connecting while no audio arrives")
        XCTAssertFalse(recorder.isRecording)

        capture.feed(seconds: 0.5)
        await wait("the recorder to publish recording") { recorder.isRecording }
        XCTAssertFalse(recorder.isConnecting)
        recorder.cancelRecording(sessionID: id)
        await settle()
    }

    // MARK: Start failures

    func testAMicrophoneThatDeclinesReportsWhyAndLeavesNothingBehind() async {
        hardware.failStandardCapture(with: StandardCaptureError.declined)
        let id = UUID()
        var completions: [String?] = []
        XCTAssertTrue(recorder.startRecording(sessionID: id, completion: { completions.append($0) }))
        await wait("the start to report") { !completions.isEmpty }

        XCTAssertEqual(completions, ["The microphone declined the recording request."])
        XCTAssertFalse(recorder.ownsRecordingSession(id))
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(recordingFiles(), [])
        XCTAssertEqual(hardware.currentDefaultInput, ScriptedRecordingHardware.originalDefaultInput)
        let stopped = await recorder.stopRecording(sessionID: id)
        XCTAssertNil(stopped, "A stop of a start that failed has no audio")

        hardware.failStandardCapture(with: nil)
        let (next, _) = await startLive()
        recorder.cancelRecording(sessionID: next)
        await settle()
    }

    func testNoMicrophoneReportsItAndOpensNothing() async {
        hardware.removeMicrophone()
        var completions: [String?] = []
        let id = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: id, completion: { completions.append($0) }))
        await wait("the start to report") { !completions.isEmpty }
        XCTAssertEqual(completions, ["The selected microphone is no longer available."])
        XCTAssertFalse(recorder.ownsRecordingSession(id))
        XCTAssertTrue(hardware.captures.isEmpty)
        XCTAssertFalse(recorder.hasActiveMicrophone)
    }

    // MARK: Cancel

    func testCancelDiscardsTheAudioAndRestoresTheInput() async {
        let (id, capture) = await startLive()
        capture.feed(seconds: 2)
        recorder.cancelRecording(sessionID: id)
        XCTAssertFalse(recorder.ownsRecordingSession(id), "Ownership ends before cancel returns")
        await wait("the capture to close") { capture.finishCount == 1 }
        await wait("the recorder to publish idle") { !recorder.isRecording }
        await wait("the cancelled audio to be deleted") { recordingFiles().isEmpty }
        XCTAssertEqual(hardware.currentDefaultInput, ScriptedRecordingHardware.originalDefaultInput)
        let stopped = await recorder.stopRecording(sessionID: id)
        XCTAssertNil(stopped)
        XCTAssertEqual(capture.finishCount, 1, "A late stop closes nothing twice")
    }

    /// Esc, or a modifier used as part of another shortcut, cancels right
    /// after the press. The main thread must not wait for the microphone,
    /// which can take a Bluetooth device seconds to open.
    func testCancelNeverWaitsForAMicrophoneThatIsStillOpening() async {
        hardware.setOpenDuration(0.6)
        let id = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: id))
        try? await Task.sleep(nanoseconds: 50_000_000)

        let began = Date()
        recorder.cancelRecording(sessionID: id)
        let waited = Date().timeIntervalSince(began)
        XCTAssertLessThan(waited, 0.2, "Cancel returned after \(waited) s while the microphone was still opening")
        XCTAssertFalse(recorder.ownsRecordingSession(id))

        // A new press is accepted at once and records after the cancelled one closed.
        hardware.setOpenDuration(0)
        let next = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: next))
        await wait("the cancelled capture to close and the next to open", timeout: 5) {
            hardware.captures.count == 2 && hardware.captures[0].finishCount == 1
        }
        await wait("the recorder to publish recording") { recorder.isRecording }
        XCTAssertEqual(recordingFiles(), [hardware.captures[1].url.lastPathComponent], "Only the new recording is on disk")
        recorder.cancelRecording(sessionID: next)
        await settle()
    }

    func testAPressCancelledBeforeItsMicrophoneWasAskedForOpensNothing() async {
        // The first press is still opening its microphone, which holds the
        // recorder's queue, when it is cancelled and the next press arrives.
        hardware.setOpenDuration(0.3)
        let first = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: first))
        try? await Task.sleep(nanoseconds: 60_000_000)
        recorder.cancelRecording(sessionID: first)
        hardware.setOpenDuration(0)

        // The second press is cancelled before the queue reaches it.
        let second = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: second))
        recorder.cancelRecording(sessionID: second)

        await wait("the first capture to close", timeout: 5) { hardware.captures.first?.finishCount == 1 }
        await settle()
        XCTAssertEqual(hardware.captures.count, 1, "The second press was cancelled before its microphone opened")
        XCTAssertEqual(recordingFiles(), [])
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(hardware.currentDefaultInput, ScriptedRecordingHardware.originalDefaultInput)
    }

    // MARK: A capture that stops on its own

    /// The microphone is unplugged, or AVAudioRecorder fails, in the middle
    /// of a recording made with the standard capture.
    func testAStandardCaptureThatStopsOnItsOwnKeepsItsAudioAndTellsItsOwnerOnce() async throws {
        let (id, capture) = await startLive()
        capture.feed(seconds: 1.5)

        capture.endOnItsOwn()
        capture.endOnItsOwn()
        await wait("the owner to be told") { !stoppedCaptures.isEmpty }
        await settle()

        XCTAssertEqual(stoppedCaptures, [id], "Told once")
        XCTAssertFalse(recorder.endedForFullDisk(id), "The disk has room, so it is not blamed")
        XCTAssertFalse(recorder.isRecording, "Never shows recording while nothing is captured")
        XCTAssertTrue(recorder.ownsRecordingSession(id), "The session stays with its owner until the owner ends it")
        XCTAssertEqual(recordingFiles(), [capture.url.lastPathComponent], "The audio recorded until then is kept")
        XCTAssertFalse(recorder.startRecording(sessionID: UUID()), "Nobody else takes the recorder before the owner ends it")

        let stopped = await recorder.stopRecording(sessionID: id)
        let url = try XCTUnwrap(stopped, "The owner's usual stop returns the audio")
        XCTAssertEqual(try seconds(of: url), 1.5, accuracy: 0.01)
        XCTAssertEqual(capture.finishCount, 1)
        XCTAssertEqual(hardware.currentDefaultInput, ScriptedRecordingHardware.originalDefaultInput)
        XCTAssertEqual(stoppedCaptures, [id])
    }

    func testACaptureThatStoppedOnItsOwnCanStillBeCancelled() async {
        let (id, capture) = await startLive()
        capture.feed(seconds: 1)
        capture.endOnItsOwn()
        await wait("the owner to be told") { !stoppedCaptures.isEmpty }
        recorder.cancelRecording(sessionID: id)
        await wait("the capture to close") { capture.finishCount == 1 }
        await settle()
        XCTAssertEqual(recordingFiles(), [], "Cancel is still the one thing that discards audio")
    }

    func testACaptureThatEndsAfterItsOwnerStoppedItTellsNobody() async {
        let (id, capture) = await startLive()
        capture.feed(seconds: 1)
        let stopped = await recorder.stopRecording(sessionID: id)
        XCTAssertNotNil(stopped)
        capture.endOnItsOwn()
        await settle()
        XCTAssertTrue(stoppedCaptures.isEmpty)
    }

    // MARK: A disk that fills

    // The ask: a disk that fills stops the recording, keeps what was
    // recorded and says so.

    /// Moves the recorder onto a small real volume the test can fill. The
    /// volume is smaller than the app's own margin, so the test names its.
    private func recordOntoAScratchVolume(minimumFreeSpace: Int64) throws -> ScratchVolume {
        let volume = try ScratchVolume()
        self.volume = volume
        try? FileManager.default.removeItem(at: directory)
        directory = volume.root.appendingPathComponent("recordings")
        makeRecorder(minimumFreeSpace: minimumFreeSpace)
        return volume
    }

    /// What a recording file on the scratch volume holds, for the test log.
    private func describe(_ url: URL) -> String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber).map { "\($0.intValue) bytes" } ?? "missing"
        let readable = RecordingRecovery.audioDuration(of: url).map { "\($0) s" } ?? "not audio"
        let unfinished = RecordingRecovery.unfinishedLayout(of: url).map { "an unfinished header over \($0.duration) s" } ?? "no unfinished header"
        return "\(size), reads as \(readable), \(unfinished)"
    }

    func testNoRecordingStartsOnAFullDiskAndTheStartSaysWhy() async {
        hardware.setFreeDiskSpace(AudioRecorder.minimumFreeDiskSpace - 1)
        for purpose in [RecordingPurpose.dictation, .meeting] {
            let id = UUID()
            var completions: [String?] = []
            XCTAssertTrue(recorder.startRecording(sessionID: id, purpose: purpose, completion: { completions.append($0) }))
            await wait("the start to report") { !completions.isEmpty }
            XCTAssertEqual(completions, ["This Mac’s disk is full. Free up some space, then record again."])
            XCTAssertFalse(recorder.ownsRecordingSession(id), "The next press is not turned away by this one")
        }
        guard hardware.captures.isEmpty else { return XCTFail("The microphone never opens") }
        XCTAssertEqual(recordingFiles(), [])

        hardware.setFreeDiskSpace(AudioRecorder.minimumFreeDiskSpace)
        let (next, _) = await startLive()
        recorder.cancelRecording(sessionID: next)
        await settle()
    }

    /// A dictation and a meeting write to the same disk, so both end.
    func testADiskThatFillsEndsEveryRecordingWithItsAudioAndSaysWhy() async throws {
        let (meeting, meetingCapture) = await startLive(purpose: .meeting)
        let (dictation, dictationCapture) = await startLive()
        meetingCapture.feed(seconds: 3)
        dictationCapture.feed(seconds: 1.5)

        hardware.setFreeDiskSpace(AudioRecorder.minimumFreeDiskSpace - 1)
        await wait("both owners to be told") { stoppedCaptures.count == 2 }

        XCTAssertEqual(Set(stoppedCaptures), [meeting, dictation])
        XCTAssertTrue(recorder.endedForFullDisk(meeting))
        XCTAssertTrue(recorder.endedForFullDisk(dictation))
        XCTAssertFalse(recorder.isRecording)
        XCTAssertFalse(recorder.isMeetingRecording)

        let dictationAudio = await recorder.stopRecording(sessionID: dictation)
        let meetingAudio = await recorder.stopRecording(sessionID: meeting)
        XCTAssertEqual(try seconds(of: try XCTUnwrap(dictationAudio)), 1.5, accuracy: 0.01)
        XCTAssertEqual(try seconds(of: try XCTUnwrap(meetingAudio)), 3, accuracy: 0.01)
        await settle()
        XCTAssertEqual(stoppedCaptures.count, 2, "Each owner is told once")
    }

    /// A standard recording stops on its own when the disk is full, and on a
    /// full disk its header cannot be finished afterwards.
    func testARecordingWhoseHeaderCannotBeFinishedStaysOnDisk() async throws {
        let (id, capture) = await startLive()
        capture.feed(seconds: 1.5)

        hardware.setFreeDiskSpace(0)
        try capture.dieWithAnUnfinishedHeader()
        await wait("the owner to be told") { !stoppedCaptures.isEmpty }
        XCTAssertTrue(recorder.endedForFullDisk(id), "A capture that dies with no room left is the full disk's doing")
        let stopped = await recorder.stopRecording(sessionID: id)

        XCTAssertNil(stopped, "It cannot be read yet, so there is nothing to transcribe")
        XCTAssertEqual(recordingFiles(), [capture.url.lastPathComponent], "Every sample is on disk, so the file stays for the next launch to recover")
        try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: capture.url.path)
        XCTAssertEqual(StandardCapture.salvagedDuration(of: capture.url), 1.5, accuracy: 0.01, "It reads in full once its header can be finished")
    }

    /// Reduce background audio is on, so the dictation is written by
    /// WorkFlow's own writer. Starts one on the scratch volume with 2 s in it.
    private func startVoiceProcessedDictation() async throws -> (id: UUID, engine: ScriptedVoiceEngine, file: URL) {
        UserDefaults.standard.set(true, forKey: "reduceBackgroundAudio")
        let engine = ScriptedVoiceEngine()
        hardware.provide(engine)
        let id = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: id))
        await wait("the recorder to publish recording") { recorder.isRecording }
        engine.deliver(seconds: 2)
        return (id, engine, directory.appendingPathComponent(try XCTUnwrap(recordingFiles().first)))
    }

    /// Fills the volume under an open dictation, keeps the microphone
    /// delivering until the recorder ends it, stops it, and returns how much
    /// of it reads once there is room again.
    private func fillTheDisk(_ volume: ScratchVolume, under dictation: (id: UUID, engine: ScriptedVoiceEngine, file: URL)) async throws -> TimeInterval {
        let filler = try volume.fill()
        print("FULL-DISK-FACT free bytes once full: \(volume.freeBytes)")
        for _ in 0..<120 where stoppedCaptures.isEmpty {
            dictation.engine.deliver(seconds: 0.5)
            await settle()
        }
        print("FULL-DISK-FACT while still open: \(describe(dictation.file))")
        XCTAssertEqual(stoppedCaptures, [dictation.id], "The dictation ends instead of listening to audio it cannot write")
        XCTAssertFalse(recorder.isRecording)

        let stopped = await recorder.stopRecording(sessionID: dictation.id)
        print("FULL-DISK-FACT after the stop: returned \(stopped?.lastPathComponent ?? "nothing"), \(describe(dictation.file))")
        XCTAssertEqual(recordingFiles(), [dictation.file.lastPathComponent], "The file is kept")

        try FileManager.default.removeItem(at: filler)
        let kept = StandardCapture.salvagedDuration(of: dictation.file)
        print("FULL-DISK-FACT once there is room again: \(describe(dictation.file))")
        return kept
    }

    /// A real volume fills while a dictation records onto it, and the
    /// recorder reads that volume's own free space.
    func testADictationOnADiskThatFillsEndsSaysWhyAndKeepsWhatWasRecorded() async throws {
        let volume = try recordOntoAScratchVolume(minimumFreeSpace: 4 * 1024 * 1024)
        let dictation = try await startVoiceProcessedDictation()

        let kept = try await fillTheDisk(volume, under: dictation)

        XCTAssertTrue(recorder.endedForFullDisk(dictation.id))
        XCTAssertGreaterThanOrEqual(kept, 2, "What was recorded before the disk filled can be read")
    }

    /// No margin is asked for, so only the volume refusing the audio itself
    /// can end the dictation.
    func testAWriteTheDiskRefusesEndsTheDictationAndKeepsWhatWasRecorded() async throws {
        let volume = try recordOntoAScratchVolume(minimumFreeSpace: 0)
        let dictation = try await startVoiceProcessedDictation()

        let kept = try await fillTheDisk(volume, under: dictation)

        XCTAssertGreaterThanOrEqual(kept, 2, "What was recorded before the disk filled can be read")
    }

    func testARealVolumeTakesARecordingUntilItIsFull() async throws {
        let volume = try recordOntoAScratchVolume(minimumFreeSpace: 4 * 1024 * 1024)
        let (first, _) = await startLive()
        recorder.cancelRecording(sessionID: first)
        await wait("the cancelled audio to be deleted") { recordingFiles().isEmpty }

        try volume.fill()
        let id = UUID()
        var completions: [String?] = []
        XCTAssertTrue(recorder.startRecording(sessionID: id, completion: { completions.append($0) }))
        await wait("the start to report") { !completions.isEmpty }
        print("FULL-DISK-FACT a start on a full disk answered: \(String(describing: completions.first)), files \(recordingFiles())")

        XCTAssertEqual(completions, ["This Mac’s disk is full. Free up some space, then record again."])
        XCTAssertEqual(hardware.captures.count, 1, "The microphone does not open again")
        XCTAssertEqual(recordingFiles(), [])
    }

    // Found in review: the recorder keeps its folder's URL, and a URL asked
    // off the main thread, as the recorder asks it, remembers its first
    // answer about the disk.
    func testTheRoomOnTheDiskIsReadAgainEachTime() async throws {
        let gigabyte: Int64 = 1 << 30
        let hasRoom = try await Task.detached {
            var before: Int64?
            let volume = try ScratchVolume { folder in
                before = try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                    .volumeAvailableCapacityForImportantUsage
            }
            defer { volume.eject() }
            try XCTSkipIf((before ?? 0) < gigabyte, "This Mac's startup disk does not say it has a gigabyte: \(String(describing: before))")
            return LiveRecordingHardware.volumeHasFreeSpace(gigabyte, at: volume.root)
        }.value
        XCTAssertFalse(hasRoom, "The folder's volume now holds 24 MB, whatever its URL read on the startup disk")
    }

    // The ask: WorkFlow records into its own folder instead of macOS's
    // temporary one, which a restart empties.
    func testRecordingsWaitInWorkFlowsOwnFolderBesideHistory() throws {
        // Test hosts can be built under an identifier of their own.
        let identifier = try XCTUnwrap(Bundle.main.bundleIdentifier)
        let applicationSupport = FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Application Support/"
        XCTAssertEqual(AudioRecorder.installedRecordingsDirectory.path, applicationSupport + identifier + "/temp_recordings")
        XCTAssertFalse(
            AudioRecorder.temporaryRecordingsDirectory.path.hasPrefix(applicationSupport),
            "A test run never writes into a person's own folder"
        )
    }

    // MARK: Voice processing through the recorder

    func testVoiceProcessingThatCannotRestartEndsTheSessionWithItsAudio() async throws {
        UserDefaults.standard.set(true, forKey: "reduceBackgroundAudio")
        let engine = ScriptedVoiceEngine()
        let replacement = ScriptedVoiceEngine()
        replacement.startError = NSError(domain: "scripted", code: -10876)
        hardware.provide(engine)
        hardware.provide(replacement)
        let id = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: id))
        await wait("the recorder to publish recording") { recorder.isRecording }
        XCTAssertTrue(hardware.captures.isEmpty, "Voice processing records without the standard capture")

        engine.deliver(seconds: 1)
        engine.changeHardware()
        await wait("the owner to be told") { !stoppedCaptures.isEmpty }
        XCTAssertEqual(stoppedCaptures, [id])
        XCTAssertFalse(recorder.isRecording)

        let stopped = await recorder.stopRecording(sessionID: id)
        let url = try XCTUnwrap(stopped)
        XCTAssertEqual(try seconds(of: url), 1, accuracy: 0.05)
        await settle()
        XCTAssertEqual(BackgroundAudioReductionMonitor.shared.status,
                       .stopped("The audio device changed during the last recording and voice processing couldn’t restart."))
    }

    func testVoiceProcessingThatCannotStartRecordsTheMicrophoneAsItIs() async throws {
        UserDefaults.standard.set(true, forKey: "reduceBackgroundAudio")
        let engine = ScriptedVoiceEngine()
        engine.enableError = NSError(domain: "scripted", code: -10876)
        hardware.provide(engine)
        let (id, capture) = await startLive()
        capture.feed(seconds: 1)
        let stopped = await recorder.stopRecording(sessionID: id)
        XCTAssertNotNil(stopped)
        await settle()
        guard case .unavailable = BackgroundAudioReductionMonitor.shared.status else {
            return XCTFail("Settings says the last recording used the microphone as is")
        }
    }

    func testAMeetingNeverUsesVoiceProcessing() async {
        UserDefaults.standard.set(true, forKey: "reduceBackgroundAudio")
        let (id, _) = await startLive(purpose: .meeting)
        XCTAssertFalse(hardware.events.contains("makeVoiceEngine"))
        recorder.cancelRecording(sessionID: id)
        await settle()
    }

    // MARK: Ownership and overlap

    func testOnlyTheOwnerCanStopOrCancel() async throws {
        let (id, capture) = await startLive()
        capture.feed(seconds: 1)
        let stranger = UUID()
        XCTAssertFalse(recorder.startRecording(sessionID: stranger), "One recording at a time")
        recorder.cancelRecording(sessionID: stranger)
        let strangerStop = await recorder.stopRecording(sessionID: stranger)
        XCTAssertNil(strangerStop)
        await settle()
        XCTAssertTrue(recorder.isRecording)
        XCTAssertEqual(capture.finishCount, 0)

        let stopped = await recorder.stopRecording(sessionID: id)
        XCTAssertNotNil(stopped)
        let again = await recorder.stopRecording(sessionID: id)
        XCTAssertNil(again, "A second stop has nothing to return")
        XCTAssertEqual(capture.finishCount, 1)
    }

    /// A press right after a release starts the next recording while the
    /// last one still captures its final word. The Mac's input must not go
    /// back to the earlier device under either of them.
    func testTheSystemInputGoesBackOnlyWhenNoRecordingIsStillCapturing() async throws {
        makeRecorder(stopTail: 0.3)
        let (first, firstCapture) = await startLive()
        firstCapture.feed(seconds: 1)
        async let firstStop = recorder.stopRecording(sessionID: first)
        try await Task.sleep(nanoseconds: 60_000_000)

        // The next press, inside the first recording's stop tail.
        let second = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: second))
        await wait("the second microphone to open") { hardware.captures.count == 2 }
        let secondCapture = hardware.captures[1]
        secondCapture.feed(seconds: 1)
        async let secondStop = recorder.stopRecording(sessionID: second)

        let urls = await [firstStop, secondStop]
        XCTAssertNotNil(urls[0])
        XCTAssertNotNil(urls[1])
        await settle()

        let events = hardware.events.filter { $0.hasPrefix("setDefaultInput") || $0.hasPrefix("finish") }
        XCTAssertEqual(events, [
            "setDefaultInput 42",
            "finish \(firstCapture.url.lastPathComponent)",
            "finish \(secondCapture.url.lastPathComponent)",
            "setDefaultInput 7",
        ], "Switched once, and restored once after both recordings closed")
        XCTAssertEqual(hardware.currentDefaultInput, ScriptedRecordingHardware.originalDefaultInput)
    }

    func testAnInputTheUserChoseWhileRecordingIsKept() async {
        let (id, capture) = await startLive()
        capture.feed(seconds: 1)
        hardware.userChoseDefaultInput(99)
        _ = await recorder.stopRecording(sessionID: id)
        await settle()
        XCTAssertEqual(hardware.currentDefaultInput, 99, "Their change during the recording is not undone")
    }

    // MARK: A dictation beside a meeting

    /// The approved plan's meeting-alongside part: the dictation shortcut
    /// works while a meeting records, both recordings save, and stopping
    /// either leaves the other running.
    func testDictationsRecordBesideAMeetingAndStoppingOneLeavesTheOtherRunning() async throws {
        let (meeting, meetingCapture) = await startLive(purpose: .meeting)
        XCTAssertFalse(recorder.isRecording, "A meeting does not show as a dictation")
        meetingCapture.feed(seconds: 1)

        var dictationFiles: [URL] = []
        for take in 1...2 {
            let (dictation, dictationCapture) = await startLive()
            XCTAssertTrue(recorder.isMeetingRecording, "Take \(take): the meeting still records")
            dictationCapture.feed(seconds: 1)
            meetingCapture.feed(seconds: 1)
            let saved = await recorder.stopRecording(sessionID: dictation)
            dictationFiles.append(try XCTUnwrap(saved, "Take \(take): the dictation is saved"))
            XCTAssertEqual(meetingCapture.finishCount, 0, "Take \(take): stopping the dictation leaves the meeting open")
            XCTAssertTrue(recorder.ownsRecordingSession(meeting))
            XCTAssertTrue(recorder.isMeetingRecording)
            XCTAssertFalse(recorder.isRecording)
            meetingCapture.feed(seconds: 1)
        }

        let meetingFile = await recorder.stopRecording(sessionID: meeting)
        let meetingURL = try XCTUnwrap(meetingFile, "The meeting is saved")
        XCTAssertEqual(try seconds(of: meetingURL), 5, accuracy: 0.01, "The meeting kept every second, the dictated ones too")
        for file in dictationFiles {
            XCTAssertEqual(try seconds(of: file), 1, accuracy: 0.01)
        }
        XCTAssertEqual(Set(recordingFiles()), Set((dictationFiles + [meetingURL]).map(\.lastPathComponent)))
        await settle()
        XCTAssertFalse(recorder.isMeetingRecording)
        XCTAssertEqual(hardware.events.filter { $0.hasPrefix("setDefaultInput") }, ["setDefaultInput 42", "setDefaultInput 7"],
                       "The input switched once and went back once, after the last recording closed")
    }

    /// "You can't start a meeting while you're having other chats, so try
    /// and make it so that you can do both at once."
    func testAMeetingStartsBesideADictationAndStoppingItLeavesTheDictationRunning() async throws {
        let (dictation, dictationCapture) = await startLive()
        dictationCapture.feed(seconds: 1)
        let (meeting, meetingCapture) = await startLive(purpose: .meeting)
        XCTAssertEqual(hardware.events.filter { $0.hasPrefix("startStandardCapture") }.count, 2)
        meetingCapture.feed(seconds: 2)
        dictationCapture.feed(seconds: 1)

        let meetingFile = await recorder.stopRecording(sessionID: meeting)
        XCTAssertEqual(try seconds(of: try XCTUnwrap(meetingFile)), 2, accuracy: 0.01)
        XCTAssertEqual(dictationCapture.finishCount, 0, "The dictation keeps recording")
        XCTAssertTrue(recorder.isRecording)
        XCTAssertNotEqual(hardware.currentDefaultInput, ScriptedRecordingHardware.originalDefaultInput,
                          "The input stays on the microphone while the dictation records")
        dictationCapture.feed(seconds: 1)

        let dictationFile = await recorder.stopRecording(sessionID: dictation)
        XCTAssertEqual(try seconds(of: try XCTUnwrap(dictationFile)), 3, accuracy: 0.01)
        await settle()
        XCTAssertEqual(hardware.currentDefaultInput, ScriptedRecordingHardware.originalDefaultInput)
    }

    /// Unplugging the microphone ends both recordings and keeps their audio,
    /// whichever capture reports it first.
    func testALostMicrophoneEndsTheMeetingAndTheDictationAndBothKeepTheirAudio() async throws {
        for meetingReportsIt in [true, false] {
            makeRecorder()
            let (meeting, meetingCapture) = await startLive(purpose: .meeting)
            let (dictation, dictationCapture) = await startLive()
            meetingCapture.feed(seconds: 2)
            dictationCapture.feed(seconds: 1)

            (meetingReportsIt ? meetingCapture : dictationCapture).endOnItsOwn()
            await wait("both owners to be told") { Set(stoppedCaptures) == [meeting, dictation] }
            XCTAssertFalse(recorder.isRecording)
            XCTAssertFalse(recorder.isMeetingRecording)
            // The other capture's own report of the same loss tells nobody again.
            (meetingReportsIt ? dictationCapture : meetingCapture).endOnItsOwn()
            await settle()
            XCTAssertEqual(stoppedCaptures.count, 2, "Each owner is told once")

            let dictationFile = await recorder.stopRecording(sessionID: dictation)
            let meetingFile = await recorder.stopRecording(sessionID: meeting)
            XCTAssertEqual(try seconds(of: try XCTUnwrap(dictationFile)), 1, accuracy: 0.01)
            XCTAssertEqual(try seconds(of: try XCTUnwrap(meetingFile)), 2, accuracy: 0.01)
            await settle()
            XCTAssertEqual(hardware.currentDefaultInput, ScriptedRecordingHardware.originalDefaultInput)
        }
    }

    /// Voice processing that cannot restart is the dictation's own engine,
    /// not the microphone: the meeting keeps recording.
    func testVoiceProcessingThatStopsBesideAMeetingEndsOnlyTheDictation() async throws {
        UserDefaults.standard.set(true, forKey: "reduceBackgroundAudio")
        let engine = ScriptedVoiceEngine()
        let replacement = ScriptedVoiceEngine()
        replacement.startError = NSError(domain: "scripted", code: -10876)
        hardware.provide(engine)
        hardware.provide(replacement)
        let dictation = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: dictation))
        await wait("voice processing to start") { recorder.isRecording }
        let (meeting, meetingCapture) = await startLive(purpose: .meeting)
        engine.deliver(seconds: 1)
        meetingCapture.feed(seconds: 1)

        engine.changeHardware()
        await wait("the dictation's owner to be told") { stoppedCaptures == [dictation] }
        await settle()
        XCTAssertEqual(stoppedCaptures, [dictation], "The meeting is not told")
        XCTAssertTrue(recorder.isMeetingRecording)
        XCTAssertEqual(meetingCapture.finishCount, 0)
        _ = await recorder.stopRecording(sessionID: dictation)
        let meetingFile = await recorder.stopRecording(sessionID: meeting)
        XCTAssertNotNil(meetingFile)
    }

    /// Voice processing would take a call out of what the microphone hears,
    /// so a dictation during a meeting records the microphone as is.
    func testADictationDuringAMeetingRecordsTheMicrophoneAsIs() async throws {
        UserDefaults.standard.set(true, forKey: "reduceBackgroundAudio")
        let (meeting, _) = await startLive(purpose: .meeting)
        let (dictation, _) = await startLive()
        XCTAssertFalse(hardware.events.contains("makeVoiceEngine"))
        await wait("Settings to say why") { BackgroundAudioReductionMonitor.shared.status == .offDuringMeeting }
        recorder.cancelRecording(sessionID: dictation)
        recorder.cancelRecording(sessionID: meeting)
        await settle()
    }

    // MARK: Ending on its own

    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    /// The repository's `jfk.wav`, 11 s of speech whose longest pause is
    /// about 1.25 s, as 16 kHz mono.
    private func jfk() async throws -> [Float] {
        let samples = try await SpeechAudioReader.samples(of: Self.root.appendingPathComponent("jfk.wav"))
        return try XCTUnwrap(samples)
    }

    /// The bug: a quick tap starts a dictation that listens until the next
    /// press, and one stray tap kept the microphone on for 50.7 hours. A
    /// dictation the bundled detector hears no speech in for the limit, here
    /// shortened to 3 s, ends on its own with all its audio; speech with
    /// pauses shorter than the limit keeps it open.
    func testALongSilenceEndsADictationAndKeepsItsAudio() async throws {
        let watch = LongSilenceWatch(limit: 3, checkInterval: 0.2)
        // A cold Debug build of the detector loads slower than the checks run.
        await watch.prepare()
        makeRecorder(silenceWatch: watch)
        let (id, capture) = await startLive()
        capture.feed(samples: try await jfk())
        // Seven checks of 11 s of speech, the last one ending in speech.
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertTrue(stoppedCaptures.isEmpty, "Speech keeps the dictation open")
        XCTAssertTrue(recorder.isRecording)

        capture.feed(samples: quietRoom(seconds: 4))
        await wait("the silence to end the dictation") { !stoppedCaptures.isEmpty }
        XCTAssertEqual(stoppedCaptures, [id], "Told once, like a microphone that went away")
        XCTAssertFalse(recorder.isRecording, "The capsule stops showing it as recording")

        let stopped = await recorder.stopRecording(sessionID: id)
        let url = try XCTUnwrap(stopped, "The owner's usual stop returns the audio")
        XCTAssertEqual(try seconds(of: url), 15, accuracy: 0.01, "The speech and the quiet after it are kept")
        XCTAssertEqual(capture.finishCount, 1)
    }

    /// The bug: the silence stop read only one-channel files and took every
    /// other recording for speech, so a stray tap on a microphone with more
    /// inputs, such as a USB interface, never ended. The voice is on the
    /// second input alone, where a watch that heard only the first input
    /// would end the dictation while the speaker talks.
    func testALongSilenceEndsADictationOnAMicrophoneWithSeveralChannels() async throws {
        let watch = LongSilenceWatch(limit: 3, checkInterval: 0.2)
        await watch.prepare()
        let speech = try await jfk()
        for channels in [2, 4] {
            hardware.setChannels(channels)
            makeRecorder(silenceWatch: watch)
            let (id, capture) = await startLive()
            capture.feed(samples: speech, onlyChannel: 1)
            try await Task.sleep(nanoseconds: 1_500_000_000)
            XCTAssertTrue(stoppedCaptures.isEmpty, "Speech on input 2 of \(channels) keeps the dictation open")

            capture.feed(samples: quietRoom(seconds: 4))
            await wait("the silence to end the \(channels)-channel dictation") { !stoppedCaptures.isEmpty }
            XCTAssertEqual(stoppedCaptures, [id])

            let stopped = await recorder.stopRecording(sessionID: id)
            let url = try XCTUnwrap(stopped)
            XCTAssertEqual(try seconds(of: url), 15, accuracy: 0.01, "The speech and the quiet after it are kept")
            XCTAssertEqual(try AVAudioFile(forReading: url).fileFormat.channelCount, AVAudioChannelCount(channels))
        }
    }

    /// Silence is normal in a meeting, and a meeting is started on purpose,
    /// so neither a silence that would end a dictation, the Mac going to
    /// sleep, a locked screen nor a switch of user ends one.
    func testSleepLockUserSwitchAndADictationsSilenceLeaveAMeetingRecording() async throws {
        let watch = LongSilenceWatch(limit: 1, checkInterval: 0.1)
        let meetingWatch = ObservedSilenceWatch(limit: 60, checkInterval: 0.1)
        await meetingWatch.prepare()
        let screenLock = Notification.Name("com.picturesuo.WorkFlow.tests.screenIsLocked.\(UUID())")
        hardware.setChannels(2)
        makeRecorder(silenceWatch: watch, meetingSilenceWatch: meetingWatch, screenLock: screenLock)
        let (id, capture) = await startLive(purpose: .meeting)
        capture.feed(samples: [Float](repeating: 0, count: 3 * 16_000))
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: NSWorkspace.shared)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.sessionDidResignActiveNotification, object: NSWorkspace.shared)
        DistributedNotificationCenter.default().postNotificationName(screenLock, object: nil, userInfo: nil, deliverImmediately: true)
        await wait("the silence to be heard") { meetingWatch.hasRead(3) }
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertTrue(stoppedCaptures.isEmpty, "The meeting was not ended")
        XCTAssertTrue(recorder.isMeetingRecording)
        let stopped = await recorder.stopRecording(sessionID: id)
        XCTAssertEqual(try seconds(of: try XCTUnwrap(stopped)), 3, accuracy: 0.01)
    }

    /// Asked for: "Dictations keep their 120 second limit, beside a meeting
    /// too." Both of the app's limits, over the same quiet room.
    func testADictationBesideAMeetingEndsAtItsOwnSilenceLimit() async throws {
        let dictationWatch = ObservedSilenceWatch(checkInterval: 0.1)
        let meetingWatch = ObservedSilenceWatch(limit: LongSilenceWatch.meetingLimit, checkInterval: 0.1)
        await dictationWatch.prepare()
        await meetingWatch.prepare()
        makeRecorder(silenceWatch: dictationWatch, meetingSilenceWatch: meetingWatch)
        let (meeting, meetingCapture) = await startLive(purpose: .meeting)
        let (dictation, dictationCapture) = await startLive()
        for capture in [meetingCapture, dictationCapture] { capture.feed(samples: quietRoom(seconds: 119)) }
        await wait("119 seconds to be heard", timeout: 30) { dictationWatch.hasRead(119) && meetingWatch.hasRead(119) }
        await settle()
        XCTAssertEqual(stoppedCaptures, [], "Neither ends before 120 seconds")

        for capture in [meetingCapture, dictationCapture] { capture.feed(samples: quietRoom(seconds: 3)) }
        await wait("the dictation to end", timeout: 30) { !stoppedCaptures.isEmpty }
        await wait("the meeting's silence to be heard", timeout: 30) { meetingWatch.hasRead(122) }
        await settle()
        XCTAssertEqual(stoppedCaptures, [dictation], "The dictation ends and the meeting records on")
        XCTAssertTrue(recorder.isMeetingRecording)
        recorder.cancelRecording(sessionID: dictation)
        recorder.cancelRecording(sessionID: meeting)
        await settle()
    }

    /// Asked for: "Audio the watch cannot read counts as speech."
    func testAudioTheWatchCannotReadNeverEndsAMeeting() async throws {
        let watch = ObservedSilenceWatch(limit: 1, checkInterval: 0.1)
        await watch.prepare()
        makeRecorder(meetingSilenceWatch: watch)
        let (id, capture) = await startLive(purpose: .meeting)
        // The recorder still has its own file open; the name now leads to
        // one that is not audio.
        try FileManager.default.removeItem(at: capture.url)
        try Data(repeating: 0x20, count: 64_000).write(to: capture.url)
        let before = watch.unreadableChecks
        capture.feed(samples: quietRoom(seconds: 3))
        await wait("checks that cannot read it") { watch.unreadableChecks >= before + 3 }
        await settle()
        XCTAssertEqual(stoppedCaptures, [])
        XCTAssertTrue(recorder.isMeetingRecording)
        recorder.cancelRecording(sessionID: id)
        await settle()
    }

    /// Each lane takes one session: a second dictation or a second meeting
    /// is refused, and neither can stop the other's.
    func testEachLaneHoldsOneSessionAndOnlyItsOwnerStopsIt() async {
        let (meeting, meetingCapture) = await startLive(purpose: .meeting)
        let (dictation, dictationCapture) = await startLive()
        XCTAssertFalse(recorder.startRecording(sessionID: UUID(), purpose: .meeting), "One meeting at a time")
        XCTAssertFalse(recorder.startRecording(sessionID: UUID()), "One dictation at a time")
        recorder.cancelRecording(sessionID: UUID())
        await settle()
        XCTAssertEqual(meetingCapture.finishCount + dictationCapture.finishCount, 0)
        recorder.cancelRecording(sessionID: dictation)
        await wait("the dictation to close") { dictationCapture.finishCount == 1 }
        XCTAssertEqual(meetingCapture.finishCount, 0, "Cancelling the dictation leaves the meeting")
        recorder.cancelRecording(sessionID: meeting)
        await wait("the meeting to close") { meetingCapture.finishCount == 1 }
        await wait("the cancelled audio to be deleted") { recordingFiles().isEmpty }
    }

    // MARK: Playback

    /// A History recording still playing through the speakers would be
    /// recorded by the microphone and transcribed as if it were spoken.
    func testAHistoryRecordingStopsPlayingWhenARecordingStarts() async {
        let played = directory.appendingPathComponent("history.wav")
        recorder.playRecording(url: played)
        XCTAssertTrue(recorder.isPlaying)
        XCTAssertEqual(recorder.currentlyPlayingURL, played)
        let playback = hardware.playbacks[0]

        let (id, _) = await startLive()
        XCTAssertEqual(playback.stopCount, 1)
        XCTAssertFalse(recorder.isPlaying)
        XCTAssertNil(recorder.currentlyPlayingURL)
        recorder.cancelRecording(sessionID: id)
        await settle()
    }

    func testARefusedStartLeavesPlaybackAlone() async {
        let (id, _) = await startLive()
        let played = directory.appendingPathComponent("history.wav")
        recorder.playRecording(url: played)
        XCTAssertFalse(recorder.startRecording(sessionID: UUID()), "The recorder is busy")
        XCTAssertTrue(recorder.isPlaying)
        XCTAssertEqual(hardware.playbacks[0].stopCount, 0)
        recorder.cancelRecording(sessionID: id)
        await settle()
    }

    func testPlaybackClearsWhenItFinishesAndWhenAnotherReplacesIt() {
        let first = directory.appendingPathComponent("first.wav")
        let second = directory.appendingPathComponent("second.wav")
        recorder.playRecording(url: first)
        recorder.playRecording(url: second)
        XCTAssertEqual(hardware.playbacks[0].stopCount, 1, "Starting another stops the one playing")
        XCTAssertEqual(recorder.currentlyPlayingURL, second)

        hardware.playbacks[0].finishPlaying()
        XCTAssertTrue(recorder.isPlaying, "A late end of the replaced playback clears nothing")
        hardware.playbacks[1].finishPlaying()
        XCTAssertFalse(recorder.isPlaying)
        XCTAssertNil(recorder.currentlyPlayingURL)
    }

    // MARK: Pressure

    /// Random presses, releases, cancels, device losses and stale signals,
    /// some of them overlapping. Afterwards every microphone that was opened
    /// has been closed exactly once, every stop has answered, a file is on
    /// disk exactly when a stop returned it, and the Mac's input is back.
    func testRandomSequencesLeaveTheRecorderConsistent() async throws {
        makeRecorder(stopTail: 0.02)
        var generator = SeededGenerator(state: 0x5EED_CAFE)
        var kept: Set<String> = []
        var stops: [Task<URL?, Never>] = []
        var endedSessions: Set<UUID> = []

        for round in 0..<60 {
            let id = UUID()
            var recordingURL: URL?
            let accepted = recorder.startRecording(sessionID: id, started: { recordingURL = $0 })
            XCTAssertTrue(accepted, "Round \(round): the recorder was free")
            // Half the time the release comes before the microphone is open.
            if Bool.random(using: &generator) {
                await wait("round \(round) to open") { recordingURL != nil }
            }
            let capture = recordingURL.flatMap { hardware.capture(writingTo: $0) }
            capture?.feed(seconds: Double.random(in: 0...1, using: &generator))

            if Int.random(in: 0..<4, using: &generator) == 0, let capture {
                capture.endOnItsOwn()
                endedSessions.insert(id)
                if Bool.random(using: &generator) { await settle() }
            }
            // Signals from a session that never owned the recorder.
            if Bool.random(using: &generator) { recorder.cancelRecording(sessionID: UUID()) }

            if Int.random(in: 0..<3, using: &generator) == 0 {
                recorder.cancelRecording(sessionID: id)
            } else {
                let recorder = recorder!
                stops.append(Task { await recorder.stopRecording(sessionID: id) })
                // Half the time the next press comes inside this stop tail.
                if Bool.random(using: &generator) { try await Task.sleep(nanoseconds: 30_000_000) }
            }
            // The recorder is free for the next press once this one let go.
            await wait("round \(round) to release the recorder") { !recorder.ownsRecordingSession(id) }
        }

        for stop in stops {
            if let url = await stop.value { kept.insert(url.lastPathComponent) }
        }
        await wait("every capture to close") { hardware.captures.allSatisfy { $0.finishCount == 1 } }
        await settle()

        XCTAssertEqual(Set(recordingFiles()), kept, "A file is on disk exactly when a stop returned it")
        XCTAssertFalse(recorder.isRecording)
        XCTAssertFalse(recorder.isConnecting)
        XCTAssertEqual(hardware.currentDefaultInput, ScriptedRecordingHardware.originalDefaultInput)
        XCTAssertEqual(Set(stoppedCaptures).count, stoppedCaptures.count, "Nobody is told twice")
        XCTAssertTrue(Set(stoppedCaptures).isSubset(of: endedSessions), "Only a session whose capture stopped on its own is told")

        let (last, lastCapture) = await startLive()
        lastCapture.feed(seconds: 1)
        let stopped = await recorder.stopRecording(sessionID: last)
        XCTAssertNotNil(stopped, "The recorder still records afterwards")
    }

    // MARK: Audio a failed recorder left behind

    func testAudioLeftByARecorderThatStoppedOnItsOwnIsMeasuredAndItsHeaderFinished() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A finished file reads as it is.
        let finished = directory.appendingPathComponent("finished.wav")
        let finishedCapture = try ScriptedCapture(url: finished, channels: 1, onEnded: {}, log: { _ in })
        finishedCapture.feed(seconds: 2)
        _ = finishedCapture.finish()
        let untouched = try Data(contentsOf: finished)
        XCTAssertEqual(StandardCapture.salvagedDuration(of: finished), 2, accuracy: 0.01)
        XCTAssertEqual(try Data(contentsOf: finished), untouched, "A file that reads correctly is never written to")

        // A file whose sizes were never filled in holds its audio behind a
        // header that declares none.
        let unfinished = directory.appendingPathComponent("unfinished.wav")
        var bytes = [UInt8](untouched)
        let dataOffset = try XCTUnwrap(dataOffset(in: bytes))
        for index in 0..<4 {
            bytes[4 + index] = UInt8(truncatingIfNeeded: UInt32(dataOffset - 8) >> (8 * index))
            bytes[dataOffset - 4 + index] = 0
        }
        try Data(bytes).write(to: unfinished)
        XCTAssertEqual(try AVAudioFile(forReading: unfinished).length, 0, "It reads as empty before")
        XCTAssertEqual(StandardCapture.salvagedDuration(of: unfinished), 2, accuracy: 0.01)
        XCTAssertEqual(try seconds(of: unfinished), 2, accuracy: 0.01, "The engine can read it afterwards")

        let garbage = directory.appendingPathComponent("garbage.wav")
        try Data("not audio".utf8).write(to: garbage)
        XCTAssertEqual(StandardCapture.salvagedDuration(of: garbage), 0)
        XCTAssertEqual(StandardCapture.salvagedDuration(of: directory.appendingPathComponent("missing.wav")), 0)
    }

    private func dataOffset(in bytes: [UInt8]) -> Int? {
        var offset = 12
        while offset + 8 <= bytes.count {
            if bytes[offset..<offset + 4].elementsEqual(Array("data".utf8)) { return offset + 8 }
            let size = (0..<4).reduce(0) { $0 | Int(bytes[offset + 4 + $1]) << (8 * $1) }
            offset += 8 + size + size % 2
        }
        return nil
    }
}

// MARK: - Meetings

/// `MeetingSessionController` on the real recorder with scripted hardware.
@MainActor
final class MeetingLifecycleTests: XCTestCase {
    private var directory: URL!
    private var hardware: ScriptedRecordingHardware!
    private var recorder: AudioRecorder!
    private var meeting: MeetingSessionController!
    private var queued: [(url: URL, title: String, cleanup: Bool)] = []

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-meeting-\(UUID())")
        hardware = ScriptedRecordingHardware()
        recorder = AudioRecorder(hardware: hardware, temporaryDirectory: directory, stopTail: 0.05)
        queued = []
        meeting = MeetingSessionController(recorder: recorder) { [weak self] url, title, cleanup in
            self?.queued.append((url, title, cleanup))
        }
    }

    override func tearDown() async throws {
        meeting = nil
        recorder = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func wait(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(condition(), "Timed out waiting for \(what)", file: file, line: line)
    }

    private func files() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    func testAMeetingRecordsStopsAndIsQueuedOnce() async throws {
        XCTAssertTrue(meeting.start(title: "  Planning sync  ", cleanupRequested: true))
        XCTAssertEqual(meeting.state, .recording(title: "Planning sync"))
        XCTAssertNil(meeting.startedAt, "The clock waits for the microphone")
        await wait("the meeting's clock to start") { meeting.startedAt != nil }
        XCTAssertFalse(meeting.isConnecting)
        hardware.captures[0].feed(seconds: 2)

        await meeting.stop()
        XCTAssertEqual(meeting.state, .idle)
        XCTAssertNil(meeting.issue)
        XCTAssertNil(meeting.startedAt)
        XCTAssertEqual(queued.count, 1)
        XCTAssertEqual(queued.first?.title, "Planning sync")
        XCTAssertEqual(queued.first?.cleanup, true)
        XCTAssertEqual(files(), [try XCTUnwrap(queued.first).url.lastPathComponent])
        await meeting.stop()
        XCTAssertEqual(queued.count, 1, "A second stop queues nothing")
    }

    /// The microphone is unplugged in the middle of a meeting.
    func testAMeetingWhoseMicrophoneStopsIsSavedWithItsAudioAndSaysSo() async throws {
        XCTAssertTrue(meeting.start(title: "Weekly sync"))
        await wait("the meeting's clock to start") { meeting.startedAt != nil }
        let capture = hardware.captures[0]
        capture.feed(seconds: 3)

        capture.endOnItsOwn()
        await wait("the meeting to be saved") { meeting.state == .idle && !queued.isEmpty }

        XCTAssertEqual(queued.count, 1, "Saved once")
        let saved = try XCTUnwrap(queued.first)
        XCTAssertEqual(saved.title, "Weekly sync")
        let file = try AVAudioFile(forReading: saved.url)
        XCTAssertEqual(Double(file.length) / file.fileFormat.sampleRate, 3, accuracy: 0.01, "With the audio recorded until then")
        XCTAssertEqual(meeting.issue, .stoppedEarly)
        XCTAssertEqual(meeting.statusLabel, "Meeting stopped early — open WorkFlow for details")
        XCTAssertFalse(meeting.isRecording, "Never keeps showing a meeting that records nothing")
        XCTAssertNil(meeting.startedAt)
        XCTAssertFalse(recorder.isRecording)

        meeting.clearError()
        XCTAssertNil(meeting.issue)
        XCTAssertTrue(meeting.start(title: "Next"), "The recorder is free for the next meeting")
        meeting.cancel()
    }

    // MARK: A forgotten meeting

    /// A meeting under the app's own 60-minute limit, checked more often
    /// than the app does, since a test feeds an hour in seconds.
    private func startForgottenMeeting() async -> (watch: LoudnessSilenceWatch, capture: ScriptedCapture) {
        let watch = LoudnessSilenceWatch(limit: LongSilenceWatch.meetingLimit, checkInterval: 0.1)
        recorder = AudioRecorder(hardware: hardware, temporaryDirectory: directory, stopTail: 0.05, meetingSilenceWatch: watch)
        meeting = MeetingSessionController(recorder: recorder) { [weak self] url, title, cleanup in
            self?.queued.append((url, title, cleanup))
        }
        XCTAssertTrue(meeting.start(title: "Weekly sync"))
        await wait("the meeting's clock to start") { meeting.startedAt != nil }
        return (watch, hardware.captures[0])
    }

    /// Asked for: 61 silent minutes end a meeting, its audio is kept and
    /// transcribed, and the notice does not blame the microphone.
    func testAMeetingEndsAfterAnHourWithoutSpeechAndKeepsItsAudio() async throws {
        let (watch, capture) = await startForgottenMeeting()
        let minute = quietRoom(seconds: 60)
        for _ in 0..<59 { capture.feed(samples: minute) }
        await wait("59 minutes to be heard", timeout: 60) { watch.hasRead(59 * 60) }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(meeting.isRecording, "Not before the hour is over")

        for _ in 0..<2 { capture.feed(samples: minute) }
        await wait("the meeting to be saved", timeout: 60) { meeting.state == .idle && !queued.isEmpty }
        XCTAssertEqual(queued.map(\.title), ["Weekly sync"], "Queued once for transcription, under its name")
        let file = try AVAudioFile(forReading: try XCTUnwrap(queued.first).url)
        XCTAssertEqual(Double(file.length) / 16_000, 61 * 60, accuracy: 0.01, "With everything it recorded")
        XCTAssertEqual(capture.finishCount, 1, "The microphone is released")
        XCTAssertEqual(meeting.issue?.message, "No speech was heard for 60 minutes, so WorkFlow ended this meeting. Everything recorded is in History.")
        XCTAssertEqual(meeting.issue?.title, "Meeting recording ended")
    }

    /// Asked for: speech at minute 59 does not end it.
    func testAMeetingWithSpeechAtMinute59RecordsOn() async throws {
        let (watch, capture) = await startForgottenMeeting()
        let minute = quietRoom(seconds: 60)
        for _ in 0..<59 { capture.feed(samples: minute) }
        let jfk = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("jfk.wav")
        let speech = try await SpeechAudioReader.samples(of: jfk)
        capture.feed(samples: try XCTUnwrap(speech))
        for _ in 0..<2 { capture.feed(samples: minute) }
        await wait("61 minutes to be heard", timeout: 60) { watch.hasRead(61 * 60 + 11) }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(meeting.isRecording)
        XCTAssertTrue(recorder.isMeetingRecording)
        XCTAssertNil(meeting.issue)
        XCTAssertEqual(queued.count, 0)
        meeting.cancel()
    }

    /// Found in review: the question a quit asks is an alert, and an
    /// unanswered one must not keep a forgotten meeting's microphone on.
    /// Not async, since the main queue delivers nothing inside its own block.
    func testAMeetingEndsWhileAnAlertIsOpen() {
        func run(_ mode: RunLoop.Mode, until condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(5)
            while !condition(), Date() < deadline {
                RunLoop.main.run(mode: mode, before: Date().addingTimeInterval(0.01))
            }
        }
        XCTAssertTrue(meeting.start(title: "Weekly sync"))
        run(.default) { meeting.startedAt != nil }
        XCTAssertNotNil(meeting.startedAt)
        let capture = hardware.captures[0]
        capture.feed(seconds: 3)

        capture.endOnItsOwn()
        run(.modalPanel) { meeting.state == .idle && !queued.isEmpty }
        XCTAssertEqual(queued.map(\.title), ["Weekly sync"], "Saved before the alert is answered")
        XCTAssertEqual(meeting.state, .idle)
        XCTAssertEqual(capture.finishCount, 1, "The microphone is released")
    }

    func testAMeetingWhoseMicrophoneStopsBeforeAnyAudioFailsAndKeepsNothing() async {
        XCTAssertTrue(meeting.start(title: "Short"))
        await wait("the meeting's clock to start") { meeting.startedAt != nil }
        hardware.captures[0].endOnItsOwn()
        await wait("the meeting to end") { meeting.state == .idle && meeting.issue != nil }
        XCTAssertEqual(meeting.issue, .failed("The microphone stopped before any usable audio was captured."))
        XCTAssertTrue(queued.isEmpty)
        XCTAssertEqual(files(), [])
    }

    /// The ask: a disk that fills stops the recording, keeps what was
    /// recorded and says so.
    func testAMeetingOnADiskThatFillsIsSavedWithItsAudioAndSaysSo() async throws {
        XCTAssertTrue(meeting.start(title: "Weekly sync"))
        await wait("the meeting's clock to start") { meeting.startedAt != nil }
        hardware.captures[0].feed(seconds: 3)

        hardware.setFreeDiskSpace(0)
        await wait("the meeting to be saved") { meeting.state == .idle && !queued.isEmpty }

        XCTAssertEqual(queued.count, 1, "Saved once")
        let file = try AVAudioFile(forReading: try XCTUnwrap(queued.first).url)
        XCTAssertEqual(Double(file.length) / file.fileFormat.sampleRate, 3, accuracy: 0.01, "With the audio recorded until then")
        XCTAssertEqual(meeting.issue?.title, "Meeting recording stopped early")
        XCTAssertEqual(
            meeting.issue?.message,
            "This Mac’s disk is full, so the meeting stopped recording. The audio recorded until then is saved in History and is being transcribed."
        )
    }

    /// The same ask: neither notice blames the microphone.
    func testAMeetingWithNothingToSaveOnAFullDiskSaysWhyItFailed() async throws {
        hardware.setFreeDiskSpace(0)
        XCTAssertTrue(meeting.start(title: "Refused"))
        await wait("the refusal") { meeting.state == .idle && meeting.issue != nil }
        XCTAssertEqual(meeting.issue, .failed("This Mac’s disk is full. Free up some space, then record again."))
        XCTAssertTrue(hardware.captures.isEmpty)

        hardware.setFreeDiskSpace(nil)
        meeting.clearError()
        XCTAssertTrue(meeting.start(title: "Cut off at once"))
        await wait("the meeting's clock to start") { meeting.startedAt != nil }
        hardware.setFreeDiskSpace(0)
        await wait("the meeting to end") { meeting.state == .idle && meeting.issue != nil }
        XCTAssertEqual(
            meeting.issue,
            .failed("This Mac’s disk is full, so the meeting could not be saved. Free up some space, then record again.")
        )
        XCTAssertTrue(queued.isEmpty)
    }

    func testAMeetingOnAConnectingMicrophoneShowsConnectingAndStartsItsClockWithTheAudio() async {
        hardware.requireConnection()
        XCTAssertTrue(meeting.start(title: "Headset"))
        await wait("the meeting to show connecting") { meeting.isConnecting }
        XCTAssertNil(meeting.startedAt, "No clock while nothing is recorded")
        XCTAssertTrue(meeting.isRecording, "The meeting is still the one to stop")

        await wait("the microphone to open") { hardware.captures.count == 1 }
        hardware.captures[0].feed(seconds: 0.5)
        await wait("the meeting's clock to start") { meeting.startedAt != nil }
        XCTAssertFalse(meeting.isConnecting)
        meeting.cancel()
        XCTAssertFalse(meeting.isConnecting)
    }

    // MARK: The toolbar's record control

    /// The window's own record control, wired to the meeting as the window wires it.
    private func recordControl(_ status: DictationStatus) -> OffscreenHost<RecordControlView> {
        OffscreenHost(
            RecordControlView(status: status, shortcut: "fn",
                              onRecord: { [meeting] in Task { await meeting?.stop() } }),
            size: CGSize(width: 240, height: WFChrome.titleBarHeight)
        )
    }

    /// A Bluetooth microphone that never delivers audio: the toolbar's record
    /// control still ends the meeting, and nothing is left behind.
    func testTheRecordControlStopsAMeetingWhoseMicrophoneNeverConnects() async throws {
        hardware.requireConnection()
        XCTAssertTrue(meeting.start(title: "Headset"))
        await wait("the meeting to show connecting") { meeting.isConnecting }
        await wait("the microphone to open") { hardware.captures.count == 1 }

        let status = DictationStatus.startedMeeting(isConnecting: meeting.isConnecting)
        XCTAssertEqual(status.title, "Connecting microphone…", "The record control does not claim to record")
        let host = recordControl(status)
        XCTAssertEqual(host.buttons.count, 1, "The record control is its one button")
        let record = try XCTUnwrap(host.buttons.first)
        XCTAssertTrue(record.isEnabled)
        record.performClick(nil)

        await wait("the meeting to end") { meeting.state == .idle && meeting.issue != nil }
        XCTAssertTrue(meeting.issue?.message.hasPrefix("No usable audio was captured") == true)
        XCTAssertFalse(meeting.isConnecting)
        XCTAssertTrue(queued.isEmpty, "Nothing was recorded, so nothing is queued")
        XCTAssertEqual(files(), [], "The empty recording is removed")
        XCTAssertEqual(hardware.captures[0].finishCount, 1, "The microphone is released")

        hardware.requireConnection(false)
        XCTAssertTrue(meeting.start(title: "Next"), "The recorder is free for the next meeting")
        meeting.cancel()
    }

    /// A slow microphone: the meeting waits, records once audio arrives, and
    /// the same control then stops and saves it.
    func testTheRecordControlStopsAndSavesAMeetingOnceItsSlowMicrophoneDeliversAudio() async throws {
        hardware.requireConnection()
        XCTAssertTrue(meeting.start(title: "Slow headset"))
        await wait("the meeting to show connecting") { meeting.isConnecting }
        await wait("the microphone to open") { hardware.captures.count == 1 }
        hardware.captures[0].feed(seconds: 2)
        await wait("the meeting's clock to start") { meeting.startedAt != nil }

        let status = DictationStatus.startedMeeting(isConnecting: meeting.isConnecting)
        XCTAssertEqual(status, .meeting(0))
        try XCTUnwrap(recordControl(status).buttons.first).performClick(nil)

        await wait("the meeting to be saved") { meeting.state == .idle && queued.count == 1 }
        XCTAssertNil(meeting.issue)
        XCTAssertEqual(queued.first?.title, "Slow headset")
        XCTAssertEqual(files(), [try XCTUnwrap(queued.first).url.lastPathComponent])
    }

    /// A dictation that is connecting has nothing to stop from the record control.
    func testTheRecordControlIgnoresAPressWhileADictationConnects() async throws {
        XCTAssertTrue(meeting.start(title: "Untouched"))
        await wait("the meeting's clock to start") { meeting.startedAt != nil }
        let host = recordControl(.connecting)
        let record = try XCTUnwrap(host.buttons.first)
        XCTAssertFalse(record.isEnabled)
        record.performClick(nil)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(meeting.isRecording, "A disabled control reaches nothing")
        meeting.cancel()
    }

    /// A dictation started and stopped beside the meeting, as the shortcut
    /// does, leaves the meeting's controller recording and its clock running.
    func testADictationBesideAMeetingLeavesTheMeetingRecording() async throws {
        XCTAssertTrue(meeting.start(title: "Standup"))
        await wait("the meeting's clock to start") { meeting.startedAt != nil }
        let startedAt = meeting.startedAt
        hardware.captures[0].feed(seconds: 1)

        let dictation = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: dictation, adaptiveStopTail: true))
        await wait("the dictation to record") { recorder.isRecording }
        hardware.captures[1].feed(seconds: 1)
        hardware.captures[0].feed(seconds: 1)
        let dictationFile = await recorder.stopRecording(sessionID: dictation)
        XCTAssertNotNil(dictationFile)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(meeting.state, .recording(title: "Standup"))
        XCTAssertEqual(meeting.startedAt, startedAt, "The clock keeps running")
        XCTAssertFalse(meeting.isConnecting)

        hardware.captures[0].feed(seconds: 1)
        await meeting.stop()
        let saved = try XCTUnwrap(queued.first)
        XCTAssertEqual(queued.count, 1)
        let file = try AVAudioFile(forReading: saved.url)
        XCTAssertEqual(Double(file.length) / file.fileFormat.sampleRate, 3, accuracy: 0.01)
    }

    /// The shortcut's capsule starts a dictation while a meeting records, and
    /// stopping it leaves the meeting recording. The meeting runs on this
    /// test's scripted recorder: the app's shared meeting records with the
    /// real microphone.
    func testTheShortcutsCapsuleStartsADictationWhileAMeetingRecords() async throws {
        let microphones = MicrophoneService.shared
        let savedMicrophone = microphones.currentMicrophone
        microphones.currentMicrophone = MainWindowFixtures.microphone
        defer { microphones.currentMicrophone = savedMicrophone }
        XCTAssertTrue(meeting.start(title: "Standup"))
        await wait("the meeting's clock to start") { meeting.startedAt != nil }

        let capsule = IndicatorViewModel(cleanupPipeline: TranscriptCleanupPipeline(
            isEnabled: { false }, vocabularyProvider: { [] }, appRuleProvider: { _ in nil },
            bedrockBudgetProvider: { nil }, filterProvider: { .builtIn(.everyday) }, failureRecorder: { _ in }
        ))
        defer { capsule.cleanup() }
        capsule.recorder = recorder
        capsule.startRecording()
        XCTAssertTrue(capsule.state == .recording, "The capsule shows recording, not Processing")
        let dictation = try XCTUnwrap(capsule.recorderSessionID, "The capsule's start reached the recorder")
        await wait("the capsule's dictation to record") { recorder.isRecording }
        hardware.captures[1].feed(seconds: 1)
        let dictationFile = await recorder.stopRecording(sessionID: dictation)
        XCTAssertNotNil(dictationFile)
        XCTAssertEqual(meeting.state, .recording(title: "Standup"))
        XCTAssertTrue(recorder.isMeetingRecording)
    }

    /// The microphone is unplugged while a dictation records beside the
    /// meeting: the meeting is saved with its audio and says it stopped early.
    func testAMeetingWhoseDictationLosesTheMicrophoneIsSavedAndSaysSo() async throws {
        XCTAssertTrue(meeting.start(title: "Review"))
        await wait("the meeting's clock to start") { meeting.startedAt != nil }
        let dictation = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: dictation))
        await wait("the dictation to record") { recorder.isRecording }
        hardware.captures[0].feed(seconds: 2)
        hardware.captures[1].feed(seconds: 1)

        hardware.captures[1].endOnItsOwn()
        await wait("the meeting to be saved") { meeting.state == .idle && !queued.isEmpty }
        XCTAssertEqual(meeting.issue, .stoppedEarly)
        let file = try AVAudioFile(forReading: try XCTUnwrap(queued.first).url)
        XCTAssertEqual(Double(file.length) / file.fileFormat.sampleRate, 2, accuracy: 0.01)
        let dictationFile = await recorder.stopRecording(sessionID: dictation)
        XCTAssertNotNil(dictationFile, "The dictation keeps its audio too")
    }

    func testCancellingAMeetingDiscardsIt() async {
        XCTAssertTrue(meeting.start(title: "Cancelled"))
        await wait("the meeting's clock to start") { meeting.startedAt != nil }
        hardware.captures[0].feed(seconds: 2)
        meeting.cancel()
        XCTAssertEqual(meeting.state, .idle)
        await wait("the capture to close") { hardware.captures[0].finishCount == 1 }
        await wait("the cancelled audio to be deleted") { files().isEmpty }
        XCTAssertTrue(queued.isEmpty)
    }

    func testAMeetingWithNoMicrophoneOrABusyRecorderSaysWhy() async {
        let other = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: other, purpose: .meeting))
        XCTAssertFalse(meeting.start(title: "Busy"))
        XCTAssertEqual(meeting.issue, .failed("Another meeting is already starting or recording."))
        recorder.cancelRecording(sessionID: other)

        hardware.removeMicrophone()
        meeting.clearError()
        XCTAssertFalse(meeting.start(title: "No microphone"))
        XCTAssertEqual(meeting.issue, .failed("No microphone is available. Choose a microphone and try again."))
        XCTAssertEqual(meeting.statusLabel, "Meeting failed — open WorkFlow for details")
    }

    func testAMicrophoneThatDeclinesFailsTheMeeting() async {
        hardware.failStandardCapture(with: StandardCaptureError.declined)
        XCTAssertTrue(meeting.start(title: "Declined"))
        await wait("the meeting to fail") { meeting.issue != nil }
        XCTAssertEqual(meeting.state, .idle)
        XCTAssertEqual(meeting.issue, .failed("The microphone could not start recording: The microphone declined the recording request."))
    }
}
