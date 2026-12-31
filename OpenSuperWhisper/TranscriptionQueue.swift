import Foundation
import Combine
import GRDB

/// Says a Regenerate failed and that the recording was left as it was.
struct RegenerationNotice: Identifiable, Equatable {
    /// The recording's id.
    let id: UUID
    let message: String

    static let noAudio = "Its audio file is missing."
    static let noSpeech = "No speech was heard in its audio."

    /// Why this cleanup must not replace the row being regenerated, or nil when
    /// it may. One that failed in part replaces a finished row only when it
    /// leaves less of the text as spoken than the row does now. A row that had
    /// failed has no text to keep.
    static func cleanupFailure(_ cleanup: TranscriptCleanupOutcome, replacing row: Recording) -> String? {
        guard row.regeneration?.keepsText == true else { return nil }
        if cleanup.source == .budgetLimited { return "This month’s cost stop was reached." }
        guard let disposition = cleanup.disposition, disposition.result != .cleaned,
              disposition.failedShare >= row.uncleanedShare else { return nil }
        let failed = disposition.result == .partlyCleaned ? "Cleanup failed for part of it" : "Cleanup failed"
        guard let reason = disposition.reason, reason != .other else { return "\(failed)." }
        return "\(failed) because \(reason.label)."
    }

    @MainActor
    init(_ recording: Recording, reason: String) {
        id = recording.id
        let unchanged = recording.status == .completed ? " Its text is unchanged." : ""
        message = "Couldn’t regenerate \(recording.nameInASentence). \(reason)\(unchanged)"
    }
}

extension Recording {
    /// What a notice or a question calls this recording.
    @MainActor
    var nameInASentence: String {
        if mode == .meeting { return "the meeting “\(HistoryInspector.title(for: self))”" }
        if let sourceFileName { return "“\(sourceFileName)”" }
        return "the dictation from \(timestamp.formatted(date: .abbreviated, time: .shortened))"
    }
}

/// A file that did not get into History, and why.
struct ImportFailure: Equatable {
    let name: String
    let reason: String
    /// The file, once it reached the queue: importing it again clears this
    /// failure. Without one, the failure stays until dismissed.
    var file: URL?

    static let notAudio = "not an audio file"
    static let notAFile = "save it as a file first, then drop that file here"

    init(name: String, reason: String) {
        self.name = name
        self.reason = reason
    }

    init(name: String, error: Error, file: URL? = nil) {
        let reason = switch (error as? CocoaError)?.code {
        // GRDB's own words quote the SQL statement.
        case nil where (error as? DatabaseError)?.resultCode == .SQLITE_FULL: "the disk is full"
        case nil where error is DatabaseError: "History couldn’t save it"
        case .fileReadNoSuchFile, .fileNoSuchFile: "the file is no longer there"
        // Foundation's own words name the folder beside the file it could not read.
        case .fileReadNoPermission, .fileWriteNoPermission: "macOS didn’t allow WorkFlow to copy it"
        case .fileWriteOutOfSpace: "the disk is full"
        default: error.localizedDescription.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }
        self.init(name: name, reason: reason)
        self.file = file
    }

    /// One notice for every file still to be read about; nil for none.
    static func message(_ failures: [ImportFailure]) -> String? {
        guard let first = failures.first else { return nil }
        if failures.count == 1 { return "Couldn’t import “\(first.name)”: \(first.reason)." }
        let shown = failures.prefix(3).map { "“\($0.name)”: \($0.reason)." }
        let rest = failures.count > shown.count ? ["And \(failures.count - shown.count) more."] : []
        return (["Couldn’t import \(failures.count) files."] + shown + rest).joined(separator: " ")
    }
}

@MainActor
class TranscriptionQueue: ObservableObject {
    static let shared = TranscriptionQueue()

    @Published private(set) var isProcessing = false
    @Published private(set) var currentRecordingId: UUID?
    /// Failed regenerations the person has not dismissed, oldest first.
    @Published private(set) var regenerationNotices: [RegenerationNotice] = []
    /// Files that could not be imported, oldest first, until dismissed. One
    /// that reached the queue also goes when that file is imported again.
    @Published private(set) var importFailures: [ImportFailure] = []

    private let transcriptionService: TranscriptionService
    private let recordingStore: RecordingStore
    private let cleanupPipeline: TranscriptCleanupPipeline
    private var processingTask: Task<Void, Never>?
    private var currentTranscriptionTask: Task<Void, Never>?
    private var cancelledRecordingIds: Set<UUID> = []
    /// Rows whose result History refused. They stay pending, and are left for
    /// the next launch instead of being transcribed again and again.
    private var unsavedRecordingIds: Set<UUID> = []
    private var progressCancellable: AnyCancellable?
    /// Awaited after an import reserves its source and before it copies it, so tests can hold that window open.
    var beforeImportCopy: (@Sendable () async -> Void)?

    /// Where learned preferences live, to check what a regeneration may reuse.
    private let learningDefaults: UserDefaults
    /// Where a Regenerate With switch teaches Auto.
    private let autoStore: AutoLearnedStore

    private convenience init() {
        self.init(
            transcriptionService: TranscriptionService.shared,
            recordingStore: RecordingStore.shared,
            cleanupPipeline: TranscriptCleanupPipeline.shared
        )
    }

    init(
        transcriptionService: TranscriptionService,
        recordingStore: RecordingStore,
        cleanupPipeline: TranscriptCleanupPipeline,
        learningDefaults: UserDefaults = .standard,
        autoStore: AutoLearnedStore = .shared
    ) {
        self.transcriptionService = transcriptionService
        self.recordingStore = recordingStore
        self.cleanupPipeline = cleanupPipeline
        self.learningDefaults = learningDefaults
        self.autoStore = autoStore
        setupProgressObserver()
    }
    
    private func setupProgressObserver() {
        progressCancellable = transcriptionService.$progress
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newProgress in
                guard let self = self,
                      let recordingId = self.currentRecordingId,
                      newProgress > 0,
                      newProgress < 1.0 else { return }
                
                self.recordingStore.updateRecordingProgressTransient(
                    recordingId,
                    progress: newProgress,
                    status: .transcribing
                )
            }
    }

    func cancelRecording(_ recordingId: UUID) {
        cancelledRecordingIds.insert(recordingId)

        if currentRecordingId == recordingId {
            transcriptionService.cancelTranscription(requestID: recordingId)
            currentTranscriptionTask?.cancel()
        }
    }

    private func isRecordingCancelled(_ recordingId: UUID) -> Bool {
        return cancelledRecordingIds.contains(recordingId)
    }

    private func clearCancellation(_ recordingId: UUID) {
        cancelledRecordingIds.remove(recordingId)
    }

    func startProcessingQueue() {
        guard !isProcessing else { return }

        isProcessing = true

        processingTask = Task {
            await cleanupMissingFiles()
            await processQueue()
            isProcessing = false
            processingTask = nil
        }
    }

    /// Older pending rows can point at a temp file already moved to their owned
    /// audio path before interruption. Recover that exact path, never another recording.
    nonisolated static func recoverPendingAudioSource(sourceURL: URL?, savedAudioURL: URL) -> URL? {
        let fileManager = FileManager.default
        if let sourceURL, fileManager.fileExists(atPath: sourceURL.path) {
            return sourceURL
        }
        return fileManager.fileExists(atPath: savedAudioURL.path) ? savedAudioURL : nil
    }

    private func cleanupMissingFiles() async {
        let pendingRecordings = recordingStore.getPendingRecordings()
            .filter { !unsavedRecordingIds.contains($0.id) }
        let recoveredSources = await Task.detached(priority: .utility) {
            pendingRecordings.map { recording in
                let sourceURL = recording.sourceFileURL.flatMap { path in
                    path.isEmpty ? nil : URL(fileURLWithPath: path)
                }
                return (recording, Self.recoverPendingAudioSource(
                    sourceURL: sourceURL, savedAudioURL: recording.url
                ))
            }
        }.value

        for (recording, sourceURL) in recoveredSources {
            guard let sourceURL else {
                await fail(
                    recording,
                    message: recording.transcription.isEmpty
                        ? "Audio file not found. This recording could not resume."
                        : recording.transcription,
                    reason: RegenerationNotice.noAudio
                )
                continue
            }
            if sourceURL.path != recording.sourceFileURL {
                do {
                    try await recordingStore.updateSourceFileURL(recording.id, sourceURL: sourceURL.path)
                } catch {
                    await fail(recording, message: recording.transcription, reason: error.localizedDescription)
                }
            }
        }
    }

    /// Queues audio for transcription. A `.live` `captureOrigin` marks a
    /// dictation's own recording: its processing time, which includes
    /// waiting in the queue, is never measured, and its active speech is
    /// measured once its audio has moved into History. Any other dictation is
    /// a file someone imports, which is copied into History before it waits:
    /// the original may be moved, deleted or on a disk that is ejected.
    /// Returns whether History took it; when it did not, `url` is left as it was.
    @discardableResult
    func addFileToQueue(
        url: URL,
        title: String? = nil,
        mode: RecordingMode = .dictation,
        cleanupRequested: Bool = false,
        targetBundleID: String? = nil,
        context: DictationContext? = nil,
        captureOrigin: CaptureOrigin = .imported
    ) async -> Bool {
        let original = url
        let isImport = mode == .dictation && captureOrigin == .imported
        var importedCopy: URL?
        do {
            let timestamp = Date()
            let id = UUID()
            var fileName = AudioRecorder.recordingFileName(id: id)
            var url = url
            var title = title
            if isImport {
                importFailures.removeAll { $0.file == original }
                title = title ?? original.lastPathComponent
                if !original.pathExtension.isEmpty {
                    fileName = "\(id.uuidString).\(original.pathExtension.lowercased())"
                }
                let copy = Recording.recordingsDirectory.appendingPathComponent(fileName)
                importedCopy = copy
                // The original can be History's own audio. Reserved, it
                // cannot be compressed away while the copy reads it.
                recordingStore.reserveAudio(original)
                defer { recordingStore.releaseAudio(original) }
                await beforeImportCopy?()
                try await Task.detached(priority: .userInitiated) {
                    try FileManager.default.createDirectory(
                        at: Recording.recordingsDirectory, withIntermediateDirectories: true
                    )
                    // Copying a link would copy only the link.
                    try FileManager.default.copyItem(at: original.resolvingSymlinksInPath(), to: copy)
                }.value
                url = copy
            }
            let durationInSeconds = await AudioUtil.audioDuration(url: url)
            // Captured at enqueue so later filter edits cannot change queued
            // work. Under Auto a Use in rule is settled now, so only the
            // rule that matched is kept, never the window title; otherwise
            // Auto picks from the words once they are transcribed.
            let plan = FilterAutoSettings.currentPlan().applying(context)
            let selected = plan.provisionalFilter
            let filter = cleanupRequested ? selected : nil
            let autoConfig = cleanupRequested ? plan.autoConfig : nil

            let recording = Recording(
                id: id,
                timestamp: timestamp,
                fileName: fileName,
                transcription: "",
                duration: durationInSeconds,
                status: .pending,
                progress: 0.0,
                sourceFileURL: url.path,
                title: title,
                mode: mode,
                cleanupRequested: cleanupRequested,
                targetBundleID: targetBundleID,
                cleanupMode: filter?.mode,
                cleanupFilterName: filter?.customName,
                cleanupFilterInstructions: filter?.customInstructions,
                cleanupFilterWritesDigits: filter?.customWritesDigits ?? false,
                cleanupFilterReason: filter == nil || autoConfig != nil ? nil : plan.fixedReason ?? .manual,
                cleanupFilterAuto: autoConfig
            )

            if mode == .dictation {
                // The selection is kept even when cleanup is off; the texts
                // are filled when the first transcription finishes.
                try await recordingStore.addRecordingSync(
                    recording,
                    source: DictationSource(
                        recordingID: id,
                        disposition: .pending,
                        filter: selected,
                        captureOrigin: captureOrigin,
                        speechActivity: captureOrigin == .live ? .measuring : nil
                    )
                )
            } else {
                try await recordingStore.addRecordingSync(recording)
            }

            startProcessingQueue()
            return true
        } catch {
            guard isImport else {
                print("Failed to add the audio file to the transcription queue.")
                return false
            }
            if let importedCopy {
                await Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: importedCopy)
                }.value
            }
            importFailed(ImportFailure(name: original.lastPathComponent, error: error, file: original))
            return false
        }
    }

    func importFailed(_ failure: ImportFailure) {
        importFailures.append(failure)
    }

    func dismissImportFailures() {
        importFailures = []
    }

    /// Regenerates a row from History, with the filter picked there by hand or
    /// with its own. The pick replaces the row's filter only once it has
    /// written the row.
    func requeueRecording(_ recording: Recording, with selection: CleanupFilterSelection? = nil) async {
        var pick: RegenerationRequest.Pick?
        if let selection {
            guard let filter = FilterAutoSettings.capture(
                selection, filters: CustomCleanupFilterStore.load()
            )?.snapshot else { return }
            pick = RegenerationRequest.Pick(selection, filter: filter)
        }
        dismissRegenerationNotice(recording.id)
        // Read before the claim, which the new cleanup later rewrites.
        let switched = selection == nil ? nil : try? await recordingStore.dictationSource(for: recording.id)
        do {
            // Resolved and claimed together from the committed row, which may
            // be newer than History's copy if compression replaced its audio.
            switch try recordingStore.claimForRegeneration(recording.id, pick: pick) {
            case .claimed:
                unsavedRecordingIds.remove(recording.id)
                if let selection, let switched { teachAuto(selection, from: switched, recording: recording) }
                startProcessingQueue()
            case .noAudio(let row): notify(RegenerationNotice(row, reason: RegenerationNotice.noAudio))
            case .busy, .missing: break
            }
        } catch {
            notify(RegenerationNotice(recording, reason: error.localizedDescription))
        }
    }

    /// A dictation moved to another filter teaches Auto that its words, app
    /// and title words mean that filter. A second switch replaces the first.
    private func teachAuto(_ selection: CleanupFilterSelection, from source: DictationSource, recording: Recording) {
        guard let text = source.cleanupInputText ?? source.recognizerText, !text.isEmpty else { return }
        let context = (source.autoContext ?? recording.targetBundleID.map { AutoContext(app: $0) })?
            .withTitleWords(autoStore.titleWords(for: recording.id))
        autoStore.add(.dictation(.switched, label: selection.tag, text: text, context: context, recordingID: recording.id))
    }

    func dismissRegenerationNotice(_ id: UUID) {
        regenerationNotices.removeAll { $0.id == id }
    }

    private func notify(_ notice: RegenerationNotice) {
        dismissRegenerationNotice(notice.id)
        regenerationNotices.append(notice)
    }

    /// Ends a row whose transcription or cleanup failed. One regenerated from a
    /// finished row keeps what it had, and a notice gives the `reason`. One
    /// finished elsewhere is left alone. Any other says `message`.
    private func fail(_ recording: Recording, message: String, reason: String) async {
        do {
            if let kept = try await recordingStore.failRecording(recording.id, message: message) {
                notify(RegenerationNotice(kept, reason: reason))
            }
        } catch {
            print("Failed to save a failed transcription.")
            leaveForNextLaunch(recording)
        }
    }

    /// Saves a row's finished text, or keeps it on the clipboard.
    private func complete(_ recording: Recording, _ cleanup: TranscriptCleanupOutcome) async {
        guard await !recordingStore.completeRecording(
            recording.id, transcription: cleanup.text, cleanup: cleanup
        ) else { return }
        leaveForNextLaunch(recording, text: cleanup.text)
    }

    /// History refused this row's result, so the row still waits. `text` is
    /// what it says, if it was transcribed.
    private func leaveForNextLaunch(_ recording: Recording, text: String? = nil) {
        unsavedRecordingIds.insert(recording.id)
        recordingStore.updateRecordingProgressTransient(recording.id, progress: 0, status: .pending)
        let name = recording.nameInASentence
        let retry = "\(AppIdentity.productName) tries again the next time it opens."
        if let text {
            recordingStore.reportUnsaved("History couldn’t save the text of \(name). The text is on the clipboard, and \(retry)", text: .plain(text))
        } else {
            recordingStore.reportUnsaved("\(AppIdentity.productName) couldn’t transcribe \(name), and History couldn’t save that. \(retry)")
        }
    }

    /// Whether a plain Regenerate of this row would send its text to be
    /// cleaned up. A meeting follows its own setting, as its first
    /// transcription does; a dictation was cleaned up before and AI cleanup
    /// is on now.
    static func regenerateUsesCleanup(_ recording: Recording, pipeline: TranscriptCleanupPipeline = .shared) -> Bool {
        if recording.mode == .meeting { return AppPreferences.shared.meetingCleanupEnabled }
        return recording.usesCleanup && pipeline.cleanupRequested()
    }

    /// The audio a regeneration reads: the row's queued source, else its own
    /// History file, as the row last committed them.
    nonisolated static func existingAudio(of recording: Recording) -> URL? {
        if let existingSource = recording.sourceFileURL,
           !existingSource.isEmpty,
           FileManager.default.fileExists(atPath: existingSource) {
            return URL(fileURLWithPath: existingSource)
        } else if FileManager.default.fileExists(atPath: recording.url.path) {
            return recording.url
        }
        return nil
    }

    /// The History text of a dictation whose transcription failed.
    nonisolated static func failedTranscriptionText(_ error: Error) -> String {
        "Failed to transcribe: \(error.localizedDescription)"
    }

    nonisolated static func shouldDiscardEmptyDictation(
        text: String,
        sourceURL: URL,
        mode: RecordingMode
    ) -> Bool {
        mode == .dictation
            && text.isEmpty
            && AudioRecorder.isTemporaryRecording(sourceURL)
    }

    private func processQueue() async {
        while let recording = recordingStore.getNextPendingRecording(excluding: unsavedRecordingIds) {
            currentRecordingId = recording.id
            await processRecording(recording)
            currentRecordingId = nil
        }
    }

    /// Cancellation comes from committed History deletion. If an awaited copy
    /// finishes after that deletion, remove the newly recreated owned audio too.
    private func discardCancelledOutput(_ recording: Recording) async -> Bool {
        guard isRecordingCancelled(recording.id) || Task.isCancelled else { return false }
        await Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: recording.url)
        }.value
        return true
    }

    /// Whether another WorkFlow finished this row while this one worked on
    /// it. What it saved stays, and History is read again to show it.
    private func finishedElsewhere(_ id: UUID) async -> Bool {
        guard let row = try? await recordingStore.recording(id), row.status == .completed else { return false }
        NotificationCenter.default.post(name: RecordingStore.recordingsDidUpdateNotification, object: nil)
        return true
    }

    private func processRecording(_ recording: Recording) async {
        if isRecordingCancelled(recording.id) {
            clearCancellation(recording.id)
            return
        }

        guard let sourceURLString = recording.sourceFileURL,
              !sourceURLString.isEmpty else {
            await fail(recording, message: "Source file not found", reason: RegenerationNotice.noAudio)
            return
        }

        let sourceURL = URL(fileURLWithPath: sourceURLString)

        let sourceExists = await Task.detached(priority: .userInitiated) {
            FileManager.default.fileExists(atPath: sourceURL.path)
        }.value
        
        guard sourceExists else {
            await fail(recording, message: "Source file not found", reason: RegenerationNotice.noAudio)
            return
        }

        // A Regenerate claimed before rows kept their request shows only by
        // the text it already has.
        let isRegeneration = recording.regeneration != nil || (!recording.transcription.isEmpty &&
            recording.transcription != "In queue..." &&
            recording.transcription != "Starting transcription...")

        if isRegeneration {
            await recordingStore.updateRecordingStatusOnly(
                recording.id,
                progress: 0.0,
                status: .converting
            )
        } else {
            await recordingStore.updateRecordingProgressOnlySync(
                recording.id,
                transcription: "",
                progress: 0.0,
                status: .converting
            )
        }

        currentTranscriptionTask = Task {
            do {
                if isRecordingCancelled(recording.id) {
                    return
                }

                if isRecordingCancelled(recording.id) || Task.isCancelled {
                    return
                }

                let settings = Settings()
                let text = try await transcriptionService.transcribeAudio(
                    url: sourceURL, settings: settings, requestID: recording.id, lane: .queue
                )

                if isRecordingCancelled(recording.id) || Task.isCancelled {
                    return
                }

                if await finishedElsewhere(recording.id) { return }

                if !isRegeneration, Self.shouldDiscardEmptyDictation(
                    text: text,
                    sourceURL: sourceURL,
                    mode: recording.mode
                ) {
                    try await recordingStore.deleteRecordingSync(recording)
                    await Task.detached(priority: .utility) {
                        try? FileManager.default.removeItem(at: sourceURL)
                    }.value
                    return
                }

                let finalURL = recording.url
                try await Task.detached(priority: .userInitiated) {
                    try? FileManager.default.createDirectory(
                        at: Recording.recordingsDirectory,
                        withIntermediateDirectories: true
                    )

                    // Without a source, the file already in History is the
                    // only audio there is, moved there by another WorkFlow.
                    let alreadyMoved = !FileManager.default.fileExists(atPath: sourceURL.path)
                        && FileManager.default.fileExists(atPath: finalURL.path)
                    if sourceURL.path != finalURL.path, !alreadyMoved {
                        if FileManager.default.fileExists(atPath: finalURL.path) {
                            try? FileManager.default.removeItem(at: finalURL)
                        }
                        // Our own temp recordings are moved (no disk duplication);
                        // user-provided files must stay in place, so they are copied.
                        if AudioRecorder.isTemporaryRecording(sourceURL) {
                            try FileManager.default.moveItem(at: sourceURL, to: finalURL)
                        } else {
                            try FileManager.default.copyItem(at: sourceURL, to: finalURL)
                        }
                    }
                }.value

                if await discardCancelledOutput(recording) { return }
                // Commit the new source before remote cleanup; startup also recovers
                // the narrow move/DB-write interruption window from recording.url,
                // so a refused write here must not cost the finished text.
                try? await recordingStore.updateSourceFileURL(recording.id, sourceURL: finalURL.path)
                if await discardCancelledOutput(recording) { return }

                if recording.mode == .meeting || isRegeneration,
                   text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    await fail(
                        recording,
                        message: "No speech was detected. The \(recording.mode == .meeting ? "meeting audio" : "audio") was saved for playback or retry.",
                        reason: RegenerationNotice.noSpeech
                    )
                    return
                }

                let pick = recording.regeneration?.pick
                // Read just before anything is sent, so switching cleanup off
                // while a Regenerate waits is enough to keep its text here.
                let usesCleanup = isRegeneration
                    ? pick != nil || Self.regenerateUsesCleanup(recording, pipeline: cleanupPipeline)
                    // A meeting queued by a version that cleaned meetings up
                    // still asks for it.
                    : recording.cleanupRequested
                        && (recording.mode != .meeting || AppPreferences.shared.meetingCleanupEnabled)
                if usesCleanup {
                    // Learned preferences captured at enqueue apply only to the
                    // mode or filter they were captured for. Queued work keeps
                    // them as captured; a regeneration keeps only the ones
                    // still in use, so a deleted, switched-off, or reset
                    // preference never comes back.
                    let captured = try? await recordingStore.dictationSource(for: recording.id)?.filter
                    let plan: CleanupFilterPlan?
                    if let tag = pick?.tag ?? recording.cleanupFilterPicked,
                       let mode = pick?.mode ?? recording.cleanupMode {
                        // Picked in Regenerate With, now or for an earlier one:
                        // the rules it has now, as a new dictation with it
                        // would send, and none once it is deleted.
                        let now = CleanupFilterSelection(tag: tag)
                            .flatMap { CustomCleanupFilterStore.snapshot(for: $0, in: learningDefaults) }
                        plan = .manual(CleanupFilterSnapshot(
                            mode: mode,
                            customName: pick == nil ? recording.cleanupFilterName : pick?.customName,
                            customInstructions: pick == nil ? recording.cleanupFilterInstructions : pick?.customInstructions,
                            customID: now?.customID,
                            customWritesDigits: pick?.customWritesDigits ?? recording.cleanupFilterWritesDigits,
                            learned: now?.learned ?? []
                        ))
                    } else if let auto = recording.cleanupFilterAuto {
                        var auto = isRegeneration ? auto.keepingStillActive(in: learningDefaults) : auto
                        auto.context = auto.context?.withTitleWords(autoStore.titleWords(for: recording.id))
                        plan = .auto(auto)
                    } else if let mode = recording.cleanupMode {
                        let learned = captured?.mode == mode ? captured?.learned ?? [] : []
                        plan = .fixed(
                            CleanupFilterSnapshot(
                                mode: mode,
                                customName: recording.cleanupFilterName,
                                customInstructions: recording.cleanupFilterInstructions,
                                customID: captured?.customName == recording.cleanupFilterName ? captured?.customID : nil,
                                customWritesDigits: recording.cleanupFilterWritesDigits,
                                learned: isRegeneration
                                    ? LearnedPreferenceStore.stillActive(learned, in: learningDefaults)
                                    : learned
                            ).writingEveryQuantityAsDigits(recording.cleanupFilterEveryQuantityAsDigits),
                            recording.cleanupFilterReason ?? .manual
                        )
                    } else {
                        plan = nil
                    }
                    let cleanup = await cleanupPipeline.finalize(
                        text,
                        cleanupOverride: true,
                        filterPlan: plan
                    )
                    if await discardCancelledOutput(recording) { return }
                    if await finishedElsewhere(recording.id) { return }
                    if let reason = RegenerationNotice.cleanupFailure(cleanup, replacing: recording) {
                        await fail(recording, message: cleanup.text, reason: reason)
                        return
                    }
                    await recordingStore.completeDictationSource(recording.id, recognizerText: text, cleanup: cleanup)
                    await complete(recording, cleanup)
                } else {
                    let localText = VocabularyRewriter.apply(text, entries: VocabularyStore.load())
                    let localOutcome = TranscriptCleanupOutcome(
                        text: localText,
                        source: .disabled,
                        inputTokens: nil,
                        outputTokens: nil,
                        modelID: nil,
                        rawTokenEstimate: LocalTokenEstimator.estimate(text),
                        finalTokenEstimate: LocalTokenEstimator.estimate(localText),
                        tokenEstimatorID: LocalTokenEstimator.identifier,
                        cleanupInput: localText
                    )
                    await recordingStore.completeDictationSource(recording.id, recognizerText: text, cleanup: localOutcome)
                    await complete(recording, localOutcome)
                }
                // A live dictation queued while busy is measured now that its
                // audio is in History. Only rows still waiting are measured,
                // so a regeneration never changes an existing figure.
                if recording.mode == .dictation {
                    recordingStore.measureSpeechActivityInBackground(for: recording.id)
                }

                _ = await discardCancelledOutput(recording)
            } catch {
                if await discardCancelledOutput(recording) { return }
                // Our own recordings leave the recorder's folder, which is swept
                // after a day, so Regenerate can still find them later.
                if AudioRecorder.isTemporaryRecording(sourceURL),
                   let kept = AudioRecorder.shared.keepTemporaryRecording(sourceURL, at: recording.url),
                   kept != sourceURL {
                    try? await recordingStore.updateSourceFileURL(recording.id, sourceURL: kept.path)
                }
                await fail(recording, message: Self.failedTranscriptionText(error), reason: error.localizedDescription)
            }
        }

        await currentTranscriptionTask?.value
        currentTranscriptionTask = nil
        clearCancellation(recording.id)
    }

}
