import Foundation
import GRDB

/// What happened to a dictation's text when it was emitted. A synthesized
/// Cmd+V only proves the keystroke was posted, never that the target app
/// inserted the text, so no case claims a confirmed insertion.
enum DictationDisposition: String, Codable, Equatable {
    /// Queued and not yet transcribed.
    case pending
    /// Cmd+V was posted to the target app; delivery is not confirmed.
    case pasteSent = "paste_sent"
    case pasteFailed = "paste_failed"
    case copiedOnly = "copied_only"
    /// Saved to History only, with paste and copy off or by an app rule from
    /// before those were removed.
    case savedOnly = "saved_only"
    /// A newer dictation started first, so this one was saved without pasting.
    case staleSkipped = "stale_skipped"
    /// Esc after the recording stopped: saved without pasting.
    case cancelled
    /// A path that never pastes: the main window, imports, and the queue.
    case notInserted = "not_inserted"
}

/// The local, original evidence for one new dictation, kept on this Mac with
/// its History row and deleted with it. Rows recorded before this table
/// existed have none and are legacy History: only their final text is known.
struct DictationSource: Codable, FetchableRecord, PersistableRecord, Equatable {
    static let databaseTableName = "dictation_sources"

    let recordingID: UUID
    var capturedAt: Date
    var recordingStartedAt: Date?
    /// The speech recognizer's words, before vocabulary or cleanup.
    var recognizerText: String?
    /// What cleanup received, stored only where vocabulary changed it.
    var cleanupInputText: String?
    /// The text WorkFlow produced and saved for this dictation.
    var emittedText: String?
    /// The exact string handed to paste or copy, if delivery was attempted.
    var insertedText: String?
    /// What the box held in the pasted passage's place when WorkFlow last
    /// read it, with "Learn from what you change after a paste" on. Nil when the
    /// switch was off, the box could not be read, the passage was left empty,
    /// or an edit ran into the text around it.
    var keptText: String?
    /// What WorkFlow would have pasted without the fixes it learned from
    /// kept text; nil when no learned fix changed anything.
    var textBeforeLearnedFixes: String?
    var disposition: DictationDisposition
    /// The mode selected for this dictation, kept even when cleanup was off.
    var selectedMode: CleanupMode
    var filterID: UUID?
    var filterName: String?
    var filterInstructions: String?
    var filterWritesDigits: Bool
    /// What earlier versions sent from matched edits, kept for the rows that
    /// used it. `Recording.cleanupLearned` holds a new row's rules.
    var learnedPreferences: [LearnedPreference] = []
    var cleanupSource: TranscriptCleanupOutcome.Source?
    /// Whether the audio was spoken into WorkFlow or imported. Nil for rows
    /// saved before WorkFlow recorded it.
    var captureOrigin: CaptureOrigin?
    /// Measured seconds from stopping the recording to the text being ready.
    /// Nil when not measured: queued work, failures, and older rows.
    var processingSeconds: TimeInterval?
    /// Why the filter was used: picked by hand, or what Auto saw. Nil for
    /// evidence from before Auto, and while Auto has not chosen yet.
    var filterReason: FilterChoiceReason?
    /// Whether the speech detector measured this dictation's active speech.
    /// Nil for rows saved before WorkFlow measured it and for imports.
    var speechActivity: SpeechActivityStatus?
    /// Seconds the detector heard speech in the original audio, pauses and
    /// silence left out. Set once, only with `.measured`; Regenerate keeps it.
    var activeSpeechSeconds: TimeInterval?
    /// Which detector and settings produced `activeSpeechSeconds`.
    var speechDetector: String?
    /// The app Auto read, so a later Regenerate With can teach Auto where
    /// this dictation went. Title words are not saved here; AutoLearnedStore
    /// keeps them in memory until WorkFlow quits.
    var autoContext: AutoContext?

    init(
        recordingID: UUID,
        capturedAt: Date = Date(),
        recordingStartedAt: Date? = nil,
        recognizerText: String? = nil,
        cleanupInputText: String? = nil,
        emittedText: String? = nil,
        insertedText: String? = nil,
        disposition: DictationDisposition,
        filter: CleanupFilterSnapshot,
        filterReason: FilterChoiceReason? = nil,
        cleanupSource: TranscriptCleanupOutcome.Source? = nil,
        captureOrigin: CaptureOrigin? = nil,
        processingSeconds: TimeInterval? = nil,
        speechActivity: SpeechActivityStatus? = nil,
        autoContext: AutoContext? = nil
    ) {
        self.recordingID = recordingID
        self.capturedAt = capturedAt
        self.recordingStartedAt = recordingStartedAt
        self.recognizerText = recognizerText
        self.cleanupInputText = cleanupInputText == recognizerText ? nil : cleanupInputText
        self.emittedText = emittedText
        self.insertedText = insertedText
        self.disposition = disposition
        self.selectedMode = filter.mode
        self.filterID = filter.customID
        self.filterName = filter.customName
        self.filterInstructions = filter.customInstructions
        self.filterWritesDigits = filter.customWritesDigits
        self.filterReason = filterReason
        self.cleanupSource = cleanupSource
        self.captureOrigin = captureOrigin
        self.processingSeconds = processingSeconds
        self.speechActivity = speechActivity
        self.autoContext = autoContext
    }

    /// Records the filter a dictation used and why.
    mutating func setFilter(_ filter: CleanupFilterSnapshot, reason: FilterChoiceReason?) {
        selectedMode = filter.mode
        filterID = filter.customID
        filterName = filter.customName
        filterInstructions = filter.customInstructions
        filterWritesDigits = filter.customWritesDigits
        filterReason = reason
    }

    /// Evidence for a dictation whose cleanup has finished.
    init(
        recordingID: UUID,
        recordingStartedAt: Date? = nil,
        recognizerText: String,
        cleanup: TranscriptCleanupOutcome,
        fallbackFilter: CleanupFilterSnapshot,
        disposition: DictationDisposition,
        insertedText: String? = nil,
        captureOrigin: CaptureOrigin? = nil,
        processingSeconds: TimeInterval? = nil,
        speechActivity: SpeechActivityStatus? = nil,
        autoContext: AutoContext? = nil
    ) {
        self.init(
            recordingID: recordingID,
            recordingStartedAt: recordingStartedAt,
            recognizerText: recognizerText,
            cleanupInputText: cleanup.cleanupInput,
            emittedText: cleanup.text,
            insertedText: insertedText,
            disposition: disposition,
            filter: cleanup.selectedFilter ?? fallbackFilter,
            filterReason: cleanup.filterReason,
            cleanupSource: cleanup.source,
            captureOrigin: captureOrigin,
            processingSeconds: processingSeconds,
            speechActivity: speechActivity,
            autoContext: autoContext
        )
    }

    init(row: Row) throws {
        self = try UnknownValues.decode(Self.self, from: row, [
            "disposition": .init(DictationDisposition.self, else: DictationDisposition.notInserted.rawValue),
            "selectedMode": .init(CleanupMode.self, else: CleanupMode.everyday.rawValue),
            "learnedPreferences": .init(json: [LearnedPreference].self, else: "[]"),
            "cleanupSource": .init(TranscriptCleanupOutcome.Source.self),
            "captureOrigin": .init(CaptureOrigin.self),
            "filterReason": .init(json: FilterChoiceReason.self),
            "speechActivity": .init(SpeechActivityStatus.self),
            "autoContext": .init(json: AutoContext.self),
        ])
    }

    /// The text cleanup saw: the vocabulary-rewritten input when it differs,
    /// otherwise the recognizer's own words.
    var cleanupInput: String? { cleanupInputText ?? recognizerText }

    /// The filter selected for this dictation, as captured.
    var filter: CleanupFilterSnapshot {
        CleanupFilterSnapshot(
            mode: selectedMode,
            customName: filterName,
            customInstructions: filterInstructions,
            customID: filterID,
            customWritesDigits: filterWritesDigits
        )
    }

    enum Columns {
        static let recordingID = Column(CodingKeys.recordingID)
        static let recognizerText = Column(CodingKeys.recognizerText)
        static let cleanupInputText = Column(CodingKeys.cleanupInputText)
        static let emittedText = Column(CodingKeys.emittedText)
        static let keptText = Column(CodingKeys.keptText)
        static let capturedAt = Column(CodingKeys.capturedAt)
        static let disposition = Column(CodingKeys.disposition)
        static let cleanupSource = Column(CodingKeys.cleanupSource)
        static let speechActivity = Column(CodingKeys.speechActivity)
        static let activeSpeechSeconds = Column(CodingKeys.activeSpeechSeconds)
        static let speechDetector = Column(CodingKeys.speechDetector)
    }
}
