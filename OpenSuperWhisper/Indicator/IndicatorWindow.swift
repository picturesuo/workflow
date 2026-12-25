import Cocoa
import Combine
import DictationCore
import SwiftUI

enum RecordingState {
    case idle
    case connecting
    case recording
    case decoding
    case busy
    case noMicrophone
    case passwordField
    case recordingFailed
    case recordingCutShort
    case diskFull
    case transcriptionFailed
    case pasteFailed
    case clipboardFailed
    case notSaved
}

@MainActor
protocol IndicatorViewDelegate: AnyObject {
    
    func didFinishDecoding(_ viewModel: IndicatorViewModel)
}

@MainActor
class IndicatorViewModel: ObservableObject {
    static let cancelConfirmationThreshold: TimeInterval = 10.0
    static let cancelConfirmationWindow: TimeInterval = 5.0
    
    @Published var state: RecordingState = .idle
    @Published var isConfirmingCancel = false
    @Published private(set) var isFinalizing = false
    @Published var recorder: AudioRecorder = .shared
    
    var recordingStartedAt: Date?
    /// How long a first Esc stays armed. Tests shorten it.
    var cancelConfirmationWindow = IndicatorViewModel.cancelConfirmationWindow
    /// The clock the confirmation window is judged by. It keeps running
    /// while the Mac sleeps. Tests move it by hand.
    var confirmationClock: () -> ContinuousClock.Instant = { .now }
    /// When the first Esc armed the confirmation.
    private var confirmationArmedAt: ContinuousClock.Instant?
    
    var delegate: IndicatorViewDelegate?
    /// Words stay as spoken and are always pasted, whatever the cleanup and
    /// paste settings say. Set before the recording starts.
    var pastesAsSpoken = false
    /// Told how this dictation goes: the microphone is on, it could not
    /// start, or it is over. Over is not pasted: the words can arrive a
    /// moment later, or not at all if the paste failed.
    var onProgress: ((MicrophoneRequestCore.Event) -> Void)?
    private var hideTimer: Timer?
    private var confirmCancelTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    
    private let recordingStore: RecordingStore
    private let transcriptionService: TranscriptionService
    private let cleanupPipeline: TranscriptCleanupPipeline
    private let latestDictationGate: LatestDictationGate
    private var dictationGeneration: UInt64?
    /// Esc after the recording stopped: finish into History, paste nothing.
    private var isDeliveryCancelled = false
    /// The capture stopped on its own; the audio until then is still delivered.
    private var isCaptureCutShort = false
    /// It stopped because the disk filled.
    private var isDiskFull = false
    /// Set while this dictation holds the recorder: cleared once it is
    /// stopped, cancelled, fails to start or ends on its own.
    var recorderSessionID: UUID?
    var isCapturing: Bool { recorderSessionID != nil }
    /// The dictation's recognition while it is recorded, if the engine can.
    private var liveTranscription: LiveTranscription?
    private let pasteTarget: PasteTarget?
    /// The focused window's title as recording began, read only when a Use
    /// in rule needs it. It stays in this object: Auto turns it into the
    /// rule that matched, and it is never saved, logged or sent.
    private var windowTitle: String?
    private var windowTitleSessionID: UUID?
    private let delivery: ((String) -> DictationDisposition)?
    private let windowTitleReader: @Sendable (pid_t) -> String?
    private let passwordFieldHasFocus: (pid_t?) -> Bool
    private let nameLookup: NameLookup
    
    init(
        pasteTarget: PasteTarget? = nil,
        latestDictationGate: LatestDictationGate? = nil,
        transcriptionService: TranscriptionService? = nil,
        recordingStore: RecordingStore? = nil,
        cleanupPipeline: TranscriptCleanupPipeline? = nil,
        delivery: ((String) -> DictationDisposition)? = nil,
        windowTitleReader: @escaping @Sendable (pid_t) -> String? = { WindowTitleReader.focusedWindowTitle(pid: $0) },
        passwordFieldHasFocus: @escaping (pid_t?) -> Bool = { PasswordField.hasFocus(in: $0) },
        nameLookup: NameLookup? = nil
    ) {
        self.recordingStore = recordingStore ?? .shared
        self.transcriptionService = transcriptionService ?? .shared
        self.cleanupPipeline = cleanupPipeline ?? .shared
        self.latestDictationGate = latestDictationGate ?? .shared
        self.pasteTarget = pasteTarget
        self.delivery = delivery
        self.windowTitleReader = windowTitleReader
        self.passwordFieldHasFocus = passwordFieldHasFocus
        self.nameLookup = nameLookup ?? .shared
        
        recorder.$isConnecting
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isConnecting in
                guard let self, let sessionID = self.recorderSessionID,
                      self.recorder.ownsRecordingSession(sessionID) else { return }
                if isConnecting {
                    self.state = .connecting
                }
            }
            .store(in: &cancellables)
        
        // Follows `recorder` when it is replaced, as `captureStopped` does below.
        $recorder
            .map(\.$isRecording)
            .switchToLatest()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isRecording in
                guard let self, let sessionID = self.recorderSessionID,
                      self.recorder.ownsRecordingSession(sessionID) else { return }
                if isRecording {
                    self.state = .recording
                    self.onProgress?(.live)
                }
            }
            .store(in: &cancellables)

        // Follows `recorder` when it is replaced, so a capture that stops
        // on its own reaches this capsule from whichever recorder it uses.
        $recorder
            .map(\.captureStopped)
            .switchToLatest()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] sessionID in
                guard let self, self.recorderSessionID == sessionID else { return }
                self.isCaptureCutShort = true
                self.isDiskFull = self.recorder.endedForFullDisk(sessionID)
                self.startDecoding()
            }
            .store(in: &cancellables)
    }
    
    /// An earlier dictation is still on its way to being pasted. Queue work
    /// (a meeting, an imported file, a regeneration) recognizes in its own
    /// lane and never makes the shortcut wait.
    var isTranscriptionBusy: Bool {
        transcriptionService.isTranscribing(in: .live) || isFinalizing
    }
    
    func showBusyMessage() {
        showAutoDismissingMessage(.busy)
    }

    private func showAutoDismissingMessage(_ message: RecordingState) {
        state = message

        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.delegate?.didFinishDecoding(self)
            }
        }
    }

    func startRecording() {
        // Asked before anything opens the microphone or warms up the AI
        // provider's connection.
        if passwordFieldHasFocus(pasteTarget?.pid) {
            ShortcutManager.endTriggerFlows(outcome: "password_field")
            showAutoDismissingMessage(.passwordField)
            onProgress?(.couldNotStart)
            return
        }

        if isTranscriptionBusy {
            ShortcutManager.endTriggerFlows(outcome: "busy")
            showBusyMessage()
            onProgress?(.couldNotStart)
            return
        }

        // getActiveMicrophone() only reads the cached currentMicrophone, so
        // this guard costs no CoreAudio HAL round-trip on the main thread.
        guard MicrophoneService.shared.getActiveMicrophone() != nil else {
            ShortcutManager.endTriggerFlows(outcome: "no_microphone")
            showAutoDismissingMessage(.noMicrophone)
            onProgress?(.couldNotStart)
            return
        }
        
        // Optimistically assume recording: querying the microphone here costs
        // CoreAudio HAL round-trips on the main thread right before the appear
        // animation. The recorder resolves the real state on its own queue and
        // publishes isConnecting/isRecording, which the sinks above translate
        // into .connecting/.recording.
        let sessionID = UUID()
        guard recorder.startRecording(sessionID: sessionID, adaptiveStopTail: true, completion: { [weak self] startError in
            guard let startError else { return }
            PerfSignpost.end(.triggerToMicLive, outcome: "failed")
            Task { @MainActor in
                guard let self, self.recorderSessionID == sessionID else { return }
                self.recorderSessionID = nil
                self.showAutoDismissingMessage(startError == AudioRecorder.diskFullMessage ? .diskFull : .recordingFailed)
                self.onProgress?(.couldNotStart)
            }
        }, started: { [weak self] recordingURL in
            MainActor.assumeIsolated {
                guard let self, self.recorderSessionID == sessionID, self.liveTranscription == nil else { return }
                self.liveTranscription = self.transcriptionService.beginLiveTranscription(
                    audioAt: recordingURL, settings: Settings()
                )
            }
        }) else {
            ShortcutManager.endTriggerFlows(outcome: "busy")
            showBusyMessage()
            onProgress?(.couldNotStart)
            return
        }

        // Starting a newer recording immediately retires every older async
        // transcription/cleanup result, even before this recording is stopped.
        recorderSessionID = sessionID
        isCaptureCutShort = false
        isDiskFull = false
        dictationGeneration = latestDictationGate.begin()
        state = .recording
        recordingStartedAt = Date()
        if !pastesAsSpoken {
            cleanupPipeline.warmConnectionIfRequested(targetBundleID: pasteTarget?.bundleID)
        }
        readWindowTitle(for: sessionID)
    }

    /// Where this dictation is going, for Auto's Use in rules.
    private var dictationContext: DictationContext? {
        guard let pasteTarget else { return nil }
        return DictationContext(bundleID: pasteTarget.bundleID, appName: pasteTarget.appName, windowTitle: windowTitle)
    }

    /// Reads the title off the main thread, since a busy app answers
    /// Accessibility slowly, and keeps it only for the recording it began with.
    /// The recording is matched by its own token, since stopping clears
    /// `recorderSessionID` before a slow read may answer.
    @discardableResult
    func readWindowTitle(for sessionID: UUID) -> Task<Void, Never>? {
        windowTitle = nil
        windowTitleSessionID = sessionID
        guard let pid = pasteTarget?.pid, FilterAutoSettings.needsWindowTitle() else { return nil }
        let reader = windowTitleReader
        return Task.detached(priority: .userInitiated) { [weak self] in
            let title = reader(pid)
            await MainActor.run {
                guard let self, self.windowTitleSessionID == sessionID else { return }
                self.windowTitle = title
            }
        }
    }
    
    func handleCancelRequest() -> Bool {
        if AppPreferences.shared.ignoreEscWhileRecording,
           state == .recording || state == .connecting {
            resetCancelConfirmation()
            return false
        }

        // The window is judged by the clock at this press, not by whether
        // its timer has run yet. The timer runs on the main run loop, so a
        // busy main thread, or a Mac that slept, can deliver it long after
        // the window closed; a second Esc that arrives first would otherwise
        // cancel a recording the first Esc no longer covers.
        if isConfirmingCancel, let armedAt = confirmationArmedAt,
           armedAt.duration(to: confirmationClock()) >= .seconds(cancelConfirmationWindow) {
            resetCancelConfirmation()
        }

        guard state == .recording,
              !AppPreferences.shared.escCancelWithoutConfirmation,
              !isConfirmingCancel,
              let startedAt = recordingStartedAt,
              Date().timeIntervalSince(startedAt) >= Self.cancelConfirmationThreshold
        else {
            return true
        }
        
        isConfirmingCancel = true
        confirmationArmedAt = confirmationClock()
        confirmCancelTimer?.invalidate()
        // The timer only clears what the capsule shows. It is scheduled on
        // the main run loop, so it fires on the main actor.
        confirmCancelTimer = Timer.scheduledTimer(withTimeInterval: cancelConfirmationWindow, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resetCancelConfirmation()
            }
        }
        return false
    }
    
    private func resetCancelConfirmation() {
        confirmCancelTimer?.invalidate()
        confirmCancelTimer = nil
        confirmationArmedAt = nil
        isConfirmingCancel = false
    }
    
    func startDecoding() {
        // A second stop request (double hotkey press, hold-mode key-up) must not
        // restart decoding or hide the window while transcription is in flight.
        guard state == .recording || state == .connecting else { return }
        resetCancelConfirmation()
        guard let sessionID = recorderSessionID else { return }
        recorderSessionID = nil
        let stopInterval = PerfSignpost.begin(.stopToDelivered)
        let live = takeLiveTranscription()
        
        state = .decoding
        let recordingStartedAt = self.recordingStartedAt
        // Processing is timed from the moment the person stopped speaking.
        let stoppedAt = ContinuousClock.now
        
        Task { [weak self] in
            guard let self = self else { return }
            let generation = self.dictationGeneration ?? self.latestDictationGate.begin()
            
            let stopTailInterval = PerfSignpost.begin(.stopTail)
            let stopped = await self.recorder.stopRecording(sessionID: sessionID)
            PerfSignpost.end(.stopTail, outcome: stopped == nil ? "no_audio" : "ok", id: stopTailInterval)
            if let tempURL = stopped {
                await self.finishDictation(
                    audioAt: tempURL,
                    generation: generation,
                    recordingStartedAt: recordingStartedAt,
                    stoppedAt: stoppedAt,
                    live: live,
                    stopInterval: stopInterval
                )
            } else {
                PerfSignpost.end(.stopToDelivered, outcome: "no_audio", id: stopInterval)
                Self.cancel(live)
                print("!!! Not found record url !!!")
                self.finishDecoding()
            }
            self.onProgress?(.ended)
        }
    }

    /// Transcribes, cleans up, saves, and delivers one stopped dictation.
    /// `stoppedAt` times processing to ready text; without it, none is claimed.
    func finishDictation(
        audioAt tempURL: URL,
        generation: UInt64,
        recordingStartedAt: Date?,
        stoppedAt: ContinuousClock.Instant? = nil,
        live: LiveTranscription? = nil,
        stopInterval: UInt64? = nil
    ) async {
        let finishInterval = PerfSignpost.begin(.finishDictation)
        // Every exit ends both intervals with what happened; the paths below
        // set it, and an exit that sets nothing is a failure.
        var perfOutcome = "failed"
        defer {
            PerfSignpost.end(.finishDictation, outcome: perfOutcome, id: finishInterval)
            if let stopInterval {
                PerfSignpost.end(.stopToDelivered, outcome: perfOutcome, id: stopInterval)
            }
        }
        let duration = await AudioUtil.audioDuration(url: tempURL)
        do {
            print("start decoding...")
            let transcribeInterval = PerfSignpost.begin(.transcribe)
            let rawText: String
            do {
                rawText = try await transcriptionService.transcribeAudio(
                    url: tempURL, settings: Settings(), live: live, lane: .live
                )
                PerfSignpost.end(.transcribe, id: transcribeInterval)
            } catch {
                PerfSignpost.end(.transcribe, outcome: error is CancellationError ? "cancelled" : "failed", id: transcribeInterval)
                throw error
            }
            
            if rawText.isEmpty {
                perfOutcome = "discarded_empty"
                try? FileManager.default.removeItem(at: tempURL)
                print("No speech detected, dictation discarded")
            } else {
                let plan = cleanupPipeline.selectedPlan().applying(self.dictationContext)
                self.isFinalizing = true
                let cleanupRequested = !self.pastesAsSpoken && self.cleanupPipeline.cleanupRequested(targetBundleID: self.pasteTarget?.bundleID)
                let cleanupInterval = PerfSignpost.begin(.cleanup)
                let cleanup = await self.cleanupPipeline.finalize(
                    rawText,
                    targetBundleID: self.pasteTarget?.bundleID,
                    // Esc before now: the words are saved as heard, and none are sent.
                    cleanupOverride: cleanupRequested && !self.isDeliveryCancelled,
                    filterPlan: plan
                )
                PerfSignpost.end(.cleanup, id: cleanupInterval)
                self.isFinalizing = false

                let text = cleanup.text
                guard !text.isEmpty else {
                    perfOutcome = "discarded_empty"
                    try? FileManager.default.removeItem(at: tempURL)
                    print("Cleanup produced an empty dictation; discarded")
                    self.finishDecoding()
                    return
                }
                let processingSeconds = stoppedAt.map { SpeakingEfficiency.seconds($0.duration(to: .now)) }

                // Kept after Esc too, so Regenerate cleans the words up with
                // the filter the dictation would have had.
                let filter = cleanupRequested ? cleanup.selectedFilter : nil
                let timestamp = Date()
                let recordingId = UUID()
                let fileName = AudioRecorder.recordingFileName(id: recordingId)
                var newRecording = Recording(
                    id: recordingId,
                    timestamp: timestamp,
                    fileName: fileName,
                    transcription: text,
                    duration: duration,
                    status: .completed,
                    progress: 1.0,
                    sourceFileURL: nil,
                    cleanupSource: cleanup.source,
                    cleanupInputTokens: cleanup.inputTokens,
                    cleanupOutputTokens: cleanup.outputTokens,
                    cleanupModelID: cleanup.modelID,
                    cleanupRequested: cleanupRequested,
                    targetBundleID: self.pasteTarget?.bundleID,
                    cleanupMode: filter?.mode,
                    cleanupFilterName: filter?.customName,
                    cleanupFilterInstructions: filter?.customInstructions,
                    cleanupFilterWritesDigits: filter?.customWritesDigits ?? false,
                    cleanupFilterEveryQuantityAsDigits: cleanup.everyQuantityAsDigits,
                    cleanupFilterReason: cleanup.filterReason,
                    rawTokenEstimate: cleanup.rawTokenEstimate,
                    finalTokenEstimate: cleanup.finalTokenEstimate,
                    tokenEstimatorID: cleanup.tokenEstimatorID,
                    cleanupDisposition: cleanup.disposition
                )
                
                // A failed move must not lose the transcript: it is still
                // delivered and saved, with whatever audio is left.
                let audioURL = recorder.keepTemporaryRecording(tempURL, at: newRecording.url)
                if audioURL != newRecording.url {
                    newRecording.sourceFileURL = audioURL?.path
                }

                // claimIfCurrent is process-wide and one-shot, so an older
                // session finishing late cannot paste over a newer dictation.
                let isCurrent = !isDeliveryCancelled && self.latestDictationGate.claimIfCurrent(generation)
                let disposition: DictationDisposition
                if isCurrent {
                    let deliverInterval = PerfSignpost.begin(.deliver)
                    let style = cleanup.selectedFilter?.pasteStyle
                    disposition = (delivery ?? { self.deliver($0, style: style) })(text)
                    PerfSignpost.end(.deliver, outcome: Self.perfOutcome(disposition), id: deliverInterval)
                } else {
                    disposition = isDeliveryCancelled ? .cancelled : .staleSkipped
                }
                perfOutcome = Self.perfOutcome(disposition)
                PerfSignpost.end(.finishDictation, outcome: perfOutcome, id: finishInterval)
                if let stopInterval {
                    PerfSignpost.end(.stopToDelivered, outcome: perfOutcome, id: stopInterval)
                }
                let attemptedDelivery = [.pasteSent, .pasteFailed, .copiedOnly].contains(disposition)
                let source = DictationSource(
                    recordingID: recordingId,
                    recordingStartedAt: recordingStartedAt,
                    recognizerText: rawText,
                    cleanup: cleanup,
                    fallbackFilter: plan.provisionalFilter,
                    disposition: disposition,
                    insertedText: attemptedDelivery ? Self.applyPostProcessing(text) : nil,
                    captureOrigin: .live,
                    processingSeconds: processingSeconds,
                    speechActivity: .measuring
                )
                let nameDeletions = nameLookup.deletions
                // Saved after delivery, which never waits for History.
                let saved = await recordingStore.saveDictation(
                    newRecording,
                    source: source,
                    audioAt: audioURL,
                    recordedAt: tempURL,
                    clipboard: .make(
                        Self.applyPostProcessing(text),
                        style: cleanup.selectedFilter?.pasteStyle,
                        targetBundleID: pasteTarget?.bundleID
                    )
                )

                guard isCurrent else {
                    print("Finished stale or already-pasted dictation generation \(generation) without pasting")
                    self.delegate?.didFinishDecoding(self)
                    return
                }

                let (nameLookup, recordingStore) = (nameLookup, recordingStore)
                Task { await nameLookup.check(cleanup, recordingID: recordingId, in: recordingStore, deletions: nameDeletions) }

                guard saved else {
                    showAutoDismissingMessage(.notSaved)
                    return
                }

                guard disposition != .pasteFailed else {
                    let recoveryState: RecordingState =
                        NSPasteboard.general.string(forType: .string) == Self.applyPostProcessing(text)
                        ? .pasteFailed
                        : .clipboardFailed
                    showAutoDismissingMessage(recoveryState)
                    return
                }
                print(
                    "Final transcript source=\(cleanup.source) " +
                    "inputTokens=\(cleanup.inputTokens.map(String.init) ?? "unknown") " +
                    "outputTokens=\(cleanup.outputTokens.map(String.init) ?? "unknown")"
                )
            }
        } catch is CancellationError {
            perfOutcome = "cancelled"
            self.isFinalizing = false
            print("Audio transcription cancelled.")
            try? FileManager.default.removeItem(at: tempURL)
        } catch {
            self.isFinalizing = false
            print("Audio transcription failed; the audio is kept.")
            let plan = cleanupPipeline.selectedPlan().applying(dictationContext)
            _ = await recordingStore.addFailedDictation(
                audioAt: tempURL,
                error: error,
                duration: duration,
                selectedFilter: plan.provisionalFilter,
                selectedReason: plan.fixedReason,
                autoConfig: plan.autoConfig,
                cleanupRequested: !pastesAsSpoken && cleanupPipeline.cleanupRequested(targetBundleID: pasteTarget?.bundleID),
                targetBundleID: pasteTarget?.bundleID,
                recordingStartedAt: recordingStartedAt,
                keepAudio: recorder.keepTemporaryRecording
            )
            // A newer dictation owns the indicator, and a cancelled one has none.
            if latestDictationGate.isCurrent(generation), !isDeliveryCancelled {
                showAutoDismissingMessage(.transcriptionFailed)
                return
            }
        }
        
        finishDecoding()
    }

    /// A fixed code for the perf signposts, never user content.
    private static func perfOutcome(_ disposition: DictationDisposition) -> String {
        switch disposition {
        case .pasteSent: "paste_sent"
        case .pasteFailed: "paste_failed"
        case .copiedOnly: "copied_only"
        case .savedOnly: "saved_only"
        case .staleSkipped: "stale_skipped"
        case .cancelled: "cancelled"
        default: "other"
        }
    }

    /// Hides the indicator, first saying so briefly if the capture stopped
    /// on its own and this dictation still owns the indicator.
    private func finishDecoding() {
        if isCaptureCutShort, !isDeliveryCancelled {
            showAutoDismissingMessage(isDiskFull ? .diskFull : .recordingCutShort)
        } else {
            delegate?.didFinishDecoding(self)
        }
    }

    /// Delivers the text as the app rule and preferences ask and reports
    /// what was done. A posted Cmd+V is not proof the target inserted it.
    func deliver(_ text: String, style: PasteStyle? = nil) -> DictationDisposition {
        guard !text.isEmpty else { return .pasteFailed }
        let finalText = Self.applyPostProcessing(text)
        let payload = ClipboardPayload.make(finalText, style: style, targetBundleID: pasteTarget?.bundleID)
        let prefs = AppPreferences.shared
        let appRule = pastesAsSpoken ? nil : TargetAppRuleStore.rule(for: pasteTarget?.bundleID)

        switch appRule?.pasteBehavior ?? .appDefault {
        case .never:
            return .savedOnly
        case .copyOnly:
            ClipboardUtil.copyToClipboard(payload)
            return .copiedOnly
        case .appDefault:
            break
        }

        if prefs.autoPasteTranscription || pastesAsSpoken {
            let posted = if prefs.autoCopyToClipboard {
                // Paste and keep in clipboard
                ClipboardUtil.insertTextAndKeepInClipboard(payload, targetPID: pasteTarget?.pid)
            } else {
                // Paste but restore original clipboard (legacy behavior)
                ClipboardUtil.insertText(payload, targetPID: pasteTarget?.pid)
            }
            return posted ? .pasteSent : .pasteFailed
        } else if prefs.autoCopyToClipboard {
            // Only copy to clipboard, don't paste
            ClipboardUtil.copyToClipboard(payload)
            return .copiedOnly
        }
        // If both are false, do nothing
        return .savedOnly
    }
    
    static func applyPostProcessing(_ text: String) -> String {
        guard AppPreferences.shared.addSpaceAfterSentence,
              let lastChar = text.last,
              lastChar.isPunctuation else {
            return text
        }
        return text + " "
    }
    
    func cleanup() {
        Self.cancel(takeLiveTranscription())
        resetCancelConfirmation()
        recordingStartedAt = nil
        hideTimer?.invalidate()
        hideTimer = nil
        cancellables.removeAll()
    }

    private func takeLiveTranscription() -> LiveTranscription? {
        defer { liveTranscription = nil }
        return liveTranscription
    }

    private static func cancel(_ live: LiveTranscription?) {
        guard let live else { return }
        Task { await live.cancel() }
    }

    func cancelRecording() {
        defer { onProgress?(.ended) }
        hideTimer?.invalidate()
        hideTimer = nil
        Self.cancel(takeLiveTranscription())
        guard let sessionID = recorderSessionID else {
            // The recording already stopped: its words still reach History.
            isDeliveryCancelled = true
            return
        }
        recorderSessionID = nil
        recorder.cancelRecording(sessionID: sessionID)
    }
}

/// The live dot: a small steady vermilion point, the capsule's only accent.
/// It does not pulse; the waveform beside it is what moves with the voice.
struct RecordingIndicator: View {
    static let diameter: CGFloat = 6
    static let ringWidth: CGFloat = 1
    var color: Color = ThemePalette.signalText(.dark)
    /// A ring around the dot, drawn outside its frame so the capsule's
    /// layout does not move. A colored capsule needs it: a wash takes the
    /// red dot to about 2.2:1 on dark glass.
    var ring: Color? = nil

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: Self.diameter, height: Self.diameter)
            .background {
                if let ring {
                    Circle()
                        .fill(ring)
                        .frame(width: Self.diameter + 2 * Self.ringWidth, height: Self.diameter + 2 * Self.ringWidth)
                }
            }
            .accessibilityHidden(true)
    }
}

/// Recent microphone levels as thin rounded bars, newest on the right, so
/// the capsule shows the voice it hears. Silence leaves short, even bars.
struct IndicatorWaveform: View {
    let levels: [CGFloat]
    var color: Color = BrandPalette.ivory
    /// The oldest bar's opacity to the newest's.
    var fade: ClosedRange<Double> = CapsuleInk.neutralFade
    static let barWidth: CGFloat = 2
    static let spacing: CGFloat = 2
    static let minHeight: CGFloat = 2
    static let maxHeight: CGFloat = 12
    @WFReduceMotion private var reduceMotion

    static func width(bars: Int) -> CGFloat {
        CGFloat(bars) * barWidth + CGFloat(max(bars - 1, 0)) * spacing
    }

    /// Newer bars are stronger; the newest reaches the fade's upper bound.
    static func opacity(bar index: Int, of count: Int, fade: ClosedRange<Double>) -> Double {
        fade.lowerBound + (fade.upperBound - fade.lowerBound) * Double(index + 1) / Double(max(count, 1))
    }

    var body: some View {
        HStack(alignment: .center, spacing: Self.spacing) {
            ForEach(Array(levels.enumerated()), id: \.offset) { index, level in
                Capsule()
                    .fill(color.opacity(Self.opacity(bar: index, of: levels.count, fade: fade)))
                    .frame(width: Self.barWidth,
                           height: Self.minHeight + (Self.maxHeight - Self.minHeight) * min(max(level, 0), 1))
            }
        }
        .frame(width: Self.width(bars: levels.count), height: Self.maxHeight)
        .animation(reduceMotion ? nil : WFMotion.level, value: levels)
        .accessibilityHidden(true)
    }
}

/// The waveform fed by the shared meter; only this view redraws at its rate.
struct LiveIndicatorWaveform: View {
    var color: Color = BrandPalette.ivory
    var fade: ClosedRange<Double> = CapsuleInk.neutralFade
    @ObservedObject private var meter = InputLevelMeter.shared
    @StateObject private var display = InputLevelDisplay()

    var body: some View {
        IndicatorWaveform(levels: meter.history, color: color, fade: fade)
    }
}

/// While transcribing, the bars settle into a slow travelling wave. With
/// Reduce Motion they hold still at a gentle slope.
struct IndicatorProcessingWave: View {
    var bars = 5
    var color: Color = BrandPalette.ivory
    var fade: ClosedRange<Double> = CapsuleInk.neutralFade
    @WFReduceMotion private var reduceMotion

    static func levels(bars: Int, at time: TimeInterval) -> [CGFloat] {
        (0..<bars).map { index in
            let phase: Double = time * 2 * .pi * 0.8 - Double(index) * 0.75
            let level: Double = 0.35 + 0.3 * sin(phase)
            return CGFloat(level)
        }
    }

    var body: some View {
        if reduceMotion {
            IndicatorWaveform(levels: (0..<bars).map { CGFloat(0.2 + 0.1 * Double($0 % 3)) }, color: color, fade: fade)
        } else {
            TimelineView(.animation) { context in
                IndicatorWaveform(levels: Self.levels(bars: bars, at: context.date.timeIntervalSinceReferenceDate), color: color, fade: fade)
            }
        }
    }
}

struct CancelConfirmationBar: View {
    var color: Color = BrandPalette.amber
    @State private var progress: CGFloat = 1
    @WFReduceMotion private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            Capsule()
                .fill(color)
                .frame(width: geo.size.width * progress, height: 2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 2)
        .padding(.horizontal, 14)
        .padding(.bottom, 2)
        .onAppear {
            // The bar is the countdown; with Reduce Motion it stays full and
            // the words carry the meaning.
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: IndicatorViewModel.cancelConfirmationWindow)) {
                progress = 0
            }
        }
    }
}

/// What the floating capsule is drawn on.
enum CapsuleSurface: Equatable {
    /// Liquid Glass, macOS 26 and later: the system frost, whose primary
    /// words turn dark over light pages and light over dark ones.
    case glass
    /// A solid pill with ivory words: macOS 14 and 15, and whenever
    /// Reduce Transparency or Increase Contrast asks for a solid surface.
    /// It is charcoal, or a deep tone of the picked color in the Capsule look.
    case charcoal

    static func resolve(glassAvailable: Bool, reduceTransparency: Bool, increaseContrast: Bool) -> CapsuleSurface {
        glassAvailable && !reduceTransparency && !increaseContrast ? .glass : .charcoal
    }

    static var glassAvailable: Bool {
        if #available(macOS 26.0, *) { true } else { false }
    }
}

/// The capsule's colors on each surface.
struct CapsuleInk: Equatable {
    let words: Color
    let clock: Color
    /// The waveform's base color; the bars add their own fade on top.
    var waveform: Color
    let dot: Color
    /// Warning symbols and the cancel countdown bar.
    let caution: Color
    /// Warning words.
    let cautionWords: Color
    /// The oldest bar's opacity to the newest's.
    var waveformFade: ClosedRange<Double> = CapsuleInk.neutralFade
    /// The charcoal pill's fill and its opacity over the thin material.
    var fill: Color = BrandPalette.charcoal
    var fillOpacity: Double = IndicatorWindow.fillOpacity
    /// A wash inside the Liquid Glass, or none for the plain glass.
    var glassWash: Color? = nil
    /// A ring around the red dot, or none.
    var dotRing: Color? = nil

    /// Today's neutral bars, faint to clear.
    static let neutralFade: ClosedRange<Double> = 0.4...0.7
    /// Colored bars are already a mid-tone, so they fade less.
    static let coloredFade: ClosedRange<Double> = 0.7...1.0

    /// Ivory and amber on charcoal, as the capsule has always been.
    static let charcoal = CapsuleInk(
        words: BrandPalette.ivory.opacity(IndicatorWindow.textOpacity),
        clock: BrandPalette.ivory.opacity(IndicatorWindow.clockOpacity),
        waveform: BrandPalette.ivory,
        dot: ThemePalette.signalText(.dark),
        caution: BrandPalette.amber,
        cautionWords: BrandPalette.amber
    )

    /// On glass the words use the primary label color, which the glass
    /// flips with what is behind it. The accents cannot flip, so they are
    /// mid-tones that keep 3:1 against both the light frost and the dark
    /// glass. On screen over a dark editor page the glass draws about
    /// rgb(29, 29, 31), lighter than black, where the light-mode caution
    /// brown measured 2.9:1; this brighter amber keeps 4:1 there and over
    /// white. Warning words stay primary because no amber reaches 4.5:1 on
    /// both.
    static let glass = CapsuleInk(
        words: Color.primary,
        clock: Color.primary.opacity(IndicatorWindow.glassClockOpacity),
        waveform: Color.primary,
        dot: ThemePalette.signal(.light),
        caution: Color(red: 186 / 255, green: 102 / 255, blue: 0 / 255),
        cautionWords: Color.primary
    )

    static func on(_ surface: CapsuleSurface) -> CapsuleInk {
        surface == .glass ? .glass : .charcoal
    }

    /// The ink for a picked color: nil keeps today's capsule. The Waveform
    /// look gives the bars the color's tone for the surface; the Capsule
    /// look washes the inside of the glass or fills the charcoal pill with
    /// a deep tone, keeps words and bars neutral, and rings the red dot in
    /// the words' color. The dot, warnings and countdown keep their colors.
    static func on(_ surface: CapsuleSurface, color source: CapsuleRGB?, target: CapsuleColorTarget) -> CapsuleInk {
        var ink = on(surface)
        guard let source else { return ink }
        switch (target, surface) {
        case (.waveform, .glass):
            ink = ink.withWaveform(source.tone(luminance: CapsuleTone.glassBarLuminance).color)
        case (.waveform, .charcoal):
            ink = ink.withWaveform(source.tone(luminance: CapsuleTone.charcoalBarLuminance).color)
        case (.capsule, .glass):
            ink.glassWash = source.tone(luminance: CapsuleTone.glassBarLuminance).color.opacity(CapsuleTone.glassWashOpacity)
            ink.dotRing = ink.words
        case (.capsule, .charcoal):
            ink.fill = source.tone(luminance: CapsuleTone.deepFillLuminance, saturationScale: CapsuleTone.deepFillSaturationScale).color
            ink.fillOpacity = CapsuleTone.deepFillOpacity
            ink.dotRing = ink.words
        }
        return ink
    }

    /// The ink the capsule draws in the current settings. Increase Contrast
    /// ignores the color, as it already ignores the glass.
    static func resolve(
        surface: CapsuleSurface, choice: CapsuleColorChoice, target: CapsuleColorTarget,
        accent: CapsuleRGB, increaseContrast: Bool
    ) -> CapsuleInk {
        on(surface, color: increaseContrast ? nil : choice.source(accent: accent), target: target)
    }

    private func withWaveform(_ color: Color) -> CapsuleInk {
        var ink = self
        ink.waveform = color
        ink.waveformFade = Self.coloredFade
        return ink
    }
}

/// The small floating capsule. On macOS 26 and later it is Liquid
/// Glass; otherwise, and with Reduce Transparency or Increase Contrast, it
/// is a quiet solid pill with ivory type that reads the same over any
/// document: charcoal, or a deep tone of the picked color when the capsule
/// itself is colored. Listening is only a steady dot, a thin waveform, and the clock; words
/// appear only for states that need them. It hugs its content, and the user
/// can drag it anywhere (IndicatorWindowManager keeps where they put it).
struct IndicatorWindow: View {
    /// Geometry shared with IndicatorWindowManager. `cardSize` is the widest
    /// the capsule may grow and its fixed height. The panel is only the
    /// capsule plus `panelPadding` on every side: enough for the soft shadow
    /// and the small appear rise, so the clickable panel stays as close to
    /// the visible pill as the drawing allows. The manager resizes the panel
    /// to the capsule's width as it changes.
    static let cardSize = CGSize(width: 224, height: 32)
    static let panelPadding: CGFloat = 12
    static let shadowRadius: CGFloat = 6
    static let shadowOffset: CGFloat = 2
    /// The panel at the capsule's widest.
    static let windowSize = windowSize(forCardWidth: cardSize.width)
    static let appearOffset: CGFloat = 4
    static let appearInitialScale: CGFloat = 0.92

    static func windowSize(forCardWidth width: CGFloat) -> CGSize {
        CGSize(width: min(width, cardSize.width) + 2 * panelPadding, height: cardSize.height + 2 * panelPadding)
    }
    /// Room inside the pill before the first and after the last element.
    static let horizontalPadding: CGFloat = 12
    /// Between the elements inside the pill.
    static let spacing: CGFloat = 8
    static let font = Font.system(size: 12, weight: .medium)
    static let clockFont = Font.system(size: 11.5, weight: .regular).monospacedDigit()
    /// The pill's fill over whatever is behind it.
    static let fillOpacity: Double = 0.82
    /// Words and their quieter companion, the clock.
    static let textOpacity: Double = 0.88
    static let clockOpacity: Double = 0.62
    /// The clock's share of the primary label color on glass.
    static let glassClockOpacity: Double = 0.72
    static let dragHint = "Drag to move. Double-click to reset its position for the next dictation."

    @ObservedObject var viewModel: IndicatorViewModel
    /// Told the capsule's drawn width whenever it changes.
    var onCardWidthChange: ((CGFloat) -> Void)? = nil

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @AppStorage private var colorValue: String
    @AppStorage private var targetValue: String
    @ObservedObject private var accent: SystemAccentColor

    /// `defaults` holds the Recording capsule color setting; Settings writes
    /// the standard defaults, and the capsule redraws when they change.
    init(
        viewModel: IndicatorViewModel,
        defaults: UserDefaults = .standard,
        accent: SystemAccentColor = .shared,
        onCardWidthChange: ((CGFloat) -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.onCardWidthChange = onCardWidthChange
        _colorValue = AppStorage(wrappedValue: CapsuleColorChoice.standard.storedValue, CapsuleColorChoice.key, store: defaults)
        _targetValue = AppStorage(wrappedValue: CapsuleColorTarget.waveform.rawValue, CapsuleColorTarget.key, store: defaults)
        self.accent = accent
    }

    private var surface: CapsuleSurface {
        CapsuleSurface.resolve(
            glassAvailable: CapsuleSurface.glassAvailable,
            reduceTransparency: reduceTransparency,
            increaseContrast: contrast == .increased
        )
    }

    private var ink: CapsuleInk {
        .resolve(
            surface: surface, choice: CapsuleColorChoice(storedValue: colorValue),
            target: CapsuleColorTarget(storedValue: targetValue), accent: accent.rgb,
            increaseContrast: contrast == .increased
        )
    }

    /// What the capsule says for each message state; nil while recording,
    /// connecting, or transcribing, which draw live content instead.
    static func message(for state: RecordingState) -> (symbol: String, text: String)? {
        switch state {
        case .busy: ("hourglass", "Processing…")
        case .noMicrophone: ("mic.slash", "No microphone")
        case .passwordField: ("lock", "Password field, not recorded")
        case .recordingFailed: ("exclamationmark.triangle", "Recording failed")
        case .recordingCutShort: ("exclamationmark.triangle", "Recording cut short")
        case .diskFull: ("internaldrive", "Disk full")
        case .transcriptionFailed: ("exclamationmark.triangle", "Transcription failed")
        case .pasteFailed: ("doc.on.clipboard", "Copied, not pasted")
        case .clipboardFailed: ("tray.full", "Not pasted, in History")
        case .notSaved: ("doc.on.clipboard", "Not saved, text copied")
        case .idle, .connecting, .recording, .decoding: nil
        }
    }

    /// What VoiceOver reads for the capsule in each state.
    static func accessibilityLabel(for state: RecordingState, isFinalizing: Bool, isConfirmingCancel: Bool) -> String {
        switch state {
        case .connecting: "Connecting microphone"
        case .recording: isConfirmingCancel ? "Press Escape to cancel" : "Listening"
        case .decoding: isFinalizing ? "Refining" : "Transcribing"
        case .idle: ""
        default: message(for: state)?.text ?? ""
        }
    }

    var body: some View {
        surfaced
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                onCardWidthChange?(width)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.accessibilityLabel(
                for: viewModel.state, isFinalizing: viewModel.isFinalizing, isConfirmingCancel: viewModel.isConfirmingCancel
            ))
            .accessibilityHint(Self.dragHint)
            // Fills the panel, whose size the manager sets from the reported
            // width; the capsule is always centered in it.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The appear/hide animation is NOT done in SwiftUI on purpose:
        // animating scaleEffect/offset/opacity re-rasterizes the card (material
        // + gradients + shadow) on the CPU every frame and stalls the main
        // thread in CABackingStoreUpdate/wait_for_synchronize (20-60 ms per
        // frame in traces). IndicatorWindowManager animates the hosting view's
        // layer with CASpringAnimation instead: content is drawn once and the
        // spring runs entirely in the render server on the GPU. Only the small
        // waveform redraws while recording.
    }

    static let shape = Capsule(style: .continuous)

    /// The pill's content, sized, with the cancel countdown along its foot.
    private var pill: some View {
        content
            .padding(.horizontal, Self.horizontalPadding)
            .frame(height: Self.cardSize.height)
            .frame(maxWidth: Self.cardSize.width)
            .fixedSize(horizontal: true, vertical: false)
            .overlay(alignment: .bottom) {
                if viewModel.isConfirmingCancel {
                    CancelConfirmationBar(color: ink.caution)
                }
            }
            .clipShape(Self.shape)
    }

    private var surfaced: some View {
        pill.capsuleSurface(surface, ink: ink)
    }

    @ViewBuilder
    private var content: some View {
        switch viewModel.state {
        case .connecting:
            HStack(spacing: Self.spacing) {
                ProgressView()
                    .controlSize(.mini)
                    .tint(ink.words)
                    .frame(width: 12)
                label("Connecting…", color: ink.words)
            }

        case .recording:
            HStack(spacing: Self.spacing) {
                RecordingIndicator(color: ink.dot, ring: ink.dotRing)
                if viewModel.isConfirmingCancel {
                    label("Press Esc to cancel", color: ink.cautionWords)
                        .transition(.opacity)
                } else {
                    LiveIndicatorWaveform(color: ink.waveform, fade: ink.waveformFade)
                        .transition(.opacity)
                    elapsed
                }
            }
            .animation(.easeInOut(duration: 0.2), value: viewModel.isConfirmingCancel)

        case .decoding:
            HStack(spacing: Self.spacing) {
                IndicatorProcessingWave(color: ink.waveform, fade: ink.waveformFade)
                label(viewModel.isFinalizing ? "Refining…" : "Transcribing…", color: ink.words)
            }

        case .idle:
            EmptyView()

        default:
            if let message = Self.message(for: viewModel.state) {
                HStack(spacing: Self.spacing) {
                    Image(systemName: message.symbol)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(ink.caution)
                        .frame(width: 14)
                        .accessibilityHidden(true)
                    label(message.text, color: ink.cautionWords)
                }
            }
        }
    }

    private func label(_ text: String, color: Color) -> some View {
        Text(text)
            .font(Self.font)
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize()
    }

    /// The running length, ticking once a second; absent until the
    /// recording has a start time.
    @ViewBuilder
    private var elapsed: some View {
        if let startedAt = viewModel.recordingStartedAt {
            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                Text(WFTime.clock(context.date.timeIntervalSince(startedAt)))
                    .font(Self.clockFont)
                    .foregroundStyle(ink.clock)
                    .fixedSize()
            }
        }
    }
}

extension View {
    /// The capsule's surface under a pill-shaped view: Liquid Glass, washed
    /// with the ink's wash when it has one, or the solid pill in the
    /// ink's fill. Shared by the floating capsule and the Settings sample.
    @ViewBuilder
    func capsuleSurface(_ surface: CapsuleSurface, ink: CapsuleInk) -> some View {
        let shape = IndicatorWindow.shape
        if surface == .glass, #available(macOS 26.0, *) {
            // The glass draws its own rim and shadow, so neither is added.
            // The wash is a fill inside the glass, not the glass's own tint:
            // macOS draws a tinted glass grey while its app is in the
            // background, which is where the capsule always is.
            GlassEffectContainer {
                if let wash = ink.glassWash {
                    self.background { shape.fill(wash) }.glassEffect(.regular, in: shape)
                } else {
                    self.glassEffect(.regular, in: shape)
                }
            }
        } else {
            self
                .background {
                    shape
                        .fill(ink.fill.opacity(ink.fillOpacity))
                        .background { shape.fill(Material.thinMaterial) }
                }
                .overlay {
                    shape.strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
                }
                .shadow(color: Color.black.opacity(0.18), radius: IndicatorWindow.shadowRadius, y: IndicatorWindow.shadowOffset)
                .environment(\.colorScheme, .dark)
        }
    }
}
