import Foundation

/// Transcribes, cleans up, saves and delivers one stopped dictation, for both
/// ways of starting one: the shortcut's capsule and the main window's record
/// button. Each caller shows the outcome its own way. Files and meetings go
/// through `TranscriptionQueue` instead.
@MainActor
struct DictationFinish {
    let transcriptionService: TranscriptionService
    let cleanupPipeline: TranscriptCleanupPipeline
    let recordingStore: RecordingStore
    let recorder: AudioRecorder
    let nameLookup: NameLookup
    var learnedFixes: LearnedFixes = .shared
    /// Where a hand pick under Auto teaches Auto.
    var autoStore: AutoLearnedStore = .shared

    /// Pasting or copying into the app the dictation was started over. The
    /// main window has none, since a paste would land in WorkFlow's own window.
    struct Delivery {
        let generation: UInt64
        let gate: LatestDictationGate
        let target: PasteTarget?
        /// Read when the filter is chosen, after recognition, so a window
        /// title that answers after the stop still reaches Auto.
        let context: () -> DictationContext?
        /// Words stay as spoken and are always pasted.
        let pastesAsSpoken: Bool
        /// Esc after the stop. Read before cleanup starts and again before
        /// the paste, since it can arrive during either.
        let isCancelled: () -> Bool
        /// Told while cleanup runs.
        let finalizing: (Bool) -> Void
        let deliver: (String, PasteStyle?) -> DictationDisposition
    }

    enum Outcome {
        /// The recognizer was cancelled; the audio is deleted.
        case cancelled
        /// Nothing was heard, or cleanup left nothing; the audio is deleted.
        case discarded
        /// The recognizer failed; the audio is kept as a failed History row when `saved`.
        case failed(saved: Bool)
        /// `disposition` is cancelled or staleSkipped when Esc or a newer
        /// dictation took over; nothing was pasted then.
        case finished(recordingID: UUID, disposition: DictationDisposition, saved: Bool, insertedText: String)
    }

    /// `stoppedAt` times processing to ready text; without it, none is claimed.
    func finish(
        audioAt tempURL: URL,
        recordingStartedAt: Date?,
        stoppedAt: ContinuousClock.Instant? = nil,
        live: LiveTranscription? = nil,
        stopInterval: UInt64? = nil,
        delivery: Delivery?
    ) async -> Outcome {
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
        // Read when it is used, so a setting changed while the words are
        // recognized applies to this dictation.
        func requestsCleanup() -> Bool { delivery?.pastesAsSpoken != true && cleanupPipeline.cleanupRequested() }
        print("start decoding...")
        let transcribeInterval = PerfSignpost.begin(.transcribe)
        let rawText: String
        do {
            rawText = try await transcriptionService.transcribeAudio(
                url: tempURL, settings: Settings(), live: live, lane: .live
            )
            PerfSignpost.end(.transcribe, id: transcribeInterval)
        } catch is CancellationError {
            PerfSignpost.end(.transcribe, outcome: "cancelled", id: transcribeInterval)
            perfOutcome = "cancelled"
            print("Audio transcription cancelled.")
            try? FileManager.default.removeItem(at: tempURL)
            return .cancelled
        } catch {
            PerfSignpost.end(.transcribe, outcome: "failed", id: transcribeInterval)
            print("Audio transcription failed; the audio is kept.")
            let plan = cleanupPipeline.takePlan().plan.applying(delivery?.context())
            let saved = await recordingStore.addFailedDictation(
                audioAt: tempURL,
                error: error,
                duration: duration,
                selectedFilter: plan.provisionalFilter,
                selectedReason: plan.fixedReason,
                autoConfig: plan.autoConfig,
                cleanupRequested: requestsCleanup(),
                targetBundleID: delivery?.target?.bundleID,
                recordingStartedAt: recordingStartedAt,
                keepAudio: recorder.keepTemporaryRecording
            )
            return .failed(saved: saved)
        }

        guard !rawText.isEmpty else {
            perfOutcome = "discarded_empty"
            try? FileManager.default.removeItem(at: tempURL)
            print("No speech detected, dictation discarded")
            return .discarded
        }
        let context = delivery?.context()
        let (selectedPlan, pick) = cleanupPipeline.takePlan()
        let plan = selectedPlan.applying(context)
        let autoContext = context.map(AutoContext.init)
        delivery?.finalizing(true)
        let cleanupRequested = requestsCleanup()
        let cleanupInterval = PerfSignpost.begin(.cleanup)
        let cleanup = await cleanupPipeline.finalize(
            rawText,
            // Esc before now: the words are saved as heard, and none are sent.
            cleanupOverride: cleanupRequested && delivery?.isCancelled() != true,
            filterPlan: plan,
            skipsShortDictation: true
        )
        PerfSignpost.end(.cleanup, id: cleanupInterval)
        delivery?.finalizing(false)

        // Learned fixes go on the final text, after cleanup, so no model can
        // undo them; words kept as spoken stay as spoken.
        let text = delivery?.pastesAsSpoken == true
            ? cleanup.text : learnedFixes.apply(cleanup.text, filter: cleanup.selectedFilter ?? plan.provisionalFilter)
        guard !text.isEmpty else {
            perfOutcome = "discarded_empty"
            try? FileManager.default.removeItem(at: tempURL)
            print("Cleanup produced an empty dictation; discarded")
            return .discarded
        }
        let processingSeconds = stoppedAt.map { SpeakingEfficiency.seconds($0.duration(to: .now)) }
        let insertedText = IndicatorViewModel.applyPostProcessing(text)

        // Kept after Esc too, so Regenerate cleans the words up with
        // the filter the dictation would have had.
        let filter = cleanupRequested ? cleanup.selectedFilter : nil
        let recordingId = UUID()
        var newRecording = Recording(
            id: recordingId,
            timestamp: Date(),
            fileName: AudioRecorder.recordingFileName(id: recordingId),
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
            targetBundleID: delivery?.target?.bundleID,
            cleanupMode: filter?.mode,
            cleanupFilterName: filter?.customName,
            cleanupFilterInstructions: filter?.customInstructions,
            cleanupFilterWritesDigits: filter?.customWritesDigits ?? false,
            cleanupFilterEveryQuantityAsDigits: cleanup.everyQuantityAsDigits,
            cleanupFilterReason: cleanup.filterReason,
            cleanupLearned: cleanup.rules,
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

        let disposition: DictationDisposition
        let isCurrent: Bool
        if let delivery {
            // claimIfCurrent is process-wide and one-shot, so an older
            // session finishing late cannot paste over a newer dictation.
            isCurrent = !delivery.isCancelled() && delivery.gate.claimIfCurrent(delivery.generation)
            if isCurrent {
                let deliverInterval = PerfSignpost.begin(.deliver)
                disposition = delivery.deliver(text, cleanup.selectedFilter?.pasteStyle)
                PerfSignpost.end(.deliver, outcome: disposition.rawValue, id: deliverInterval)
            } else {
                disposition = delivery.isCancelled() ? .cancelled : .staleSkipped
            }
        } else {
            isCurrent = true
            disposition = .notInserted
        }
        // A fixed code, never user content.
        perfOutcome = disposition.rawValue
        PerfSignpost.end(.finishDictation, outcome: perfOutcome, id: finishInterval)
        if let stopInterval {
            PerfSignpost.end(.stopToDelivered, outcome: perfOutcome, id: stopInterval)
        }
        let attemptedDelivery = [.pasteSent, .pasteFailed, .copiedOnly].contains(disposition)
        var source = DictationSource(
            recordingID: recordingId,
            recordingStartedAt: recordingStartedAt,
            recognizerText: rawText,
            cleanup: cleanup,
            fallbackFilter: plan.provisionalFilter,
            disposition: disposition,
            insertedText: attemptedDelivery ? insertedText : nil,
            captureOrigin: .live,
            processingSeconds: processingSeconds,
            speechActivity: .measuring,
            autoContext: autoContext
        )
        if text != cleanup.text {
            source.emittedText = text
            source.textBeforeLearnedFixes = cleanup.text
        }
        let nameDeletions = nameLookup.deletions
        // Saved after delivery, which never waits for History.
        let saved = await recordingStore.saveDictation(
            newRecording,
            source: source,
            audioAt: audioURL,
            recordedAt: tempURL,
            clipboard: .make(insertedText, style: cleanup.selectedFilter?.pasteStyle, targetBundleID: delivery?.target?.bundleID)
        )

        if saved, let autoContext {
            autoStore.rememberTitleWords(autoContext.titleWords, for: recordingId)
        }
        if saved, let pick {
            autoStore.add(.dictation(
                .picked, label: pick.tag, text: cleanup.cleanupInput ?? rawText,
                context: autoContext, recordingID: recordingId
            ))
        }

        if isCurrent {
            let (nameLookup, recordingStore) = (nameLookup, recordingStore)
            Task { await nameLookup.check(cleanup, recordingID: recordingId, in: recordingStore, deletions: nameDeletions) }
            print(
                "Final transcript source=\(cleanup.source) " +
                "inputTokens=\(cleanup.inputTokens.map(String.init) ?? "unknown") " +
                "outputTokens=\(cleanup.outputTokens.map(String.init) ?? "unknown")"
            )
        } else {
            print("Finished stale or already-pasted dictation without pasting")
        }
        return .finished(recordingID: recordingId, disposition: disposition, saved: saved, insertedText: insertedText)
    }
}
