import GRDB
import XCTest
@testable import OpenSuperWhisper

/// What Auto learned is kept as counts in one file on this Mac, and goes
/// when the dictation it came from goes. Review findings: deleted dictations
/// stayed in Auto, and a file this version could not wholly read was
/// replaced at the next save.
@MainActor
final class AutoForgettingTests: XCTestCase {
    private var scratch: URL!

    override func setUp() async throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("auto-forgetting-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    func testDeletingDictationsDeletesWhatTheyTaughtAuto() async throws {
        let auto = AutoLearnedStore(url: nil, starter: [:])
        let store = try RecordingStore(
            database: DatabaseQueue(), recordingsDirectory: scratch,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }, speechDetector: FixedSpeechDetector(), autoStore: auto
        )
        let now = Date()
        let kept = dictation("Ship the hotfix after the tests pass", at: now)
        let deleted = dictation("Move the quarterly numbers into the deck", at: now)
        let old = dictation("Find the derivative of x squared", at: now.addingTimeInterval(-40 * 86_400))
        for row in [kept, deleted, old] {
            try await store.addRecordingSync(row)
            auto.add(.dictation(.switched, label: "technical", text: row.transcription, context: AutoContext(app: "com.apple.dt.Xcode"), recordingID: row.id))
        }
        // A dictation from a History set aside earlier, no longer in this one.
        let setAside = UUID()
        auto.add(.dictation(.picked, label: "writing", text: "Thanks for the notes on the draft", context: nil, recordingID: setAside))
        let file = AutoLearnedSource(label: "writing", kind: .file, name: "essay.txt", date: now, bag: AutoCountBag(finishedText: "The essay argues for shorter sentences."))
        auto.add(file)
        auto.rememberTitleWords(["quarterly", "planning"], for: deleted.id)

        try await store.deleteRecordingSync(deleted)
        XCTAssertEqual(learnedFrom(auto), [kept.id, old.id, setAside, nil])
        XCTAssertEqual(auto.titleWords(for: deleted.id), [], "Its title words go too")

        try await store.deleteRecordings(olderThanDays: 30, now: now)
        XCTAssertEqual(learnedFrom(auto), [kept.id, setAside, nil])

        try await store.deleteAllRecordingsSync()
        XCTAssertEqual(learnedFrom(auto), [nil], "Delete All leaves only the file, which has its own Remove")
        XCTAssertEqual(auto.sources(for: "writing"), [file])
    }

    func testAFilePartlyUnreadableIsSetAsideAndWhatCanBeReadIsKept() throws {
        let url = scratch.appendingPathComponent("auto-learned.json")
        let readable = AutoLearnedSource(label: "technical", kind: .file, name: "notes.md", date: Date(timeIntervalSince1970: 2_000_000_000),
                                         bag: AutoCountBag(finishedText: "Run the migration before the deploy."))
        let entry = String(decoding: try JSONEncoder().encode(readable), as: UTF8.self)
        // A later version's kind of source, which this one cannot read.
        let written = Data("[\(entry), {\"label\": \"writing\", \"kind\": \"meeting\"}]".utf8)
        try written.write(to: url)

        let auto = AutoLearnedStore(url: url, starter: [:])
        XCTAssertEqual(auto.sources(for: "technical"), [readable])
        XCTAssertEqual(try setAside(), [], "Only a save that replaces the file copies it aside")
        auto.add(AutoLearnedSource(label: "writing", kind: .file, name: "essay.txt", date: Date(), bag: AutoCountBag(finishedText: "The essay argues for shorter sentences.")))
        auto.waitForWrites()

        XCTAssertEqual(try setAside().map { try Data(contentsOf: $0) }, [written], "The file as it was is kept beside the new one")
        let reread = AutoLearnedStore(url: url, starter: [:])
        XCTAssertEqual(reread.sources(for: "technical"), [readable])
        XCTAssertEqual(reread.sources(for: "writing").map(\.name), ["essay.txt"])
    }

    func testAFileNotReadableAtAllIsSetAsideToo() throws {
        let url = scratch.appendingPathComponent("auto-learned.json")
        let written = Data("{ not json".utf8)
        try written.write(to: url)

        let auto = AutoLearnedStore(url: url, starter: [:])
        auto.add(AutoLearnedSource(label: "writing", kind: .file, name: "essay.txt", date: Date(), bag: AutoCountBag(finishedText: "The essay argues for shorter sentences.")))
        auto.waitForWrites()

        XCTAssertEqual(try setAside().map { try Data(contentsOf: $0) }, [written])

        auto.add(AutoLearnedSource(label: "writing", kind: .file, name: "notes.txt", date: Date(), bag: AutoCountBag(finishedText: "Notes on the second draft.")))
        auto.waitForWrites()
        XCTAssertEqual(try setAside().count, 1, "Copied once, not at every save")

        auto.removeAllDictations()
        auto.waitForWrites()
        XCTAssertEqual(try setAside(), [], "Delete All takes the copies too, which may hold dictations")
    }

    /// Review finding: an unreadable file was copied aside and left as it
    /// was until something else changed, so Delete All left the dictations
    /// it held.
    func testDeleteAllReplacesAFileItCouldNotRead() throws {
        let url = scratch.appendingPathComponent("auto-learned.json")
        try Data("{ not json".utf8).write(to: url)
        let auto = AutoLearnedStore(url: url, starter: [:])
        auto.removeAllDictations()
        auto.waitForWrites()
        XCTAssertEqual(try Data(contentsOf: url), Data("[]".utf8))
        XCTAssertEqual(try setAside(), [])
    }

    /// Saves run off the main thread; quitting waits for them, so a delete
    /// just before the quit is not undone at the next launch.
    func testQuittingWaitsForADeleteStillBeingWritten() throws {
        let url = scratch.appendingPathComponent("auto-learned.json")
        let first = AutoLearnedStore(url: url, starter: [:])
        let id = UUID()
        first.add(.dictation(.picked, label: "writing", text: "Thanks for the notes on the draft", context: nil, recordingID: id))
        first.waitForWrites()

        let writer = DispatchQueue(label: "held writer")
        let auto = AutoLearnedStore(url: url, starter: [:], writer: writer)
        let held = DispatchSemaphore(value: 0)
        writer.async { held.wait() }
        auto.removeDictations([id])
        // Released from another thread while the quit waits on this one.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { held.signal() }
        let app = AppDelegate(meeting: .shared, autoStore: auto)
        app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))

        XCTAssertEqual(learnedFrom(AutoLearnedStore(url: url, starter: [:])), [], "The next launch reads the delete")
        auto.waitForWrites()
    }

    /// History from before Auto has no place for where a dictation went.
    /// Opening it adds one, keeps the rows, and saves new dictations with it.
    func testHistoryFromTheVersionBeforeAutoOpensAndSavesWhereADictationWent() async throws {
        let folder = scratch.appendingPathComponent("history", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("recordings.sqlite")
        let earlier = dictation("Ship the hotfix after the tests pass", at: Date(timeIntervalSince1970: 2_000_000_000))
        do {
            let older = try DatabaseQueue(path: file.path)
            try RecordingStore.migrator().migrate(older, upTo: "v21_add_text_before_learned_fixes")
            try await older.write { db in
                try earlier.insert(db)
                // The evidence is today's record, written while the column
                // this version adds is there.
                try db.execute(sql: "ALTER TABLE dictation_sources ADD COLUMN autoContext TEXT")
                try DictationSource(recordingID: earlier.id, recognizerText: earlier.transcription, disposition: .pasteSent, filter: .builtIn(.technical)).insert(db)
                try db.execute(sql: "ALTER TABLE dictation_sources DROP COLUMN autoContext")
            }
            try older.close()
        }

        let store = RecordingStore(
            history: HistoryDatabase(folder: folder), recordingsDirectory: folder,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }, autoStore: AutoLearnedStore(url: nil, starter: [:])
        )
        XCTAssertNil(store.historyProblem)
        let read = try await store.dictationSource(for: earlier.id)
        XCTAssertEqual(read?.recognizerText, earlier.transcription)
        XCTAssertNil(read?.autoContext)

        let later = dictation("Move the quarterly numbers into the deck", at: Date(timeIntervalSince1970: 2_000_000_100))
        let context = AutoContext(DictationContext(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", windowTitle: "Bio HW 4 grades for Sam"))
        try await store.addRecordingSync(later, source: DictationSource(
            recordingID: later.id, recognizerText: later.transcription, disposition: .pasteSent, filter: .builtIn(.writing), autoContext: context
        ))
        let saved = try await store.dictationSource(for: later.id)
        XCTAssertEqual(saved?.autoContext, AutoContext(app: "com.tinyspeck.slackmacgap", appName: "Slack"), "Saved without its title words")
    }

    // MARK: Harness

    private func dictation(_ text: String, at timestamp: Date) -> Recording {
        let id = UUID()
        return Recording(id: id, timestamp: timestamp, fileName: "\(id).wav", transcription: text, duration: 2, status: .completed, progress: 1)
    }

    private func setAside() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: scratch, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("auto-learned.unreadable-") }
    }

    /// The History dictations Auto learned from, nil for a file, in a fixed order.
    private func learnedFrom(_ auto: AutoLearnedStore) -> [UUID?] {
        (auto.sources(for: "technical") + auto.sources(for: "writing"))
            .sorted { ($0.recordingID == nil ? 1 : 0, $0.date) < ($1.recordingID == nil ? 1 : 0, $1.date) }
            .map(\.recordingID)
    }
}
