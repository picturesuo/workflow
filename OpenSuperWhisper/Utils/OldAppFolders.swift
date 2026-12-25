import AppKit
import GRDB

/// The Application Support folders WorkFlow left behind when it was called
/// Chat and GlowScribe. What they hold is copied into WorkFlow's own folder
/// once, so a recording deleted afterwards never comes back. The old folders
/// stay as they are until the person removes them.
///
/// An interrupted copy goes on at a later launch. Audio is copied only for a
/// recording that is in History, and rows are added in one transaction, so
/// neither an interruption nor a deletion between two launches brings a
/// deleted recording back.
struct OldAppFolders {
    /// How far a folder's copy got. A folder with none has not been looked
    /// at, or was copied by a version that kept no record and copied every
    /// missing file again at each launch.
    private enum Progress: String {
        case started, rowsAdded, done
    }

    static let progressKey = "oldAppFolderCopies"

    let applicationSupport: URL
    var defaults: UserDefaults = .standard
    /// Whether the old app is open now, and so may be writing in its folder.
    var isRunning: (String) -> Bool = { identifier in
        NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains { !$0.isTerminated }
    }
    /// Called before each step of the copy; tests stop it there.
    var beforeStep: () throws -> Void = {}

    static var standard: OldAppFolders {
        // The test host never looks into the user's own folders.
        OldAppFolders(applicationSupport: OpenSuperWhisperApp.isRunningTests
            ? FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowTestApplicationSupport")
            : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!)
    }

    private var files: FileManager { .default }
    private var current: URL { applicationSupport.appendingPathComponent(AppIdentity.bundleIdentifier) }
    private var history: URL { HistoryDatabase.historyFile(in: current) }
    /// Where an old History is opened, never in its own folder.
    private var workspace: URL { current.appendingPathComponent(".old-history") }
    private static let recordings = "recordings"
    private static let unfinished = ".unfinished-"

    // MARK: Copying

    /// Copies what is left to copy and opens History. A step that fails is
    /// tried again at the next launch.
    func openHistory() -> HistoryDatabase {
        removeUnfinishedCopies()
        // Newest first, and the older one only after the newer: Chat copied
        // GlowScribe's History once, so GlowScribe's rows arriving first
        // would make Chat's look as if they had.
        var waiting = AppIdentity.legacyBundleIdentifiers.filter { progress(of: $0) != .done && exists(folder($0)) }
        if waiting.contains(where: isRunning) { waiting = [] }
        do {
            // With no History here yet, the newest old one becomes it.
            if !exists(history), let identifier = waiting.first(where: { exists(oldHistory($0)) }) {
                try placeHistory(of: identifier)
            }
        } catch {
            waiting = []
            print("An old app folder could not be copied; the next launch tries again.")
        }
        let database = HistoryDatabase(folder: current)
        guard database.problem == nil else { return database }
        for identifier in waiting {
            do {
                try copy(identifier, into: database)
            } catch {
                print("Copying an old app folder is not finished; the next launch goes on with it.")
                guard Self.isDamage(error) else { break }
            }
        }
        return database
    }

    /// What a quit or a crash in the middle of a copy left behind.
    private func removeUnfinishedCopies() {
        try? files.removeItem(at: workspace)
        guard AppIdentity.legacyBundleIdentifiers.contains(where: { ![nil, .done].contains(progress(of: $0)) }) else { return }
        for folder in [current, current.appendingPathComponent(Self.recordings)] {
            for name in (try? files.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(Self.unfinished) {
                try? files.removeItem(at: folder.appendingPathComponent(name))
            }
        }
    }

    private static func isDamage(_ error: Error) -> Bool {
        guard let code = (error as? DatabaseError)?.resultCode else { return false }
        return code == .SQLITE_NOTADB || code == .SQLITE_CORRUPT
    }

    private func placeHistory(of identifier: String) throws {
        try beforeStep()
        setProgress(.started, of: identifier)
        try withCopiedHistory(of: identifier, evenIfDamaged: true) { file in
            try beforeStep()
            try files.moveItem(at: file, to: history)
        }
    }

    private func copy(_ identifier: String, into database: HistoryDatabase) throws {
        if progress(of: identifier) != .rowsAdded {
            let arrived = try hasArrived(identifier, in: database)
            if arrived, progress(of: identifier) == nil {
                // A version that kept no record copied this folder, so what
                // is missing here was deleted here.
                try removeReturnedAudio(of: identifier, in: database)
                try copyAudio(of: identifier, in: database)
                return setProgress(.done, of: identifier)
            }
            setProgress(.started, of: identifier)
            if !arrived, exists(oldHistory(identifier)) {
                try withCopiedHistory(of: identifier) { file in
                    try beforeStep()
                    try database.add(oldHistory: file)
                }
            }
            setProgress(.rowsAdded, of: identifier)
        }
        try copyAudio(of: identifier, in: database)
        try copyMissing(from: folder(identifier), to: current) { name in
            // History's files and audio are handled above, and a journal
            // copied beside the current History would damage it.
            !name.hasPrefix("recordings") && !name.hasPrefix(".") && name != "running.lock"
        }
        setProgress(.done, of: identifier)
    }

    /// Whether this folder's History already became the current one, one set
    /// aside by Start Fresh, or another old folder's: a copied file keeps its
    /// creation date, and added rows keep their ids.
    private func hasArrived(_ identifier: String, in database: HistoryDatabase) throws -> Bool {
        let old = oldHistory(identifier)
        guard exists(old) else { return false }
        // A newer folder that could not be copied brought nothing here.
        let newer = AppIdentity.legacyBundleIdentifiers.prefix { $0 != identifier }
            .filter { [.rowsAdded, .done].contains(progress(of: $0)) }.map(oldHistory)
        if let created = creationDate(old),
           ([history] + database.setAside + newer).contains(where: { creationDate($0) == created }) { return true }
        let ids = try withCopiedHistory(of: identifier) { try rowIDs(in: $0) }
        guard !ids.isEmpty else { return false }
        return try !ids.isDisjoint(with: database.read { try Self.rowIDs($0) })
    }

    /// Opens a private copy of an old History, so that SQLite finishes or
    /// undoes an interrupted write there and the old folder is never written.
    private func withCopiedHistory<Value>(
        of identifier: String, evenIfDamaged: Bool = false, _ body: (URL) throws -> Value
    ) throws -> Value {
        let old = oldHistory(identifier)
        try? files.removeItem(at: workspace)
        try files.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: workspace) }
        let copy = workspace.appendingPathComponent(old.lastPathComponent)
        for suffix in ["", "-journal", "-wal"] where exists(URL(fileURLWithPath: old.path + suffix)) {
            try files.copyItem(atPath: old.path + suffix, toPath: copy.path + suffix)
        }
        do {
            let queue = try DatabaseQueue(path: copy.path)
            try queue.writeWithoutTransaction { db in
                _ = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_master")
                // Leaves one file, with nothing in a write-ahead log.
                try db.execute(sql: "PRAGMA journal_mode = DELETE")
            }
            try queue.close()
        } catch where evenIfDamaged && Self.isDamage(error) {
            // History then says that its file is damaged and offers a way on.
            try files.removeItem(at: copy)
            try files.copyItem(at: old, to: copy)
        }
        return try body(copy)
    }

    private func rowIDs(in file: URL) throws -> Set<DatabaseValue> {
        let queue = try DatabaseQueue(path: file.path)
        defer { try? queue.close() }
        return try queue.read { try Self.rowIDs($0) }
    }

    private static func rowIDs(_ db: Database) throws -> Set<DatabaseValue> {
        guard try db.tableExists(Recording.databaseTableName) else { return [] }
        return try DatabaseValue.fetchSet(db, Recording.select(Recording.Columns.id))
    }

    private func audioNames(in database: HistoryDatabase) throws -> Set<String> {
        try database.read { db in
            let names = try String.fetchAll(db, Recording.select(Recording.Columns.fileName))
            let sources = try String.fetchAll(
                db, Recording.select(Recording.Columns.sourceFileURL).filter(Recording.Columns.sourceFileURL != nil)
            )
            return Set(names + sources.map { URL(fileURLWithPath: $0).lastPathComponent })
        }
    }

    private func copyAudio(of identifier: String, in database: HistoryDatabase) throws {
        let used = try audioNames(in: database)
        // Its rows are in a file set aside by Start Fresh, which may be put
        // back, so its audio is all still in use.
        let created = creationDate(oldHistory(identifier))
        let isSetAside = created != nil && database.setAside.contains { creationDate($0) == created }
        try copyMissing(
            from: folder(identifier).appendingPathComponent(Self.recordings),
            to: current.appendingPathComponent(Self.recordings)
        ) { isSetAside || used.contains($0) }
    }

    /// Earlier versions copied a deleted recording's audio back at each
    /// launch. The original is still in the old folder.
    private func removeReturnedAudio(of identifier: String, in database: HistoryDatabase) throws {
        // Audio of a History set aside by Start Fresh has no row here.
        guard database.startFreshMarks.isEmpty else { return }
        let used = try audioNames(in: database)
        let old = folder(identifier).appendingPathComponent(Self.recordings)
        for name in (try? files.contentsOfDirectory(atPath: old.path)) ?? [] {
            let returned = current.appendingPathComponent(Self.recordings).appendingPathComponent(name)
            guard UUID(uuidString: returned.deletingPathExtension().lastPathComponent) != nil, !used.contains(name),
                  files.contentsEqual(atPath: old.appendingPathComponent(name).path, andPath: returned.path) else { continue }
            try beforeStep()
            try files.removeItem(at: returned)
        }
    }

    /// Copies the files `destination` lacks. Each appears under its name only
    /// once it is whole.
    private func copyMissing(from source: URL, to destination: URL, where isWanted: (String) -> Bool) throws {
        guard exists(source) else { return }
        try files.createDirectory(at: destination, withIntermediateDirectories: true)
        for item in try files.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        where isWanted(item.lastPathComponent) {
            let target = destination.appendingPathComponent(item.lastPathComponent)
            let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values.isDirectory == true, values.isSymbolicLink != true {
                try copyMissing(from: item, to: target) { _ in true }
            } else if !exists(target) {
                try beforeStep()
                let unfinished = destination.appendingPathComponent(Self.unfinished + item.lastPathComponent)
                try? files.removeItem(at: unfinished)
                try files.copyItem(at: item, to: unfinished)
                try beforeStep()
                try files.moveItem(at: unfinished, to: target)
            }
        }
    }

    // MARK: Removing

    /// What Settings shows while an old folder exists.
    struct Leftover: Equatable {
        let identifiers: [String]
        let bytes: Int64
        /// Whether WorkFlow has copied everything in them.
        let isCopied: Bool

        var names: String { identifiers.map { $0.components(separatedBy: ".").last ?? $0 }.formatted(.list(type: .and)) }
    }

    struct InUse: LocalizedError {
        let name: String
        var errorDescription: String? { "\(name) is open. Quit it, then remove its folder." }
    }

    func leftover() -> Leftover? {
        let found = AppIdentity.legacyBundleIdentifiers.filter { exists(folder($0)) }
        guard !found.isEmpty else { return nil }
        return Leftover(
            identifiers: found,
            bytes: found.reduce(0) { $0 + SpeechModelStorage.allocatedSize(of: folder($1)) },
            isCopied: found.allSatisfy { progress(of: $0) == .done }
        )
    }

    /// Deletes the folders the person was shown.
    func remove(_ leftover: Leftover) throws {
        for identifier in leftover.identifiers where AppIdentity.legacyBundleIdentifiers.contains(identifier) {
            guard exists(folder(identifier)) else { continue }
            guard !isRunning(identifier) else {
                throw InUse(name: identifier.components(separatedBy: ".").last ?? identifier)
            }
            try files.removeItem(at: folder(identifier))
        }
    }

    // MARK: Small parts

    private func folder(_ identifier: String) -> URL { applicationSupport.appendingPathComponent(identifier) }
    private func oldHistory(_ identifier: String) -> URL { HistoryDatabase.historyFile(in: folder(identifier)) }
    private func exists(_ url: URL) -> Bool { files.fileExists(atPath: url.path) }

    private func creationDate(_ url: URL) -> Date? {
        (try? files.attributesOfItem(atPath: url.path))?[.creationDate] as? Date
    }

    private func progress(of identifier: String) -> Progress? {
        (defaults.dictionary(forKey: Self.progressKey)?[identifier] as? String).flatMap(Progress.init)
    }

    private func setProgress(_ progress: Progress, of identifier: String) {
        var all = defaults.dictionary(forKey: Self.progressKey) ?? [:]
        all[identifier] = progress.rawValue
        defaults.set(all, forKey: Self.progressKey)
    }
}
