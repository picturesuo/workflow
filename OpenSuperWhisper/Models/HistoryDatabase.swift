import Foundation
import GRDB

/// Why History's own file is not the one in use.
struct HistoryProblem: Equatable {
    let reason: String
    /// Whether new dictations are saved to a file that joins History later.
    /// False when not even that file could be made, so they last until quit.
    let keepsNewDictations: Bool

    init(_ error: Error, keepsNewDictations: Bool) {
        self.keepsNewDictations = keepsNewDictations
        let file = (error as? CocoaError)?.code
        reason = switch (error as? DatabaseError)?.resultCode {
        case nil where file == .fileWriteOutOfSpace: "Your Mac is out of storage."
        case nil where file == .fileWriteNoPermission || file == .fileReadNoPermission:
            "\(AppIdentity.productName) isn’t allowed to change its file."
        case .SQLITE_BUSY, .SQLITE_LOCKED: "Another app is using its file."
        case .SQLITE_FULL: "Your Mac is out of storage."
        case .SQLITE_PERM, .SQLITE_READONLY, .SQLITE_CANTOPEN, .SQLITE_AUTH:
            "\(AppIdentity.productName) isn’t allowed to change its file."
        case .SQLITE_CORRUPT, .SQLITE_NOTADB: "Its file is damaged."
        default: "Its file couldn’t be read or upgraded."
        }
    }
}

/// The database History reads and writes. When `recordings.sqlite` cannot be
/// opened or upgraded it is left as it is, and a waiting file beside it takes
/// the new dictations until History opens again and they join it.
final class HistoryDatabase: @unchecked Sendable {
    /// Thrown inside a queue that was replaced while the call waited its turn.
    private struct Replaced: Error {}

    private let lock = NSLock()
    private var queue: DatabaseQueue
    private var currentProblem: HistoryProblem?
    private let folder: URL?

    private var current: DatabaseQueue { lock.withLock { queue } }
    var problem: HistoryProblem? { lock.withLock { currentProblem } }

    /// A database that is already open.
    init(_ queue: DatabaseQueue) throws {
        try RecordingStore.migrator().migrate(queue)
        self.queue = queue
        folder = nil
    }

    /// Always gives a database to work with; `problem` says when it is not History's own.
    init(folder: URL) {
        self.folder = folder
        do {
            queue = try Self.openHistory(in: folder)
            try? joinWaiting(to: queue)
        } catch {
            let waiting = try? Self.openWaiting(in: folder)
            currentProblem = HistoryProblem(error, keepsNewDictations: waiting != nil)
            queue = waiting ?? Self.inMemory()
        }
    }

    static func inMemory() -> DatabaseQueue {
        // Needs no file; without it there is no SQLite to run on at all.
        let queue = try! DatabaseQueue()
        try! RecordingStore.migrator().migrate(queue)
        return queue
    }

    // MARK: Reading and writing

    func read<T>(_ value: (Database) throws -> T) throws -> T {
        while true {
            let queue = current
            do {
                return try queue.read { db in
                    guard queue === current else { throw Replaced() }
                    return try value(db)
                }
            } catch where queue !== current {}
        }
    }

    func write<T>(_ updates: (Database) throws -> T) throws -> T {
        while true {
            let queue = current
            do {
                return try queue.write { db in
                    guard queue === current else { throw Replaced() }
                    return try updates(db)
                }
            } catch where queue !== current {}
        }
    }

    func read<T: Sendable>(_ value: @escaping @Sendable (Database) throws -> T) async throws -> T {
        while true {
            let queue = current
            do {
                return try await queue.read { [self] db in
                    guard queue === current else { throw Replaced() }
                    return try value(db)
                }
            } catch where queue !== current {}
        }
    }

    func write<T: Sendable>(_ updates: @escaping @Sendable (Database) throws -> T) async throws -> T {
        while true {
            let queue = current
            do {
                return try await queue.write { [self] db in
                    guard queue === current else { throw Replaced() }
                    return try updates(db)
                }
            } catch where queue !== current {}
        }
    }

    // MARK: Opening again

    /// Opens History's file again and moves what was dictated meanwhile into it.
    func tryAgain() {
        guard let folder, let old = lock.withLock({ currentProblem == nil ? nil : queue }) else { return }
        do {
            let history = try Self.openHistory(in: folder)
            // Inside the old database's turn: a call before it is copied, and
            // one after it finds the database replaced and goes to the new one.
            try old.writeWithoutTransaction { db in
                try Self.copyRows(from: db, to: history)
                lock.withLock {
                    queue = history
                    currentProblem = nil
                }
            }
            try? old.close()
            Self.removeWaiting(in: folder)
        } catch {
            stillOut(error)
        }
    }

    private func stillOut(_ error: Error) {
        lock.withLock {
            currentProblem = currentProblem.map { HistoryProblem(error, keepsNewDictations: $0.keepsNewDictations) }
        }
    }

    /// Moves History's file aside under a new name and starts a new one.
    /// Returns where the old file is now. Nil when it could not be moved or no
    /// new one could be started, and then it is back in its place.
    func startFresh(now: Date = Date()) -> URL? {
        guard let folder, problem != nil else { return nil }
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd-HHmmss"
        let history = Self.historyFile(in: folder)
        let aside = folder.appendingPathComponent("\(Self.setAsidePrefix)\(stamp.string(from: now)).sqlite")
        let mark = folder.appendingPathComponent(".\(aside.lastPathComponent)")
        var moved: [(from: URL, to: URL)] = []
        func putBack() {
            try? FileManager.default.removeItem(at: mark)
            for file in moved {
                // At most a new History that failed before it took any row.
                try? FileManager.default.removeItem(at: file.from)
                try? FileManager.default.moveItem(at: file.to, to: file.from)
            }
        }
        do {
            // SQLite needs a journal under its database's name to finish or
            // undo an interrupted write, so they move together.
            for suffix in ["", "-journal", "-wal", "-shm"] {
                let from = URL(fileURLWithPath: history.path + suffix)
                guard FileManager.default.fileExists(atPath: from.path) else { continue }
                let to = URL(fileURLWithPath: aside.path + suffix)
                try FileManager.default.moveItem(at: from, to: to)
                moved.append((from, to))
            }
            try Data().write(to: mark)
        } catch {
            putBack()
            stillOut(error)
            return nil
        }
        tryAgain()
        guard problem == nil else {
            putBack()
            return nil
        }
        return aside
    }

    /// Deleted recordings leave the copies made before an upgrade too.
    func forget(_ ids: [UUID]) {
        for copy in files(Self.copyPrefix) where copy.pathExtension == "sqlite" {
            try? DatabaseQueue(path: copy.path).write { db in
                for id in ids {
                    try db.execute(sql: "DELETE FROM recordings WHERE id = ?", arguments: [id])
                }
            }
        }
    }

    // MARK: Files

    static func historyFile(in folder: URL) -> URL { folder.appendingPathComponent("recordings.sqlite") }
    static func waitingFile(in folder: URL) -> URL { folder.appendingPathComponent("recordings-waiting.sqlite") }
    static let copyPrefix = "recordings-before-"
    static let setAsidePrefix = "recordings-set-aside-"

    /// Files beside History whose names start with `prefix`, journals included.
    private func files(_ prefix: String) -> [URL] {
        guard let folder else { return [] }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasPrefix(prefix) }.map(folder.appendingPathComponent)
    }

    /// Histories set aside by Start Fresh.
    var setAside: [URL] { files(Self.setAsidePrefix) }
    /// A hidden, empty file for each Start Fresh, written at its moment. The
    /// person may move or delete the set-aside History they were shown, and
    /// its audio must still be found.
    var startFreshMarks: [URL] { files(".\(Self.setAsidePrefix)") }
    /// Copies made before an upgrade. After Start Fresh they still hold what
    /// the set-aside History held.
    var copies: [URL] { files(Self.copyPrefix) }

    private static func open(_ file: URL) throws -> DatabaseQueue {
        var configuration = Configuration()
        // Another app reading the file for a moment is not a failure.
        configuration.busyMode = .timeout(2)
        return try DatabaseQueue(path: file.path, configuration: configuration)
    }

    private static func openHistory(in folder: URL) throws -> DatabaseQueue {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let history = try open(historyFile(in: folder))
        let migrator = RecordingStore.migrator()
        let needsUpgrade = try history.read { db in
            try db.tableExists(Recording.databaseTableName) && !migrator.hasCompletedMigrations(db)
        }
        if needsUpgrade, let last = migrator.migrations.last {
            try copyBeforeUpgrade(history, to: folder.appendingPathComponent("\(copyPrefix)\(last).sqlite"))
        }
        try migrator.migrate(history)
        // SQLite opens a protected file for reading only and finds a damaged
        // page only when it reads it, so ask for both now.
        try history.write { db in
            try db.execute(sql: "DELETE FROM recordings WHERE 0")
            _ = try Row.fetchAll(db, Recording.order(Recording.Columns.timestamp.desc).limit(100))
            _ = try Row.fetchAll(db, sql: "SELECT * FROM dictation_sources ORDER BY rowid DESC LIMIT 100")
        }
        return history
    }

    private static func copyBeforeUpgrade(_ history: DatabaseQueue, to copy: URL) throws {
        // From an earlier try at this upgrade, which may have got partway:
        // that copy is the older, whole one.
        guard !FileManager.default.fileExists(atPath: copy.path) else { return }
        let unfinished = copy.appendingPathExtension("unfinished")
        try? FileManager.default.removeItem(at: unfinished)
        do {
            let destination = try DatabaseQueue(path: unfinished.path)
            try history.backup(to: destination)
            try destination.close()
            try FileManager.default.moveItem(at: unfinished, to: copy)
        } catch {
            try? FileManager.default.removeItem(at: unfinished)
            throw error
        }
    }

    private static func openWaiting(in folder: URL) throws -> DatabaseQueue {
        let waiting = try open(waitingFile(in: folder))
        try RecordingStore.migrator().migrate(waiting)
        return waiting
    }

    /// Joins what an earlier launch dictated while History was out.
    private func joinWaiting(to history: DatabaseQueue) throws {
        guard let folder, FileManager.default.fileExists(atPath: Self.waitingFile(in: folder).path) else { return }
        let waiting = try Self.openWaiting(in: folder)
        try waiting.read { try Self.copyRows(from: $0, to: history) }
        try waiting.close()
        Self.removeWaiting(in: folder)
    }

    private static func copyRows(from waiting: Database, to history: DatabaseQueue) throws {
        try history.write { db in
            // Evidence rows refer to their recording, so recordings go first.
            for table in [Recording.databaseTableName, DictationSource.databaseTableName] {
                for row in try Row.fetchAll(waiting, sql: "SELECT * FROM \(table)") {
                    let names = row.columnNames.map { "\"\($0)\"" }.joined(separator: ", ")
                    let marks = databaseQuestionMarks(count: row.count)
                    try db.execute(
                        sql: "INSERT OR IGNORE INTO \(table) (\(names)) VALUES (\(marks))",
                        arguments: StatementArguments(row.databaseValues)
                    )
                }
            }
        }
    }

    private static func removeWaiting(in folder: URL) {
        try? FileManager.default.removeItem(at: waitingFile(in: folder))
    }
}
