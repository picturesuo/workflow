import AppKit

/// The Set up with your AI sheet: what the person unticked, the text to
/// copy, and the changes of a pasted answer, each waiting for Keep or Skip.
/// It sends nothing; the clipboard is the only way in and out.
@MainActor
final class AISetupSession: ObservableObject {
    struct Row: Identifiable {
        enum State: Equatable {
            case waiting, skipped
            case kept(Undo)
        }

        let id: Int
        /// Nil for a kind WorkFlow does not know.
        let kind: AISetupKind?
        let filterName: String
        let why: String
        fileprivate let change: Any
        fileprivate(set) var proposal: AISetupProposal?
        fileprivate(set) var refusal: String?
        fileprivate(set) var state = State.waiting
        /// Why the last Keep or Undo changed nothing.
        fileprivate(set) var error: String?
    }

    /// What Undo puts back, and what has to be there still for it to fit.
    enum Undo: Equatable {
        case builtInRules(LearningTarget, before: [String], after: [String])
        case edited(before: CustomCleanupFilter, after: CustomCleanupFilter)
        case added(CustomCleanupFilter)
        case removed(UUID)
    }

    @Published private(set) var share: AIShare
    @Published private(set) var historyError: String?
    @Published private(set) var copiedText: String?
    @Published private(set) var rows: [Row] = []
    @Published private(set) var note = ""
    @Published private(set) var unread = 0
    @Published private(set) var pasteProblem: String?
    @Published private(set) var removed: [RemovedFilter]
    @Published private(set) var bringBackError: String?
    @Published private(set) var choices: AIShareChoices {
        didSet {
            choices.save(to: defaults)
            share = makeShare()
            recheck()
        }
    }

    /// Whether WorkFlow saves what the person changes after a paste at all.
    var savesChanges: Bool { defaults.bool(forKey: AppPreferences.keepsRetypedTextKey) }

    /// The ids in the text last copied, which an answer may name even when
    /// the sheet would share others by now.
    private static let copiedIDsKey = "aiShareCopiedIDs"

    private let defaults: UserDefaults
    private let history: () async throws -> [ChangedDictation]
    private let pasteboard: NSPasteboard
    private let findApp: (String) -> UseInApp?
    private let appName: @MainActor (String) -> String?
    private var changed: [ChangedDictation] = []
    /// The apps this answer names, so a check after each press searches once.
    private var foundApps: [String: UseInApp?] = [:]

    init(
        defaults: UserDefaults = .standard,
        history: @escaping () async throws -> [ChangedDictation] = {
            try await RecordingStore.shared.changedDictations(limit: ChangedDictation.limit)
        },
        pasteboard: NSPasteboard = .general,
        findApp: @escaping (String) -> UseInApp? = UseInApp.onThisMac,
        appName: @escaping @MainActor (String) -> String? = { AppIdentityLookup.name(for: $0) }
    ) {
        self.defaults = defaults
        self.history = history
        self.pasteboard = pasteboard
        self.findApp = findApp
        self.appName = appName
        let choices = AIShareChoices.load(from: defaults)
        self.choices = choices
        share = AIShare(changed: [], choices: choices, in: defaults, appName: appName)
        removed = RemovedFilterStore.load(from: defaults)
    }

    private func makeShare() -> AIShare {
        AIShare(changed: changed, choices: choices, in: defaults, appName: appName)
    }

    func load() async {
        do {
            changed = try await history()
            historyError = nil
        } catch {
            changed = []
            historyError = "History can’t be read, so no dictation is included."
        }
        share = makeShare()
        recheck()
    }

    // MARK: What the AI may see

    func setApp(_ id: String, isTicked: Bool) {
        if isTicked { choices.apps.remove(id) } else { choices.apps.insert(id) }
    }

    func setFilter(_ id: String, isTicked: Bool) {
        if isTicked { choices.filters.remove(id) } else { choices.filters.insert(id) }
    }

    func copyPrompt() {
        ClipboardUtil.copyToClipboard(.plain(share.text), pasteboard: pasteboard)
        copiedText = share.text
        defaults.set(share.dictations.map(\.shownID), forKey: Self.copiedIDsKey)
    }

    // MARK: The answer

    /// Reads the clipboard, once.
    func pasteAnswer() {
        do {
            let answer = try AISetupAnswer.parse(pasteboard.string(forType: .string))
            pasteProblem = nil
            note = answer.note
            unread = answer.unread
            foundApps = [:]
            rows = answer.changes.enumerated().map { index, change in
                let why = (change as? [String: Any])?["why"] as? String ?? ""
                return Row(
                    id: index, kind: AISetupChecker.kind(of: change), filterName: AISetupChecker.filterName(of: change),
                    why: AISetupAnswer.shown(why, limit: 200), change: change
                )
            }
            recheck()
        } catch {
            // The earlier answer stays, with the Undo of what was kept.
            pasteProblem = error.localizedDescription
        }
    }

    private var checker: AISetupChecker {
        AISetupChecker(
            defaults: defaults, unticked: choices.filters,
            shownIDs: Set(share.dictations.map(\.shownID) + (defaults.stringArray(forKey: Self.copiedIDsKey) ?? [])),
            changed: changed,
            findApp: { [self] name in
                if let found = foundApps[name] { return found }
                let app = findApp(name)
                foundApps[name] = .some(app)
                return app
            }
        )
    }

    /// Shows each change not kept yet as it fits the filters now, so one Keep
    /// is enough after another change to the same filter.
    private func recheck() {
        for index in rows.indices {
            rows[index].error = nil
            if case .kept = rows[index].state { continue }
            switch checker.check(rows[index].change) {
            case .success(let proposal): (rows[index].proposal, rows[index].refusal) = (proposal, nil)
            case .failure(let refusal): (rows[index].proposal, rows[index].refusal) = (nil, refusal.reason)
            }
        }
    }

    /// Makes the change, unless the filter was edited elsewhere and it is now
    /// unfit or different from what the row shows.
    func keep(_ id: Int) {
        update(id) { row in
            guard row.state == .waiting, let shown = row.proposal else { return }
            switch checker.check(row.change) {
            case .failure(let refusal):
                throw refusal
            case .success(let now) where !now.saves(like: shown):
                row.proposal = now
                throw AISetupRefusal("This filter changed, so look at this change again.")
            case .success:
                row.state = .kept(try apply(shown.edit))
            }
        }
    }

    func skip(_ id: Int) {
        update(id) { row in
            if row.state == .waiting { row.state = .skipped }
        }
    }

    func undo(_ id: Int) {
        update(id) { row in
            if case .kept(let undo) = row.state { try self.undo(undo) }
            row.state = .waiting
        }
    }

    func bringBack(_ id: UUID) {
        do {
            try RemovedFilterStore.bringBack(id: id, in: defaults)
            bringBackError = nil
            for index in rows.indices where rows[index].state == .kept(.removed(id)) { rows[index].state = .waiting }
            filtersChanged()
        } catch {
            bringBackError = error.localizedDescription
        }
    }

    private func update(_ id: Int, _ change: (inout Row) throws -> Void) {
        guard var row = rows.first(where: { $0.id == id }) else { return }
        row.error = nil
        let before = row.state
        do {
            try change(&row)
        } catch {
            row.error = (error as? AISetupRefusal)?.reason ?? error.localizedDescription
        }
        rows[id] = row
        if row.state != before { filtersChanged() }
    }

    private func filtersChanged() {
        removed = RemovedFilterStore.load(from: defaults)
        share = makeShare()
        recheck()
        NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
    }

    private func filter(_ id: UUID) -> CustomCleanupFilter? {
        CustomCleanupFilterStore.load(from: defaults).first { $0.id == id }
    }

    private func apply(_ edit: AISetupProposal.Edit) throws -> Undo {
        switch edit {
        case .rules(let target, let before, let after):
            guard let id = target.filterID else {
                try FilterRules.save(after.joined(separator: "\n"), for: target, in: defaults)
                return .builtInRules(target, before: before, after: after)
            }
            guard let old = filter(id) else { throw AISetupRefusal("No filter has that name.") }
            try FilterRules.save(after.joined(separator: "\n"), for: target, in: defaults)
            return .edited(before: old, after: filter(id) ?? old)
        case .add(let new):
            try CustomCleanupFilterStore.upsert(new, in: defaults)
            return .added(filter(new.id) ?? new)
        case .remove(let old):
            RemovedFilterStore.remove(id: old.id, in: defaults)
            guard filter(old.id) == nil else { throw AISetupRefusal("The filter could not be removed.") }
            return .removed(old.id)
        }
    }

    /// Puts back what was there, or throws when a later change would be lost.
    private func undo(_ undo: Undo) throws {
        let changedSince = AISetupRefusal("This filter changed after this. Undo the later change first.")
        switch undo {
        case .builtInRules(let target, let before, let after):
            guard FilterRules.rules(for: target, in: defaults) == after else { throw changedSince }
            try FilterRules.save(before.joined(separator: "\n"), for: target, in: defaults)
        case .edited(let before, let after):
            guard filter(after.id) == after else { throw changedSince }
            try CustomCleanupFilterStore.upsert(before, in: defaults)
        case .added(let new):
            guard filter(new.id) == new else { throw changedSince }
            CustomCleanupFilterStore.delete(id: new.id, in: defaults)
        case .removed(let id):
            try RemovedFilterStore.bringBack(id: id, in: defaults)
        }
    }
}

extension AISetupProposal {
    /// Whether Keep saves the same: a new filter gets a new id at each check.
    func saves(like other: AISetupProposal) -> Bool {
        guard case .add(let new) = edit, case .add(var old) = other.edit else { return edit == other.edit }
        old.id = new.id
        return new == old
    }
}

extension UseInApp {
    /// The app on this Mac with this name, running or installed.
    static func onThisMac(named name: String) -> UseInApp? {
        func isNamed(_ other: String) -> Bool { other.caseInsensitiveCompare(name) == .orderedSame }
        guard !name.isEmpty else { return nil }
        if let app = running().first(where: { isNamed($0.name) }) { return app }
        let files = FileManager.default
        func contents(_ folder: URL) -> [URL] {
            (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        }
        let folders = files.urls(for: .applicationDirectory, in: [.userDomainMask, .localDomainMask, .systemDomainMask])
            // Where macOS keeps Safari.
            + [URL(fileURLWithPath: "/System/Cryptexes/App/System/Applications")]
        for folder in folders {
            let found = contents(folder)
            // One folder deep, for Utilities and suites.
            let apps = found.filter { $0.pathExtension == "app" }
                + found.filter { $0.pathExtension.isEmpty && $0.hasDirectoryPath }.flatMap(contents).filter { $0.pathExtension == "app" }
            for url in apps {
                let shown = files.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
                guard isNamed(shown) || isNamed(url.deletingPathExtension().lastPathComponent),
                      let bundleID = Bundle(url: url)?.bundleIdentifier, bundleID != Bundle.main.bundleIdentifier else { continue }
                return UseInApp(bundleID: bundleID, name: shown)
            }
        }
        return nil
    }
}
