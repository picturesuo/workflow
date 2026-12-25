import AVFoundation
import Combine
import Foundation
import SwiftUI
import AppKit
import CoreAudio
import DictationCore

/// Reserves one recorder session across the synchronous start call and its work queue.
/// Only the recorder's own engine failure takes the current session unscoped.
final class AudioRecordingSessionGate {
    private let lock = NSLock()
    private var sessionID: UUID?

    func reserve(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard sessionID == nil else { return false }
        sessionID = id
        return true
    }

    func isCurrent(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return sessionID == id
    }

    /// Consumes ownership atomically; a rejected or stale owner cannot stop a newer session.
    func take(ifMatching id: UUID?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let current = sessionID, id == nil || id == current else { return false }
        sessionID = nil
        return true
    }
}

/// One recording purpose's session and open capture. Dictation and a
/// meeting each have one, so a dictation starts, stops and cancels beside a
/// meeting without touching it. Touched only on the recorder's work queue,
/// except `gate`, which is its own lock.
final class RecordingLane {
    let purpose: RecordingPurpose
    let gate = AudioRecordingSessionGate()
    /// The open recording: the standard capture, or the voice-processed engine.
    var capture: RecordingCapture?
    /// The session `capture` belongs to.
    var captureSessionID: UUID?
    /// The session already told that it ended without its owner.
    var endedSessionID: UUID?
    /// `endedSessionID` ended because the disk filled.
    var endedForFullDisk = false
    var recordingURL: URL?
    var connectionCheckTimer: DispatchSourceTimer?
    /// Asks the long-silence watch while the lane records.
    var silenceTimer: DispatchSourceTimer?
    /// What the watch has heard of the open recording.
    var silence: LongSilenceCore?
    var isJudgingSilence = false

    init(purpose: RecordingPurpose) {
        self.purpose = purpose
    }
}

/// Why a session ended before its owner stopped it.
enum EarlyCaptureEnd {
    /// The capture stopped on its own, or the Mac was left.
    case stopped
    /// No speech was heard for as long as its lane allows.
    case longSilence
    /// The disk filled.
    case diskFull
}

class AudioRecorder: NSObject, ObservableObject {
    /// The dictation lane's state; a meeting publishes its own below.
    @Published var isRecording = false
    @Published var isPlaying = false
    @Published var currentlyPlayingURL: URL?
    @Published var canRecord = false
    @Published var isConnecting = false
    @Published var isMeetingRecording = false
    @Published var isMeetingConnecting = false
    /// Sends, on the main queue, the session that ended before its owner
    /// stopped it: its capture stopped on its own, the Mac was left (see
    /// `endDictationLeftOpen`), it went silent too long, or the disk filled.
    /// The owner ends it through its usual stop, which keeps the audio
    /// recorded until then; a capture still running keeps the microphone open
    /// until that stop.
    ///
    /// Owners receive this and the states above on `DispatchQueue.main`:
    /// `RunLoop.main` delivers nothing while an alert is open, and an alert
    /// nobody answers would keep the microphone on.
    let captureStopped = PassthroughSubject<UUID, Never>()
    /// Why `captureStopped` sent each session. Main queue only.
    private var earlyEnds: [UUID: EarlyCaptureEnd] = [:]
    
    /// Short commands such as “yes”, “stop”, or a single name are valid
    /// dictations. Blank-audio suppression remains the authority for silence.
    static let minimumRecordingDuration: TimeInterval = 0.35
    static let temporaryFileMaxAge: TimeInterval = 24 * 60 * 60
    /// Extra audio captured after a stop request, so the tail of the last word
    /// (released together with the hotkey) is not clipped.
    static let stopTailDuration: TimeInterval = 0.25
    /// With less than this free, no recording starts and the open ones end.
    /// It is what saving them still needs: the header's sizes, the move into
    /// History and History's row. A full volume never reads as 0 free: a
    /// made-up APFS volume that refused every write still read 1.2 MB.
    static let minimumFreeDiskSpace: Int64 = 100 * 1024 * 1024
    /// What a start refused for lack of room hands its `completion`.
    static let diskFullMessage = "This Mac’s disk is full. Free up some space, then record again."

    /// Sessions can overlap while the previous recording captures its final
    /// word. Wall-clock seconds are not unique enough for either audio path.
    static func recordingFileName(id: UUID = UUID()) -> String {
        "\(id.uuidString).wav"
    }
    
    // Serializes all recording state mutations (start/stop/cancel/connection monitoring)
    // so a stop arriving right after a start can never overtake it.
    private let workQueue = DispatchQueue(label: "com.opensuperwhisper.audiorecorder")
    private let dictation = RecordingLane(purpose: .dictation)
    private let meeting = RecordingLane(purpose: .meeting)
    private var lanes: [RecordingLane] { [dictation, meeting] }
    
    private let hardware: RecordingHardware
    /// How long a stopped recording keeps capturing; see `stopTailDuration`.
    private let stopTail: TimeInterval
    /// Ends the tail early when the speech already ended; nil always keeps it.
    private let stopTailDecider: StopTailDeciding?
    /// Ends a dictation left open in silence; nil never does.
    private let silenceWatch: LongSilenceWatch?
    /// See `minimumFreeDiskSpace`.
    private let minimumFreeSpace: Int64
    /// Ends a forgotten meeting, after a longer silence; nil never does.
    private let meetingSilenceWatch: LongSilenceWatch?
    private var workspaceObservers: [NSObjectProtocol] = []
    /// The session whose stop may end the tail early: a hotkey dictation.
    /// Meetings keep the whole tail.
    private var adaptiveTailSessionID: UUID?
    /// Captures still writing, in both lanes: the open ones and any
    /// finishing their stop tail. They all read one shared system input.
    private var openCaptureCount = 0
    /// The channel count of the shared input, chosen by the first capture.
    private var sharedInputChannelCount = 1
    private var playback: RecordingPlayback?
    private let temporaryDirectory: URL
    private var observers: [NSObjectProtocol] = []
    private var levelTimer: DispatchSourceTimer?
    private var diskTimer: DispatchSourceTimer?
    private var isLevelShown = false
    private var levelShown: AnyCancellable?
    private var recordingDeviceID: AudioDeviceID?
    private var previousDefaultInputDeviceID: AudioDeviceID?

    /// What macOS posts to every process when the screen locks. Apple does
    /// not document it, and offers no documented one.
    static let screenIsLockedNotification = Notification.Name("com.apple.screenIsLocked")

    // MARK: - Singleton Instance

    static let shared = AudioRecorder(
        stopTailDecider: SileroStopTailDecider(),
        silenceWatch: LongSilenceWatch(),
        meetingSilenceWatch: LongSilenceWatch(limit: LongSilenceWatch.meetingLimit)
    )
    
    /// Where a recording is written and waits until History has it.
    static var temporaryRecordingsDirectory: URL {
        // The test host is the real-identity app: its recordings never go
        // into the user's folder.
        OpenSuperWhisperApp.isRunningTests
            ? FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowTestTempRecordings")
            : installedRecordingsDirectory
    }

    /// WorkFlow's own folder, beside History. macOS empties its temporary
    /// folder at every restart, which took every dictation and waiting
    /// meeting still in it.
    static var installedRecordingsDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent(Bundle.main.bundleIdentifier!)
            .appendingPathComponent("temp_recordings")
    }

    /// Where builds before WorkFlow's own folder recorded: macOS's temporary
    /// folder. A row may still point at audio there, and a recording such a
    /// build left may still wait there, so it is read; nothing new goes in.
    static var earlierRecordingsDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(
            OpenSuperWhisperApp.isRunningTests ? "WorkFlowTestEarlierTempRecordings" : "temp_recordings"
        )
    }

    /// Whether `url` is a recording of the recorder's own, in either folder,
    /// and not a file the user chose.
    static func isTemporaryRecording(_ url: URL) -> Bool {
        [temporaryRecordingsDirectory, earlierRecordingsDirectory].contains { url.path.hasPrefix($0.path + "/") }
    }
    
    /// The app's one recorder uses the Mac's real devices. Tests pass
    /// scripted hardware and their own folder, so the whole lifecycle runs
    /// without opening a microphone or playing a sound.
    init(
        hardware: RecordingHardware = LiveRecordingHardware(),
        temporaryDirectory: URL = AudioRecorder.temporaryRecordingsDirectory,
        stopTail: TimeInterval = AudioRecorder.stopTailDuration,
        stopTailDecider: StopTailDeciding? = nil,
        silenceWatch: LongSilenceWatch? = nil,
        minimumFreeSpace: Int64 = AudioRecorder.minimumFreeDiskSpace,
        meetingSilenceWatch: LongSilenceWatch? = nil,
        screenLockNotification: Notification.Name = AudioRecorder.screenIsLockedNotification
    ) {
        self.hardware = hardware
        self.temporaryDirectory = temporaryDirectory
        self.stopTail = stopTail
        self.stopTailDecider = stopTailDecider
        self.silenceWatch = silenceWatch
        self.minimumFreeSpace = minimumFreeSpace
        self.meetingSilenceWatch = meetingSilenceWatch
        
        super.init()
        createTemporaryDirectoryIfNeeded()
        setup(screenLockNotification: screenLockNotification)
    }
    
    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        DistributedNotificationCenter.default().removeObserver(self)
    }
    
    private func setup(screenLockNotification: Notification.Name) {
        updateCanRecordStatus()
        levelShown = InputLevelMeter.shared.isShown.sink { [weak self] shown in
            self?.workQueue.async {
                self?.isLevelShown = shown
                self?.refreshRecordingTimers()
            }
        }
        
        for name in [Notification.Name.AVCaptureDeviceWasConnected, .AVCaptureDeviceWasDisconnected, .microphoneDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.updateCanRecordStatus()
            })
        }
        // Closing the lid sleeps the Mac and posts willSleep first; switching
        // to another user posts sessionDidResignActive.
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.endDictationLeftOpen()
            })
        }
        // AppKit holds distributed notifications back until the app is in
        // front, which it is not while someone dictates into another app.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(endDictationLeftOpen), name: screenLockNotification,
            object: nil, suspensionBehavior: .deliverImmediately
        )
    }

    /// The Mac is about to sleep, its screen locked or another user took
    /// over. A dictation still open ends the way one whose microphone went
    /// away ends, keeping its audio: a quick tap starts one that listens
    /// until the next press, and nobody is there to press. A meeting is
    /// started on purpose and keeps recording.
    @objc private func endDictationLeftOpen() {
        workQueue.async { [weak self] in
            guard let self, let open = self.dictation.captureSessionID else { return }
            self.captureEnded(sessionID: open, in: self.dictation)
        }
    }
    
    private func updateCanRecordStatus() {
        canRecord = hardware.activeMicrophone() != nil
    }

    /// Whether a microphone is available right now, asked of the hardware.
    var hasActiveMicrophone: Bool {
        hardware.activeMicrophone() != nil
    }
    
    private func createTemporaryDirectoryIfNeeded() {
        do {
            try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        } catch {
            print("Failed to create temporary recordings directory.")
        }
    }
    
    /// Removes stale temporary recordings except those History still uses
    /// and those written since `launchedAt`, which recovery has not judged.
    static func sweepTemporaryRecordings(
        in directory: URL, olderThan maxAge: TimeInterval, launchedAt: Date = .distantFuture, keeping referencedPaths: Set<String>
    ) {
        cleanupOldTemporaryFiles(in: directory, olderThan: maxAge, launchedAt: launchedAt, keeping: referencedPaths)
    }

    /// Runs the sweep on the recorder's queue once recovery has said which
    /// temporary recordings to keep.
    func sweepTemporaryRecordings(launchedAt: Date, keeping referencedPaths: Set<String>) {
        workQueue.async { [temporaryDirectory] in
            Self.sweepTemporaryRecordings(
                in: temporaryDirectory, olderThan: Self.temporaryFileMaxAge, launchedAt: launchedAt, keeping: referencedPaths
            )
        }
    }

    static func cleanupOldTemporaryFiles(
        in directory: URL, olderThan maxAge: TimeInterval, launchedAt: Date = .distantFuture, keeping referencedPaths: Set<String> = []
    ) {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        
        let cutoff = min(Date().addingTimeInterval(-maxAge), launchedAt)
        for file in files where !referencedPaths.contains(file.standardizedFileURL.path) {
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey])
            if let modified = values?.contentModificationDate, modified < cutoff {
                try? fileManager.removeItem(at: file)
            }
        }
    }
    
    /// `started` receives, on the main queue, the file the recording is being
    /// written to once the capture has begun. Called on the main thread.
    ///
    /// A dictation and a meeting record at the same time, in either order:
    /// each purpose has its own lane, and both read the same microphone.
    @discardableResult
    func startRecording(
        sessionID: UUID,
        purpose: RecordingPurpose = .dictation,
        adaptiveStopTail: Bool = false,
        completion: ((String?) -> Void)? = nil,
        started: ((URL) -> Void)? = nil
    ) -> Bool {
        let lane = lane(for: purpose)
        guard lane.gate.reserve(sessionID) else { return false }
        // A History recording still playing through the speakers would be
        // recorded by the microphone and transcribed as if it were spoken.
        stopPlaying()

        // Everything below costs CoreAudio HAL round-trips (device queries,
        // AudioQueue start for the notification sound) — 20-35 ms that used to
        // block the main thread right when the indicator appear animation
        // starts, so the whole start sequence runs on the work queue.
        let playSound = AppPreferences.shared.playSoundOnRecordStart
        let configuration = MicrophoneCaptureConfiguration.forNextRecording(purpose)
        workQueue.async {
            // Cancelled before the microphone was asked for: nothing to open.
            guard lane.gate.isCurrent(sessionID) else { return }
            guard let activeMic = self.hardware.activeMicrophone() else {
                print("Cannot start recording - no audio input available")
                _ = lane.gate.take(ifMatching: sessionID)
                DispatchQueue.main.async {
                    completion?("The selected microphone is no longer available.")
                }
                return
            }
            guard self.hasRoomToRecord else {
                print("Cannot start recording - the disk is full")
                _ = lane.gate.take(ifMatching: sessionID)
                DispatchQueue.main.async {
                    completion?(Self.diskFullMessage)
                }
                return
            }
            
            if playSound {
                self.hardware.playStartSound()
            }
            
            let requiresConnection = self.hardware.activeMicrophoneRequiresConnection()
            self.updateRecordingState(of: lane, isRecording: false, isConnecting: requiresConnection)
            if adaptiveStopTail { self.adaptiveTailSessionID = sessionID }
            let failure = self.performStart(in: lane, activeMic: activeMic, configuration: configuration, monitorConnection: requiresConnection, sessionID: sessionID)
            let recordingURL = failure == nil ? lane.recordingURL : nil
            DispatchQueue.main.async {
                completion?(failure)
                if let recordingURL {
                    started?(recordingURL)
                }
            }
        }
        return true
    }
    
    private func performStart(in lane: RecordingLane, activeMic: MicrophoneService.AudioDevice, configuration: MicrophoneCaptureConfiguration, monitorConnection: Bool, sessionID: UUID) -> String? {
        let fileURL = temporaryDirectory.appendingPathComponent(Self.recordingFileName())
        lane.recordingURL = fileURL

        print("Starting audio recording.")
        let channelCount = prepareSharedInput(for: activeMic)

        // Voice processing would take the call out of what the microphone
        // hears and duck the call's audio, so a dictation during a meeting
        // records the microphone as is, like the meeting does.
        let offDuringMeeting = configuration == .voiceProcessing && meeting.capture != nil
        if offDuringMeeting {
            Self.publishBackgroundAudioReduction(.offDuringMeeting)
        }

        // If voice processing can't start, this recording uses the
        // microphone as is and Settings says so.
        if configuration == .voiceProcessing, !offDuringMeeting,
           startVoiceProcessedCapture(in: lane, at: fileURL, monitorConnection: monitorConnection, sessionID: sessionID) {
            print("Recording started with voice processing")
            return nil
        }

        do {
            let standardCapture = try hardware.startStandardCapture(at: fileURL, channels: channelCount) { [weak self] in
                self?.workQueue.async { self?.microphoneEnded(sessionID: sessionID) }
            }
            // The capture has begun. A no-op unless a dictation press is timed.
            PerfSignpost.end(.triggerToMicLive)
            open(standardCapture, in: lane, sessionID: sessionID)
            if monitorConnection {
                startConnectionMonitoring(lane)
            } else {
                updateRecordingState(of: lane, isRecording: true, isConnecting: false)
            }
            print("Recording started successfully")
            return nil
        } catch {
            print("Failed to start recording.")
            lane.recordingURL = nil
            try? FileManager.default.removeItem(at: fileURL)
            restoreSystemDefaultInputWhenIdle()
            _ = lane.gate.take(ifMatching: sessionID)
            updateRecordingState(of: lane, isRecording: false, isConnecting: false)
            return (error as? StandardCaptureError)?.message ?? error.localizedDescription
        }
    }

    /// The first capture makes the selected microphone the system input and
    /// reads its channel count. A capture that opens while another still
    /// writes reads that same input, so a dictation during a meeting never
    /// moves the meeting, or a call that follows the system input, to
    /// another microphone. Returns the channel count to record.
    private func prepareSharedInput(for device: MicrophoneService.AudioDevice) -> Int {
        guard openCaptureCount == 0 else { return sharedInputChannelCount }
        #if os(macOS)
        switchSystemDefaultInput(to: device)
        sharedInputChannelCount = hardware.inputChannelCount(for: device)
        print("Recording with \(sharedInputChannelCount) input channel(s).")
        #endif
        return sharedInputChannelCount
    }

    /// Makes `capture` the open recording of `sessionID` in `lane`.
    private func open(_ capture: RecordingCapture, in lane: RecordingLane, sessionID: UUID) {
        lane.capture = capture
        lane.captureSessionID = sessionID
        openCaptureCount += 1
        refreshRecordingTimers()
        if adaptiveTailSessionID == sessionID { stopTailDecider?.prepare() }
        startSilenceWatch(lane, sessionID: sessionID)
    }

    /// A standard capture stopped on its own: the device went away, the
    /// recorder failed, or the disk took no more audio. Both lanes read that
    /// one microphone and write to that one disk, so every open recording
    /// ends here, each keeping its audio.
    private func microphoneEnded(sessionID: UUID) {
        guard lanes.contains(where: { $0.captureSessionID == sessionID }) else { return }
        endOpenRecordings(diskIsFull: !hasRoomToRecord)
    }

    /// The session of `lane` ended without its owner: its capture stopped on
    /// its own, the Mac was left, or it went silent too long. The
    /// session stays with its owner, who is told once and ends it through its
    /// usual stop, which keeps the audio recorded until then; a capture still
    /// running records until that stop. Runs on the work queue.
    private func captureEnded(sessionID: UUID, in lane: RecordingLane, why: EarlyCaptureEnd = .stopped) {
        guard lane.captureSessionID == sessionID, lane.capture != nil, lane.endedSessionID != sessionID,
              lane.gate.isCurrent(sessionID) else { return }
        lane.endedSessionID = sessionID
        lane.endedForFullDisk = why == .diskFull
        stopConnectionMonitoring(lane)
        stopSilenceWatch(lane)
        updateRecordingState(of: lane, isRecording: false, isConnecting: false)
        refreshRecordingTimers()
        DispatchQueue.main.async {
            self.earlyEnds[sessionID] = why
            self.captureStopped.send(sessionID)
        }
    }

    /// Why `captureStopped` sent `sessionID`, so its owner can say so. Asked
    /// on the main queue.
    func earlyEnd(of sessionID: UUID) -> EarlyCaptureEnd? {
        earlyEnds[sessionID]
    }

    func endedForFullDisk(_ sessionID: UUID) -> Bool {
        earlyEnd(of: sessionID) == .diskFull
    }

    private var hasRoomToRecord: Bool {
        hardware.hasFreeDiskSpace(minimumFreeSpace, at: temporaryDirectory)
    }

    private func endOpenRecordings(diskIsFull: Bool) {
        for lane in lanes {
            if let open = lane.captureSessionID { captureEnded(sessionID: open, in: lane, why: diskIsFull ? .diskFull : .stopped) }
        }
    }

    /// Starts the voice-processed engine; false leaves nothing running.
    private func startVoiceProcessedCapture(in lane: RecordingLane, at fileURL: URL, monitorConnection: Bool, sessionID: UUID) -> Bool {
        do {
            let voiceCapture = try VoiceProcessedCapture(url: fileURL, queue: workQueue) { [hardware] in
                hardware.makeVoiceEngine()
            }
            // Voice processing that cannot restart ends only its own
            // dictation; a lost microphone also ends a meeting's standard
            // capture, which ends both lanes.
            voiceCapture.onStopped = { [weak self, weak lane] reason in
                Self.publishBackgroundAudioReduction(.stopped(reason))
                guard let lane else { return }
                self?.captureEnded(sessionID: sessionID, in: lane)
            }
            // The disk refused audio. A reading that agrees ends every
            // recording for the full disk; without one, only this dictation
            // ends, as for any capture that stopped on its own.
            voiceCapture.onWriteFailed = { [weak self, weak lane] in
                guard let self, let lane else { return }
                if self.hasRoomToRecord {
                    self.captureEnded(sessionID: sessionID, in: lane)
                } else {
                    self.endOpenRecordings(diskIsFull: true)
                }
            }
            try voiceCapture.start()
            PerfSignpost.end(.triggerToMicLive)
            open(voiceCapture, in: lane, sessionID: sessionID)
            Self.publishBackgroundAudioReduction(.active)
            if monitorConnection {
                startConnectionMonitoring(lane)
            } else {
                updateRecordingState(of: lane, isRecording: true, isConnecting: false)
            }
            return true
        } catch {
            print("Voice processing could not start; recording the microphone as is.")
            try? FileManager.default.removeItem(at: fileURL)
            Self.publishBackgroundAudioReduction(.unavailable(VoiceProcessedCapture.reason(for: error)))
            return false
        }
    }

    private static func publishBackgroundAudioReduction(_ status: BackgroundAudioReductionStatus) {
        DispatchQueue.main.async {
            BackgroundAudioReductionMonitor.shared.status = status
        }
    }

    func ownsRecordingSession(_ sessionID: UUID) -> Bool {
        lanes.contains { $0.gate.isCurrent(sessionID) }
    }

    private func lane(for purpose: RecordingPurpose) -> RecordingLane {
        purpose == .meeting ? meeting : dictation
    }

    /// Takes `sessionID` from whichever lane holds it.
    private func takeSession(_ sessionID: UUID) -> RecordingLane? {
        lanes.first { $0.gate.take(ifMatching: sessionID) }
    }

    func stopRecording(sessionID: UUID) async -> URL? {
        await withCheckedContinuation { continuation in
            stopRecording(sessionID: sessionID) { continuation.resume(returning: $0) }
        }
    }

    /// Stops the session and hands `completion`, on the recorder's queue,
    /// the recording if it is long enough to use.
    private func stopRecording(sessionID: UUID, completion: @escaping (URL?) -> Void) {
        workQueue.async {
            guard let lane = self.takeSession(sessionID) else {
                completion(nil)
                return
            }
            guard let capture = lane.capture, let url = lane.recordingURL else {
                completion(self.performStop(lane, discard: false))
                return
            }

            let diskFilled = lane.endedSessionID == sessionID && lane.endedForFullDisk
            // Detach the session immediately (UI state, connection monitoring),
            // then keep capturing a short tail before actually stopping, so the
            // end of the last word released together with the hotkey survives.
            lane.capture = nil
            lane.captureSessionID = nil
            lane.recordingURL = nil
            self.stopConnectionMonitoring(lane)
            self.stopSilenceWatch(lane)
            self.refreshRecordingTimers()
            self.updateRecordingState(of: lane, isRecording: false, isConnecting: false)

            // The tail ends at its timer or at a verdict to skip it,
            // whichever comes first. Both finish on the work queue, so the
            // capture closes exactly once; the decision reads the file off
            // this queue, so the timer never waits for it.
            let decider = self.adaptiveTailSessionID == sessionID ? self.stopTailDecider : nil
            if self.adaptiveTailSessionID == sessionID { self.adaptiveTailSessionID = nil }
            var isFinished = false
            var verdict: StopTailVerdict?
            var judged: [Float] = []
            var unwrittenMs = -1
            let finish = { (outcome: String) in
                guard !isFinished else { return }
                isFinished = true
                if decider != nil {
                    PerfSignpost.event("stop_tail_\(outcome) unwritten_ms=\(unwrittenMs)")
                }
                var recordedDuration = capture.finish()
                // A full disk can leave less in the file than the capture
                // counted, behind a header it could not finish: the file
                // says what was kept.
                if diskFilled { recordedDuration = StandardCapture.salvagedDuration(of: url) }
                // A new recording may have started during the tail window,
                // a meeting may still record, or another recording may be
                // finishing its own tail; the system input goes back once
                // nothing records any more.
                self.closedCapture()
                if outcome == StopTailVerdict.skip.code {
                    Self.padSkippedTail(of: url, repeating: judged.suffix(Int(self.stopTail * StopTailRule.sampleRate)))
                }
                
                if recordedDuration < Self.minimumRecordingDuration {
                    Self.discardTooShort(url)
                    completion(nil)
                } else {
                    completion(url)
                }
            }
            self.workQueue.asyncAfter(deadline: .now() + self.stopTail) {
                finish(verdict?.code ?? "kept_undecided")
            }
            guard let decider else { return }
            let deadline = ContinuousClock.now + .milliseconds(Int(self.stopTail * 1_000))
            Task.detached(priority: .userInitiated) {
                let audio = await Self.stopTailAudio(of: url, capture: capture, until: deadline)
                let result: StopTailVerdict
                if let audio {
                    result = await decider.verdict(for: audio)
                } else {
                    result = .keep(.unreadable)
                }
                self.workQueue.async {
                    verdict = result
                    judged = audio?.samples ?? []
                    unwrittenMs = audio.map { Int(($0.unwrittenSeconds * 1_000).rounded()) } ?? -1
                    if result == .skip { finish(result.code) }
                }
            }
        }
    }

    /// Ends a recording whose tail was skipped with `quiet`, the last
    /// stretch of audio the decision judged quiet, repeated in place of the
    /// tail. Parakeet reads an abrupt end differently: on a public
    /// LibriSpeech dictation it read a sentence cut 0.3 s after its last word
    /// as garbled capitals. Digital silence instead of the tail lost a
    /// sentence's last four words in a noisy room (libri-060s-3729 at
    /// 54.57 s, 25 dB), and over 180 public skips the repeated room read like
    /// the tail and lost no ending. The repeat comes from the judged audio,
    /// not the file's own end, because the file goes on past what was judged
    /// once the capture finishes. Only a 16 kHz mono 16-bit file whose
    /// samples end it is changed; on any write failure it is put back as it
    /// was.
    static func padSkippedTail(of url: URL, repeating quiet: ArraySlice<Float>) {
        guard let handle = try? FileHandle(forUpdating: url) else { return }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: WAVLayoutCore.maximumHeaderBytes),
              let fileSize = try? handle.seekToEnd(),
              case let .success(layout) = WAVLayoutCore.layout(header: [UInt8](header), fileSize: Int(fileSize)),
              !layout.needsRepair, layout.sampleRate == GrowingWAVReader.sampleRate,
              layout.channels == 1, layout.bitsPerSample == 16,
              layout.dataOffset + layout.payloadByteCount == Int(fileSize)
        else { return }
        // The judged samples were read from this file as Int16 / 32768, so
        // scaling back writes them exactly.
        var padding = Data(capacity: quiet.count * 2)
        for sample in quiet {
            let value = Int16(max(-32_768, min(32_767, (sample * 32_768).rounded())))
            withUnsafeBytes(of: value.littleEndian) { padding.append(contentsOf: $0) }
        }
        let originalRIFFSize = header[WAVLayoutCore.riffSizeFieldOffset..<WAVLayoutCore.riffSizeFieldOffset + 4]
        let originalDataSize = header[layout.dataSizeFieldOffset..<layout.dataSizeFieldOffset + 4]
        func write(_ value: Int, at offset: Int) throws {
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: withUnsafeBytes(of: UInt32(value).littleEndian) { Data($0) })
        }
        do {
            try handle.write(contentsOf: padding)
            try write(layout.payloadByteCount + padding.count, at: layout.dataSizeFieldOffset)
            try write(Int(fileSize) - 8 + padding.count, at: WAVLayoutCore.riffSizeFieldOffset)
            try handle.synchronize()
        } catch {
            try? handle.truncate(atOffset: fileSize)
            try? handle.seek(toOffset: UInt64(WAVLayoutCore.riffSizeFieldOffset))
            try? handle.write(contentsOf: Data(originalRIFFSize))
            try? handle.seek(toOffset: UInt64(layout.dataSizeFieldOffset))
            try? handle.write(contentsOf: Data(originalDataSize))
        }
    }

    /// The end of the recording on disk once it reaches what the microphone
    /// had delivered at release, read again every 10 ms until `deadline`;
    /// the last read when it never does, which keeps the tail. Nil when the
    /// file is not 16 kHz mono or cannot be read.
    private static func stopTailAudio(of url: URL, capture: RecordingCapture,
                                      until deadline: ContinuousClock.Instant) async -> StopTailAudio? {
        // Read after release, so it errs late: more audio must reach disk.
        let releaseSeconds = capture.receivedSeconds()
        while true {
            guard let end = try? GrowingWAVReader.trailingSamples(of: url, seconds: StopTailRule.analyzedSeconds) else {
                return nil
            }
            let audio = StopTailAudio(samples: end.samples, totalSeconds: end.totalSeconds, releaseSeconds: releaseSeconds)
            if audio.unwrittenSeconds <= StopTailRule.maximumUnwrittenSeconds || ContinuousClock.now >= deadline {
                return audio
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
    
    /// Ends the session at once and discards its audio. The capture is
    /// closed on the recorder's queue, so the caller, usually the main
    /// thread, never waits behind a microphone that is still opening.
    func cancelRecording(sessionID: UUID) {
        guard let lane = takeSession(sessionID) else { return }
        workQueue.async {
            // A start that failed left nothing of this session to close.
            guard lane.captureSessionID == sessionID else { return }
            _ = self.performStop(lane, discard: true)
        }
    }

    private func performStop(_ lane: RecordingLane, discard: Bool) -> URL? {
        let recordedDuration = lane.capture?.finish() ?? 0
        let closed = lane.capture != nil
        lane.capture = nil
        lane.captureSessionID = nil
        stopConnectionMonitoring(lane)
        stopSilenceWatch(lane)
        refreshRecordingTimers()
        if closed {
            closedCapture()
        } else {
            restoreSystemDefaultInputWhenIdle()
        }
        updateRecordingState(of: lane, isRecording: false, isConnecting: false)

        guard let url = lane.recordingURL else { return nil }
        lane.recordingURL = nil

        if discard {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        if recordedDuration < Self.minimumRecordingDuration {
            Self.discardTooShort(url)
            return nil
        }
        return url
    }

    /// Deletes a recording that reads as too short to use, unless its
    /// samples are on disk behind a header that could not be finished, as a
    /// full disk leaves it. That file stays for launch recovery, which
    /// finishes the header once it can.
    private static func discardTooShort(_ url: URL) {
        if let unfinished = RecordingRecovery.unfinishedLayout(of: url), unfinished.duration >= minimumRecordingDuration {
            return
        }
        try? FileManager.default.removeItem(at: url)
    }

    /// One capture finished writing. The system input goes back only when
    /// none is left, so it never changes under a recording's stop tail.
    private func closedCapture() {
        openCaptureCount = max(openCaptureCount - 1, 0)
        restoreSystemDefaultInputWhenIdle()
    }

    private func restoreSystemDefaultInputWhenIdle() {
        if openCaptureCount == 0 {
            restoreSystemDefaultInputIfNeeded()
        }
    }

    #if os(macOS)
    private func switchSystemDefaultInput(to device: MicrophoneService.AudioDevice) {
        guard let targetID = hardware.deviceID(for: device) else { return }
        recordingDeviceID = targetID
        
        let currentDefault = hardware.defaultInputDevice()
        guard currentDefault != targetID else { return }
        
        if hardware.setDefaultInputDevice(targetID) {
            // The first switch of overlapping recordings holds the input to
            // go back to; a later one finds it already switched.
            if previousDefaultInputDeviceID == nil {
                previousDefaultInputDeviceID = currentDefault
            }
            print("Set the selected microphone as the system default input.")
        }
    }
    
    private func restoreSystemDefaultInputIfNeeded() {
        guard let previous = previousDefaultInputDeviceID else { return }
        previousDefaultInputDeviceID = nil
        
        // Restore only if the default is still the device we set,
        // so a manual change made by the user during recording is kept.
        if hardware.defaultInputDevice() == recordingDeviceID {
            _ = hardware.setDefaultInputDevice(previous)
        }
    }
    #else
    private func switchSystemDefaultInput(to device: MicrophoneService.AudioDevice) {}
    private func restoreSystemDefaultInputIfNeeded() {}
    #endif
    
    func moveTemporaryRecording(from tempURL: URL, to finalURL: URL) throws {

        let directory = finalURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        try FileManager.default.moveItem(at: tempURL, to: finalURL)
    }

    /// Moves a finished recording into History. If that fails, audio still at
    /// its temporary path stays there; nil means no audio is left.
    func keepTemporaryRecording(_ tempURL: URL, at finalURL: URL) -> URL? {
        do {
            try moveTemporaryRecording(from: tempURL, to: finalURL)
            return finalURL
        } catch {
            print("Could not move the recording into History.")
            return FileManager.default.fileExists(atPath: tempURL.path) ? tempURL : nil
        }
    }
    
    /// Posted when a saved recording stops playing, by reaching its end or
    /// being stopped, so audio left alone while it played can be compressed.
    static let playbackDidEndNotification = Notification.Name("AudioRecorder.playbackDidEnd")

    /// Plays a History row's audio as History last committed it. It is
    /// resolved in the same main-actor turn playback starts, so a
    /// compression that finished after the row was drawn cannot remove the
    /// file between the two.
    @MainActor
    func playHistoryRecording(_ recording: Recording, in store: RecordingStore) {
        guard let url = store.committedPlayableAudioURL(for: recording.id) ?? recording.playableAudioURL else { return }
        playRecording(url: url)
    }

    func playRecording(url: URL) {
        // Stop current playback if any
        stopPlaying()
        
        do {
            playback = try hardware.startPlayback(of: url) { [weak self] in
                // Only the playback that finished clears the state.
                guard let self, self.currentlyPlayingURL == url else { return }
                self.playback = nil
                self.isPlaying = false
                self.currentlyPlayingURL = nil
                NotificationCenter.default.post(name: Self.playbackDidEndNotification, object: self)
            }
            isPlaying = true
            currentlyPlayingURL = url
        } catch {
            print("Failed to play recording.")
            isPlaying = false
            currentlyPlayingURL = nil
        }
    }
    
    func stopPlaying() {
        playback?.stop()
        playback = nil
        if isPlaying { isPlaying = false }
        if currentlyPlayingURL != nil {
            currentlyPlayingURL = nil
            NotificationCenter.default.post(name: Self.playbackDidEndNotification, object: self)
        }
    }
    
    private func updateRecordingState(of lane: RecordingLane, isRecording: Bool, isConnecting: Bool) {
        let purpose = lane.purpose
        DispatchQueue.main.async {
            switch purpose {
            case .dictation:
                self.isRecording = isRecording
                self.isConnecting = isConnecting
            case .meeting:
                self.isMeetingRecording = isRecording
                self.isMeetingConnecting = isConnecting
            }
        }
    }

    private func startConnectionMonitoring(_ lane: RecordingLane) {
        stopConnectionMonitoring(lane)

        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + 0.05, repeating: 0.05)
        let initialFileSize: Int64 = 4096
        var growthCount = 0
        
        timer.setEventHandler { [weak self, weak lane] in
            guard let self, let lane, let capture = lane.capture, let url = lane.recordingURL else { return }

            let totalGrowth: Int64
            if let voiceCapture = capture as? VoiceProcessedCapture {
                // 16-bit mono at 16 kHz, the same bytes the file grows by.
                totalGrowth = Int64(voiceCapture.recordedDuration * SpeechFileWriter.sampleRate) * 2
            } else {
                let currentFileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
                totalGrowth = currentFileSize - initialFileSize
            }
            
            if totalGrowth > 8000 {
                growthCount += 1
            }
            
            if growthCount >= 2 {
                self.stopConnectionMonitoring(lane)
                self.updateRecordingState(of: lane, isRecording: true, isConnecting: false)
            }
        }
        lane.connectionCheckTimer = timer
        timer.resume()
    }

    private func stopConnectionMonitoring(_ lane: RecordingLane) {
        lane.connectionCheckTimer?.cancel()
        lane.connectionCheckTimer = nil
    }

    /// Asks the long-silence watch about `sessionID` every check interval
    /// until the session stops; see `LongSilenceWatch`.
    private func startSilenceWatch(_ lane: RecordingLane, sessionID: UUID) {
        stopSilenceWatch(lane)
        guard let watch = lane.purpose == .meeting ? meetingSilenceWatch : silenceWatch else { return }
        Task.detached(priority: .utility) { await watch.prepare() }
        lane.silence = LongSilenceCore(limit: watch.limit)
        lane.isJudgingSilence = false
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + watch.checkInterval, repeating: watch.checkInterval)
        timer.setEventHandler { [weak self, weak lane] in
            guard let self, let lane else { return }
            self.judgeSilence(in: lane, sessionID: sessionID, with: watch)
        }
        lane.silenceTimer = timer
        timer.resume()
    }

    private func stopSilenceWatch(_ lane: RecordingLane) {
        lane.silenceTimer?.cancel()
        lane.silenceTimer = nil
    }

    /// Reads the audio not judged yet off the work queue, then ends the
    /// session once `LongSilenceCore` says its silence reached the limit.
    private func judgeSilence(in lane: RecordingLane, sessionID: UUID, with watch: LongSilenceWatch) {
        guard lane.captureSessionID == sessionID, lane.endedSessionID != sessionID, !lane.isJudgingSilence,
              let capture = lane.capture, let url = lane.recordingURL, let silence = lane.silence else { return }
        lane.isJudgingSilence = true
        let seconds = silence.secondsToRead(received: capture.receivedSeconds())
        // Runs on the work queue, which owns the lane.
        let judge = { (reading: LongSilenceWatch.Reading?) in
            guard lane.captureSessionID == sessionID, lane.endedSessionID != sessionID else { return }
            lane.isJudgingSilence = false
            guard let reading else {
                lane.silence?.couldNotRead(received: capture.receivedSeconds())
                return
            }
            if lane.silence?.read(total: reading.totalSeconds, lastSpeechEnd: reading.lastSpeechEnd) == true {
                self.captureEnded(sessionID: sessionID, in: lane, why: .longSilence)
            }
        }
        let workQueue = self.workQueue
        Task.detached(priority: .utility) {
            let reading = await watch.reading(of: url, lastSeconds: seconds)
            workQueue.async { judge(reading) }
        }
    }

    /// The room left on the disk is watched while either lane has a capture
    /// still recording. The meter runs then too, but only while something
    /// shows its level.
    private func refreshRecordingTimers() {
        let isRecording = meteredCapture != nil
        if !isRecording {
            diskTimer?.cancel()
            diskTimer = nil
        } else if diskTimer == nil {
            startDiskWatch()
        }
        if !isRecording || !isLevelShown {
            stopLevelMetering()
        } else if levelTimer == nil {
            startLevelMetering()
        }
    }

    /// A dictation's level shows over a meeting's, since that is what the
    /// speaker is watching. A capture that stopped on its own is not read.
    private var meteredCapture: RecordingCapture? {
        for lane in lanes where lane.capture != nil && lane.endedSessionID != lane.captureSessionID {
            return lane.capture
        }
        return nil
    }

    /// Reads the room left on the disk once a second.
    private func startDiskWatch() {
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, self.meteredCapture != nil, !self.hasRoomToRecord else { return }
            self.endOpenRecordings(diskIsFull: true)
        }
        diskTimer = timer
        timer.resume()
    }

    /// Reads the open capture's loudness 20 times a second on the work queue,
    /// the only queue that touches the capture.
    private func startLevelMetering() {
        stopLevelMetering()
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + 0.05, repeating: 0.05)
        timer.setEventHandler { [weak self] in
            guard let self, let capture = self.meteredCapture else { return }
            let level = capture.currentLevel()
            DispatchQueue.main.async {
                InputLevelMeter.shared.push(level)
            }
        }
        levelTimer = timer
        timer.resume()
    }

    private func stopLevelMetering() {
        guard let timer = levelTimer else { return }
        timer.cancel()
        levelTimer = nil
        DispatchQueue.main.async {
            InputLevelMeter.shared.reset()
        }
    }
}

/// One open recording from either capture path.
protocol RecordingCapture: AnyObject {
    /// Stops capturing and returns how long the recording is.
    func finish() -> TimeInterval
    /// How loud the microphone is right now, 0...1.
    func currentLevel() -> CGFloat
    /// Seconds of audio the microphone has delivered so far, whether or
    /// not it is on disk yet; never less than what is on disk.
    func receivedSeconds() -> TimeInterval
}

extension VoiceProcessedCapture: RecordingCapture {}
