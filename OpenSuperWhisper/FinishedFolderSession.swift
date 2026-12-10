import Combine
import Foundation

/// Watches the Finished folder while WorkFlow runs. New or changed files are
/// read and matched against all of History on this Mac, which sends nothing;
/// files that matched dictations show a badge. One Learn then teaches from
/// every pending file: each dictation learns from the newest file that
/// contains it, and every mode or filter with new edits gets its request.
@MainActor
final class FinishedFolderSession: ObservableObject {
    static let shared = FinishedFolderSession()

    enum FileState: Equatable {
        case reading
        case matched(FinishedFolderMatch.FileResult)
        case noMatch
        case unreadable(String)
    }

    struct PendingFile: Identifiable, Equatable {
        let file: FinishedFile
        var state: FileState
        var id: String { file.relativePath }

        var hasMatches: Bool {
            if case .matched(let result) = state { return result.dictations > 0 }
            return false
        }
    }

    @Published private(set) var folderURL: URL?
    /// Why the folder cannot be watched, such as when it was deleted.
    @Published private(set) var folderProblem: String?
    @Published private(set) var pending: [PendingFile] = []
    @Published private(set) var isChecking = false
    @Published private(set) var isLearning = false
    @Published private(set) var progress: String?
    @Published private(set) var summary: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var suggestions: [AutoWordSuggestion] = []
    @Published private(set) var suggestionNotice: String?
    /// The folder holds more files than are checked.
    @Published private(set) var isOverFileLimit = false
    @Published private(set) var learningEnabled: Bool

    /// Files that matched dictations and wait for Learn.
    var badgeCount: Int { learningEnabled ? pending.filter(\.hasMatches).count : 0 }

    var canLearn: Bool {
        folderURL != nil && learningEnabled && !isLearning && !isChecking && !pending.isEmpty
            && !pending.contains { $0.state == .reading }
    }

    let defaults: UserDefaults
    private let candidateProvider: () async throws -> [CorrectionCandidate]
    private let chatResolver: () throws -> any CleanupChatCompleting
    private let budgetProvider: () async -> BedrockBudgetStatus?
    private let filterProvider: () -> [CustomCleanupFilter]
    private let quietPeriod: TimeInterval
    private let settleDelay: TimeInterval
    private let watcherLatency: TimeInterval

    /// Pending files' text, in memory only; never saved. Files that matched
    /// nothing are dropped from it.
    private var documents: [String: FinishedDocument] = [:]
    /// Each pending file's alignment, by the file as read and the History it
    /// was aligned against, so a refresh aligns only new or changed files.
    private var aligned: [String: (file: FinishedFile, history: Int, alignment: CorrectionAlignment)] = [:]
    /// The files and History the pending list was last matched from.
    private var lastMatched: (files: [String: FinishedFile], history: Int)?
    /// Edits sent while WorkFlow runs, by target. The saved reviewed list
    /// keeps only the newest few hundred per target, so a large backlog
    /// would otherwise push out and send again edits already classified.
    private var sentThisRun: [String: Set<String>] = [:]
    /// Suggestions were counted at least once; refreshes that bring nothing
    /// new to match leave them as they are.
    private var hasSuggested = false
    private var watcher: FinishedFolderWatcher?
    private var accessedURL: URL?
    private var refreshTask: Task<Void, Never>?
    private var needsRefresh = false
    private var settleTask: Task<Void, Never>?
    private var autoLearnTask: Task<Void, Never>?
    private var learnTask: Task<Void, Never>?
    /// A failed Learn on its own waits for the folder to change again, so a
    /// missing key or an exhausted budget is not retried in a loop.
    private var autoLearnBlocked = false
    private var defaultsObserver: AnyCancellable?

    static let maximumRequests = 12

    /// - Parameters:
    ///   - quietPeriod: how long the folder must stay unchanged before Learn
    ///     runs on its own.
    ///   - settleDelay: how long after a change the folder is checked, so a
    ///     burst of saves is read once.
    init(
        defaults: UserDefaults = .standard,
        candidateProvider: @escaping () async throws -> [CorrectionCandidate] = { try await allHistory(in: .shared) },
        chatResolver: @escaping () throws -> any CleanupChatCompleting = { try CleanupProviderFactory.makeSelectedChat() },
        budgetProvider: @escaping () async -> BedrockBudgetStatus? = { await BedrockBudgetStatus.current() },
        filterProvider: (() -> [CustomCleanupFilter])? = nil,
        quietPeriod: TimeInterval = 30,
        settleDelay: TimeInterval = 0.5,
        watcherLatency: TimeInterval = 1.0
    ) {
        self.defaults = defaults
        self.candidateProvider = candidateProvider
        self.chatResolver = chatResolver
        self.budgetProvider = budgetProvider
        self.filterProvider = filterProvider ?? { CustomCleanupFilterStore.load(from: defaults) }
        self.quietPeriod = quietPeriod
        self.settleDelay = settleDelay
        self.watcherLatency = watcherLatency
        learningEnabled = LearnedPreferenceStore.isLearningEnabled(in: defaults)
        defaultsObserver = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.preferencesChanged() }
    }

    /// Every dictation in History, oldest included: the folder is not held to
    /// the pasted Learn's newest 5,000.
    nonisolated static func allHistory(in store: RecordingStore) async throws -> [CorrectionCandidate] {
        try await store.learningCandidates(limit: .max)
    }

    var destination: CleanupProviderDestination { CleanupProviderFactory.selectedDestination() }
    var learnsAutomatically: Bool { FinishedFolderSettings.learnsAutomatically(in: defaults) }

    // MARK: - Folder

    /// Resumes watching the saved folder; called once at launch.
    func start() {
        guard folderURL == nil, let url = resolveSavedFolder() else { return }
        begin(url)
    }

    /// Watches this folder from now on. Its files, past ones included, are
    /// checked against History.
    func choose(_ url: URL) {
        let isSameFolder = savedFolderPath().map { $0 == Self.path(url) } ?? false
        do {
            defaults.set(try Self.bookmark(for: url), forKey: FinishedFolderSettings.bookmarkKey)
        } catch {
            folderProblem = "WorkFlow could not keep access to \(url.lastPathComponent). Choose the folder again."
            return
        }
        // Stamps belong to the old folder's files. Choosing the same folder
        // again, as every folder problem asks, keeps what it already learned.
        if !isSameFolder { clearStamps() }
        summary = nil
        errorMessage = nil
        begin(url)
    }

    /// Stops watching and forgets the folder. Nothing in it is touched.
    func forgetFolder() {
        end()
        defaults.removeObject(forKey: FinishedFolderSettings.bookmarkKey)
        clearStamps()
        folderURL = nil
        folderProblem = nil
        pending = []
        documents = [:]
        summary = nil
        errorMessage = nil
    }

    /// Stops watching but keeps the folder for the next launch.
    func stopWatching() {
        end()
        folderURL = nil
    }

    private func clearStamps() {
        FinishedFolderSettings.saveStamps([:], in: defaults)
        FinishedFolderSettings.saveStamps([:], in: defaults, key: FinishedFolderSettings.unmatchedStampsKey)
        documents = [:]
        aligned = [:]
        lastMatched = nil
    }

    private static func path(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// The saved folder's path, without reporting a problem if it is gone.
    private func savedFolderPath() -> String? {
        guard let data = defaults.data(forKey: FinishedFolderSettings.bookmarkKey) else { return nil }
        var stale = false
        let url = (try? URL(resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale))
            ?? (try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale))
        return url.map(Self.path)
    }

    private func begin(_ url: URL) {
        end()
        if url.startAccessingSecurityScopedResource() { accessedURL = url }
        folderURL = url
        folderProblem = nil
        watcher = FinishedFolderWatcher(folder: url, latency: watcherLatency) { [weak self] paths in
            // .DS_Store writes, lock files and other files cannot change what a scan finds.
            guard paths.isEmpty || paths.contains(where: { FinishedFolderScanner.mayMatter($0, below: url) }) else { return }
            Task { @MainActor in self?.folderDidChange() }
        }
        if watcher == nil { folderProblem = "WorkFlow could not watch \(url.lastPathComponent) for changes. Choose it again." }
        refresh()
    }

    private func end() {
        watcher?.stop()
        watcher = nil
        settleTask?.cancel()
        autoLearnTask?.cancel()
        accessedURL?.stopAccessingSecurityScopedResource()
        accessedURL = nil
    }

    private func resolveSavedFolder() -> URL? {
        guard let data = defaults.data(forKey: FinishedFolderSettings.bookmarkKey) else { return nil }
        var stale = false
        let url = (try? URL(resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale))
            ?? (try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale))
        guard let url, !url.pathComponents.contains(".Trash") else {
            folderProblem = "WorkFlow can no longer find the Finished folder. Choose it again."
            return nil
        }
        if stale, let fresh = try? Self.bookmark(for: url) {
            defaults.set(fresh, forKey: FinishedFolderSettings.bookmarkKey)
        }
        return url
    }

    /// A security-scoped bookmark where macOS allows one, so access to a
    /// folder the person chose survives relaunch; a plain one otherwise.
    static func bookmark(for url: URL) throws -> Data {
        if let data = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) {
            return data
        }
        return try url.bookmarkData()
    }

    private func preferencesChanged() {
        let enabled = LearnedPreferenceStore.isLearningEnabled(in: defaults)
        guard enabled != learningEnabled else { return }
        learningEnabled = enabled
        if enabled { refresh() } else { autoLearnTask?.cancel() }
    }

    // MARK: - Checking

    func folderDidChange() {
        autoLearnBlocked = false
        autoLearnTask?.cancel()
        settleTask?.cancel()
        settleTask = Task { [weak self, settleDelay] in
            try? await Task.sleep(nanoseconds: UInt64(settleDelay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    /// Reads new or changed files and matches every pending file against
    /// History, all on this Mac. Nothing is sent.
    func refresh() {
        guard let folder = folderURL, learningEnabled else { return }
        guard refreshTask == nil, !isLearning else {
            needsRefresh = true
            return
        }
        needsRefresh = false
        isChecking = true
        let stamps = FinishedFolderSettings.stamps(in: defaults)
        let unmatched = FinishedFolderSettings.stamps(in: defaults, key: FinishedFolderSettings.unmatchedStampsKey)
        let known = documents
        refreshTask = Task { [weak self] in
            let read = await Task.detached(priority: .utility) {
                Self.read(folder, stamps: stamps, unmatched: unmatched, known: known)
            }.value
            guard let self else { return }
            await self.finishRefresh(read, folder: folder)
        }
    }

    private struct ReadResult: Sendable {
        var files: [FinishedFile] = []
        var documents: [String: FinishedDocument] = [:]
        var unreadable: [String: String] = [:]
        /// Files that matched nothing before and have not changed since.
        var unmatched: Set<String> = []
        /// Files whose date changed but whose words did not.
        var touched: [String: FinishedFileStamp] = [:]
        var isOverLimit = false
        var problem: String?
    }

    private nonisolated static func read(
        _ folder: URL, stamps: [String: FinishedFileStamp], unmatched: [String: FinishedFileStamp],
        known: [String: FinishedDocument]
    ) -> ReadResult {
        var result = ReadResult()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            result.problem = "The Finished folder \(folder.lastPathComponent) is missing. Choose it again."
            return result
        }
        do {
            result.files = try FinishedFolderScanner.scan(folder)
        } catch {
            result.problem = "WorkFlow could not read the Finished folder \(folder.lastPathComponent). Choose it again."
            return result
        }
        result.isOverLimit = result.files.count >= FinishedFolderScanner.maximumFiles
        for file in result.files where !file.isUnchanged(since: stamps[file.relativePath]) {
            if file.isUnchanged(since: unmatched[file.relativePath]) {
                result.unmatched.insert(file.relativePath)
                continue
            }
            if let document = known[file.relativePath], document.file == file {
                result.documents[file.relativePath] = document
                continue
            }
            do {
                let text = try DocumentTextExtractor.text(from: file.url, maximumCharacters: CorrectionAligner.maximumDocumentLength)
                let digest = FinishedFolderScanner.digest(text)
                if stamps[file.relativePath]?.digest == digest {
                    result.touched[file.relativePath] = file.stamp(digest: digest)
                } else {
                    result.documents[file.relativePath] = FinishedDocument(file: file, text: text)
                }
            } catch {
                result.unreadable[file.relativePath] = (error as? LocalizedError)?.errorDescription ?? "It could not be read."
            }
        }
        return result
    }

    private func finishRefresh(_ read: ReadResult, folder: URL) async {
        defer {
            refreshTask = nil
            isChecking = false
            // Every check ends by restarting Learn on its own's quiet period,
            // even one that finds nothing new to match: the folder event
            // behind it cancelled the timer (one save can arrive as two event
            // batches), switching Learn on its own on checks the folder only
            // to start it, and a Learn the timer started mid-check was refused.
            if needsRefresh { refresh() } else { scheduleAutomaticLearn() }
        }
        guard folderURL == folder else { return }
        if let problem = read.problem {
            folderProblem = problem
            pending = []
            documents = [:]
            // A folder that comes back, such as a drive plugged in again, is
            // matched afresh rather than from states that were just cleared.
            aligned = [:]
            lastMatched = nil
            return
        }
        folderProblem = nil
        isOverFileLimit = read.isOverLimit
        var stamps = FinishedFolderSettings.stamps(in: defaults)
        var unmatched = FinishedFolderSettings.stamps(in: defaults, key: FinishedFolderSettings.unmatchedStampsKey)
        stamps.merge(read.touched) { _, new in new }
        if !read.isOverLimit {
            // Files removed from the folder no longer need a stamp.
            let present = Set(read.files.map(\.relativePath))
            stamps = stamps.filter { present.contains($0.key) }
            unmatched = unmatched.filter { present.contains($0.key) }
        }
        FinishedFolderSettings.saveStamps(stamps, in: defaults)

        let previous = Dictionary(pending.map { ($0.id, $0.state) }, uniquingKeysWith: { first, _ in first })
        documents = read.documents
        let order = read.files.map(\.relativePath)
        pending = order.compactMap { path in
            guard let file = read.files.first(where: { $0.relativePath == path }) else { return nil }
            if read.documents[path] != nil { return PendingFile(file: file, state: .reading) }
            if read.unmatched.contains(path) { return PendingFile(file: file, state: .noMatch) }
            if let message = read.unreadable[path] { return PendingFile(file: file, state: .unreadable(message)) }
            return nil
        }
        let files = documents.mapValues(\.file)
        let canReuse = pending.allSatisfy { file in
            file.state != .reading || previous[file.id].map { $0 != .reading } == true
        }
        if let lastMatched, lastMatched.files == files, canReuse {
            // Nothing to match changed, such as a file saved with the same words.
            pending = pending.map { file in
                guard file.state == .reading, let state = previous[file.id] else { return file }
                var value = file
                value.state = state
                return value
            }
            FinishedFolderSettings.saveStamps(unmatched, in: defaults, key: FinishedFolderSettings.unmatchedStampsKey)
            return
        }
        guard !documents.isEmpty else {
            FinishedFolderSettings.saveStamps(unmatched, in: defaults, key: FinishedFolderSettings.unmatchedStampsKey)
            lastMatched = (files, 0)
            aligned = [:]
            if !hasSuggested { await updateSuggestions(history: nil, current: nil) }
            return
        }

        let docs = Array(documents.values)
        do {
            let candidates = try await candidateProvider()
            let history = await Task.detached(priority: .utility) { FinishedFolderMatch.historySignature(candidates) }.value
            let reusable = aligned.compactMapValues { entry in
                entry.history == history && files[entry.file.relativePath] == entry.file ? entry.alignment : nil
            }
            let match = await Task.detached(priority: .utility) {
                FinishedFolderMatch.match(docs, candidates: candidates, aligned: reusable)
            }.value
            guard folderURL == folder else { return }
            aligned = [:]
            pending = pending.map { file in
                guard file.state == .reading else { return file }
                var value = file
                if let result = match.files[file.id], result.dictations > 0 || result.supersededDictations > 0 {
                    value.state = .matched(result)
                    if let alignment = match.fileAlignments[file.id] {
                        aligned[file.id] = (file.file, history, alignment)
                    }
                } else {
                    // Matched nothing: its text is let go, and it is not read
                    // again until it changes.
                    value.state = .noMatch
                    unmatched[file.id] = file.file.stamp(digest: documents[file.id].map { FinishedFolderScanner.digest($0.text) } ?? "")
                    documents[file.id] = nil
                }
                return value
            }
            FinishedFolderSettings.saveStamps(unmatched, in: defaults, key: FinishedFolderSettings.unmatchedStampsKey)
            lastMatched = (documents.mapValues(\.file), history)
            if reusable.count < docs.count || !hasSuggested {
                await updateSuggestions(history: candidates, current: match)
            }
        } catch {
            // The next change tries History again instead of keeping this answer.
            lastMatched = nil
            pending = pending.map { file in
                var value = file
                if value.state == .reading { value.state = .unreadable("History could not be read.") }
                return value
            }
        }
    }

    /// Takes a file off the list until it changes again.
    func skip(_ file: PendingFile) {
        stamp([file])
        pending.removeAll { $0.id == file.id }
    }

    /// Records these files as handled, so they come back only once their
    /// words change.
    private func stamp(_ files: [PendingFile]) {
        var stamps = FinishedFolderSettings.stamps(in: defaults)
        var unmatched = FinishedFolderSettings.stamps(in: defaults, key: FinishedFolderSettings.unmatchedStampsKey)
        for file in files {
            let digest = documents[file.id].map { FinishedFolderScanner.digest($0.text) } ?? unmatched[file.id]?.digest ?? ""
            stamps[file.id] = file.file.stamp(digest: digest)
            unmatched[file.id] = nil
            documents[file.id] = nil
            aligned[file.id] = nil
        }
        FinishedFolderSettings.saveStamps(stamps, in: defaults)
        FinishedFolderSettings.saveStamps(unmatched, in: defaults, key: FinishedFolderSettings.unmatchedStampsKey)
        lastMatched = nil
    }

    // MARK: - Learning

    private func scheduleAutomaticLearn() {
        autoLearnTask?.cancel()
        guard learnsAutomatically, !autoLearnBlocked, badgeCount > 0 else { return }
        autoLearnTask = Task { [weak self, quietPeriod] in
            try? await Task.sleep(nanoseconds: UInt64(quietPeriod * 1_000_000_000))
            guard !Task.isCancelled, let self, self.learnsAutomatically, self.badgeCount > 0 else { return }
            self.learn()
        }
    }

    /// Learns from every pending file in one go. Only short matched edits,
    /// with a few words around each, are sent to the cleanup provider.
    func learn() {
        guard canLearn else { return }
        autoLearnTask?.cancel()
        isLearning = true
        errorMessage = nil
        summary = nil
        progress = nil
        let files = pending
        let docs = files.compactMap { documents[$0.id] }
        let filters = filterProvider()
        let fallback = CustomCleanupFilterStore.currentSnapshot(in: defaults).mode
        let cached = aligned
        learnTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.runLearn(docs: docs, cached: cached, filters: filters, fallback: fallback)
            self.isLearning = false
            self.progress = nil
            self.learnTask = nil
            switch outcome {
            case .finished(let text, let match, let candidates):
                self.summary = text
                self.markLearned(files)
                self.recordMatched(match, candidates: candidates)
                await self.updateSuggestions(history: candidates, current: nil)
            case .partial(let text, let done):
                self.summary = text
                // Files whose every edit was sent are finished; the rest stay.
                self.markLearned(files.filter { done.contains($0.id) })
            case .failure(let message):
                self.errorMessage = message
                self.autoLearnBlocked = true
            }
            if self.needsRefresh { self.refresh() }
        }
    }

    func cancel() {
        guard isLearning else { return }
        learnTask?.cancel()
    }

    private enum LearnOutcome {
        case finished(String, FinishedFolderMatch, [CorrectionCandidate])
        /// More edits than one Learn sends: the files whose edits were all
        /// sent are done, and the rest stay pending.
        case partial(String, done: Set<String>)
        case failure(String)
    }

    private func runLearn(
        docs: [FinishedDocument],
        cached: [String: (file: FinishedFile, history: Int, alignment: CorrectionAlignment)],
        filters: [CustomCleanupFilter],
        fallback: CleanupMode
    ) async -> LearnOutcome {
        var requests = 0
        var added = 0
        var reinforced = 0
        var targets: [String] = []
        do {
            let candidates = try await candidateProvider()
            try Task.checkCancellation()
            let match = await Task.detached(priority: .userInitiated) {
                let history = FinishedFolderMatch.historySignature(candidates)
                let reusable = cached.compactMapValues { entry in
                    entry.history == history && docs.contains { $0.file == entry.file } ? entry.alignment : nil
                }
                return FinishedFolderMatch.match(docs, candidates: candidates, aligned: reusable)
            }.value
            let fileCount = docs.count
            while true {
                try Task.checkCancellation()
                let known = knownEvidence(filters)
                let plan = await Task.detached(priority: .userInitiated) {
                    CorrectionLearningPlan.make(
                        alignment: match.alignment, candidates: candidates, filters: filters,
                        fallbackMode: fallback, knownEvidence: known
                    )
                }.value
                guard let target = plan.target, !plan.batch.isEmpty else { break }
                guard requests < Self.maximumRequests else {
                    let left = Set(plan.items.filter { $0.disposition == .send || $0.disposition == .later }
                        .compactMap { match.owners[$0.dictationID] })
                    let done = Set(docs.map(\.file.relativePath)).subtracting(left)
                    return .partial("Learned from \(requests) requests; \(plan.unreviewedEdits) edits are left. Select Learn again to continue.",
                                    done: done)
                }
                progress = "Learning for \(target.phrase)…"
                let validated = try await CorrectionLearningRequest.send(
                    plan.batch, for: target, chatResolver: chatResolver, budgetProvider: budgetProvider, defaults: defaults
                )
                try Task.checkCancellation()
                // Learning switched off mid-flight discards the result.
                guard LearnedPreferenceStore.isLearningEnabled(in: defaults) else { throw CorrectionLearningError.learningDisabled }
                LearnedPreferenceStore.markReviewed(plan.batch.map(\.fingerprint), for: target, in: defaults)
                sentThisRun[target.storageKey, default: []].formUnion(plan.batch.map(\.fingerprint))
                if !validated.accepted.isEmpty {
                    // Each preference names the files its own dictations were found in.
                    let named = validated.accepted.map { preference in
                        var named = preference
                        named.sourceFileNames = LearnedPreference.sourceFileNames(
                            preference.sourceFileNames, adding: preference.sourceRecordingIDs.compactMap { match.owners[$0] }
                        )
                        return named
                    }
                    let merge = LearnedPreferenceStore.merge(named, into: target, in: defaults)
                    added += merge.added.count
                    reinforced += merge.reinforced.count
                    if !merge.added.isEmpty || !merge.reinforced.isEmpty {
                        NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
                    }
                }
                requests += 1
                if !targets.contains(target.displayName) { targets.append(target.displayName) }
            }
            return .finished(Self.summary(files: fileCount, match: match, requests: requests, added: added,
                                          reinforced: reinforced, targets: targets), match, candidates)
        } catch is CancellationError {
            return .failure(Self.stopped("Cancelled.", requests: requests))
        } catch let error as URLError where error.code == .cancelled {
            return .failure(Self.stopped("Cancelled.", requests: requests))
        } catch let error as URLError where error.code == .timedOut {
            return .failure(Self.stopped("The provider did not answer in time.", requests: requests))
        } catch {
            let description = (error as? LocalizedError)?.errorDescription ?? "The request failed."
            return .failure(Self.stopped(String(description.prefix(300)), requests: requests))
        }
    }

    private static func stopped(_ reason: String, requests: Int) -> String {
        let kept = requests > 0 ? " What \(requests == 1 ? "the first request" : "the first \(requests) requests") taught is kept." : ""
        return "\(reason) The files stay listed, so Learn can try them again.\(kept)"
    }

    static func summary(files: Int, match: FinishedFolderMatch, requests: Int, added: Int, reinforced: Int, targets: [String]) -> String {
        let fileWord = files == 1 ? "1 file" : "\(files) files"
        guard match.matchedDictations > 0 else {
            return "No dictation in History matched \(files == 1 ? "this file" : "these files"), so nothing was sent."
        }
        let dictations = "\(match.matchedDictations) \(match.matchedDictations == 1 ? "dictation" : "dictations")"
        guard requests > 0 else {
            return "Found \(dictations) in \(fileWord). Their edits were already learned or were not small style changes, so nothing was sent."
        }
        var changes: [String] = []
        if added > 0 { changes.append("learned \(added) new") }
        if reinforced > 0 { changes.append("reinforced \(reinforced)") }
        let changed = changes.isEmpty ? "nothing new qualified" : changes.joined(separator: " and ") + " \(added + reinforced == 1 ? "preference" : "preferences")"
        return "Found \(dictations) in \(fileWord) and sent \(requests) \(requests == 1 ? "request" : "requests") (\(targets.joined(separator: ", "))); \(changed)."
    }

    private func knownEvidence(_ filters: [CustomCleanupFilter]) -> [String: Set<String>] {
        let targets = CleanupMode.allCases.map { LearningTarget.mode($0) } + filters.map { LearningTarget.filter($0) }
        return Dictionary(targets.map {
            ($0.storageKey, LearnedPreferenceStore.knownEvidence(for: $0, in: defaults).union(sentThisRun[$0.storageKey] ?? []))
        }, uniquingKeysWith: { first, _ in first })
    }

    private func markLearned(_ files: [PendingFile]) {
        stamp(files)
        let learned = Set(files.map(\.id))
        pending.removeAll { learned.contains($0.id) }
    }

    private func recordMatched(_ match: FinishedFolderMatch, candidates: [CorrectionCandidate]) {
        FinishedFolderSettings.recordMatched(Self.filterDictations(match, candidates: candidates), in: defaults)
    }

    /// Matched dictations by the saved filter they were made with.
    private static func filterDictations(_ match: FinishedFolderMatch, candidates: [CorrectionCandidate]) -> [UUID: [UUID]] {
        var result: [UUID: [UUID]] = [:]
        for candidate in candidates.sorted(by: { $0.timestamp < $1.timestamp }) where match.owners[candidate.id] != nil {
            if case .filter(let id) = candidate.provenance { result[id, default: []].append(candidate.id) }
        }
        return result
    }

    // MARK: - Suggested Auto words

    /// - Parameters:
    ///   - history: all of History, when already read.
    ///   - current: pending files' matches, which count before Learn too.
    private func updateSuggestions(history: [CorrectionCandidate]?, current: FinishedFolderMatch?) async {
        hasSuggested = true
        guard FinishedFolderSettings.suggestsAutoWords(in: defaults) else {
            suggestions = []
            return
        }
        var matched = FinishedFolderSettings.matchedDictations(in: defaults)
        guard !matched.isEmpty || current != nil else {
            suggestions = []
            return
        }
        let candidates: [CorrectionCandidate]
        if let history {
            candidates = history
        } else {
            guard let loaded = try? await candidateProvider() else { return }
            candidates = loaded
        }
        if let current {
            for (filter, ids) in Self.filterDictations(current, candidates: candidates) {
                matched[filter, default: []] += ids
            }
        }
        let filters = filterProvider()
        let dismissed = FinishedFolderSettings.dismissedAutoWords(in: defaults)
        suggestions = await Task.detached(priority: .utility) { [matched] in
            AutoWordSuggester.suggestions(filters: filters, matched: matched, history: candidates, dismissed: dismissed)
        }.value
    }

    /// Recomputes suggestions, such as after Suggest Auto words is switched on.
    func refreshSuggestions() {
        Task { await updateSuggestions(history: nil, current: nil) }
    }

    /// Adds the word to the filter's Auto phrases: the person's own choice.
    func add(_ suggestion: AutoWordSuggestion) {
        guard var filter = filterProvider().first(where: { $0.id == suggestion.filterID }) else {
            suggestions.removeAll { $0.filterID == suggestion.filterID }
            return
        }
        filter.triggers.append(suggestion.word)
        do {
            try CustomCleanupFilterStore.upsert(filter, in: defaults)
            suggestionNotice = nil
            suggestions.removeAll { $0.id == suggestion.id }
            // A filter with no room left gets no more offers.
            if filter.triggers.count >= FilterTriggers.maximumCount {
                suggestions.removeAll { $0.filterID == filter.id }
            }
            NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
        } catch {
            suggestionNotice = (error as? LocalizedError)?.errorDescription ?? "The phrase could not be added."
        }
    }

    /// Never offers this word for this filter again.
    func dismiss(_ suggestion: AutoWordSuggestion) {
        FinishedFolderSettings.dismissAutoWord(suggestion.word, for: suggestion.filterID, in: defaults)
        suggestions.removeAll { $0.id == suggestion.id }
    }
}
