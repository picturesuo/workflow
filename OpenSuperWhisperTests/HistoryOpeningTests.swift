import GRDB
import XCTest
@testable import OpenSuperWhisper

/// The ask: a History that cannot open or upgrade never locks WorkFlow out,
/// is copied before an upgrade, and loses nothing.
@MainActor
final class HistoryOpeningTests: XCTestCase {
    private var folder: URL!
    private var history: URL { folder.appendingPathComponent("recordings.sqlite") }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-history-opening-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try? FileManager.default.removeItem(at: folder)
    }

    func testADamagedHistoryIsKeptAndStartFreshSetsItAside() async throws {
        try await store().addRecordingSync(dictation("book the dentist"))
        let file = try FileHandle(forWritingTo: history)
        try file.write(contentsOf: Data(repeating: 0xA5, count: 4096))
        try file.close()
        let damaged = try Data(contentsOf: history)

        let store = store()
        XCTAssertEqual(store.historyProblem?.reason, "Its file is damaged.")
        XCTAssertEqual(store.historyProblem?.keepsNewDictations, true)
        try await store.addRecordingSync(dictation("call the plumber"), source: evidence)
        do {
            _ = try await store.referencedAudioPaths()
            XCTFail("Nothing may be swept while History cannot say what it uses")
        } catch {}

        await store.reopenHistory()
        XCTAssertNotNil(store.historyProblem, "Trying again changes nothing while the file is still damaged")
        XCTAssertEqual(try Data(contentsOf: history), damaged)

        let reopened = await store.reopenHistory(startingFresh: true)
        let aside = try XCTUnwrap(reopened)
        XCTAssertNil(store.historyProblem)
        XCTAssertTrue(aside.lastPathComponent.hasPrefix("recordings-set-aside-"))
        XCTAssertEqual(try Data(contentsOf: aside), damaged, "The old file is whole under its new name")
        let texts = try await texts(store)
        XCTAssertEqual(texts, ["call the plumber"])
        let kept = try await store.dictationSource(for: lastID)
        XCTAssertEqual(kept?.recognizerText, "um call the plumber")
        let relaunched = try await self.texts(self.store())
        XCTAssertEqual(relaunched, ["call the plumber"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("recordings-waiting.sqlite").path))
    }

    func testAnUpgradeKeepsACopyThatDeletedRecordingsLeaveToo() async throws {
        try makeOlderHistory(["buy oat milk", "call the plumber"])

        let store = store()
        XCTAssertNil(store.historyProblem)
        let copy = try copyBeforeUpgrade()
        XCTAssertEqual(try stored(in: copy), ["buy oat milk", "call the plumber"])
        XCTAssertFalse(try columns(of: copy).contains("cleanupFilterPicked"), "The copy is History as it was")
        XCTAssertTrue(try columns(of: history).contains("cleanupFilterPicked"))

        let rows = try await store.fetchRecordings(limit: 10, offset: 0)
        try await store.deleteRecordingSync(try XCTUnwrap(rows.first { $0.transcription == "call the plumber" }))
        XCTAssertEqual(try stored(in: copy), ["buy oat milk"])
    }

    func testAnUpgradeThatFailsAfterItsCopyKeepsBoth() async throws {
        try makeOlderHistory(["buy oat milk"])
        let before = try Data(contentsOf: history)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: history.path)

        let store = store()
        XCTAssertEqual(store.historyProblem?.reason, "WorkFlow isn’t allowed to change its file.")
        XCTAssertEqual(store.historyProblem?.keepsNewDictations, true)
        let copy = try copyBeforeUpgrade()
        let copied = try Data(contentsOf: copy)
        try await store.addRecordingSync(dictation("call the plumber"))
        await store.reopenHistory()
        XCTAssertNotNil(store.historyProblem)
        XCTAssertEqual(try Data(contentsOf: history), before)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: history.path)
        await store.reopenHistory()
        XCTAssertNil(store.historyProblem)
        let texts = try await texts(store)
        XCTAssertEqual(texts.sorted(), ["buy oat milk", "call the plumber"])
        XCTAssertEqual(try Data(contentsOf: copy), copied, "Trying again never replaces the copy")
        XCTAssertEqual(try stored(in: copy), ["buy oat milk"])
    }

    func testAHistoryThatCannotBeCopiedIsNotUpgradedUntilItCan() async throws {
        try makeOlderHistory(["buy oat milk"])
        let before = try Data(contentsOf: history)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)

        let store = store()
        XCTAssertEqual(store.historyProblem?.reason, "WorkFlow isn’t allowed to change its file.")
        XCTAssertEqual(store.historyProblem?.keepsNewDictations, false, "No file can be made beside it")
        try await store.addRecordingSync(dictation("call the plumber"))
        XCTAssertEqual(try Data(contentsOf: history), before)
        let refused = await store.reopenHistory(startingFresh: true)
        XCTAssertNil(refused)
        XCTAssertEqual(try Data(contentsOf: history), before, "A file that cannot be moved stays where it is")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        await store.reopenHistory()
        XCTAssertNil(store.historyProblem)
        let texts = try await texts(store)
        XCTAssertEqual(texts.sorted(), ["buy oat milk", "call the plumber"])
        XCTAssertEqual(try stored(in: copyBeforeUpgrade()), ["buy oat milk"])
    }

    func testDictationsMadeWhileAnotherAppHeldHistoryJoinItAtTheNextLaunch() async throws {
        try await store().addRecordingSync(dictation("buy oat milk"))
        var configuration = Configuration()
        // The other app keeps its transaction open between calls.
        configuration.allowsUnsafeTransactions = true
        let other = try DatabaseQueue(path: history.path, configuration: configuration)
        try await other.writeWithoutTransaction { try $0.execute(sql: "BEGIN EXCLUSIVE") }

        let store = store()
        XCTAssertEqual(store.historyProblem?.reason, "Another app is using its file.")
        try await store.addRecordingSync(dictation("call the plumber"))
        try await other.writeWithoutTransaction { try $0.execute(sql: "ROLLBACK") }

        let next = self.store()
        XCTAssertNil(next.historyProblem)
        let texts = try await texts(next)
        XCTAssertEqual(texts.sorted(), ["buy oat milk", "call the plumber"])
    }

    /// The ask: Delete All's words, "every recording", hold after Start Fresh.
    func testDeleteAllTakesTheHistoryStartFreshSetAside() async throws {
        try makeOlderHistory(["buy oat milk"])
        let oldAudio = try await DatabaseQueue(path: history.path).read { try String.fetchOne($0, sql: "SELECT fileName FROM recordings") }
        try audio(XCTUnwrap(oldAudio))
        try audio("Voice Memo.wav")
        _ = store()
        let copy = try copyBeforeUpgrade()
        try Data(repeating: 0xA5, count: 4096).write(to: history)

        let store = store()
        XCTAssertNotNil(store.historyProblem)
        try await store.deleteAllRecordingsSync()
        XCTAssertEqual(try stored(in: copy), ["buy oat milk"], "It may be all that is left while History is out")
        await store.reopenHistory(startingFresh: true)
        XCTAssertTrue(store.hasSetAsideHistory)
        let today = dictation("call the plumber")
        try audio(today.fileName)
        try await store.addRecordingSync(today)
        let beingSaved = "\(UUID()).wav"
        try audio(beingSaved)

        try await store.deleteAllRecordingsSync()
        XCTAssertFalse(store.hasSetAsideHistory)
        XCTAssertEqual(
            try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)),
            ["recordings.sqlite", "Voice Memo.wav", beingSaved],
            "Audio WorkFlow did not name, or that is newer than Start Fresh, stays"
        )
    }

    func testDeleteAllTakesOldAudioWhenTheSetAsideFileWasRemovedByHand() async throws {
        try await store().addRecordingSync(dictation("buy oat milk"))
        try audio("\(lastID).wav")
        try audio("\(UUID()).mp3")
        try Data(repeating: 0xA5, count: 4096).write(to: history)
        let store = store()
        let reopened = await store.reopenHistory(startingFresh: true)
        try FileManager.default.removeItem(at: XCTUnwrap(reopened))
        XCTAssertTrue(store.hasSetAsideHistory, "Its audio is still there to delete")

        try await store.deleteAllRecordingsSync()
        XCTAssertFalse(store.hasSetAsideHistory)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["recordings.sqlite"])
    }

    // MARK: Made-up files

    private func audio(_ name: String) throws {
        try Data("made-up audio".utf8).write(to: folder.appendingPathComponent(name))
    }

    private var lastID = UUID()
    private var evidence: DictationSource {
        DictationSource(recordingID: lastID, recognizerText: "um call the plumber", disposition: .pasteSent, filter: .builtIn(.everyday))
    }

    private func dictation(_ text: String) -> Recording {
        lastID = UUID()
        return Recording(
            id: lastID, timestamp: Date(), fileName: "\(lastID).wav", transcription: text,
            duration: 2, status: .completed, progress: 1
        )
    }

    /// History as the version before the picked filter left it.
    private func makeOlderHistory(_ texts: [String]) throws {
        let queue = try DatabaseQueue(path: history.path)
        try RecordingStore.migrator().migrate(queue, upTo: "v15_add_cleanup_disposition")
        try queue.write { db in
            for text in texts {
                let id = UUID()
                try db.execute(
                    sql: "INSERT INTO recordings (id, timestamp, fileName, transcription, duration) VALUES (?, ?, ?, ?, 2)",
                    arguments: [id, Date(), "\(id).wav", text]
                )
            }
        }
        try queue.close()
    }

    private func store() -> RecordingStore {
        RecordingStore(
            history: HistoryDatabase(folder: folder), recordingsDirectory: folder,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }, speechDetector: FixedSpeechDetector()
        )
    }

    private func texts(_ store: RecordingStore) async throws -> [String] {
        try await store.fetchRecordings(limit: 10, offset: 0).map(\.transcription)
    }

    private func copyBeforeUpgrade() throws -> URL {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("recordings-before-") }
        XCTAssertEqual(names.count, 1)
        return folder.appendingPathComponent(try XCTUnwrap(names.first))
    }

    private func stored(in file: URL) throws -> [String] {
        try DatabaseQueue(path: file.path).read { try String.fetchAll($0, sql: "SELECT transcription FROM recordings ORDER BY transcription") }
    }

    private func columns(of file: URL) throws -> [String] {
        try DatabaseQueue(path: file.path).read { try $0.columns(in: "recordings").map(\.name) }
    }
}
