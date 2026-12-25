import Foundation
import GRDB

// The few stored values each whole-History question needs, read without the
// rest of the row. A value this version does not know reads as it does in
// `Recording` and `DictationSource`.

/// What the monthly cost figures add up.
struct CleanupUsageColumns: Decodable, FetchableRecord {
    let timestamp: Date
    let cleanupSource: TranscriptCleanupOutcome.Source?
    let cleanupInputTokens: Int?
    let cleanupOutputTokens: Int?
    let cleanupModelID: String?

    static func request(since startDate: Date) -> QueryInterfaceRequest<CleanupUsageColumns> {
        Recording
            .select(
                Recording.Columns.timestamp, Recording.Columns.cleanupSource, Recording.Columns.cleanupInputTokens,
                Recording.Columns.cleanupOutputTokens, Recording.Columns.cleanupModelID
            )
            .filter(Recording.Columns.timestamp >= startDate)
            .asRequest(of: CleanupUsageColumns.self)
    }
}

extension CleanupUsageColumns {
    init(row: Row) throws {
        self = try UnknownValues.decode(Self.self, from: row, [
            "cleanupSource": .init(TranscriptCleanupOutcome.Source.self),
        ])
    }
}

/// What decides whether a dictation counts in speaking versus typing, and its
/// figures. The evidence is nil for a row that has none.
struct SpeakingColumns: Decodable, FetchableRecord {
    let mode: RecordingMode
    let status: RecordingStatus
    let duration: TimeInterval
    let recognizerText: String?
    let emittedText: String?
    let captureOrigin: CaptureOrigin?
    let speechActivity: SpeechActivityStatus?
    let activeSpeechSeconds: TimeInterval?
    let processingSeconds: TimeInterval?

    static func request(since startDate: Date) -> SQLRequest<SpeakingColumns> {
        """
        SELECT r.mode, r.status, r.duration, s.recognizerText, s.emittedText, s.captureOrigin,
            s.speechActivity, s.activeSpeechSeconds, s.processingSeconds
        FROM recordings r LEFT JOIN dictation_sources s ON s.recordingID = r.id
        WHERE r.timestamp >= \(startDate)
        """
    }
}

extension SpeakingColumns {
    init(row: Row) throws {
        self = try UnknownValues.decode(Self.self, from: row, [
            "mode": .init(RecordingMode.self, else: RecordingMode.dictation.rawValue),
            "status": .init(RecordingStatus.self, else: RecordingStatus.completed.rawValue),
            "captureOrigin": .init(CaptureOrigin.self),
            "speechActivity": .init(SpeechActivityStatus.self),
        ])
    }

    init(_ recording: Recording, source: DictationSource?) {
        self.init(
            mode: recording.mode, status: recording.status, duration: recording.duration,
            recognizerText: source?.recognizerText, emittedText: source?.emittedText,
            captureOrigin: source?.captureOrigin, speechActivity: source?.speechActivity,
            activeSpeechSeconds: source?.activeSpeechSeconds, processingSeconds: source?.processingSeconds
        )
    }
}

/// What a finished document is compared with.
struct LearningColumns: Decodable, FetchableRecord {
    let id: UUID
    let timestamp: Date
    let cleanupMode: CleanupMode?
    let cleanupFilterName: String?
    /// The row's saved text, read only when its evidence lacks the original.
    let legacyText: String?
    let recognizerText: String?
    let cleanupInputText: String?
    let emittedText: String?
    let selectedMode: CleanupMode?
    let filterID: UUID?
    let filterName: String?

    /// Completed dictations, newest first.
    static func request(limit: Int) -> SQLRequest<LearningColumns> {
        """
        SELECT r.id, r.timestamp, r.cleanupMode, r.cleanupFilterName,
            CASE WHEN s.recognizerText IS NULL OR s.emittedText IS NULL THEN r.transcription END AS legacyText,
            s.recognizerText, s.cleanupInputText, s.emittedText, s.selectedMode, s.filterID, s.filterName
        FROM recordings r LEFT JOIN dictation_sources s ON s.recordingID = r.id
        WHERE r.mode = \(RecordingMode.dictation.rawValue) AND r.status = \(RecordingStatus.completed.rawValue)
        ORDER BY r.timestamp DESC LIMIT \(limit)
        """
    }
}

extension LearningColumns {
    init(row: Row) throws {
        self = try UnknownValues.decode(Self.self, from: row, [
            "cleanupMode": .init(CleanupMode.self),
            "selectedMode": .init(CleanupMode.self, else: CleanupMode.everyday.rawValue),
        ])
    }
}

extension CorrectionCandidate {
    /// New dictations use their first emitted text and original input, even if
    /// History was regenerated since. Rows without evidence are legacy: their
    /// saved text is the only thing known, and no original words are invented.
    init?(_ row: LearningColumns) {
        if let emitted = row.emittedText, let recognizer = row.recognizerText {
            let provenance: CorrectionProvenance = if let id = row.filterID {
                .filter(id)
            } else if row.filterName != nil {
                .unknownFilter
            } else {
                .mode(row.selectedMode ?? .everyday)
            }
            self.init(
                id: row.id,
                timestamp: row.timestamp,
                emitted: emitted,
                cleanupInput: row.cleanupInputText ?? recognizer,
                recognizer: recognizer,
                provenance: provenance
            )
        } else {
            // Legacy rows name a saved filter but never recorded which one.
            let provenance: CorrectionProvenance = if row.cleanupFilterName != nil {
                .unknownFilter
            } else if let mode = row.cleanupMode {
                .mode(mode)
            } else {
                .unrecorded
            }
            self.init(
                id: row.id,
                timestamp: row.timestamp,
                emitted: row.legacyText ?? "",
                provenance: provenance
            )
        }
        guard !emitted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    }
}
