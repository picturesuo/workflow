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

    func testExistingHistoryIsPreservedAndBecomesLegacyCandidates() async throws {
        let store = try makeStore()
        let legacyID = UUID()
        let newID = UUID()
        try await store.addRecordingSync(recording(legacyID, text: "Saved text only."))
        try await store.addRecordingSync(recording(newID, text: "Regenerated later."), source: DictationSource(
            recordingID: newID, recognizerText: "first take", emittedText: "First take.", disposition: .pasteSent,
            filter: .builtIn(.everyday)
        ))
        try await store.addRecordingSync(recording(UUID(), text: "Meeting notes.", mode: .meeting))

        let candidates = try await store.learningCandidates()
        XCTAssertEqual(candidates.count, 2, "Meetings are never inserted, so they are not candidates")
        let legacy = try XCTUnwrap(candidates.first { $0.id == legacyID })
        XCTAssertTrue(legacy.isLegacy)
        XCTAssertNil(legacy.cleanupInput, "No original is invented for legacy History")
        XCTAssertEqual(legacy.emitted, "Saved text only.")
        let new = try XCTUnwrap(candidates.first { $0.id == newID })
        XCTAssertFalse(new.isLegacy)
        XCTAssertEqual(new.emitted, "First take.", "The first emission is compared, not a regeneration")
        XCTAssertEqual(new.cleanupInput, "first take")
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

final class CorrectionAlignerTests: XCTestCase {
    private let first = "The museum opened a new wing for modern sculpture last spring and the crowds have not slowed down since then."
    private let second = "Our guide explained how each piece was cast in bronze using a method that dates back several thousand years."

    func testMatchesSeveralDictationsInsideALongerDocumentAndIgnoresGaps() {
        let a = CorrectionCandidate(emitted: first)
        let b = CorrectionCandidate(emitted: second)
        let unrelated = CorrectionCandidate(emitted: "Please remind me to call the dentist tomorrow morning before work starts at nine.")
        let document = "A heading that was typed.\n\n" + second.replacingOccurrences(of: "Our guide", with: "The guide")
            + " This sentence was typed by hand and never dictated at all.\n\n" + first

        let alignment = CorrectionAligner.align(document: document, candidates: [a, b, unrelated])
        XCTAssertEqual(alignment.matchedDictations, [a.id, b.id])
        XCTAssertTrue(alignment.passages.first { $0.candidateID == a.id }?.edits.isEmpty == true, "Unchanged anchors have no edits")
        let edits = alignment.edits
        XCTAssertEqual(edits.count, 1)
        XCTAssertEqual(edits.first?.emitted, "Our")
        XCTAssertEqual(edits.first?.final, "The")
    }

    func testReorderedPassagesOfOneDictationAlignSeparately() {
        let candidate = CorrectionCandidate(emitted: first + " " + second)
        let document = second + "\n\n" + first.replacingOccurrences(of: "last spring", with: "last Spring")
        let alignment = CorrectionAligner.align(document: document, candidates: [candidate])
        XCTAssertEqual(alignment.passages.count, 2)
        XCTAssertEqual(alignment.edits.map(\.final), ["Spring"])
    }

    func testDuplicatedOrUnrelatedTextGivesNoMatch() {
        let candidate = CorrectionCandidate(emitted: first)
        XCTAssertTrue(CorrectionAligner.align(document: first + "\n\n" + first, candidates: [candidate]).passages.isEmpty,
                      "Text pasted twice cannot be attributed to one place")
        XCTAssertTrue(CorrectionAligner.align(document: "Completely different words about cooking dinner tonight with friends.", candidates: [candidate]).passages.isEmpty)
        XCTAssertTrue(CorrectionAligner.align(document: "Too short", candidates: [CorrectionCandidate(emitted: "Too short")]).passages.isEmpty)
    }

    func testQuotationsAndContentRewritesAreNotLearnable() {
        let candidate = CorrectionCandidate(emitted: first)
        let quoted = "My friend wrote, “\(first)”"
        XCTAssertTrue(CorrectionAligner.align(document: quoted, candidates: [candidate]).passages.isEmpty)

        let rewritten = first.replacingOccurrences(of: "for modern sculpture last spring", with: "that nobody in our town expected to ever see built")
        let alignment = CorrectionAligner.align(document: rewritten, candidates: [candidate])
        XCTAssertEqual(alignment.passages.count, 1)
        XCTAssertTrue(alignment.edits.isEmpty)
        XCTAssertEqual(alignment.excludedEdits, 1)

        let changedValue = CorrectionCandidate(emitted: "We counted twelve paintings in the first room and the guard said there were more upstairs.")
        let valueEdit = CorrectionAligner.align(
            document: "We counted fifteen paintings in the first room and the guard said there were more upstairs.",
            candidates: [changedValue]
        )
        XCTAssertTrue(valueEdit.edits.isEmpty, "A changed value is content, not style")
        XCTAssertEqual(valueEdit.excludedEdits, 1)
    }

    func testWordsAddedAcrossALineBreakAreTooUncertainToLearn() {
        let candidate = CorrectionCandidate(emitted: first)
        // A neighboring column or heading interleaved by a PDF layout.
        let interleaved = first.replacingOccurrences(of: "wing for modern", with: "wing\nOur guide explained\nfor modern")
        let column = CorrectionAligner.align(document: interleaved, candidates: [candidate])
        XCTAssertEqual(column.passages.count, 1)
        XCTAssertTrue(column.edits.isEmpty, "\(column.edits.map(\.final))")
        XCTAssertEqual(column.excludedEdits, 1)

        // The same words added inside a line remain the user's edit, and
        // punctuation added where a line ends is still learnable.
        let inline = first.replacingOccurrences(of: "wing for modern", with: "wing, honestly, for modern")
            .replacingOccurrences(of: "last spring and", with: "last spring;\nand")
        let kept = CorrectionAligner.align(document: inline, candidates: [candidate])
        XCTAssertEqual(Set(kept.edits.map(\.final)), [", honestly,", ";"])
        XCTAssertEqual(kept.excludedEdits, 0)
    }

    /// Regression: with the second dictation's opening "Basically" deleted,
    /// its leftover "the" must not be matched in the first dictation; both
    /// dictations stay matched and each keeps its own edit.
    func testDeletingTheOpeningWordsOfTheSecondOfTwoDictationsKeepsBothMatched() {
        let notebook = "I tried a new note book for my classes, and it made planning the week much easier than before."
        let budget = "Basically the field trip budget covers the bus and lunch, and parents only pay for the museum tickets."
        let document = "I tried a new notebook for my classes, and it made planning the week much easier than before.\n\n"
            + "The field trip budget covers the bus and lunch, and parents only pay for the museum tickets."
        for budgetMode in [CleanupMode.everyday, .writing] {
            let a = CorrectionCandidate(emitted: notebook, cleanupInput: notebook, recognizer: notebook, provenance: .mode(.everyday))
            let b = CorrectionCandidate(emitted: budget, cleanupInput: budget, recognizer: budget, provenance: .mode(budgetMode))
            let alignment = CorrectionAligner.align(document: document, candidates: [a, b])
            XCTAssertEqual(alignment.passages.map(\.candidateID), [a.id, b.id], "\(budgetMode)")
            XCTAssertEqual(alignment.ambiguousRegions, 0, "\(budgetMode)")
            XCTAssertEqual(alignment.exclusions.map(\.reason), [], "\(budgetMode)")
            XCTAssertEqual(alignment.edits.map { [$0.emitted, $0.final, $0.origin.rawValue] },
                           [["note book", "notebook", "recognition"], ["Basically the", "The", "final_edit"]], "\(budgetMode)")
            XCTAssertEqual(alignment.edits.map(\.candidateID), [a.id, b.id], "\(budgetMode)")
        }
    }

    /// Regression: with an opening "Um," deleted, its comma alone must not
    /// pull the passage into the dictation before; both stay matched.
    func testDeletingAnOpeningThatLeavesOnlyACommaKeepsBothMatched() {
        let notebook = "I tried a new note book for my classes, and it made planning the week much easier than before."
        let running = "Um, so I started running in the spring and I noticed two things, the mornings were cooler and the trails were nearly empty every single day."
        let document = "I tried a new notebook for my classes, and it made planning the week much easier than before.\n\n"
            + "So I started running in the spring and I noticed two things, the mornings were cooler and the trails were nearly empty every single day."
        let a = CorrectionCandidate(emitted: notebook, cleanupInput: notebook, recognizer: notebook, provenance: .mode(.everyday))
        let b = CorrectionCandidate(emitted: running, cleanupInput: running, recognizer: running, provenance: .mode(.everyday))
        let alignment = CorrectionAligner.align(document: document, candidates: [a, b])
        XCTAssertEqual(Set(alignment.passages.map(\.candidateID)), [a.id, b.id])
        XCTAssertEqual(alignment.passages.count, 2)
        XCTAssertEqual(alignment.ambiguousRegions, 0)
        XCTAssertEqual(alignment.exclusions.map(\.reason), [])
        XCTAssertEqual(alignment.edits.map { [$0.emitted, $0.final, $0.origin.rawValue] },
                       [["note book", "notebook", "recognition"], ["Um, so", "So", "final_edit"]])
    }

    /// Regression: with the first dictation's closing ", and so on" deleted,
    /// its leftover "and" must not be matched in the dictation after it; both
    /// stay matched and the deletion is learned.
    func testDeletingTheClosingWordsOfTheFirstOfTwoDictationsKeepsBothMatched() {
        let notebook = "I tried a new note book for my classes, and it made planning the week much easier than before, and so on."
        let budget = "The field trip budget covers the bus and lunch, and parents only pay for the museum tickets."
        let a = CorrectionCandidate(emitted: notebook, cleanupInput: notebook, recognizer: notebook, provenance: .mode(.everyday))
        let b = CorrectionCandidate(emitted: budget, cleanupInput: budget, recognizer: budget, provenance: .mode(.writing))
        let document = "I tried a new notebook for my classes, and it made planning the week much easier than before.\n\n" + budget
        let alignment = CorrectionAligner.align(document: document, candidates: [a, b])
        XCTAssertEqual(Set(alignment.passages.map(\.candidateID)), [a.id, b.id])
        XCTAssertEqual(alignment.passages.count, 2)
        XCTAssertEqual(alignment.ambiguousRegions, 0)
        XCTAssertEqual(alignment.exclusions.map(\.reason), [])
        XCTAssertEqual(alignment.edits.map { [$0.emitted, $0.final, $0.origin.rawValue] },
                       [["note book", "notebook", "recognition"], [", and so on", "", "final_edit"]])
    }

    /// Regression: a short sentence the person split off a dictation's
    /// opening, right after another dictation, stays in the dictation's
    /// passage instead of being dropped as the other dictation's text.
    func testASentenceSplitOffTheOpeningAfterAnotherDictationStaysMatched() throws {
        let notebook = CorrectionCandidate(emitted: "I tried a new note book for my classes, and it made planning the week much easier than before.")
        let before = "I tried a new notebook for my classes, and it made planning the week much easier than before.\n\n"
        // "so first" → ". First," swaps a word, so it is left out rather than
        // learned; what matters is that "Okay" stays in the passage.
        let cases: [(emitted: String, finished: String, firstWord: String, edits: [[String]])] = [
            ("Okay so first we buy the tickets then we pack the bags tonight and leave early in the morning.",
             "Okay. First, we buy the tickets then we pack the bags tonight and leave early in the morning.",
             "Okay", []),
            ("um so we went there and the field trip budget covers the bus and lunch, and parents only pay for the museum tickets.",
             "We went there. The field trip budget covers the bus and lunch, and parents only pay for the museum tickets.",
             "We", [["um so we", "We"], ["and the", ". The"]])
        ]
        for value in cases {
            let candidate = CorrectionCandidate(emitted: value.emitted)
            let document = before + value.finished
            let alignment = CorrectionAligner.align(document: document, candidates: [notebook, candidate])
            XCTAssertEqual(alignment.matchedDictations, [notebook.id, candidate.id], value.finished)
            let passage = try XCTUnwrap(alignment.passages.first { $0.candidateID == candidate.id })
            XCTAssertEqual(CorrectionText.tokens(document)[passage.documentTokens.lowerBound].text, value.firstWord, value.finished)
            XCTAssertEqual(alignment.edits.filter { $0.candidateID == candidate.id }.map { [$0.emitted, $0.final] },
                           value.edits, value.finished)
        }
    }

    /// Regression: a dictation's own first or last word that the person kept
    /// and wrote a sentence around stays matched and is never learned as
    /// deleted.
    func testAKeptFirstOrLastWordWithASentenceAroundItIsNotLearnedAsDeleted() throws {
        let budget = "field trip budget covers the bus and lunch, and parents only pay for the museum tickets"
        let cases: [(emitted: String, finished: String, kept: String, edits: [[String]])] = [
            ("So the \(budget).", "So, quick update. The \(budget).", "So", [["the", ", quick update. The"]]),
            ("The \(budget) on Friday.", "The \(budget). Friday is when we collect the money from everyone.", "Friday", [["on", "."]])
        ]
        for value in cases {
            let candidate = CorrectionCandidate(emitted: value.emitted, cleanupInput: value.emitted, recognizer: value.emitted, provenance: .mode(.everyday))
            let alignment = CorrectionAligner.align(document: value.finished, candidates: [candidate])
            let passage = try XCTUnwrap(alignment.passages.first, value.finished)
            XCTAssertTrue(CorrectionText.tokens(value.finished)[passage.documentTokens].contains { $0.text == value.kept }, value.finished)
            XCTAssertEqual(alignment.edits.map { [$0.emitted, $0.final] }, value.edits, value.finished)
        }
    }

    func testRepeatedTakesKeepOnlyEditsBothTakesShow() {
        let takeOne = CorrectionCandidate(emitted: first.replacingOccurrences(of: "crowds", with: "crowd"))
        let takeTwo = CorrectionCandidate(emitted: first.replacingOccurrences(of: "since then", with: "since"))
        let document = first.replacingOccurrences(of: "last spring and", with: "last spring; and")
        let alignment = CorrectionAligner.align(document: document, candidates: [takeOne, takeTwo])
        XCTAssertEqual(alignment.ambiguousRegions, 1)
        XCTAssertEqual(alignment.passages.count, 1)
        XCTAssertEqual(alignment.edits.map(\.final), [";"], "Only the semicolon edit appears in both takes")
    }

    func testOriginsSeparateRecognitionCleanupAndFinalEdits() {
        let input = "I kept a note book of every route and I wrote down the distance like every single time"
        let emitted = "I kept a note book of every route. And I wrote down the distance every single time."
        let candidate = CorrectionCandidate(emitted: emitted, cleanupInput: input, recognizer: input)
        let document = "I kept a notebook of every route and I wrote down the distance like every single time."
        let edits = CorrectionAligner.align(document: document, candidates: [candidate]).edits
        XCTAssertEqual(edits.first { $0.final == "notebook" }?.origin, .recognition)
        XCTAssertEqual(edits.first { $0.final == "and" || $0.final.isEmpty && $0.emitted.contains(".") }?.origin, .cleanup)
        XCTAssertEqual(edits.first { $0.final == "like" }?.origin, .cleanup)

        let legacy = CorrectionAligner.align(document: document, candidates: [CorrectionCandidate(emitted: emitted)]).edits
        XCTAssertTrue(legacy.allSatisfy { $0.origin == .finalEdit && $0.isLegacy }, "Legacy History cannot teach recognition")
    }

    func testMeaningEditsAreNeitherLearnableNorRecognitionFixes() {
        let spoken = "i could attend the design review on friday because the trains were possible to catch this week"
        let emitted = "I could attend the design review on Friday because the trains were possible to catch this week."
        let candidate = CorrectionCandidate(emitted: emitted, cleanupInput: spoken, recognizer: spoken)

        // A flipped negation is content, like a changed value.
        let flipped = CorrectionAligner.align(
            document: emitted.replacingOccurrences(of: "I could", with: "I couldn't"), candidates: [candidate]
        )
        XCTAssertEqual(flipped.passages.count, 1)
        XCTAssertTrue(flipped.edits.isEmpty, "\(flipped.edits.map(\.final))")
        XCTAssertEqual(flipped.excludedEdits, 1)

        // An antonym is the person's own revision, never a recognizer slip.
        let antonym = CorrectionAligner.align(
            document: emitted.replacingOccurrences(of: "were possible", with: "were impossible"), candidates: [candidate]
        ).edits
        XCTAssertEqual(antonym.map(\.final), ["impossible"])
        XCTAssertEqual(antonym.first?.origin, .finalEdit)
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
            XCTAssertFalse(CorrectionText.isWordChange(from: from, to: to), "Never offered for Vocabulary: \(from) → \(to)")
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
        // it is never learned on its own and is offered for Vocabulary instead.
        let wordChanges = [
            ("colour", "color"), ("Smyth", "Smith"), ("recieve", "receive"), ("unecessary", "unnecessary"),
            ("carefull", "careful"), ("dissapear", "disappear"), ("get hub", "GitHub")
        ]
        for (from, to) in wordChanges {
            XCTAssertTrue(CorrectionText.isWordChange(from: from, to: to), "\(from) → \(to)")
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
