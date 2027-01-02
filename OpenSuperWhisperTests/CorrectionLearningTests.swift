import GRDB
import XCTest
@testable import OpenSuperWhisper

// Every fixture here is synthetic.

@MainActor
private func makeStore() throws -> RecordingStore {
    try RecordingStore(
        database: DatabaseQueue(),
        recordingsDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("CorrectionLearningTests"),
        cancelQueuedRecording: { _ in },
        stopPlayback: { _ in }
    )
}

private func recording(_ id: UUID, text: String, at date: Date = Date(), mode: RecordingMode = .dictation) -> Recording {
    Recording(
        id: id, timestamp: date, fileName: "\(id).wav", transcription: text,
        duration: 1, status: .completed, progress: 1, mode: mode
    )
}

@MainActor
final class DictationSourceEvidenceTests: XCTestCase {
    func testNewDictationKeepsOriginalEvidenceAndDeletingTheRecordingDeletesIt() async throws {
        let store = try makeStore()
        let id = UUID()
        let cleanup = TranscriptCleanupOutcome(
            text: "So I started running.",
            source: .ollama,
            inputTokens: 3,
            outputTokens: 3,
            modelID: "m",
            filter: .builtIn(.writing),
            rawTokenEstimate: 4,
            finalTokenEstimate: 4,
            tokenEstimatorID: LocalTokenEstimator.identifier,
            cleanupInput: "um so I started running"
        )
        let source = DictationSource(
            recordingID: id,
            recordingStartedAt: Date(timeIntervalSince1970: 100),
            recognizerText: "um so I started runing",
            cleanup: cleanup,
            fallbackFilter: .builtIn(.everyday),
            disposition: .pasteSent,
            insertedText: "So I started running. "
        )
        try await store.addRecordingSync(recording(id, text: cleanup.text), source: source)

        let fetched = try await store.dictationSource(for: id)
        let saved = try XCTUnwrap(fetched)
        XCTAssertEqual(saved.recognizerText, "um so I started runing")
        XCTAssertEqual(saved.cleanupInputText, "um so I started running", "Kept because vocabulary changed it")
        XCTAssertEqual(saved.emittedText, "So I started running.")
        XCTAssertEqual(saved.insertedText, "So I started running. ")
        XCTAssertEqual(saved.disposition, .pasteSent)
        XCTAssertEqual(saved.selectedMode, .writing)
        XCTAssertEqual(saved.recordingStartedAt, Date(timeIntervalSince1970: 100))

        try await store.deleteRecordingSync(recording(id, text: ""))
        let deleted = try await store.dictationSource(for: id)
        XCTAssertNil(deleted, "Deleting History deletes its original transcript")

        let other = UUID()
        try await store.addRecordingSync(recording(other, text: "x"), source: DictationSource(
            recordingID: other, recognizerText: "x", emittedText: "x", disposition: .notInserted, filter: .builtIn(.everyday)
        ))
        try await store.deleteAllRecordingsSync()
        let afterDeleteAll = try await store.dictationSource(for: other)
        XCTAssertNil(afterDeleteAll)
    }

    func testCleanupOffStillRecordsTheSelectedModeAndFilterIdentity() async {
        let filter = CustomCleanupFilter(name: "Essay", baseMode: .writing, instructions: "Keep semicolons.")
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { false },
            providerResolver: { XCTFail("No provider while cleanup is off"); return FakeCleanupProvider() },
            vocabularyProvider: { [VocabularyEntry(spoken: "note book", replacement: "notebook")] },
            bedrockBudgetProvider: { nil },
            filterProvider: { CleanupFilterSnapshot(filter: filter) },
            failureRecorder: { _ in }
        )
        let outcome = await pipeline.finalize("ten percent of my note book")
        XCTAssertEqual(outcome.source, .disabled)
        XCTAssertNil(outcome.cleanupMode, "History still says cleanup shaped nothing")
        XCTAssertEqual(outcome.text, "ten percent of my notebook", "No digit formatting without AI cleanup")
        XCTAssertEqual(outcome.cleanupInput, "ten percent of my notebook")

        let source = DictationSource(
            recordingID: UUID(), recognizerText: "ten percent of my note book", cleanup: outcome,
            fallbackFilter: .builtIn(.everyday), disposition: .savedOnly
        )
        XCTAssertEqual(source.selectedMode, .writing)
        XCTAssertEqual(source.filterID, filter.id)
        XCTAssertEqual(source.filterName, "Essay")
        XCTAssertEqual(source.cleanupSource, .disabled)
    }

    func testQueuedEvidenceIsFilledOnceAndRegenerationKeepsTheOriginal() async throws {
        let store = try makeStore()
        let id = UUID()
        var pending = recording(id, text: "")
        pending.status = .pending
        try await store.addRecordingSync(pending, source: DictationSource(
            recordingID: id, disposition: .pending, filter: .builtIn(.homework)
        ))
        let first = TranscriptCleanupOutcome(
            text: "First.", source: .disabled, inputTokens: nil, outputTokens: nil, modelID: nil, cleanupInput: "first"
        )
        await store.completeDictationSource(id, recognizerText: "first", cleanup: first)
        let regenerated = TranscriptCleanupOutcome(
            text: "Second.", source: .disabled, inputTokens: nil, outputTokens: nil, modelID: nil, cleanupInput: "second"
        )
        await store.completeDictationSource(id, recognizerText: "second", cleanup: regenerated)

        let fetched = try await store.dictationSource(for: id)
        let source = try XCTUnwrap(fetched)
        XCTAssertEqual(source.recognizerText, "first")
        XCTAssertEqual(source.emittedText, "First.")
        XCTAssertEqual(source.disposition, .notInserted, "The queue never pastes")
        XCTAssertEqual(source.selectedMode, .homework)
    }

    func testExistingHistoryIsPreservedWithNoInventedOriginal() async throws {
        let store = try makeStore()
        let legacyID = UUID()
        let newID = UUID()
        try await store.addRecordingSync(recording(legacyID, text: "Saved text only."))
        try await store.addRecordingSync(recording(newID, text: "Regenerated later."), source: DictationSource(
            recordingID: newID, recognizerText: "first take", emittedText: "First take.", disposition: .pasteSent,
            filter: .builtIn(.everyday)
        ))
        try await store.addRecordingSync(recording(UUID(), text: "Meeting notes.", mode: .meeting))

        let rows = try await store.fetchRecordings(limit: 5, offset: 0)
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.first { $0.id == legacyID }?.transcription, "Saved text only.")
        let legacy = try await store.dictationSource(for: legacyID)
        XCTAssertNil(legacy, "No original is invented for legacy History")
        let new = try await store.dictationSource(for: newID)
        XCTAssertEqual(new?.emittedText, "First take.", "The first emission is kept, not a regeneration")
    }

    func testMigrationLeavesExistingRowsUntouched() async throws {
        let database = try DatabaseQueue()
        try await database.write { db in
            try db.execute(sql: "CREATE TABLE recordings (id TEXT PRIMARY KEY, timestamp DATETIME NOT NULL, fileName TEXT NOT NULL, transcription TEXT NOT NULL, duration DOUBLE NOT NULL)")
            try db.execute(sql: "INSERT INTO recordings VALUES (?, ?, 'a.wav', 'Old text.', 1)", arguments: [UUID(), Date()])
        }
        let store = try RecordingStore(
            database: database, recordingsDirectory: FileManager.default.temporaryDirectory,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        let rows = try await store.fetchRecordings(limit: 5, offset: 0)
        XCTAssertEqual(rows.map(\.transcription), ["Old text."])
        let sources = try await database.read { try DictationSource.fetchCount($0) }
        XCTAssertEqual(sources, 0)
    }
}

final class CorrectionTextTests: XCTestCase {
    func testSpellingNeverChangesWhatTheWordsMean() {
        // Each pair passes the letter-distance test, but trading one for the
        // other flips a negation or polarity, a date, a number, a contraction,
        // or a look-alike word, so it is never a reusable spelling.
        let meaningChanges = [
            ("could", "couldn't"), ("should", "shouldn't"), ("does", "doesn't"), ("have", "haven't"),
            ("were", "weren't"), ("could attend", "couldn't attend"), ("possible", "impossible"),
            ("likely", "unlikely"), ("legal", "illegal"), ("able", "unable"), ("approve", "disapprove"),
            ("include", "exclude"), ("increase", "decrease"), ("import", "export"), ("maximum", "minimum"),
            ("Monday", "Sunday"), ("Tuesday", "Thursday"), ("accept", "except"), ("affect", "effect"),
            ("then", "than"), ("tree", "three"), ("its", "it's")
        ]
        for (from, to) in meaningChanges {
            XCTAssertFalse(CorrectionText.isRespelling(from: from, to: to), "\(from) → \(to)")
            XCTAssertFalse(CorrectionText.isRespelling(from: to, to: from), "\(to) → \(from)")
        }
        // The same letters written another way are learned automatically.
        let orthographic = [
            ("key board", "keyboard"), ("long term", "long-term"), ("note book", "notebook"), ("can not", "cannot"),
            ("monday", "Monday"), ("iphone", "iPhone")
        ]
        for (from, to) in orthographic {
            XCTAssertTrue(CorrectionText.isOrthographicChange(from: from, to: to), "\(from) → \(to)")
        }
        // A respelling that changes letters may be a name ("Smyth" → "Smith")
        // or a regional or corrected spelling; letters cannot tell which, so
        // it is never learned on its own.
        let wordChanges = [
            ("colour", "color"), ("Smyth", "Smith"), ("recieve", "receive"), ("unecessary", "unnecessary"),
            ("carefull", "careful"), ("dissapear", "disappear"), ("get hub", "GitHub")
        ]
        for (from, to) in wordChanges {
            XCTAssertTrue(CorrectionText.isRespelling(from: from, to: to), "\(from) → \(to)")
            XCTAssertFalse(CorrectionText.isOrthographicChange(from: from, to: to), "\(from) → \(to)")
        }
    }
}

final class WritingModeTests: XCTestCase {
    func testWritingIsADistinctModeWithItsOwnContract() {
        let writing = CleanupPromptBuilder.systemPrompt(mode: .writing)
        XCTAssertTrue(writing.contains("Keep the speaker's vocabulary, natural rhythm, tone, and intentional informality."))
        XCTAssertTrue(writing.contains("Never split a long sentence into short ones"))
        XCTAssertTrue(writing.contains("mark the items inline as (1) and (2)"))
        XCTAssertFalse(writing.contains("Hyphenate"), "No compulsory hyphen rule")
        let everyday = CleanupPromptBuilder.systemPrompt(mode: .everyday)
        XCTAssertNotEqual(writing, everyday)
        XCTAssertFalse(everyday.contains("(1) and (2)"))
        XCTAssertFalse(everyday.contains("10%"))
        XCTAssertTrue(CleanupPromptBuilder.systemPrompt(mode: .homework).contains("\"ten percent\" → \"10%\""))
        XCTAssertThrowsError(try CustomCleanupFilterStore.validate(
            CustomCleanupFilter(name: "writing", baseMode: .everyday, instructions: "x"), existing: []
        ))
        XCTAssertEqual(CleanupFilterSelection(tag: "writing"), .builtIn(.writing))
    }

    func testWritingKeepsTheSpeakersLongConnectedFlow() throws {
        // An invented sample with the features Writing must keep: spoken
        // "first ... second ..." items marked inline as (1) and (2), one
        // semicolon join, the speaker's own words, and only a filler and a
        // stutter removed.
        let spoken = "the ferry schedule changed twice this spring um which meant we had to plan around two things first the early boat no longer stops at the north pier and second the the last boat now leaves before the market closes the harbor office posted a notice but nobody at the cafe had seen it"
        let written = "The ferry schedule changed twice this spring, which meant we had to plan around two things: (1) the early boat no longer stops at the north pier, and (2) the last boat now leaves before the market closes. The harbor office posted a notice; but nobody at the cafe had seen it."
        XCTAssertEqual(try CleanupGuard.postprocess(written, source: spoken, mode: .writing, allowsNumberFormatting: true), written)
        XCTAssertThrowsError(
            try CleanupGuard.postprocess(written, source: spoken, mode: .everyday),
            "Everyday does not inherit Writing's inline markers"
        )
        let shortened = "The schedule changed. Boats left early. Nobody knew."
        XCTAssertThrowsError(try CleanupGuard.postprocess(shortened, source: spoken + " " + spoken, mode: .writing, allowsNumberFormatting: true),
                             "Writing may not compress the speaker into short sentences")
    }

    func testHomeworkWritesGroundedDigitsThroughThePipeline() async {
        let provider = ScriptedCleanup(output: "About 10% of the 105 students finished by 2026, and 15% did not.")
        let homework = TranscriptCleanupPipeline(
            isEnabled: { true }, providerResolver: { provider }, vocabularyProvider: { [] },
            bedrockBudgetProvider: { nil }, filterProvider: { .builtIn(.homework) },
            failureRecorder: { _ in }
        )
        let spoken = "about ten percent of the one hundred five students finished by twenty twenty six and fifteen percent did not"
        let accepted = await homework.finalize(spoken)
        XCTAssertEqual(accepted.source, .ollama)
        XCTAssertEqual(accepted.text, "About 10% of the 105 students finished by 2026, and 15% did not.")

        // Checked at the guard, so no fallback is recorded in app preferences.
        let homeworkFilter = CleanupFilterSnapshot.builtIn(.homework)
        XCTAssertThrowsError(try CleanupGuard.postprocess(
            "About 10% of the 105 students finished by 2026, and 50% did not.",
            source: spoken, mode: .homework, allowsNumberFormatting: homeworkFilter.allowsNumberFormatting
        ), "A changed value falls back to the local text")
        let everydayFilter = CleanupFilterSnapshot.builtIn(.everyday)
        XCTAssertFalse(everydayFilter.allowsNumberFormatting)
        XCTAssertThrowsError(try CleanupGuard.postprocess(
            accepted.text, source: spoken, mode: .everyday, allowsNumberFormatting: everydayFilter.allowsNumberFormatting
        ), "Everyday never inherits Homework digits")
    }
}

/// Returns a fixed output, validated by the real guard like the shipped providers.
private final class ScriptedCleanup: TranscriptCleanupProviding {
    let providerID: CleanupProviderID = .ollama
    var output: String
    init(output: String) { self.output = output }

    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        CleanupProviderResult(
            text: try CleanupGuard.postprocess(output, source: transcript, mode: filter.mode, allowsNumberFormatting: filter.allowsNumberFormatting),
            inputTokens: nil, outputTokens: nil, modelID: "scripted"
        )
    }
}
