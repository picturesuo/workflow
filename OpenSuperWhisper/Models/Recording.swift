import AppKit
import AVFoundation
import Foundation
import GRDB

enum RecordingStatus: String, Codable {
    case pending
    case converting
    case transcribing
    case completed
    case failed

    var isPending: Bool {
        self == .pending || self == .converting || self == .transcribing
    }
}

enum RecordingMode: String, Codable {
    case dictation
    case meeting
}

/// A Regenerate that is waiting or running. The row keeps its text, filter
/// and learned preferences until the new ones are written, so one that fails
/// or is cut off by a quit has nothing to put back.
struct RegenerationRequest: Codable, Equatable {
    /// The filter picked in Regenerate With, captured when it was picked.
    struct Pick: Codable, Equatable {
        /// The `CleanupFilterSelection` tag.
        let tag: String
        let mode: CleanupMode
        let customName: String?
        let customInstructions: String?
        let customWritesDigits: Bool

        init(_ selection: CleanupFilterSelection, filter: CleanupFilterSnapshot) {
            tag = selection.tag
            mode = filter.mode
            customName = filter.customName
            customInstructions = filter.customInstructions
            customWritesDigits = filter.customWritesDigits
        }
    }

    /// Nil for a plain Regenerate, which keeps the row's own filter.
    var pick: Pick?
    /// The row was finished when Regenerate was pressed, so a failure leaves
    /// it finished; a row that had already failed says why it failed again.
    let keepsText: Bool
}

struct Recording: Identifiable, Codable, FetchableRecord, PersistableRecord, Equatable {
    let id: UUID
    let timestamp: Date
    /// Changes once, when History's compression rewrites the audio as AAC.
    var fileName: String
    var transcription: String
    let duration: TimeInterval
    var status: RecordingStatus
    var progress: Float
    var sourceFileURL: String?
    var cleanupSource: TranscriptCleanupOutcome.Source? = nil
    var cleanupInputTokens: Int? = nil
    var cleanupOutputTokens: Int? = nil
    var cleanupModelID: String? = nil
    /// A meeting's name, or a finished import's own file name.
    var title: String? = nil
    var mode: RecordingMode = .dictation
    var cleanupRequested: Bool = false
    var targetBundleID: String? = nil
    var cleanupMode: CleanupMode? = nil
    /// The saved custom filter captured for this recording, if any. Queued
    /// recordings keep the instructions so later edits cannot change them.
    var cleanupFilterName: String? = nil
    var cleanupFilterInstructions: String? = nil
    var cleanupFilterWritesDigits: Bool = false
    /// Auto heard math and the person asked for every quantity as digits, so
    /// a regeneration of this row writes zero to nine as digits too.
    var cleanupFilterEveryQuantityAsDigits: Bool = false
    /// Why the filter above was used: picked by hand, or what Auto saw.
    /// Nil for rows from before Auto existed.
    var cleanupFilterReason: FilterChoiceReason? = nil
    /// Auto's choices captured at enqueue, kept until the queued dictation
    /// is transcribed and the choice is made from its words.
    var cleanupFilterAuto: FilterAutoConfig? = nil
    /// The filter last picked in Regenerate With, as its
    /// `CleanupFilterSelection` tag. The dictation's evidence keeps the
    /// filter it was made with, so only this identifies the picked one.
    var cleanupFilterPicked: String? = nil
    /// What the filter that last wrote this row had learned, as worded in its
    /// request. Nil until the queue finishes the row: a live dictation has
    /// this only in its evidence.
    var cleanupLearned: [String]? = nil
    var rawTokenEstimate: Int? = nil
    var finalTokenEstimate: Int? = nil
    var tokenEstimatorID: String? = nil
    /// How cleanup ended: cleaned, partly cleaned or kept as spoken, and
    /// why. Nil when cleanup was off, the cost stop was reached or a short
    /// dictation skipped it, and for rows saved before it.
    var cleanupDisposition: CleanupDisposition? = nil
    /// Set while a Regenerate of this row waits or runs.
    var regeneration: RegenerationRequest? = nil
    
    var isRegeneration: Bool = false
    /// Not stored: History attaches it from the dictation's evidence when it loads.
    var speaking: SpeakingEligibility? = nil
    /// Not stored, attached with `speaking`: whether the audio was spoken or
    /// imported. Nil for rows from before WorkFlow kept it.
    var captureOrigin: CaptureOrigin? = nil
    
    enum CodingKeys: String, CodingKey {
        case id, timestamp, fileName, transcription, duration, status, progress, sourceFileURL
        case cleanupSource, cleanupInputTokens, cleanupOutputTokens, cleanupModelID
        case title, mode, cleanupRequested, targetBundleID
        case cleanupMode, rawTokenEstimate, finalTokenEstimate, tokenEstimatorID, cleanupDisposition
        case cleanupFilterName, cleanupFilterInstructions, cleanupFilterWritesDigits, cleanupFilterEveryQuantityAsDigits
        case cleanupFilterReason, cleanupFilterAuto, cleanupFilterPicked, cleanupLearned, regeneration
    }

    /// `==` plus the stored properties it leaves out, for deciding whether a
    /// freshly read row differs from the one on screen.
    func hasSameContent(as other: Recording) -> Bool {
        self == other && timestamp == other.timestamp && fileName == other.fileName
            && duration == other.duration && sourceFileURL == other.sourceFileURL
    }

    static func == (lhs: Recording, rhs: Recording) -> Bool {
        return lhs.id == rhs.id &&
               lhs.status == rhs.status &&
               lhs.progress == rhs.progress &&
               lhs.transcription == rhs.transcription &&
               lhs.cleanupSource == rhs.cleanupSource &&
               lhs.cleanupInputTokens == rhs.cleanupInputTokens &&
               lhs.cleanupOutputTokens == rhs.cleanupOutputTokens &&
               lhs.cleanupModelID == rhs.cleanupModelID &&
               lhs.title == rhs.title &&
               lhs.mode == rhs.mode &&
               lhs.cleanupRequested == rhs.cleanupRequested &&
               lhs.targetBundleID == rhs.targetBundleID &&
               lhs.cleanupMode == rhs.cleanupMode &&
               lhs.cleanupFilterName == rhs.cleanupFilterName &&
               lhs.cleanupFilterInstructions == rhs.cleanupFilterInstructions &&
               lhs.cleanupFilterWritesDigits == rhs.cleanupFilterWritesDigits &&
               lhs.cleanupFilterEveryQuantityAsDigits == rhs.cleanupFilterEveryQuantityAsDigits &&
               lhs.cleanupFilterReason == rhs.cleanupFilterReason &&
               lhs.cleanupFilterAuto == rhs.cleanupFilterAuto &&
               lhs.cleanupFilterPicked == rhs.cleanupFilterPicked &&
               lhs.cleanupLearned == rhs.cleanupLearned &&
               lhs.rawTokenEstimate == rhs.rawTokenEstimate &&
               lhs.finalTokenEstimate == rhs.finalTokenEstimate &&
               lhs.tokenEstimatorID == rhs.tokenEstimatorID &&
               lhs.cleanupDisposition == rhs.cleanupDisposition &&
               lhs.regeneration == rhs.regeneration &&
               lhs.isRegeneration == rhs.isRegeneration &&
               lhs.speaking == rhs.speaking &&
               lhs.captureOrigin == rhs.captureOrigin
    }

    static var recordingsDirectory: URL {
        // The test host is the real-identity app: its audio never goes into the user's History folder.
        if OpenSuperWhisperApp.isRunningTests {
            return FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowTestRecordings")
        }
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first!
        let appDirectory = applicationSupport.appendingPathComponent(Bundle.main.bundleIdentifier!)
        return appDirectory.appendingPathComponent("recordings")
    }

    var url: URL {
        Self.recordingsDirectory.appendingPathComponent(fileName)
    }

    /// The audio this row can still play or regenerate from: its History file,
    /// else audio kept at its temporary path after a failed move; nil if none is left.
    var playableAudioURL: URL? {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: url.path) { return url }
        if let sourceFileURL, !sourceFileURL.isEmpty, fileManager.fileExists(atPath: sourceFileURL) {
            return URL(fileURLWithPath: sourceFileURL)
        }
        return nil
    }
    
    /// Whether this row's text was cleaned up, or was meant to be.
    var usesCleanup: Bool {
        cleanupRequested || (cleanupSource != nil && cleanupSource != .disabled)
    }

    /// How much of the text this row shows now AI cleanup left as spoken,
    /// from 0 to 1. Rows cleaned before parts were counted read as whole.
    var uncleanedShare: Double {
        switch cleanupSource {
        case nil, .disabled, .rawFallback, .budgetLimited, .shortSkipped: 1
        default: cleanupDisposition?.failedShare ?? 0
        }
    }

    /// Whether no filter's AI cleanup shaped this row's text: cleanup was
    /// off, or the dictation was short enough to skip it, when only the
    /// filter's digits on this Mac may have run. An older row, which names
    /// no source, counts as written by its filter.
    var filterWroteNothing: Bool {
        cleanupSource == .disabled || cleanupSource == .shortSkipped
    }

    /// Whether this outcome is a Regenerate with cleanup switched off since:
    /// the row keeps its filter, so the next one with cleanup on uses it.
    fileprivate func keepsFilter(after cleanup: TranscriptCleanupOutcome) -> Bool {
        cleanup.source == .disabled && usesCleanup
    }

    var isPending: Bool { status.isPending }
    
    /// The name of the file an imported row came from. Nil for a meeting and
    /// for a row known to be a dictation, whose `sourceFileURL` is only ever
    /// WorkFlow's own audio.
    var sourceFileName: String? {
        guard mode == .dictation, captureOrigin != .live, let sourceFileURL else { return nil }
        return title ?? URL(fileURLWithPath: sourceFileURL).lastPathComponent
    }

    static let databaseTableName = "recordings"

    enum Columns {
        static let id = Column(CodingKeys.id)
        static let timestamp = Column(CodingKeys.timestamp)
        static let fileName = Column(CodingKeys.fileName)
        static let transcription = Column(CodingKeys.transcription)
        static let duration = Column(CodingKeys.duration)
        static let status = Column(CodingKeys.status)
        static let progress = Column(CodingKeys.progress)
        static let sourceFileURL = Column(CodingKeys.sourceFileURL)
        static let cleanupSource = Column(CodingKeys.cleanupSource)
        static let cleanupInputTokens = Column(CodingKeys.cleanupInputTokens)
        static let cleanupOutputTokens = Column(CodingKeys.cleanupOutputTokens)
        static let cleanupModelID = Column(CodingKeys.cleanupModelID)
        static let title = Column(CodingKeys.title)
        static let mode = Column(CodingKeys.mode)
        static let cleanupRequested = Column(CodingKeys.cleanupRequested)
        static let targetBundleID = Column(CodingKeys.targetBundleID)
        static let cleanupMode = Column(CodingKeys.cleanupMode)
        static let cleanupFilterName = Column(CodingKeys.cleanupFilterName)
        static let cleanupFilterInstructions = Column(CodingKeys.cleanupFilterInstructions)
        static let cleanupFilterWritesDigits = Column(CodingKeys.cleanupFilterWritesDigits)
        static let cleanupFilterEveryQuantityAsDigits = Column(CodingKeys.cleanupFilterEveryQuantityAsDigits)
        static let cleanupFilterReason = Column(CodingKeys.cleanupFilterReason)
        static let cleanupFilterAuto = Column(CodingKeys.cleanupFilterAuto)
        static let cleanupFilterPicked = Column(CodingKeys.cleanupFilterPicked)
        static let cleanupLearned = Column(CodingKeys.cleanupLearned)
        static let rawTokenEstimate = Column(CodingKeys.rawTokenEstimate)
        static let finalTokenEstimate = Column(CodingKeys.finalTokenEstimate)
        static let tokenEstimatorID = Column(CodingKeys.tokenEstimatorID)
        static let cleanupDisposition = Column(CodingKeys.cleanupDisposition)
        static let regeneration = Column(CodingKeys.regeneration)
    }
}

// In an extension, so the struct keeps its memberwise initializer.
extension Recording {
    init(row: Row) throws {
        self = try UnknownValues.decode(Self.self, from: row, [
            // Finished, so a row this version cannot read is never queued.
            "status": .init(RecordingStatus.self, else: RecordingStatus.completed.rawValue),
            "mode": .init(RecordingMode.self, else: RecordingMode.dictation.rawValue),
            "cleanupSource": .init(TranscriptCleanupOutcome.Source.self),
            "cleanupMode": .init(CleanupMode.self),
            "cleanupFilterReason": .init(json: FilterChoiceReason.self),
            "cleanupFilterAuto": .init(json: FilterAutoConfig.self),
            "cleanupDisposition": .init(json: CleanupDisposition.self),
            "cleanupLearned": .init(json: [String].self),
            "regeneration": .init(json: RegenerationRequest.self),
        ])
    }
}

struct BedrockUsageSummary: Equatable {
    var cleanedDictations = 0
    var fallbackDictations = 0
    var inputTokens = 0
    var outputTokens = 0
    var estimatedCostUSD = 0.0
    var unpricedDictations = 0
    var localCleanedDictations = 0

    mutating func add(_ usage: ProviderUsageStore.MonthUsage) {
        inputTokens += usage.inputTokens
        outputTokens += usage.outputTokens
        estimatedCostUSD += usage.estimatedCostUSD
        unpricedDictations += usage.unpricedRequests
    }
}

/// One notice for every refusal since the last dismissal. The clipboard holds
/// one text, so each new text there replaces the one before.
struct SaveFailure {
    /// What became of the newest one.
    let message: String
    /// Whether any of them had finished text.
    let hasText: Bool
    let earlier: Int
    /// The recordings no History row holds, where Finder can show them.
    let audio: [URL]

    var description: String {
        guard earlier > 0 else { return message }
        let others = earlier == 1
            ? "1 earlier recording wasn’t saved either. Its audio is kept"
            : "\(earlier) earlier recordings weren’t saved either. Their audio is kept"
        return "\(message) \(others)\(hasText ? ", but only the newest text is on the clipboard." : ".")"
    }
}

@MainActor
class RecordingStore: ObservableObject {
    static let shared = RecordingStore()

    @Published private(set) var recordings: [Recording] = []
    /// Why History's own file is not in use, nil when it is.
    @Published var historyProblem: HistoryProblem?
    /// What became of the recordings History could not save, until dismissed.
    @Published var saveFailure: SaveFailure?
    /// Recordings that could not get a row since WorkFlow opened, by
    /// standardized path. `saveFailure` leaves them to the next launch, so the
    /// daily recovery skips them: it would add them early, or count the same
    /// recording again.
    private(set) var refusedRecordings: Set<String> = []
    private let dbQueue: HistoryDatabase
    private let recordingsDirectory: URL
    /// Where the recorder writes; a deleted row's audio still here goes with it.
    private let temporaryRecordingsDirectory: URL
    private let cancelQueuedRecording: (UUID) -> Void
    private let stopPlayback: ([URL]) -> Void
    /// Empties learned fixes' example words taken from deleted recordings.
    var forgetLearnedExamples: @MainActor (Set<String>) -> Void = { LearnedFixes.shared.forgetExamples(from: $0) }
    /// Whether the player is playing this file; its audio is left as it is.
    private let isPlaying: (URL) -> Bool
    /// Runs after a compressed copy is written and checked, before the row
    /// is repointed at it; tests hold a compression in that window.
    private nonisolated let beforeCompressionSwap: (@Sendable () async -> Void)?
    /// Measures each new live dictation's active speech on this Mac.
    private nonisolated let speechDetector: any SpeechDetecting
    /// Takes the text of what History could not save.
    private let pasteboard: NSPasteboard
    /// What Auto learned from a dictation goes when the dictation is deleted.
    private let autoStore: AutoLearnedStore

    private convenience init() {
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first!
        let appDirectory = applicationSupport.appendingPathComponent(Bundle.main.bundleIdentifier!)
        // The test host is the real-identity app, so tests that reach the
        // shared store get a private in-memory database, never the user's History.
        self.init(
            history: OpenSuperWhisperApp.isRunningTests
                ? try! HistoryDatabase(HistoryDatabase.inMemory()) : Self.openHistory(in: appDirectory),
            recordingsDirectory: Recording.recordingsDirectory,
            cancelQueuedRecording: { TranscriptionQueue.shared.cancelRecording($0) },
            stopPlayback: { urls in
                let recorder = AudioRecorder.shared
                if let playingURL = recorder.currentlyPlayingURL,
                   urls.contains(playingURL.standardizedFileURL) {
                    recorder.stopPlaying()
                }
            },
            isPlaying: { url in
                AudioRecorder.shared.currentlyPlayingURL?.standardizedFileURL == url.standardizedFileURL
            }
        )
    }

    /// Only WorkFlow itself takes over the old folders: a build under another
    /// identifier would copy them again, beside a record of its own.
    private static func openHistory(in folder: URL) -> HistoryDatabase {
        Bundle.main.bundleIdentifier == AppIdentity.bundleIdentifier
            ? OldAppFolders.standard.openHistory() : HistoryDatabase(folder: folder)
    }

    convenience init(
        database: DatabaseQueue,
        recordingsDirectory: URL,
        temporaryRecordingsDirectory: URL = AudioRecorder.temporaryRecordingsDirectory,
        cancelQueuedRecording: @escaping (UUID) -> Void,
        stopPlayback: @escaping ([URL]) -> Void,
        isPlaying: @escaping (URL) -> Bool = { _ in false },
        speechDetector: any SpeechDetecting = SileroSpeechDetector.shared,
        beforeCompressionSwap: (@Sendable () async -> Void)? = nil,
        pasteboard: NSPasteboard = .general,
        autoStore: AutoLearnedStore = .shared
    ) throws {
        self.init(
            history: try HistoryDatabase(database),
            recordingsDirectory: recordingsDirectory,
            temporaryRecordingsDirectory: temporaryRecordingsDirectory,
            cancelQueuedRecording: cancelQueuedRecording,
            stopPlayback: stopPlayback,
            isPlaying: isPlaying,
            speechDetector: speechDetector,
            beforeCompressionSwap: beforeCompressionSwap,
            pasteboard: pasteboard,
            autoStore: autoStore
        )
    }

    init(
        history: HistoryDatabase,
        recordingsDirectory: URL,
        temporaryRecordingsDirectory: URL = AudioRecorder.temporaryRecordingsDirectory,
        cancelQueuedRecording: @escaping (UUID) -> Void,
        stopPlayback: @escaping ([URL]) -> Void,
        isPlaying: @escaping (URL) -> Bool = { _ in false },
        speechDetector: any SpeechDetecting = SileroSpeechDetector.shared,
        beforeCompressionSwap: (@Sendable () async -> Void)? = nil,
        pasteboard: NSPasteboard = .general,
        autoStore: AutoLearnedStore = .shared
    ) {
        self.autoStore = autoStore
        self.dbQueue = history
        self.recordingsDirectory = recordingsDirectory.standardizedFileURL
        self.temporaryRecordingsDirectory = temporaryRecordingsDirectory.standardizedFileURL
        self.cancelQueuedRecording = cancelQueuedRecording
        self.stopPlayback = stopPlayback
        self.isPlaying = isPlaying
        self.speechDetector = speechDetector
        self.beforeCompressionSwap = beforeCompressionSwap
        self.pasteboard = pasteboard
        historyProblem = history.problem
    }

    /// Opens History's file again, or first sets it aside and starts a new
    /// one. Returns where the old file is when it was set aside.
    @discardableResult
    func reopenHistory(startingFresh: Bool = false) async -> URL? {
        let database = dbQueue
        let aside = await Task.detached(priority: .userInitiated) { () -> URL? in
            if startingFresh { return database.startFresh() }
            database.tryAgain()
            return nil
        }.value
        historyProblem = database.problem
        if historyProblem == nil {
            NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
        }
        return aside
    }

    nonisolated static func migrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        
        migrator.registerMigration("v1") { db in
            try db.create(table: Recording.databaseTableName, ifNotExists: true) { t in
                t.column("id", .text).primaryKey()
                t.column("timestamp", .datetime).notNull().indexed()
                t.column("fileName", .text).notNull()
                t.column("transcription", .text).notNull().indexed().collate(.nocase)
                t.column("duration", .double).notNull()
            }
        }
        
        migrator.registerMigration("v2_add_status") { db in
            let columns = try db.columns(in: Recording.databaseTableName)
            let columnNames = columns.map { $0.name }
            
            if !columnNames.contains("status") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "status", .text).notNull().defaults(to: "completed")
                }
            }
            if !columnNames.contains("progress") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "progress", .double).notNull().defaults(to: 1.0)
                }
            }
            if !columnNames.contains("sourceFileURL") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "sourceFileURL", .text)
                }
            }
        }

        migrator.registerMigration("v3_add_cleanup_metadata") { db in
            let columnNames = try db.columns(in: Recording.databaseTableName).map(\.name)
            if !columnNames.contains("cleanupSource") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "cleanupSource", .text)
                }
            }
            if !columnNames.contains("cleanupInputTokens") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "cleanupInputTokens", .integer)
                }
            }
            if !columnNames.contains("cleanupOutputTokens") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "cleanupOutputTokens", .integer)
                }
            }
            if !columnNames.contains("cleanupModelID") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "cleanupModelID", .text)
                }
            }
        }

        migrator.registerMigration("v4_add_recording_context") { db in
            let columnNames = try db.columns(in: Recording.databaseTableName).map(\.name)
            if !columnNames.contains("title") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "title", .text)
                }
            }
            if !columnNames.contains("mode") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "mode", .text).notNull().defaults(to: RecordingMode.dictation.rawValue)
                }
            }
            if !columnNames.contains("cleanupRequested") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "cleanupRequested", .boolean).notNull().defaults(to: false)
                }
            }
        }

        migrator.registerMigration("v5_add_target_app") { db in
            let columnNames = try db.columns(in: Recording.databaseTableName).map(\.name)
            if !columnNames.contains("targetBundleID") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "targetBundleID", .text)
                }
            }
        }

        migrator.registerMigration("v6_add_cleanup_efficiency") { db in
            let columnNames = try db.columns(in: Recording.databaseTableName).map(\.name)
            if !columnNames.contains("cleanupMode") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "cleanupMode", .text)
                }
            }
            if !columnNames.contains("rawTokenEstimate") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "rawTokenEstimate", .integer)
                }
            }
            if !columnNames.contains("finalTokenEstimate") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "finalTokenEstimate", .integer)
                }
            }
            if !columnNames.contains("tokenEstimatorID") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "tokenEstimatorID", .text)
                }
            }
        }

        // A prerelease 0.5 build briefly stored a duplicate raw transcript.
        // The efficiency feature needs only counts, so remove that private
        // preview column for anyone who ran the prerelease build.
        migrator.registerMigration("v7_remove_preview_raw_transcription") { db in
            let columnNames = try db.columns(in: Recording.databaseTableName).map(\.name)
            if columnNames.contains("rawTranscription") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.drop(column: "rawTranscription")
                }
            }
        }
        
        migrator.registerMigration("v8_add_custom_cleanup_filter") { db in
            let columnNames = try db.columns(in: Recording.databaseTableName).map(\.name)
            if !columnNames.contains("cleanupFilterName") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "cleanupFilterName", .text)
                }
            }
            if !columnNames.contains("cleanupFilterInstructions") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "cleanupFilterInstructions", .text)
                }
            }
        }

        // New dictations keep their original evidence locally for correction
        // learning. Existing rows are untouched and stay legacy History.
        migrator.registerMigration("v9_add_dictation_sources") { db in
            try db.create(table: DictationSource.databaseTableName, ifNotExists: true) { t in
                t.column("recordingID", .blob)
                    .primaryKey()
                    .references(Recording.databaseTableName, column: "id", onDelete: .cascade)
                t.column("capturedAt", .datetime).notNull()
                t.column("recordingStartedAt", .datetime)
                t.column("recognizerText", .text)
                t.column("cleanupInputText", .text)
                t.column("emittedText", .text)
                t.column("insertedText", .text)
                t.column("disposition", .text).notNull()
                t.column("selectedMode", .text).notNull()
                t.column("filterID", .blob)
                t.column("filterName", .text)
                t.column("filterInstructions", .text)
                t.column("learnedPreferences", .text).notNull().defaults(to: "[]")
                t.column("cleanupSource", .text)
            }
        }

        // A saved filter may write quantities as digits; rows from before
        // that choice existed did not.
        migrator.registerMigration("v10_add_filter_writes_digits") { db in
            if !(try db.columns(in: Recording.databaseTableName).map(\.name).contains("cleanupFilterWritesDigits")) {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "cleanupFilterWritesDigits", .boolean).notNull().defaults(to: false)
                }
            }
            if !(try db.columns(in: DictationSource.databaseTableName).map(\.name).contains("filterWritesDigits")) {
                try db.alter(table: DictationSource.databaseTableName) { t in
                    t.add(column: "filterWritesDigits", .boolean).notNull().defaults(to: false)
                }
            }
        }

        // Speaking-versus-typing needs to know whether a dictation was spoken
        // into WorkFlow and how long its text took to be ready. Only rows that
        // recorded a start time came from a live indicator dictation; others
        // stay unclassified rather than guessed.
        migrator.registerMigration("v11_add_dictation_timing") { db in
            let columnNames = try db.columns(in: DictationSource.databaseTableName).map(\.name)
            if !columnNames.contains("captureOrigin") {
                try db.alter(table: DictationSource.databaseTableName) { t in
                    t.add(column: "captureOrigin", .text)
                }
            }
            if !columnNames.contains("processingSeconds") {
                try db.alter(table: DictationSource.databaseTableName) { t in
                    t.add(column: "processingSeconds", .double)
                }
            }
            try db.execute(
                sql: "UPDATE \(DictationSource.databaseTableName) SET captureOrigin = ? WHERE captureOrigin IS NULL AND recordingStartedAt IS NOT NULL",
                arguments: [CaptureOrigin.live.rawValue]
            )
        }

        // Why each dictation used its filter, and Auto's choices for queued
        // work. Older rows have neither and read as before.
        migrator.registerMigration("v12_add_filter_choice") { db in
            let recordingColumns = try db.columns(in: Recording.databaseTableName).map(\.name)
            try db.alter(table: Recording.databaseTableName) { t in
                if !recordingColumns.contains("cleanupFilterReason") { t.add(column: "cleanupFilterReason", .text) }
                if !recordingColumns.contains("cleanupFilterAuto") { t.add(column: "cleanupFilterAuto", .text) }
            }
            if !(try db.columns(in: DictationSource.databaseTableName).map(\.name).contains("filterReason")) {
                try db.alter(table: DictationSource.databaseTableName) { t in
                    t.add(column: "filterReason", .text)
                }
            }
        }

        // Active speech is measured once for each new live dictation. Older
        // rows keep no value: they stay unknown and are never backfilled.
        migrator.registerMigration("v13_add_speech_activity") { db in
            let columnNames = try db.columns(in: DictationSource.databaseTableName).map(\.name)
            try db.alter(table: DictationSource.databaseTableName) { t in
                if !columnNames.contains("speechActivity") { t.add(column: "speechActivity", .text) }
                if !columnNames.contains("activeSpeechSeconds") { t.add(column: "activeSpeechSeconds", .double) }
                if !columnNames.contains("speechDetector") { t.add(column: "speechDetector", .text) }
            }
        }

        // Math digits chosen by Auto, kept so Regenerate writes the same
        // quantities. Older rows never had it.
        migrator.registerMigration("v14_add_filter_every_quantity_digits") { db in
            if !(try db.columns(in: Recording.databaseTableName).map(\.name).contains("cleanupFilterEveryQuantityAsDigits")) {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "cleanupFilterEveryQuantityAsDigits", .boolean).notNull().defaults(to: false)
                }
            }
        }

        // How each dictation's cleanup ended, as JSON counts and a reason;
        // older rows have none.
        migrator.registerMigration("v15_add_cleanup_disposition") { db in
            if !(try db.columns(in: Recording.databaseTableName).map(\.name).contains("cleanupDisposition")) {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "cleanupDisposition", .text)
                }
            }
        }

        // The filter picked in Regenerate With; older rows never kept it.
        migrator.registerMigration("v16_add_picked_filter") { db in
            if !(try db.columns(in: Recording.databaseTableName).map(\.name).contains("cleanupFilterPicked")) {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "cleanupFilterPicked", .text)
                }
            }
        }

        // What the filter that last wrote a row had learned, as a JSON list;
        // older rows never kept it.
        migrator.registerMigration("v17_add_cleanup_learned") { db in
            if !(try db.columns(in: Recording.databaseTableName).map(\.name).contains("cleanupLearned")) {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "cleanupLearned", .text)
                }
            }
        }

        // The Regenerate a row waits for, as JSON; empty on every settled row.
        migrator.registerMigration("v18_add_regeneration_request") { db in
            if !(try db.columns(in: Recording.databaseTableName).map(\.name).contains("regeneration")) {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "regeneration", .text)
                }
            }
        }

        // Search looks for text anywhere in a transcript, which an index
        // cannot serve, so this one only kept a second copy of every text.
        migrator.registerMigration("v19_drop_transcription_index") { db in
            try db.execute(sql: "DROP INDEX IF EXISTS recordings_on_transcription")
        }

        // The passage a person left after retyping a pasted dictation.
        migrator.registerMigration("v20_add_kept_text") { db in
            if !(try db.columns(in: DictationSource.databaseTableName).map(\.name).contains("keptText")) {
                try db.alter(table: DictationSource.databaseTableName) { t in
                    t.add(column: "keptText", .text)
                }
            }
        }

        // The text before the fixes WorkFlow learned from kept text, so it
        // can learn again from what it would have pasted.
        migrator.registerMigration("v21_add_text_before_learned_fixes") { db in
            if !(try db.columns(in: DictationSource.databaseTableName).map(\.name).contains("textBeforeLearnedFixes")) {
                try db.alter(table: DictationSource.databaseTableName) { t in
                    t.add(column: "textBeforeLearnedFixes", .text)
                }
            }
        }

        // Where a dictation went, as Auto read it, for Regenerate With to teach Auto.
        migrator.registerMigration("v22_add_auto_context") { db in
            if !(try db.columns(in: DictationSource.databaseTableName).map(\.name).contains("autoContext")) {
                try db.alter(table: DictationSource.databaseTableName) { t in
                    t.add(column: "autoContext", .text)
                }
            }
        }

        return migrator
    }

    /// Attaches what History shows from each row's evidence: its
    /// speaking-versus-typing eligibility and where its audio came from.
    private nonisolated static func attachEvidence(_ recordings: [Recording], db: Database) throws -> [Recording] {
        guard !recordings.isEmpty else { return recordings }
        let sources = try DictationSource.filter(keys: recordings.map(\.id)).fetchAll(db)
        let sourcesByID = Dictionary(sources.map { ($0.recordingID, $0) }, uniquingKeysWith: { first, _ in first })
        return recordings.map { recording in
            var recording = recording
            let source = sourcesByID[recording.id]
            recording.speaking = SpeakingEfficiency.classify(recording, source: source)
            recording.captureOrigin = source?.captureOrigin
            return recording
        }
    }
    
    /// Every audio path History still points to outside its own folder:
    /// queued sources, failed queue items, and audio kept after a failed move.
    /// Throws while History is out, since only its own rows can say.
    nonisolated func referencedAudioPaths() async throws -> Set<String> {
        guard dbQueue.problem == nil else { throw CocoaError(.fileReadUnknown) }
        return try await dbQueue.read { db in
            let paths = try String.fetchAll(
                db,
                Recording.select(Recording.Columns.sourceFileURL).filter(Recording.Columns.sourceFileURL != nil)
            )
            return Set(paths.filter { !$0.isEmpty }.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        }
    }

    nonisolated func fetchRecordings(limit: Int, offset: Int) async throws -> [Recording] {
        try await fetchRecordings(limit: limit, offset: offset, mode: nil)
    }

    /// One page of History, newest first; only recordings of `mode` when given.
    nonisolated func fetchRecordings(limit: Int, offset: Int, mode: RecordingMode?) async throws -> [Recording] {
        try await dbQueue.read { db in
            try Self.attachEvidence(
                Self.filtered(Recording.all(), mode: mode)
                    .order(Recording.Columns.timestamp.desc)
                    .limit(limit, offset: offset)
                    .fetchAll(db),
                db: db
            )
        }
    }

    /// How many recordings History holds; only those of `mode` when given.
    nonisolated func recordingCount(mode: RecordingMode? = nil) async throws -> Int {
        try await dbQueue.read { db in
            try Self.filtered(Recording.all(), mode: mode).fetchCount(db)
        }
    }

    private nonisolated static func filtered(_ request: QueryInterfaceRequest<Recording>, mode: RecordingMode?) -> QueryInterfaceRequest<Recording> {
        guard let mode else { return request }
        return request.filter(Recording.Columns.mode == mode.rawValue)
    }

    /// The filter that wrote a dictation: a saved filter by its id, with
    /// the name it has now for rows saved before History kept the id, or a
    /// built-in by its mode.
    enum FilterUse: Hashable {
        case builtIn(CleanupMode)
        case custom(id: UUID, name: String)
    }

    /// The newest dictations a filter wrote last, newest first. Rows that
    /// keep the saved filter's id match by id, so a rename keeps them and a
    /// new filter reusing a deleted one's name starts empty; older rows match
    /// by name. A failed row, one written with cleanup off, or a short one
    /// that skipped cleanup names a filter that has not written it.
    nonisolated func recentDictations(by filter: FilterUse, limit: Int) async throws -> [Recording] {
        try await dbQueue.read { db in
            try Self.written(by: filter, Recording.filter(Recording.Columns.mode == RecordingMode.dictation.rawValue))
                .filter(Recording.Columns.status == RecordingStatus.completed.rawValue)
                // The IS NULL keeps older rows, which have no source.
                .filter(
                    sql: "(cleanupSource IS NULL OR cleanupSource NOT IN (?, ?))",
                    arguments: [TranscriptCleanupOutcome.Source.disabled.rawValue,
                                TranscriptCleanupOutcome.Source.shortSkipped.rawValue]
                )
                .order(Recording.Columns.timestamp.desc)
                .limit(limit)
                .fetchAll(db)
        }
    }

    private nonisolated static func written(by filter: FilterUse, _ request: QueryInterfaceRequest<Recording>) -> QueryInterfaceRequest<Recording> {
        switch filter {
        case .builtIn(let mode):
            return request.filter(Recording.Columns.cleanupMode == mode.rawValue)
                .filter(Recording.Columns.cleanupFilterName == nil || Recording.Columns.cleanupFilterName == "")
        case .custom(let id, let name):
            // The evidence keeps the first filter's id, which counts only
            // while the row still has that filter's name.
            return request.filter(sql: """
                CASE WHEN cleanupFilterPicked IS NOT NULL THEN cleanupFilterPicked = ?
                ELSE COALESCE(
                    (SELECT filterID = ? FROM \(DictationSource.databaseTableName)
                     WHERE recordingID = recordings.id AND filterName = cleanupFilterName),
                    cleanupFilterName = ?)
                END
                """, arguments: [CleanupFilterSelection.custom(id).tag, id, name])
        }
    }

    /// This month's usage, as Settings shows it and the monthly stop counts it.
    nonisolated func usageThisMonth() async -> BedrockUsageSummary {
        let monthStart = BedrockBudgetStatus.currentMonthStart()
        let cleanupStart = UserDefaults.standard.object(forKey: ProviderUsageStore.cleanupStartKey) as? Date ?? .distantFuture
        var summary = BedrockUsageSummary()
        // Only in the month of the update does History hold tokens the count lacks.
        if cleanupStart > monthStart {
            summary = (try? await bedrockUsage(since: monthStart, tokensBefore: cleanupStart)) ?? summary
        }
        summary.add(ProviderUsageStore.usage(since: monthStart))
        return summary
    }

    /// History's dictations since the date, with the tokens and cost of those
    /// from before `cutoff`.
    nonisolated func bedrockUsage(since startDate: Date, tokensBefore cutoff: Date = .distantFuture) async throws -> BedrockUsageSummary {
        let recentRecordings = try await dbQueue.read { db in
            try CleanupUsageColumns.request(since: startDate).fetchAll(db)
        }

        return recentRecordings.reduce(into: BedrockUsageSummary()) { summary, recording in
            // A short dictation skipped AI cleanup: it sent nothing.
            guard let source = recording.cleanupSource, source != .disabled, source != .shortSkipped else { return }
            let provider = CleanupProviderID(rawValue: source.rawValue)
            if provider == nil { summary.fallbackDictations += 1 } else { summary.cleanedDictations += 1 }
            if provider == .ollama { summary.localCleanedDictations += 1 }
            guard source != .budgetLimited, recording.timestamp < cutoff else { return }
            var usage = ProviderUsageStore.MonthUsage()
            // A fallback row names no provider. Before 10 December 2026 it kept
            // the model and tokens of its cleaned parts, enough for their price.
            usage.add(
                provider ?? .bedrock, modelID: recording.cleanupModelID ?? "",
                inputTokens: recording.cleanupInputTokens, outputTokens: recording.cleanupOutputTokens
            )
            if provider == nil { usage.unpricedRequests = 0 }
            summary.add(usage)
        }
    }

    /// Speaking-versus-typing totals for History rows saved since the date.
    /// Each row is counted once and every excluded row is counted by reason.
    nonisolated func speakingSummary(since startDate: Date) async throws -> SpeakingSummary {
        try await dbQueue.read { db in
            SpeakingEfficiency.summarize(
                try SpeakingColumns.request(since: startDate).fetchAll(db).map(SpeakingEfficiency.classify)
            )
        }
    }

    func getPendingRecordings() -> [Recording] {
        do {
            return try dbQueue.read { db in
                try Recording
                    .filter([RecordingStatus.pending.rawValue, RecordingStatus.converting.rawValue, RecordingStatus.transcribing.rawValue].contains(Recording.Columns.status))
                    .order(Recording.Columns.timestamp.asc)
                    .fetchAll(db)
            }
        } catch {
            print("Failed to get pending recordings.")
            return []
        }
    }

    /// The oldest row waiting for the queue, leaving out `skipped`.
    func getNextPendingRecording(excluding skipped: Set<UUID> = []) -> Recording? {
        do {
            return try dbQueue.read { db in
                try Recording
                    .filter([RecordingStatus.pending.rawValue, RecordingStatus.converting.rawValue, RecordingStatus.transcribing.rawValue].contains(Recording.Columns.status))
                    .filter(!skipped.contains(Recording.Columns.id))
                    .order(Recording.Columns.timestamp.asc)
                    .limit(1)
                    .fetchOne(db)
            }
        } catch {
            print("Failed to get the next pending recording.")
            return nil
        }
    }

    static let recordingsDidUpdateNotification = Notification.Name("RecordingStore.recordingsDidUpdate")

    func addRecording(_ recording: Recording) {
        Task {
            do {
                try await insertRecording(recording)
                await MainActor.run {
                    NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
                }
            } catch {
                print("Failed to add recording.")
            }
        }
    }
    
    func addRecordingSync(_ recording: Recording) async throws {
        try await insertRecording(recording)
        await MainActor.run {
            NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
        }
    }
    
    private nonisolated func insertRecording(_ recording: Recording, source: DictationSource? = nil) async throws {
        try await dbQueue.write { db in
            try recording.insert(db)
            try source?.insert(db)
        }
    }

    /// Keeps a dictation the recognizer failed on as a failed row with its
    /// audio, the way the queue keeps its failures, so Regenerate can retry
    /// it. `keepAudio` moves the audio into History and returns where it is
    /// left. If History refuses the row, the audio goes back to `tempURL` for
    /// a later launch and `saveFailure` says so. Returns whether History
    /// saved the row.
    ///
    /// A recording recovered at launch passes its file's date as `timestamp`.
    func addFailedDictation(
        audioAt tempURL: URL,
        error: Error,
        duration: TimeInterval,
        timestamp: Date = Date(),
        selectedFilter: CleanupFilterSnapshot,
        selectedReason: FilterChoiceReason? = .manual,
        autoConfig: FilterAutoConfig? = nil,
        cleanupRequested: Bool,
        targetBundleID: String?,
        recordingStartedAt: Date?,
        keepAudio: (URL, URL) -> URL?
    ) async -> Bool {
        let filter = cleanupRequested ? selectedFilter : nil
        let id = UUID()
        var recording = Recording(
            id: id,
            timestamp: timestamp,
            fileName: AudioRecorder.recordingFileName(id: id),
            transcription: TranscriptionQueue.failedTranscriptionText(error),
            duration: duration,
            status: .failed,
            progress: 0,
            sourceFileURL: nil,
            cleanupRequested: cleanupRequested,
            targetBundleID: targetBundleID,
            cleanupMode: filter?.mode,
            cleanupFilterName: filter?.customName,
            cleanupFilterInstructions: filter?.customInstructions,
            cleanupFilterWritesDigits: filter?.customWritesDigits ?? false,
            // Under Auto, Regenerate chooses from the words with the choices
            // captured now, not with later edits.
            cleanupFilterReason: filter == nil || autoConfig != nil ? nil : selectedReason ?? .manual,
            cleanupFilterAuto: cleanupRequested ? autoConfig : nil
        )
        let audioURL = keepAudio(tempURL, recording.url)
        if audioURL != recording.url {
            recording.sourceFileURL = audioURL?.path
        }
        do {
            try await addRecordingSync(
                recording,
                source: DictationSource(
                    recordingID: id,
                    recordingStartedAt: recordingStartedAt,
                    disposition: .pending,
                    filter: selectedFilter,
                    captureOrigin: .live,
                    speechActivity: .measuring
                )
            )
            // Its audio is settled, so Regenerate later keeps this figure.
            measureSpeechActivityInBackground(for: id)
            return true
        } catch {
            print("Failed to save the failed dictation to History.")
            leaveOutOfHistory(audioURL, recordedAt: tempURL)
            return false
        }
    }

    /// Saves a finished dictation with its original evidence in one
    /// transaction, then measures its active speech in the background when
    /// the evidence asks. `audioURL` is where its audio is now, `tempURL`
    /// where it was recorded. If History refuses it, the audio goes back
    /// there, the text goes on the clipboard and `saveFailure` says so.
    /// Returns whether History saved it.
    func saveDictation(
        _ recording: Recording,
        source: DictationSource,
        audioAt audioURL: URL?,
        recordedAt tempURL: URL,
        clipboard: @autoclosure () -> ClipboardPayload
    ) async -> Bool {
        do {
            try await addRecordingSync(recording, source: source)
        } catch {
            print("Failed to save a dictation to History.")
            putBack(audioURL, at: tempURL)
            reportUnsaved("History couldn’t save a dictation. Its text is on the clipboard. Its audio is kept, and \(AppIdentity.productName) tries again the next time it opens.", text: clipboard(), audio: tempURL)
            return false
        }
        if source.speechActivity == .measuring {
            measureSpeechActivityInBackground(for: recording.id)
        }
        return true
    }

    /// Leaves a recording without a row to the next launch, and says so. The
    /// words are also true of a dictation whose text History refused at an
    /// earlier launch: the file does not hold it.
    func leaveOutOfHistory(_ audioURL: URL?, recordedAt tempURL: URL) {
        putBack(audioURL, at: tempURL)
        reportUnsaved("A recording has no transcript, and \(AppIdentity.productName) couldn’t add it to History. Its audio is kept, and \(AppIdentity.productName) tries again the next time it opens.", audio: tempURL)
    }

    /// Returns audio no row owns to where it was recorded, the only place
    /// launch recovery looks for it, and leaves it to the next launch.
    private func putBack(_ audioURL: URL?, at tempURL: URL) {
        if let audioURL, audioURL != tempURL {
            try? FileManager.default.moveItem(at: audioURL, to: tempURL)
        }
        refusedRecordings.insert(tempURL.standardizedFileURL.path)
    }

    /// Says History could not save something, and puts its finished text, if
    /// it has any, on the clipboard. `audio` is a recording left without a row.
    func reportUnsaved(_ message: String, text: ClipboardPayload? = nil, audio: URL? = nil) {
        if let text { ClipboardUtil.keepOnClipboard(text, pasteboard: pasteboard) }
        saveFailure = SaveFailure(
            message: message,
            hasText: text != nil || saveFailure?.hasText == true,
            earlier: saveFailure.map { $0.earlier + 1 } ?? 0,
            audio: (saveFailure?.audio ?? []) + [audio].compactMap { $0 }
        )
    }

    func addRecordingSync(_ recording: Recording, source: DictationSource) async throws {
        try await insertRecording(recording, source: source)
        await MainActor.run {
            NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
        }
    }

    /// Measures a saved live dictation's active speech once, from its audio
    /// in History, and stores the result on its evidence. Rows that are not
    /// waiting for a measurement, including every row from before WorkFlow
    /// measured it and every row already measured, are left alone, so
    /// Regenerate never changes the figure and History is never backfilled.
    /// The audio and transcript are only read.
    nonisolated func measureSpeechActivity(for id: UUID) async {
        let audioURL: URL?
        do {
            let target = try await dbQueue.read { db -> Recording? in
                guard let source = try DictationSource.fetchOne(db, key: id),
                      source.speechActivity == .measuring,
                      let recording = try Recording.fetchOne(db, key: id),
                      !recording.isPending else { return nil }
                return recording
            }
            guard let target else { return }
            audioURL = target.playableAudioURL
        } catch {
            print("Failed to read the dictation to measure.")
            return
        }
        let measurement: SpeechActivityMeasurement
        if let audioURL {
            measurement = await SpeechActivity.measure(audioURL, with: speechDetector)
        } else {
            measurement = .unavailable(speechDetector.detectorID)
        }
        do {
            // Only the three measurement columns of a row still waiting, so a
            // regeneration that finished meanwhile keeps all of its evidence.
            let changed = try await dbQueue.write { db in
                try DictationSource
                    .filter(key: id)
                    .filter(DictationSource.Columns.speechActivity == SpeechActivityStatus.measuring.rawValue)
                    .updateAll(db, [
                        DictationSource.Columns.speechActivity.set(to: measurement.status.rawValue),
                        DictationSource.Columns.activeSpeechSeconds.set(to: measurement.activeSeconds),
                        DictationSource.Columns.speechDetector.set(to: measurement.detectorID),
                    ])
            }
            guard changed > 0 else { return }
            await MainActor.run {
                NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
            }
        } catch {
            print("Failed to save the dictation's active speech.")
        }
    }

    /// Measures at low priority, off the caller's path.
    nonisolated func measureSpeechActivityInBackground(for id: UUID) {
        Task.detached(priority: .utility) { [self] in
            await measureSpeechActivity(for: id)
        }
    }

    /// Finishes measurements the app quit before saving. Only rows this
    /// feature marked as measuring are read; History is not scanned.
    nonisolated func measureInterruptedSpeechActivity() async {
        let ids: [UUID]
        do {
            ids = try await dbQueue.read { db in
                try UUID.fetchAll(
                    db,
                    DictationSource
                        .select(Column("recordingID"))
                        .filter(DictationSource.Columns.speechActivity == SpeechActivityStatus.measuring.rawValue)
                )
            }
        } catch {
            return
        }
        for id in ids {
            await measureSpeechActivity(for: id)
        }
    }

    /// Fills a queued dictation's evidence when its first transcription
    /// finishes. A regeneration never replaces the original evidence.
    nonisolated func completeDictationSource(
        _ id: UUID,
        recognizerText: String,
        cleanup: TranscriptCleanupOutcome
    ) async {
        do {
            try await dbQueue.write { db in
                guard var source = try DictationSource.fetchOne(db, key: id),
                      source.recognizerText == nil else { return }
                let stored = source
                source.recognizerText = recognizerText
                source.cleanupInputText = cleanup.cleanupInput == recognizerText ? nil : cleanup.cleanupInput
                source.emittedText = cleanup.text
                source.cleanupSource = cleanup.source
                source.disposition = .notInserted
                // Auto chose from the words just transcribed; the evidence
                // names the filter actually used and why.
                if let reason = cleanup.filterReason, reason.isAutomatic, let filter = cleanup.selectedFilter {
                    source.setFilter(filter, reason: reason)
                }
                try source.updateChanges(db, from: stored)
            }
        } catch {
            print("Failed to save dictation evidence.")
        }
    }

    enum RegenerationClaim {
        case claimed
        /// The row is already waiting or being transcribed.
        case busy
        /// No audio is left; the row was not touched.
        case noAudio(Recording)
        /// The row was deleted.
        case missing
    }

    /// Claims a row for Regenerate: in one main-actor turn and one
    /// transaction, finds its audio from the committed row, then marks it
    /// pending with that audio as its source. Compression repoints audio
    /// only in another main-actor turn and only on a settled row, so the
    /// claimed file is not removed after this, and a worker never sees the
    /// row pending with an older source.
    func claimForRegeneration(_ id: UUID, pick: RegenerationRequest.Pick?) throws -> RegenerationClaim {
        var request: RegenerationRequest?
        var audioPath: String?
        let claim = try dbQueue.write { db -> RegenerationClaim in
            guard let row = try Recording.fetchOne(db, key: id) else { return .missing }
            guard !row.isPending else { return .busy }
            guard let audio = TranscriptionQueue.existingAudio(of: row) else {
                return .noAudio(try Self.attachEvidence([row], db: db).first ?? row)
            }
            let claimed = RegenerationRequest(pick: pick, keepsText: row.status == .completed)
            try Recording.filter(Recording.Columns.id == id).updateAll(db, [
                Recording.Columns.progress.set(to: 0),
                Recording.Columns.status.set(to: RecordingStatus.pending.rawValue),
                Recording.Columns.sourceFileURL.set(to: audio.path),
                Recording.Columns.regeneration.set(to: Self.encoded(claimed))
            ])
            request = claimed
            audioPath = audio.path
            return .claimed
        }
        guard case .claimed = claim else { return claim }
        applyLocalProgressUpdate(id, progress: 0, status: .pending, isRegeneration: true)
        if let index = recordings.firstIndex(where: { $0.id == id }) {
            recordings[index].regeneration = request
            recordings[index].sourceFileURL = audioPath
        }
        return claim
    }

    /// The row as History last committed it.
    nonisolated func recording(_ id: UUID) async throws -> Recording? {
        try await dbQueue.read { db in
            try Recording.fetchOne(db, key: id)
        }
    }

    /// Keeps the passage the person left in the box a dictation was pasted
    /// into on that dictation's evidence, which is deleted with its row.
    /// Returns whether a row took it: one deleted meanwhile takes nothing.
    @discardableResult
    nonisolated func saveKeptText(_ text: String, for id: UUID) async -> Bool {
        do {
            return try await dbQueue.write { db in
                try DictationSource
                    .filter(DictationSource.Columns.recordingID == id)
                    .updateAll(db, DictationSource.Columns.keptText.set(to: text)) > 0
            }
        } catch {
            print("Failed to keep the retyped text of a dictation.")
            return false
        }
    }

    /// The newest dictations with a kept passage, oldest first, for learning
    /// small fixes. Only rows that have one are read.
    nonisolated func keptDictations(limit: Int) async -> [DictationSource] {
        do {
            return try await dbQueue.read { db in
                try DictationSource
                    .filter(DictationSource.Columns.keptText != nil)
                    .order(DictationSource.Columns.capturedAt.desc)
                    .limit(limit)
                    .fetchAll(db)
                    .reversed()
            }
        } catch {
            print("Failed to read kept dictations.")
            return []
        }
    }

    nonisolated func dictationSource(for id: UUID) async throws -> DictationSource? {
        try await dbQueue.read { db in
            try DictationSource.fetchOne(db, key: id)
        }
    }

    /// How many of the newest completed dictations a finished document is compared with.
    nonisolated static let learningCandidateLimit = 5_000

    /// Completed dictations, newest first, with their original evidence when
    /// it exists, read off the main actor. Meetings are excluded: they are
    /// never inserted into a document.
    nonisolated func learningCandidates(limit: Int = RecordingStore.learningCandidateLimit) async throws -> [CorrectionCandidate] {
        try await dbQueue.read { db in
            try LearningColumns.request(limit: limit).fetchAll(db).compactMap(CorrectionCandidate.init)
        }
    }

    /// Which of these History rows still exist; reads ids only.
    nonisolated func existingRecordingIDs(_ ids: [UUID]) async throws -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        return try await dbQueue.read { db in
            try Recording.filter(keys: ids).select(Recording.Columns.id, as: UUID.self).fetchSet(db)
        }
    }
    
    static let recordingProgressDidUpdateNotification = Notification.Name("RecordingStore.recordingProgressDidUpdate")
    
    /// Updates the in-memory copy and notifies observers without touching the database.
    private func applyLocalProgressUpdate(
        _ id: UUID,
        transcription: String? = nil,
        progress: Float,
        status: RecordingStatus,
        isRegeneration: Bool? = nil,
        cleanup: TranscriptCleanupOutcome? = nil
    ) {
        if let index = recordings.firstIndex(where: { $0.id == id }) {
            var updated = recordings[index]
            if let transcription = transcription {
                updated.transcription = transcription
            }
            updated.progress = progress
            updated.status = status
            if let isRegeneration = isRegeneration {
                updated.isRegeneration = isRegeneration
            }
            if let cleanup = cleanup {
                if updated.keepsFilter(after: cleanup) {
                    updated.cleanupRequested = true
                } else {
                    updated.cleanupRequested = cleanup.source != .disabled
                    updated.cleanupFilterPicked = updated.regeneration?.pick?.tag ?? updated.cleanupFilterPicked
                    updated.cleanupMode = cleanup.cleanupMode
                    updated.cleanupFilterName = cleanup.customFilterName
                    updated.cleanupFilterInstructions = cleanup.customFilterInstructions
                    updated.cleanupFilterWritesDigits = cleanup.customFilterWritesDigits
                    updated.cleanupFilterEveryQuantityAsDigits = cleanup.everyQuantityAsDigits
                    if let reason = cleanup.filterReason {
                        updated.cleanupFilterReason = reason
                        updated.cleanupFilterAuto = nil
                    }
                }
                updated.cleanupSource = cleanup.source
                updated.cleanupInputTokens = cleanup.inputTokens
                updated.cleanupOutputTokens = cleanup.outputTokens
                updated.cleanupModelID = cleanup.modelID
                updated.cleanupLearned = cleanup.learnedInstructions
                updated.rawTokenEstimate = cleanup.rawTokenEstimate
                updated.finalTokenEstimate = cleanup.finalTokenEstimate
                updated.tokenEstimatorID = cleanup.tokenEstimatorID
                updated.cleanupDisposition = cleanup.disposition
                updated.regeneration = nil
            }
            recordings[index] = updated
        }
        
        var userInfo: [String: Any] = [
            "id": id,
            "progress": progress,
            "status": status
        ]
        if let transcription = transcription {
            userInfo["transcription"] = transcription
        }
        if let isRegeneration = isRegeneration {
            userInfo["isRegeneration"] = isRegeneration
        }
        
        NotificationCenter.default.post(name: Self.recordingProgressDidUpdateNotification, object: nil, userInfo: userInfo)
    }
    
    /// Progress ticks are ephemeral UI state: persisting each one caused up to
    /// ~100 SQLite transactions per transcription. Status transitions are still
    /// persisted by the explicit update methods.
    func updateRecordingProgressTransient(_ id: UUID, progress: Float, status: RecordingStatus) {
        applyLocalProgressUpdate(id, progress: progress, status: status)
    }
    
    /// The row unless it already has its transcript: another WorkFlow may
    /// finish it first, and what is finished is never replaced by progress
    /// or a failure. Regenerate marks a finished row pending before it starts.
    private nonisolated static func unfinished(_ id: UUID) -> QueryInterfaceRequest<Recording> {
        Recording
            .filter(Recording.Columns.id == id)
            .filter(Recording.Columns.status != RecordingStatus.completed.rawValue || Recording.Columns.transcription == "")
    }

    func updateRecordingProgressOnlySync(_ id: UUID, transcription: String, progress: Float, status: RecordingStatus, isRegeneration: Bool? = nil) async {
        do {
            let changed = try await dbQueue.write { db -> Int in
                try Self.unfinished(id)
                    .updateAll(db, [
                        Recording.Columns.transcription.set(to: transcription),
                        Recording.Columns.progress.set(to: progress),
                        Recording.Columns.status.set(to: status.rawValue)
                    ])
            }
            guard changed > 0 else { return }
            applyLocalProgressUpdate(id, transcription: transcription, progress: progress, status: status, isRegeneration: isRegeneration)
        } catch {
            print("Failed to update recording progress.")
        }
    }

    /// Writes a looked-up name into one finished dictation. Its original
    /// evidence keeps what was heard and pasted. A row being regenerated is
    /// left alone, since its text is about to be replaced.
    func correctName(_ entry: VocabularyEntry, in id: UUID) async {
        do {
            let corrected = try await dbQueue.write { db -> String? in
                guard let row = try Recording.filter(Recording.Columns.id == id).fetchOne(db),
                      row.status == .completed else { return nil }
                let text = VocabularyRewriter.apply(row.transcription, entries: [entry])
                guard text != row.transcription else { return nil }
                try Recording.filter(Recording.Columns.id == id)
                    .updateAll(db, [Recording.Columns.transcription.set(to: text)])
                return text
            }
            guard let corrected else { return }
            applyLocalProgressUpdate(id, transcription: corrected, progress: 1, status: .completed)
            NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
        } catch {
            print("Failed to correct a name in History.")
        }
    }

    /// Returns false when History refused the finished text.
    @discardableResult
    func completeRecording(_ id: UUID, transcription: String, cleanup: TranscriptCleanupOutcome) async -> Bool {
        do {
            try await dbQueue.write { db in
                guard let row = try Recording.fetchOne(db, key: id) else { return }
                let filter: [ColumnAssignment] = if row.keepsFilter(after: cleanup) {
                    [Recording.Columns.cleanupRequested.set(to: true)]
                } else {
                    [
                        Recording.Columns.cleanupRequested.set(to: cleanup.source != .disabled),
                        Recording.Columns.cleanupFilterPicked.set(to: row.regeneration?.pick?.tag ?? row.cleanupFilterPicked),
                        Recording.Columns.cleanupMode.set(to: cleanup.cleanupMode?.rawValue),
                        Recording.Columns.cleanupFilterName.set(to: cleanup.customFilterName),
                        Recording.Columns.cleanupFilterInstructions.set(to: cleanup.customFilterInstructions),
                        Recording.Columns.cleanupFilterWritesDigits.set(to: cleanup.customFilterWritesDigits),
                        Recording.Columns.cleanupFilterEveryQuantityAsDigits.set(to: cleanup.everyQuantityAsDigits),
                        Recording.Columns.cleanupFilterReason.set(to: cleanup.filterReason.flatMap(Self.encoded)),
                        Recording.Columns.cleanupFilterAuto.set(to: nil)
                    ]
                }
                try Recording
                    .filter(Recording.Columns.id == id)
                    .updateAll(db, filter + [
                        Recording.Columns.transcription.set(to: transcription),
                        Recording.Columns.progress.set(to: 1.0),
                        Recording.Columns.status.set(to: RecordingStatus.completed.rawValue),
                        Recording.Columns.cleanupSource.set(to: cleanup.source.rawValue),
                        Recording.Columns.cleanupInputTokens.set(to: cleanup.inputTokens),
                        Recording.Columns.cleanupOutputTokens.set(to: cleanup.outputTokens),
                        Recording.Columns.cleanupModelID.set(to: cleanup.modelID),
                        Recording.Columns.cleanupLearned.set(to: cleanup.learnedInstructions.flatMap(Self.encoded)),
                        Recording.Columns.rawTokenEstimate.set(to: cleanup.rawTokenEstimate),
                        Recording.Columns.finalTokenEstimate.set(to: cleanup.finalTokenEstimate),
                        Recording.Columns.tokenEstimatorID.set(to: cleanup.tokenEstimatorID),
                        Recording.Columns.cleanupDisposition.set(to: cleanup.disposition.flatMap(Self.encoded)),
                        Recording.Columns.regeneration.set(to: nil)
                    ])
            }
            applyLocalProgressUpdate(
                id,
                transcription: transcription,
                progress: 1,
                status: .completed,
                isRegeneration: false,
                cleanup: cleanup
            )
            NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
            return true
        } catch {
            print("Failed to complete recording.")
            return false
        }
    }

    private nonisolated static func encoded(_ value: some Encodable) -> String? {
        (try? JSONEncoder().encode(value)).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Ends a row whose transcription or cleanup failed. A row regenerated from a
    /// finished one goes back to how it was, and is returned. A row another
    /// WorkFlow finished meanwhile is left alone. Any other row becomes a
    /// failed one that says `message`. Throws when History refuses the change.
    func failRecording(_ id: UUID, message: String) async throws -> Recording? {
        let row = try await dbQueue.write { db -> Recording? in
            guard var row = try Self.unfinished(id).fetchOne(db) else { return nil }
            if row.regeneration?.keepsText == true {
                row.status = .completed
                row.progress = 1
            } else {
                row.transcription = message
                row.status = .failed
                row.progress = 0
            }
            try Recording.filter(Recording.Columns.id == id).updateAll(db, [
                Recording.Columns.transcription.set(to: row.transcription),
                Recording.Columns.progress.set(to: row.progress),
                Recording.Columns.status.set(to: row.status.rawValue),
                Recording.Columns.regeneration.set(to: nil)
            ])
            row.regeneration = nil
            return try Self.attachEvidence([row], db: db).first
        }
        guard let row else { return nil }
        applyLocalProgressUpdate(
            id, transcription: row.transcription, progress: row.progress, status: row.status, isRegeneration: false
        )
        if let index = recordings.firstIndex(where: { $0.id == id }) {
            recordings[index].regeneration = nil
        }
        NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
        return row.status == .completed ? row : nil
    }

    /// Points a row at other audio, usually History's own copy. The path this
    /// replaces is the only place an unfinished import's file name is kept,
    /// so the same write moves the name to `title`.
    nonisolated func updateSourceFileURL(_ id: UUID, sourceURL: String) async throws {
        try await dbQueue.write { db in
            let request = Recording.filter(Recording.Columns.id == id)
            guard let row = try Self.attachEvidence(request.fetchAll(db), db: db).first,
                  row.sourceFileURL != sourceURL else { return }
            try request.updateAll(db, [
                Recording.Columns.title.set(to: row.title ?? row.sourceFileName),
                Recording.Columns.sourceFileURL.set(to: sourceURL)
            ])
        }
    }

    func updateRecordingStatusOnly(_ id: UUID, progress: Float, status: RecordingStatus, isRegeneration: Bool? = nil) async {
        do {
            let changed = try await dbQueue.write { db -> Int in
                try Self.unfinished(id)
                    .updateAll(db, [
                        Recording.Columns.progress.set(to: progress),
                        Recording.Columns.status.set(to: status.rawValue)
                    ])
            }
            guard changed > 0 else { return }
            applyLocalProgressUpdate(id, progress: progress, status: status, isRegeneration: isRegeneration)
        } catch {
            print("Failed to update recording status.")
        }
    }

    func deleteRecording(_ recording: Recording) {
        Task {
            do {
                try await deleteRecordingSync(recording)
            } catch {
                print("Failed to delete recording.")
            }
        }
    }

    func deleteRecordingSync(_ recording: Recording) async throws {
        let deleted = try await dbQueue.write { db in
            let request = Recording.filter(Recording.Columns.id == recording.id)
            let deleted = try request.fetchAll(db)
            _ = try request.deleteAll(db)
            return deleted
        }
        await finishDeleting(deleted)
    }

    func deleteAllRecordings() {
        Task {
            do {
                try await deleteAllRecordingsSync()
            } catch {
                print("Failed to delete all recordings.")
            }
        }
    }

    /// Deletes every recording and the names looked up from them.
    func deleteAllRecordingsSync(lookups: NameLookupLog = NameLookupLog()) async throws {
        let deleted = try await deleteRecordingsFromDB(olderThan: nil)
        lookups.deleteNames()
        await finishDeleting(deleted)
        autoStore.removeAllDictations()
        await deleteOtherHistories()
    }

    /// Whether anything from before a Start Fresh may be left.
    var hasSetAsideHistory: Bool { !dbQueue.startFreshMarks.isEmpty }

    /// Deletes the Histories set aside by Start Fresh with their audio, and
    /// the copies made before an upgrade. While History itself cannot open
    /// they may be all that is left of it, so they stay.
    private func deleteOtherHistories() async {
        await Task.detached(priority: .utility) { [dbQueue, recordingsDirectory] in
            guard dbQueue.problem == nil else { return }
            var toDelete = dbQueue.setAside + dbQueue.copies
            let marks = dbQueue.startFreshMarks
            // A damaged History cannot say which audio is its own. That is
            // audio older than Start Fresh that no row of today's History uses.
            let moments = marks.compactMap {
                try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }
            if let moment = moments.max() {
                guard let used = try? await dbQueue.read({ db in
                    let names = try String.fetchAll(db, Recording.select(Recording.Columns.fileName))
                    let sources = try String.fetchAll(
                        db, Recording.select(Recording.Columns.sourceFileURL).filter(Recording.Columns.sourceFileURL != nil)
                    )
                    return Set(names + sources.map { URL(fileURLWithPath: $0).lastPathComponent })
                }) else { return }
                let audio = (try? FileManager.default.contentsOfDirectory(
                    at: recordingsDirectory, includingPropertiesForKeys: [.contentModificationDateKey]
                )) ?? []
                // WorkFlow names audio by UUID; any other file is someone else's.
                for file in audio where UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil
                    && !used.contains(file.lastPathComponent) {
                    guard let saved = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                          saved < moment else { continue }
                    toDelete.append(file)
                }
            }
            for file in toDelete {
                try? FileManager.default.removeItem(at: file)
            }
            // While something could not be deleted the marks stay, so Delete
            // All can be chosen again and still finds it.
            guard !toDelete.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) else { return }
            for mark in marks {
                try? FileManager.default.removeItem(at: mark)
            }
        }.value
    }

    /// Select and delete in one transaction, so audio cleanup only receives
    /// rows whose deletion actually committed, never a stale read snapshot.
    private nonisolated func deleteRecordingsFromDB(olderThan cutoff: Date?) async throws -> [Recording] {
        try await dbQueue.write { db in
            let request = cutoff.map(Self.outdated(before:)) ?? Recording.all()
            let deleted = try request.fetchAll(db)
            _ = try request.deleteAll(db)
            return deleted
        }
    }

    private func finishDeleting(_ deleted: [Recording]) async {
        guard !deleted.isEmpty else { return }
        forgetLearnedExamples(Set(deleted.map(\.id.uuidString)))
        for recording in deleted where recording.isPending {
            cancelQueuedRecording(recording.id)
        }
        let directoryPath = recordingsDirectory.path
        // A compression the app quit in the middle of can leave the row's
        // own other copy beside its audio; it goes with the row too, unless
        // a remaining row names it as its audio or its source.
        let counterparts = deleted.compactMap { Self.compressionCounterpart(of: $0, in: recordingsDirectory) }
        let stillUsed = (try? await dbQueue.read { [self] db in
            try referencedFiles(counterparts.map(\.lastPathComponent), in: db)
        }) ?? Set(counterparts.map(\.lastPathComponent))
        let historyAudio = (deleted.map { recordingsDirectory.appendingPathComponent($0.fileName) }
            + counterparts.filter { !stillUsed.contains($0.lastPathComponent) })
            .map(\.standardizedFileURL).filter { $0.path.hasPrefix(directoryPath + "/") }
        // Audio still in a recorder's folder (a queued row's, or audio kept
        // there after a failed move) goes with its row. Left behind, the next
        // launch would recover a recording the user deleted. A source
        // anywhere else is the user's own file and is never touched.
        let temporaryPaths = [temporaryRecordingsDirectory, AudioRecorder.earlierRecordingsDirectory.standardizedFileURL]
            .map { $0.path + "/" }
        let temporaryAudio = deleted.compactMap { recording -> URL? in
            guard let source = recording.sourceFileURL, !source.isEmpty else { return nil }
            return URL(fileURLWithPath: source).standardizedFileURL
        }.filter { url in temporaryPaths.contains { url.path.hasPrefix($0) } }
        let urls = historyAudio + temporaryAudio
        stopPlayback(urls)
        let deletedIDs = Set(deleted.map(\.id))
        recordings.removeAll { deletedIDs.contains($0.id) }
        autoStore.removeDictations(deletedIDs)
        await Task.detached(priority: .utility) { [dbQueue] in
            dbQueue.forget(Array(deletedIDs))
            for url in urls {
                try? FileManager.default.removeItem(at: url)
            }
        }.value
        NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
    }

    nonisolated static func retentionCutoffDate(daysToKeep: Int, now: Date = Date()) -> Date? {
        guard daysToKeep > 0 else { return nil }
        return Calendar.current.date(byAdding: .day, value: -daysToKeep, to: now)
    }

    nonisolated static func isDeletableRecordingURL(_ url: URL) -> Bool {
        let recordingsPath = Recording.recordingsDirectory.standardizedFileURL.path
        let filePath = url.standardizedFileURL.path
        return filePath.hasPrefix(recordingsPath + "/") && filePath != recordingsPath
    }

    private nonisolated static let pendingStatuses = [
        RecordingStatus.pending.rawValue,
        RecordingStatus.converting.rawValue,
        RecordingStatus.transcribing.rawValue
    ]

    /// The recordings automatic delete takes at `cutoff`: dated before it and
    /// not waiting to be transcribed. A recording recovered at launch is
    /// dated when it was recorded, which can be before the cutoff on the day
    /// it first shows; it stays until it has been in History that long too.
    private nonisolated static func outdated(before cutoff: Date) -> QueryInterfaceRequest<Recording> {
        Recording
            .filter(Recording.Columns.timestamp < cutoff)
            .filter(!pendingStatuses.contains(Recording.Columns.status))
            .filter(sql: """
                NOT EXISTS (
                    SELECT 1 FROM \(DictationSource.databaseTableName) AS source
                    WHERE source.recordingID = \(Recording.databaseTableName).id AND source.capturedAt >= ?
                )
                """, arguments: [cutoff])
    }

    /// Throws while History is out, since the rows it would delete once it
    /// opens again are only in its own file.
    nonisolated func recordingsOlderThan(days: Int, now: Date = Date()) async throws -> (count: Int, oldestDate: Date?) {
        guard dbQueue.problem == nil else { throw CocoaError(.fileReadUnknown) }
        guard let cutoff = Self.retentionCutoffDate(daysToKeep: days, now: now) else { return (0, nil) }
        return try await dbQueue.read { db in
            let request = Self.outdated(before: cutoff)
            let count = try request.fetchCount(db)
            let oldest = try request
                .order(Recording.Columns.timestamp.asc)
                .limit(1)
                .fetchOne(db)
            return (count, oldest?.timestamp)
        }
    }

    func deleteRecordings(olderThanDays days: Int, now: Date = Date()) async throws {
        guard let cutoff = Self.retentionCutoffDate(daysToKeep: days, now: now) else { return }
        let deleted = try await deleteRecordingsFromDB(olderThan: cutoff)
        await finishDeleting(deleted)
    }

    // MARK: Audio compression

    /// History's uncompressed recordings that compression may rewrite: settled
    /// rows (not queued or transcribing) whose WAV is in History's own folder
    /// and whose active speech is not still being measured from it, oldest
    /// first. Reads only which row and which file, never the transcripts.
    nonisolated func compressibleFiles() async throws -> [CompressionCandidate] {
        let (rows, measuring) = try await dbQueue.read { [self] db in
            let request = Recording
                .filter(!Self.pendingStatuses.contains(Recording.Columns.status))
                .filter(sql: "lower(fileName) LIKE '%.wav'")
                .order(Recording.Columns.timestamp.asc)
                .select(Recording.Columns.id, Recording.Columns.fileName)
            return (try Row.fetchAll(db, request).map { CompressionCandidate(id: $0[0], fileName: $0[1]) }, try measuringIDs(db))
        }
        return rows.filter { !measuring.contains($0.id) && hasHistoryWAV($0.fileName) }
    }

    /// Recordings whose speech is still being measured from their WAV.
    private nonisolated func measuringIDs(_ db: Database) throws -> Set<UUID> {
        Set(try UUID.fetchAll(
            db,
            DictationSource
                .select(Column("recordingID"))
                .filter(DictationSource.Columns.speechActivity == SpeechActivityStatus.measuring.rawValue)
        ))
    }

    private nonisolated func hasHistoryWAV(_ fileName: String) -> Bool {
        let url = recordingsDirectory.appendingPathComponent(fileName).standardizedFileURL
        return url.path.hasPrefix(recordingsDirectory.path + "/") && FileManager.default.fileExists(atPath: url.path)
    }

    /// A recording compression may rewrite: which row, and the file it had
    /// when History was read.
    struct CompressionCandidate: Equatable {
        let id: UUID
        let fileName: String
    }

    /// Rewrites one row's History WAV as AAC. The M4A is written and checked
    /// first; then the row is pointed at it only if it is still settled and
    /// still points at the WAV, and only then is the WAV removed. A row
    /// deleted, requeued, changed or playing meanwhile keeps its WAV and the
    /// M4A is removed. The transcript is never written. Returns nil when the
    /// row was left as it was, and `.skipped` when its audio stays WAV.
    /// History is not told: the caller announces the update, once for the
    /// many recordings of a pass.
    nonisolated func compressAudio(of recording: Recording) async -> RecordingAudioCompressor.Outcome? {
        let source = recordingsDirectory.appendingPathComponent(recording.fileName).standardizedFileURL
        guard source.pathExtension.lowercased() == "wav",
              source.path.hasPrefix(recordingsDirectory.path + "/") else { return nil }
        // Saves encoding a file that is playing; the swap checks again.
        if await MainActor.run(body: { isPlaying(source) }) { return nil }
        let destination = source.deletingPathExtension().appendingPathExtension(RecordingAudioCompressor.compressedExtension)
        // A file already at that name is not this compression's to replace
        // or remove; launch reconciliation decides whose it is.
        guard !FileManager.default.fileExists(atPath: destination.path) else { return nil }
        let outcome: RecordingAudioCompressor.Outcome
        do {
            outcome = try await Task.detached(priority: .utility) {
                try RecordingAudioCompressor.compress(source, to: destination)
            }.value
        } catch {
            print("Could not compress a recording; its audio stays uncompressed.")
            return nil
        }
        guard case .compressed = outcome else { return .skipped }
        await beforeCompressionSwap?()
        let committed = await MainActor.run {
            commitCompression(of: recording, from: source, to: destination)
        }
        guard committed else {
            try? FileManager.default.removeItem(at: destination)
            return nil
        }
        return outcome
    }

    /// Files a reader outside the database holds open, by standardized path,
    /// with how many readers hold each. Compression never removes one.
    private var reservedAudio: [String: Int] = [:]

    func reserveAudio(_ url: URL) {
        reservedAudio[url.standardizedFileURL.path, default: 0] += 1
    }

    func releaseAudio(_ url: URL) {
        let path = url.standardizedFileURL.path
        guard let count = reservedAudio[path] else { return }
        reservedAudio[path] = count > 1 ? count - 1 : nil
    }

    /// Playback starts and Regenerate claims its row on the main actor, so
    /// checking the player, repointing the row and removing the WAV in one
    /// main-actor turn leaves neither a moment to open the WAV being removed.
    private func commitCompression(of recording: Recording, from source: URL, to destination: URL) -> Bool {
        guard !isPlaying(source), reservedAudio[source.standardizedFileURL.path] == nil,
              FileManager.default.fileExists(atPath: destination.path) else { return false }
        let newName = destination.lastPathComponent
        let changed: Int
        do {
            changed = try dbQueue.write { db in
                // A WAV another row also names, as its audio or as the
                // source its queued work reads, is not this row's alone to
                // remove.
                let sourcePaths = [source.path, recording.url.path, recordingsDirectory.appendingPathComponent(recording.fileName).path]
                let sharedElsewhere = try Recording
                    .filter(Recording.Columns.id != recording.id)
                    .filter(Recording.Columns.fileName == recording.fileName || sourcePaths.contains(Recording.Columns.sourceFileURL))
                    .fetchCount(db) > 0
                guard !sharedElsewhere else { return 0 }
                let row = Recording
                    .filter(Recording.Columns.id == recording.id)
                    .filter(Recording.Columns.fileName == recording.fileName)
                    .filter(!Self.pendingStatuses.contains(Recording.Columns.status))
                let count = try row.updateAll(db, [Recording.Columns.fileName.set(to: newName)])
                if count > 0 {
                    _ = try Recording
                        .filter(Recording.Columns.id == recording.id)
                        .filter([source.path, recording.url.path].contains(Recording.Columns.sourceFileURL))
                        .updateAll(db, [Recording.Columns.sourceFileURL.set(to: destination.path)])
                }
                return count
            }
        } catch {
            return false
        }
        guard changed > 0 else { return false }
        try? FileManager.default.removeItem(at: source)
        if let index = recordings.firstIndex(where: { $0.id == recording.id }) {
            recordings[index].fileName = newName
            if let kept = recordings[index].sourceFileURL, [source.path, recording.url.path].contains(kept) {
                recordings[index].sourceFileURL = destination.path
            }
        }
        return true
    }

    /// The audio to play for a row, from what History last committed, so a
    /// row shown before its compression plays the AAC copy. Read on the
    /// main actor in the same turn playback starts.
    func committedPlayableAudioURL(for id: UUID) -> URL? {
        (try? dbQueue.read { db in try Recording.fetchOne(db, key: id) })?.playableAudioURL
    }

    /// The other file a compression of `recording` writes or leaves: the
    /// AAC copy of its WAV, or the WAV of its AAC copy. Both carry the row's
    /// own id, so neither can be another row's audio.
    nonisolated static func compressionCounterpart(of recording: Recording, in directory: URL) -> URL? {
        let name = recording.fileName as NSString
        guard name.deletingPathExtension == recording.id.uuidString else { return nil }
        let other: String
        switch name.pathExtension.lowercased() {
        case "wav": other = RecordingAudioCompressor.compressedExtension
        case RecordingAudioCompressor.compressedExtension: other = "wav"
        default: return nil
        }
        let counterpart = directory.appendingPathComponent(recording.id.uuidString).appendingPathExtension(other)
        // Only a pair the compressor made: the M4A carries the name of the
        // WAV it was encoded from. A file that merely shares the stem is
        // someone else's and stays.
        let (m4a, wav) = other == "wav"
            ? (directory.appendingPathComponent(recording.fileName), counterpart)
            : (counterpart, directory.appendingPathComponent(recording.fileName))
        guard RecordingAudioCompressor.isCopy(m4a, of: wav.lastPathComponent) else { return nil }
        return counterpart
    }

    /// File names among `names` that a row names as its History audio or
    /// as its queued source in the recordings folder.
    private nonisolated func referencedFiles(_ names: [String], in db: Database) throws -> Set<String> {
        guard !names.isEmpty else { return [] }
        let paths = names.flatMap { name -> [String] in
            let url = recordingsDirectory.appendingPathComponent(name)
            return [url.path, url.standardizedFileURL.path, Recording.recordingsDirectory.appendingPathComponent(name).path]
        }
        let byName = try String.fetchAll(
            db, Recording.select(Recording.Columns.fileName).filter(names.contains(Recording.Columns.fileName))
        )
        let bySource = try String.fetchAll(
            db, Recording.select(Recording.Columns.sourceFileURL).filter(paths.contains(Recording.Columns.sourceFileURL))
        )
        return Set(byName).union(bySource.map { URL(fileURLWithPath: $0).lastPathComponent })
    }

    /// Finishes a compression the app quit in the middle of. Half-written
    /// copies are removed. Of a WAV and an M4A of the same name side by
    /// side, only an M4A the compressor marked as the copy of that WAV is
    /// treated as a pair; any other file is left alone. Of a marked pair, a
    /// file is removed only when no row names it as its audio or source:
    /// the M4A when a row still uses the WAV (it quit before repointing the
    /// row), the WAV when a row uses the M4A and the M4A decodes completely
    /// to the WAV's length (it quit before removing the WAV). A row left on
    /// an M4A that does not decode is pointed back at its WAV.
    nonisolated func reconcileInterruptedCompressions() async {
        let directory = recordingsDirectory
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasSuffix(RecordingAudioCompressor.partialSuffix) {
            try? FileManager.default.removeItem(at: file)
        }
        let names = Set(files.map(\.lastPathComponent))
        let pairs = files.compactMap { file -> (wav: String, m4a: String)? in
            let m4a = file.lastPathComponent
            guard file.pathExtension == RecordingAudioCompressor.compressedExtension,
                  !m4a.hasSuffix(RecordingAudioCompressor.partialSuffix) else { return nil }
            let wav = file.deletingPathExtension().appendingPathExtension("wav").lastPathComponent
            guard names.contains(wav), RecordingAudioCompressor.isCopy(file, of: wav) else { return nil }
            return (wav, m4a)
        }
        guard !pairs.isEmpty else { return }
        guard let used = try? await dbQueue.read({ [self] db in
            try referencedFiles(pairs.flatMap { [$0.wav, $0.m4a] }, in: db)
        }) else { return }
        for pair in pairs {
            let wav = directory.appendingPathComponent(pair.wav)
            let m4a = directory.appendingPathComponent(pair.m4a)
            switch (used.contains(pair.wav), used.contains(pair.m4a)) {
            case (true, false):
                try? FileManager.default.removeItem(at: m4a)
            case (false, true):
                guard let source = try? AVAudioFile(forReading: wav), source.length > 0 else { break }
                if RecordingAudioCompressor.decodesCompletely(m4a, frames: source.length) {
                    try? FileManager.default.removeItem(at: wav)
                } else {
                    await restoreUncompressedAudio(wav: wav, from: m4a)
                }
            default:
                break
            }
        }
    }

    /// Points the row whose committed copy `m4a` does not decode back at
    /// the WAV it was made from, then removes the copy if no row still
    /// names it.
    private nonisolated func restoreUncompressedAudio(wav: URL, from m4a: URL) async {
        guard let id = UUID(uuidString: m4a.deletingPathExtension().lastPathComponent) else { return }
        let restored = try? await dbQueue.write { [self] db -> Bool in
            let changed = try Recording
                .filter(Recording.Columns.id == id)
                .filter(Recording.Columns.fileName == m4a.lastPathComponent)
                .updateAll(db, [Recording.Columns.fileName.set(to: wav.lastPathComponent)])
            guard changed > 0 else { return false }
            _ = try Recording
                .filter(Recording.Columns.id == id)
                .filter([m4a.path, Recording.recordingsDirectory.appendingPathComponent(m4a.lastPathComponent).path]
                    .contains(Recording.Columns.sourceFileURL))
                .updateAll(db, [Recording.Columns.sourceFileURL.set(to: wav.path)])
            return try referencedFiles([m4a.lastPathComponent], in: db).isEmpty
        }
        guard let restored else { return }
        if restored { try? FileManager.default.removeItem(at: m4a) }
        await MainActor.run {
            if let index = recordings.firstIndex(where: { $0.id == id }) {
                recordings[index].fileName = wav.lastPathComponent
                if recordings[index].sourceFileURL == m4a.path { recordings[index].sourceFileURL = wav.path }
            }
            NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
        }
    }

    /// Recordings created through the indicator flow used to be saved with
    /// duration = 0. Restores real durations from the audio files on disk.
    nonisolated func backfillMissingDurations() async {
        let zeroDurationRecordings = (try? await dbQueue.read { db in
            try Recording
                .filter(Recording.Columns.duration <= 0)
                .filter(Recording.Columns.status == RecordingStatus.completed.rawValue)
                .fetchAll(db)
        }) ?? []
        guard !zeroDurationRecordings.isEmpty else { return }

        var updatedAny = false
        for recording in zeroDurationRecordings {
            guard FileManager.default.fileExists(atPath: recording.url.path) else { continue }
            let duration = await AudioUtil.audioDuration(url: recording.url)
            guard duration > 0 else { continue }
            do {
                try await dbQueue.write { db in
                    _ = try Recording
                        .filter(Recording.Columns.id == recording.id)
                        .updateAll(db, [Recording.Columns.duration.set(to: duration)])
                }
                updatedAny = true
            } catch {
                print("Failed to backfill a recording duration.")
            }
        }

        if updatedAny {
            await MainActor.run {
                NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
            }
        }
    }

    nonisolated static func recordingsDiskUsage() -> Int64 {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(
            at: Recording.recordingsDirectory,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }

        return files.reduce(Int64(0)) { total, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            return total + Int64(size)
        }
    }

    private nonisolated static func literalSearchPattern(_ query: String) -> String {
        let escaped = query
            .replacingOccurrences(of: "!", with: "!!")
            .replacingOccurrences(of: "%", with: "!%")
            .replacingOccurrences(of: "_", with: "!_")
        return "%\(escaped)%"
    }

    func searchRecordings(query: String) -> [Recording] {
        do {
            return try dbQueue.read { db in
                try Recording
                    .filter(sql: "transcription LIKE ? ESCAPE '!'", arguments: [Self.literalSearchPattern(query)])
                    .order(Recording.Columns.timestamp.desc)
                    .limit(100)
                    .fetchAll(db)
            }
        } catch {
            print("Failed to search recordings.")
            return []
        }
    }
    
    nonisolated func searchRecordingsAsync(query: String, limit: Int = 100, offset: Int = 0, mode: RecordingMode? = nil) async throws -> [Recording] {
        try await dbQueue.read { db in
            try Self.attachEvidence(
                Self.filtered(Recording.all(), mode: mode)
                    .filter(sql: "transcription LIKE ? ESCAPE '!'", arguments: [Self.literalSearchPattern(query)])
                    .order(Recording.Columns.timestamp.desc)
                    .limit(limit, offset: offset)
                    .fetchAll(db),
                db: db
            )
        }
    }
}
