import GRDB
import XCTest
@testable import OpenSuperWhisper

/// The asks: a finished recording is never deleted or overwritten by another
/// WorkFlow, and one row with a value this version does not know never hides
/// the others.
@MainActor
final class SharedHistoryTests: XCTestCase {
    private var scratch: URL!
    private var cleanup: [URL] = []

    override func setUp() async throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-shared-history-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for url in cleanup + [scratch!] { try? FileManager.default.removeItem(at: url) }
        cleanup = []
    }

    /// Each WorkFlow has its own queue, engine and connection to one History
    /// file; only the engines are scripted.
    func testAWorkFlowThatFinishesSecondKeepsTheFinishedRecording() async throws {
        let meeting = AudioRecorder.temporaryRecordingsDirectory.appendingPathComponent("\(UUID()).wav")
        try FileManager.default.createDirectory(at: meeting.deletingLastPathComponent(), withIntermediateDirectories: true)
        cleanup.append(meeting)
        try writeSilentWAV(to: meeting, seconds: 2)
        let audio = try Data(contentsOf: meeting)

        let firstEntered = expectation(description: "The first WorkFlow is transcribing")
        let firstEngine = ControlledTranscriptionEngine { _ in firstEntered.fulfill() }
        let firstStore = try store()
        let first = queue(firstEngine, firstStore)
        await first.addFileToQueue(url: meeting, title: "Standup", mode: .meeting)
        await fulfillment(of: [firstEntered], timeout: 5)

        let secondEntered = expectation(description: "The second WorkFlow took the same meeting")
        let secondEngine = ControlledTranscriptionEngine { _ in secondEntered.fulfill() }
        let second = queue(secondEngine, try store())
        second.startProcessingQueue()
        await fulfillment(of: [secondEntered], timeout: 5)

        firstEngine.finish(meeting, text: "we agreed to ship on friday")
        await wait("the first to finish") { !first.isProcessing }
        secondEngine.finish(meeting, text: "we agreed to ship on friday")
        await wait("the second to finish") { !second.isProcessing }

        let rows = try await firstStore.fetchRecordings(limit: 10, offset: 0)
        let row = try XCTUnwrap(rows.first)
        cleanup.append(row.url)
        XCTAssertEqual(row.transcription, "we agreed to ship on friday")
        XCTAssertEqual(row.status, .completed)
        XCTAssertEqual(try? Data(contentsOf: row.url), audio, "The finished audio is still the recording")
    }

    func testARowWithValuesThisVersionDoesNotKnowHidesNothing() async throws {
        let store = try store()
        let rows = ["buy oat milk", "call the plumber", "book the dentist"].enumerated().map { index, text in
            let id = UUID()
            return Recording(
                id: id, timestamp: Date(timeIntervalSince1970: 1_766_000_000 + Double(index)), fileName: "\(id).wav",
                transcription: text, duration: 2, status: .completed, progress: 1
            )
        }
        for row in rows {
            try await store.addRecordingSync(row, source: DictationSource(
                recordingID: row.id, recognizerText: "um \(row.transcription)", emittedText: row.transcription, disposition: .pasteSent,
                filter: .builtIn(.everyday), captureOrigin: .live
            ))
        }
        let newer = rows[1].id
        let other = try DatabaseQueue(path: file.path)
        try await other.write { db in
            try db.execute(sql: """
                UPDATE recordings SET status = 'archived', mode = 'interview', cleanupSource = 'new_provider',
                    cleanupMode = 'podcast', cleanupFilterReason = '{"moonPhase":{}}', cleanupFilterAuto = '{"v":9}',
                    cleanupDisposition = '{"v":9}',
                    cleanupLearned = '{"v":9}', regeneration = '{"v":9}'
                WHERE id = ?
                """, arguments: [newer])
            try db.execute(sql: """
                UPDATE dictation_sources SET disposition = 'sent_by_mail', selectedMode = 'podcast', cleanupSource = 'new_provider',
                    captureOrigin = 'phone', filterReason = '{"moonPhase":{}}', speechActivity = 'guessed',
                    learnedPreferences = '[{"v":9}]'
                WHERE recordingID = ?
                """, arguments: [newer])
        }
        let stored = try await other.read { try Row.fetchAll($0, sql: "SELECT * FROM recordings ORDER BY timestamp") }

        let shown = try await store.fetchRecordings(limit: 10, offset: 0)
        XCTAssertEqual(shown.map(\.transcription), ["book the dentist", "call the plumber", "buy oat milk"])
        XCTAssertEqual(shown[1].status, .completed, "A status it does not know never puts the row back in the queue")
        XCTAssertNil(shown[1].cleanupSource)
        let found = try await store.searchRecordingsAsync(query: "plumber")
        XCTAssertEqual(found.map(\.id), [newer])
        let taught = try await store.learningCandidates()
        XCTAssertEqual(taught.count, 2, "Learn still reads the rows it knows")
        let heard = try await store.dictationSource(for: newer)
        XCTAssertEqual(heard?.recognizerText, "um call the plumber")
        let after = try await other.read { try Row.fetchAll($0, sql: "SELECT * FROM recordings ORDER BY timestamp") }
        XCTAssertEqual(after, stored, "Reading a row never rewrites the values it does not know")

        try await store.deleteAllRecordingsSync()
        let left = try await store.recordingCount()
        XCTAssertEqual(left, 0)
    }

    private var file: URL { scratch.appendingPathComponent("recordings.sqlite") }

    private func store() throws -> RecordingStore {
        try RecordingStore(
            database: DatabaseQueue(path: file.path),
            recordingsDirectory: scratch,
            cancelQueuedRecording: { _ in },
            stopPlayback: { _ in },
            speechDetector: FixedSpeechDetector()
        )
    }

    private func queue(_ engine: ControlledTranscriptionEngine, _ store: RecordingStore) -> TranscriptionQueue {
        TranscriptionQueue(
            transcriptionService: TranscriptionService(engine: engine), recordingStore: store,
            cleanupPipeline: BesideQueueFixtures.localPipeline()
        )
    }

    private func wait(_ what: String, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(condition(), "Timed out waiting for \(what)", file: file, line: line)
    }
}
