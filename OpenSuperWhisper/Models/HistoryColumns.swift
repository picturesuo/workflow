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
