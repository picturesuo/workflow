import GRDB
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// An old app's folder as Chat or GlowScribe left it: History, audio named
/// after its rows, and other files. Made up by the test, in a private folder.
enum OldAppFixture {
    @discardableResult
    static func make(_ identifier: String, in root: URL, texts: [String], others: [String: String] = [:]) throws -> URL {
        let folder = root.appendingPathComponent(identifier)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("recordings"), withIntermediateDirectories: true)
        let queue = try DatabaseQueue(path: folder.appendingPathComponent("recordings.sqlite").path)
        try RecordingStore.migrator().migrate(queue)
        for text in texts {
            let row = recording(text)
            try queue.write { try row.insert($0) }
            try Data("audio of \(text)".utf8).write(to: folder.appendingPathComponent("recordings/\(row.fileName)"))
        }
        try queue.close()
        for (name, content) in others { try Data(content.utf8).write(to: folder.appendingPathComponent(name)) }
        return folder
    }

    static func recording(_ text: String) -> Recording {
        let id = UUID()
        return Recording(id: id, timestamp: Date(), fileName: "\(id).wav", transcription: text, duration: 2, status: .completed, progress: 1)
    }
}

/// The ask: the old Chat and GlowScribe folders are copied over once, so a
/// deleted recording never comes back; a copy counts as done only when all of
/// it succeeded, an interrupted one finishes later with its rows, both
/// folders' rows arrive, no journal is copied beside the current History, and
/// the old folders go only on the person's click.
@MainActor
final class OldAppFoldersTests: XCTestCase {
    private static let chat = "com.picturesuo.Chat"
    private static let glow = "com.picturesuo.GlowScribe"
    private struct Interrupted: Error {}

    private var root: URL!
    private var suites: [String] = []

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("OldAppFoldersTests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    }

    // MARK: Every interruption

    /// The rule: wherever the copy is interrupted, later launches bring every
    /// old recording and its audio exactly once, and one deleted after a
    /// launch never comes back. Every pair of interruptions is tried, both as
    /// steps that fail and both as quits. A failed step leaves WorkFlow open,
    /// and one recording is deleted there before the next launch. A quit
    /// leaves the disk as it was at that step, so one is deleted only after
    /// the launch that follows the quits.
    func testNoInterruptionLosesARecordingOrBringsADeletedOneBack() async throws {
        let start = try mac("start")
        try OldAppFixture.make(Self.chat, in: start.root, texts: ["book the dentist", "buy oat milk"], others: ["model.bin": "a model"])
        try OldAppFixture.make(Self.glow, in: start.root, texts: ["call the plumber"])
        let steps = try steps(from: start)
        XCTAssertGreaterThan(steps, 8, "The fixture has a file, rows, audio and a model to stop between")

        for isQuit in [false, true] {
            var pairs = 0
            for first in 1...steps {
                // What is left after the first stop decides how many second
                // stops there are. The last try, which none reaches, is the
                // first stop alone.
                var second = 1
                while try await check(start, stops: [first, second], isQuit: isQuit) { second += 1 }
                pairs += second - 1
            }
            XCTAssertGreaterThan(pairs, steps, "Second stops are reached, \(isQuit ? "quit" : "failed")")
        }
    }

    /// The same rule where an earlier version already copied Chat's folder,
    /// kept no record of it, and left GlowScribe's rows behind.
    func testNoInterruptionAfterAnEarlierVersionsCopyBringsADeletedRecordingBack() async throws {
        let start = try mac("start")
        let old = try OldAppFixture.make(Self.chat, in: start.root, texts: ["book the dentist", "buy oat milk"])
        try OldAppFixture.make(Self.glow, in: start.root, texts: ["call the plumber"])
        // What that version did: a plain copy of every file.
        try FileManager.default.copyItem(at: old, to: start.current)
        let store = store(HistoryDatabase(folder: start.current), start)
        let deleted = try await row("buy oat milk", in: store)
        try await store.deleteRecordingSync(deleted)
        // And at the next launch it copied the deleted audio back.
        try FileManager.default.copyItem(
            at: old.appendingPathComponent("recordings/\(deleted.fileName)"),
            to: start.current.appendingPathComponent("recordings/\(deleted.fileName)")
        )

        let steps = try steps(from: start)
        XCTAssertGreaterThan(steps, 2)
        for isQuit in [false, true] {
            for first in 1...steps {
                let isReached = try await check(
                    start, stops: [first], isQuit: isQuit, expected: ["book the dentist", "call the plumber"]
                )
                XCTAssertTrue(isReached, "stop \(first)")
            }
        }
    }

    /// Launches once for each stop, deletes one recording as the rule says,
    /// then launches twice undisturbed. Returns whether the last stop was
    /// reached; every earlier one must be.
    private func check(
        _ start: Mac, stops: [Int], isQuit: Bool,
        expected: Set<String> = ["book the dentist", "buy oat milk", "call the plumber"]
    ) async throws -> Bool {
        let mac = try copy(of: start)
        defer { try? FileManager.default.removeItem(at: mac.root) }
        var left = expected
        let name = "stopped at \(stops), \(isQuit ? "quit" : "failed")"
        var isReached = true
        for (index, stop) in stops.enumerated() {
            XCTAssertTrue(isReached, "\(name): an earlier stop was not reached")
            var store: RecordingStore
            (store, isReached) = try launch(mac, stoppingAt: stop, isQuit: isQuit)
            if isQuit, isReached {
                guard index == stops.count - 1 else { continue }
                store = try launch(mac)
            }
            if let row = try await store.fetchRecordings(limit: 10, offset: 0).max(by: { $0.transcription < $1.transcription }) {
                try await store.deleteRecordingSync(row)
                left.remove(row.transcription)
            }
        }
        for _ in 0..<2 {
            let store = try launch(mac)
            let rows = try await store.fetchRecordings(limit: 10, offset: 0)
            XCTAssertEqual(rows.map(\.transcription).sorted(), left.sorted(), name)
            for row in rows {
                XCTAssertEqual(try String(contentsOf: mac.audio(row), encoding: .utf8), "audio of \(row.transcription)", name)
            }
            XCTAssertEqual(try names(in: mac.current.appendingPathComponent("recordings")), Set(rows.map(\.fileName)), name)
            let beside = try names(in: mac.current).subtracting(["recordings", "recordings.sqlite", "model.bin"])
            XCTAssertEqual(beside, [], name)
            XCTAssertEqual(mac.folders().leftover()?.isCopied, true, name)
        }
        return isReached
    }

    // MARK: What the copy takes

    func testAnInterruptedWritesJournalIsUsedAndNotCopied() async throws {
        let mac = try mac("mac")
        // Long and many, so the unfinished save below reaches the file before
        // it ends: SQLite keeps a shorter one in memory.
        let spoken = (0..<60).map { "\($0) " + String(repeating: "book the dentist ", count: 200) }.sorted()
        let folder = try OldAppFixture.make(Self.chat, in: mac.root, texts: spoken)
        // Chat crashed while it was saving: some rows are half saved, and
        // the journal holds them as they were.
        let writing = root.appendingPathComponent("writing.sqlite")
        try FileManager.default.copyItem(at: folder.appendingPathComponent("recordings.sqlite"), to: writing)
        try await DatabaseQueue(path: writing.path).writeWithoutTransaction { db in
            try db.execute(sql: """
                PRAGMA cache_size = 1; PRAGMA cache_spill = 1;
                BEGIN IMMEDIATE; UPDATE recordings SET transcription = 'half saved'
                """)
            for suffix in ["", "-journal"] {
                let file = folder.path + "/recordings.sqlite" + suffix
                try? FileManager.default.removeItem(atPath: file)
                try FileManager.default.copyItem(atPath: writing.path + suffix, toPath: file)
            }
            try db.execute(sql: "ROLLBACK")
        }
        let before = try Data(contentsOf: folder.appendingPathComponent("recordings.sqlite"))
        XCTAssertNotNil(before.range(of: Data("half saved".utf8)), "The fixture is caught in the middle of a write")

        let store = try launch(mac)

        let texts = try await store.fetchRecordings(limit: 100, offset: 0).map(\.transcription).sorted()
        XCTAssertEqual(texts, spoken)
        XCTAssertFalse(try names(in: mac.current).contains("recordings.sqlite-journal"))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("recordings.sqlite")), before, "The old folder is never written")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path + "/recordings.sqlite-journal"))
    }

    func testRecordingsMadeInWorkFlowStayBesideTheOldOnes() async throws {
        let mac = try mac("mac")
        let own = store(HistoryDatabase(folder: mac.current), mac)
        try await own.addRecordingSync(OldAppFixture.recording("water the plants"))
        try OldAppFixture.make(Self.chat, in: mac.root, texts: ["book the dentist"])
        try OldAppFixture.make(Self.glow, in: mac.root, texts: ["call the plumber"])

        let texts = try await texts(try launch(mac))
        XCTAssertEqual(texts, ["book the dentist", "call the plumber", "water the plants"])
    }

    func testADamagedOldHistoryIsNotCalledCopiedAndStopsNothingElse() async throws {
        let mac = try mac("mac")
        try OldAppFixture.make(Self.chat, in: mac.root, texts: ["book the dentist"])
        let glow = try OldAppFixture.make(Self.glow, in: mac.root, texts: ["call the plumber"])
        try Data(repeating: 0xA5, count: 4_096).write(to: glow.appendingPathComponent("recordings.sqlite"))

        for _ in 0..<2 {
            let store = try launch(mac)
            XCTAssertNil(store.historyProblem)
            let texts = try await texts(store)
            XCTAssertEqual(texts, ["book the dentist"])
            XCTAssertEqual(mac.folders().leftover()?.isCopied, false)
        }
    }

    /// Chat's History began as a copy of GlowScribe's, so both files carry one
    /// creation date. A damaged one of Chat's brought no rows over, so
    /// GlowScribe's still have to be.
    func testADamagedChatHistoryDoesNotHideGlowScribesRows() async throws {
        let mac = try mac("mac")
        let own = store(HistoryDatabase(folder: mac.current), mac)
        try await own.addRecordingSync(OldAppFixture.recording("water the plants"))
        let glow = try OldAppFixture.make(Self.glow, in: mac.root, texts: ["call the plumber"])
        let chat = try OldAppFixture.make(Self.chat, in: mac.root, texts: ["book the dentist"])
        let created = Date(timeIntervalSince1970: 1_780_000_000)
        let histories = [glow, chat].map { $0.appendingPathComponent("recordings.sqlite") }
        try Data(repeating: 0xA5, count: 4_096).write(to: histories[1])
        for file in histories { try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: file.path) }

        for _ in 0..<2 {
            let texts = try await texts(try launch(mac))
            XCTAssertEqual(texts, ["call the plumber", "water the plants"])
            XCTAssertEqual(mac.folders().leftover()?.isCopied, false)
        }
    }

    /// Start Fresh sets the copied History aside. The next launch neither
    /// brings it back nor leaves its audio only in the old folder.
    func testAHistorySetAsideByStartFreshIsNotCopiedAgain() async throws {
        let mac = try mac("mac")
        let chat = try OldAppFixture.make(Self.chat, in: mac.root, texts: ["book the dentist"])
        try Data(repeating: 0xA5, count: 4_096).write(to: chat.appendingPathComponent("recordings.sqlite"))
        let first = try launch(mac)
        XCTAssertEqual(first.historyProblem?.reason, "Its file is damaged.", "It is shown, so the person can act on it")
        let aside = await first.reopenHistory(startingFresh: true)
        XCTAssertNotNil(aside)

        let second = try launch(mac)
        XCTAssertNil(second.historyProblem)
        let texts = try await texts(second)
        XCTAssertEqual(texts, [])
        XCTAssertEqual(try names(in: mac.current.appendingPathComponent("recordings")), try names(in: chat.appendingPathComponent("recordings")))
        XCTAssertEqual(mac.folders().leftover()?.isCopied, true)
    }

    // MARK: Removing

    func testTheOldFoldersStayUntilTheyAreRemovedAndOnlyTheyGo() async throws {
        let mac = try mac("mac")
        try OldAppFixture.make(Self.chat, in: mac.root, texts: ["book the dentist"])
        try OldAppFixture.make(Self.glow, in: mac.root, texts: ["call the plumber"])
        _ = try launch(mac)
        let left = try XCTUnwrap(mac.folders().leftover())
        XCTAssertEqual(left.identifiers, [Self.chat, Self.glow], "The copy removes nothing")
        XCTAssertGreaterThan(left.bytes, 0)

        try mac.folders().remove(left)

        XCTAssertEqual(try names(in: mac.root), [AppIdentity.bundleIdentifier])
        XCTAssertNil(mac.folders().leftover())
        let texts = try await texts(try launch(mac))
        XCTAssertEqual(texts, ["book the dentist", "call the plumber"])
    }

    /// Settings offers the removal only while an old folder exists, and says
    /// when something in it is not copied yet.
    func testStorageOffersTheOldFoldersOnlyWhileTheyExist() throws {
        let mac = try mac("mac")
        func shown(_ name: String) throws -> (texts: [String], buttons: [String]) {
            let model = SettingsViewModel(
                credentials: StoredCredentialStatus(bedrock: { false }, cleanup: { _ in false }),
                speechModelRoots: SpeechModelStorage.Roots(parakeetFolders: [], whisperDirectory: root.appendingPathComponent("none"))
            )
            let page = StorageSettingsSection(viewModel: model, oldFolders: mac.folders()).padding(24)
                .background(Color(nsColor: .windowBackgroundColor))
            let host = OffscreenHost(page, size: CGSize(width: 680, height: 900))
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            host.host.layoutSubtreeIfNeeded()
            if ProcessInfo.processInfo.environment["WF_RENDER_DIR"] != nil {
                let bitmap = try XCTUnwrap(host.host.bitmapImageRepForCachingDisplay(in: host.host.bounds))
                host.host.cacheDisplay(in: host.host.bounds, to: bitmap)
                ShareReadyRenders.save(bitmap, name: "storage-\(name)", in: self)
            }
            return AccessibilityTree.withSwiftUITree {
                (AccessibilityTree.texts(in: host.host),
                 AccessibilityTree.labels(in: host.host, roles: [.button]).filter { $0.hasPrefix("Remove Old") })
            }
        }

        XCTAssertEqual(try shown("none").buttons, [])

        try OldAppFixture.make(Self.chat, in: mac.root, texts: ["book the dentist"])
        try OldAppFixture.make(Self.glow, in: mac.root, texts: ["call the plumber"])
        let before = try shown("not-copied")
        XCTAssertEqual(before.buttons.count, 1)
        XCTAssertTrue(before.texts.contains("Old Chat and GlowScribe folders"), before.texts.description)
        XCTAssertTrue(before.texts.contains { $0.contains("Not all copied into WorkFlow yet.") }, before.texts.description)

        _ = try launch(mac)
        let after = try shown("copied")
        XCTAssertEqual(after.buttons.count, 1)
        XCTAssertTrue(after.texts.contains { $0.contains("Already copied into WorkFlow.") }, after.texts.description)
    }

    func testAnOldAppThatIsOpenIsNeitherCopiedNorRemoved() async throws {
        let mac = try mac("mac")
        try OldAppFixture.make(Self.chat, in: mac.root, texts: ["book the dentist"])
        var open = mac.folders()
        open.isRunning = { $0 == Self.chat }

        let during = try await texts(store(open.openHistory(), mac))
        XCTAssertEqual(during, [])
        let left = try XCTUnwrap(open.leftover())
        XCTAssertFalse(left.isCopied)
        XCTAssertThrowsError(try open.remove(left)) {
            XCTAssertEqual($0.localizedDescription, "Chat is open. Quit it, then remove its folder.")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: mac.root.appendingPathComponent(Self.chat).path))

        let after = try await texts(try launch(mac))
        XCTAssertEqual(after, ["book the dentist"])
    }

    // MARK: Made-up Macs

    /// One Application Support folder and the preferences beside it.
    private struct Mac {
        let root: URL
        let defaults: UserDefaults
        var current: URL { root.appendingPathComponent(AppIdentity.bundleIdentifier) }

        func audio(_ row: Recording) -> URL { current.appendingPathComponent("recordings/\(row.fileName)") }

        func folders() -> OldAppFolders {
            var folders = OldAppFolders(applicationSupport: root, defaults: defaults)
            folders.isRunning = { _ in false }
            return folders
        }
    }

    private func mac(_ name: String) throws -> Mac {
        let suite = testSuiteName("OldAppFoldersTests")
        suites.append(suite)
        let mac = Mac(root: root.appendingPathComponent(name), defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        // WorkFlow's own folder is there before the copy: it holds the lock
        // that keeps a second WorkFlow from opening.
        try FileManager.default.createDirectory(at: mac.root, withIntermediateDirectories: true)
        return mac
    }

    private func copy(of start: Mac) throws -> Mac {
        let mac = try mac(UUID().uuidString)
        try restore(start.root, to: mac)
        return mac
    }

    private func restore(_ disk: URL, to mac: Mac) throws {
        try? FileManager.default.removeItem(at: mac.root)
        try FileManager.default.copyItem(at: disk, to: mac.root)
    }

    private func steps(from start: Mac) throws -> Int {
        let mac = try copy(of: start)
        var steps = 0
        var folders = mac.folders()
        folders.beforeStep = { steps += 1 }
        _ = folders.openHistory()
        return steps
    }

    private func launch(_ mac: Mac) throws -> RecordingStore {
        store(mac.folders().openHistory(), mac)
    }

    /// Opens WorkFlow, whose copy is stopped before step `stop`, counted from
    /// 1, and says whether the copy got that far. A quit leaves the disk and
    /// the preferences as they were then, and its History is not to be used.
    private func launch(_ mac: Mac, stoppingAt stop: Int, isQuit: Bool) throws -> (RecordingStore, isReached: Bool) {
        var step = 0
        var atQuit: (disk: URL, progress: Any?)?
        var folders = mac.folders()
        folders.beforeStep = { [root] in
            step += 1
            guard step == stop else { return }
            guard isQuit else { throw Interrupted() }
            let disk = root!.appendingPathComponent("quit-\(UUID())")
            try FileManager.default.copyItem(at: mac.root, to: disk)
            atQuit = (disk, mac.defaults.object(forKey: OldAppFolders.progressKey))
        }
        let database = folders.openHistory()
        let opened = store(database, mac)
        guard let atQuit else { return (opened, step >= stop) }
        try restore(atQuit.disk, to: mac)
        try FileManager.default.removeItem(at: atQuit.disk)
        mac.defaults.set(atQuit.progress, forKey: OldAppFolders.progressKey)
        return (opened, true)
    }

    private func store(_ database: HistoryDatabase, _ mac: Mac) -> RecordingStore {
        RecordingStore(
            history: database, recordingsDirectory: mac.current.appendingPathComponent("recordings"),
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }, speechDetector: FixedSpeechDetector()
        )
    }

    private func texts(_ store: RecordingStore) async throws -> [String] {
        try await store.fetchRecordings(limit: 10, offset: 0).map(\.transcription).sorted()
    }

    private func row(_ text: String, in store: RecordingStore) async throws -> Recording {
        let rows = try await store.fetchRecordings(limit: 10, offset: 0)
        return try XCTUnwrap(rows.first { $0.transcription == text })
    }

    private func names(in folder: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
    }
}
