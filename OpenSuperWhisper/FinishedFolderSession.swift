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

    /// Pending files' text, in memory only; never saved.
    private var documents: [String: FinishedDocument] = [:]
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
        candidateProvider: @escaping () async throws -> [CorrectionCandidate] = {
            try await RecordingStore.shared.learningCandidates(limit: .max)
        },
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
        do {
            defaults.set(try Self.bookmark(for: url), forKey: FinishedFolderSettings.bookmarkKey)
        } catch {
            folderProblem = "WorkFlow could not keep access to \(url.lastPathComponent). Choose the folder again."
            return
        }
        // Stamps belong to the old folder's files.
        FinishedFolderSettings.saveStamps([:], in: defaults)
        summary = nil
        errorMessage = nil
        begin(url)
    }

    /// Stops watching and forgets the folder. Nothing in it is touched.
    func forgetFolder() {
        end()
        defaults.removeObject(forKey: FinishedFolderSettings.bookmarkKey)
        FinishedFolderSettings.saveStamps([:], in: defaults)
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

    private func begin(_ url: URL) {
        end()
        if url.startAccessingSecurityScopedResource() { accessedURL = url }
        folderURL = url
        folderProblem = nil
        watcher = FinishedFolderWatcher(folder: url, latency: watcherLatency) { [weak self] in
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
        let known = documents
        refreshTask = Task { [weak self] in
            let read = await Task.detached(priority: .utility) { Self.read(folder, stamps: stamps, known: known) }.value
            guard let self else { return }
            await self.finishRefresh(read, folder: folder)
        }
    }

    private struct ReadResult: Sendable {
        var files: [FinishedFile] = []
        var documents: [String: FinishedDocument] = [:]
        var unreadable: [String: String] = [:]
        /// Files whose date changed but whose words did not.
        var touched: [String: FinishedFileStamp] = [:]
        var isOverLimit = false
        var problem: String?
    }

    private nonisolated static func read(
        _ folder: URL, stamps: [String: FinishedFileStamp], known: [String: FinishedDocument]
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
            if needsRefresh { refresh() }
        }
        guard folderURL == folder else { return }
        if let problem = read.problem {
            folderProblem = problem
            pending = []
            documents = [:]
            return
        }
        folderProblem = nil
        isOverFileLimit = read.isOverLimit
        var stamps = FinishedFolderSettings.stamps(in: defaults)
        stamps.merge(read.touched) { _, new in new }
        if !read.isOverLimit {
            // Files removed from the folder no longer need a stamp.
            let present = Set(read.files.map(\.relativePath))
            stamps = stamps.filter { present.contains($0.key) }
        }
        FinishedFolderSettings.saveStamps(stamps, in: defaults)

        documents = read.documents
        let order = read.files.map(\.relativePath)
        pending = order.compactMap { path in
            if let document = read.documents[path] { return PendingFile(file: document.file, state: .reading) }
            if let message = read.unreadable[path], let file = read.files.first(where: { $0.relativePath == path }) {
                return PendingFile(file: file, state: .unreadable(message))
            }
            return nil
        }
        guard !documents.isEmpty else {
            await updateSuggestions(history: nil, current: nil)
            return
        }

        let docs = Array(documents.values)
        do {
            let candidates = try await candidateProvider()
            let match = await Task.detached(priority: .utility) { FinishedFolderMatch.match(docs, candidates: candidates) }.value
            guard folderURL == folder else { return }
            pending = pending.map { file in
                guard file.state == .reading else { return file }
                var value = file
                if let result = match.files[file.id], result.dictations > 0 || result.supersededDictations > 0 {
                    value.state = .matched(result)
                } else {
                    value.state = .noMatch
                }
                return value
            }
            await updateSuggestions(history: candidates, current: match)
            scheduleAutomaticLearn()
        } catch {
            pending = pending.map { file in
                var value = file
                if value.state == .reading { value.state = .unreadable("History could not be read.") }
                return value
            }
        }
    }

    /// Takes a file off the list until it changes again.
    func skip(_ file: PendingFile) {
        var stamps = FinishedFolderSettings.stamps(in: defaults)
        stamps[file.id] = file.file.stamp(digest: documents[file.id].map { FinishedFolderScanner.digest($0.text) } ?? "")
        FinishedFolderSettings.saveStamps(stamps, in: defaults)
        documents[file.id] = nil
        pending.removeAll { $0.id == file.id }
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
        learnTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.runLearn(docs: docs, filters: filters, fallback: fallback)
            self.isLearning = false
            self.progress = nil
            self.learnTask = nil
            switch outcome {
            case .finished(let text, let match, let candidates):
                self.summary = text
                self.markLearned(files)
                self.recordMatched(match, candidates: candidates)
                await self.updateSuggestions(history: candidates, current: nil)
            case .partial(let text):
                self.summary = text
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
        /// More edits than one Learn sends; the files stay pending.
        case partial(String)
        case failure(String)
    }

    private func runLearn(docs: [FinishedDocument], filters: [CustomCleanupFilter], fallback: CleanupMode) async -> LearnOutcome {
        var requests = 0
        var added = 0
        var reinforced = 0
        var targets: [String] = []
        do {
            let candidates = try await candidateProvider()
            try Task.checkCancellation()
            let match = await Task.detached(priority: .userInitiated) { FinishedFolderMatch.match(docs, candidates: candidates) }.value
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
                    return .partial("Learned from \(requests) requests; \(plan.unreviewedEdits) edits are left. Select Learn again to continue.")
                }
                progress = "Learning for \(target.phrase)…"
                let validated = try await CorrectionLearningRequest.send(
                    plan.batch, for: target, chatResolver: chatResolver, budgetProvider: budgetProvider, defaults: defaults
                )
                try Task.checkCancellation()
                // Learning switched off mid-flight discards the result.
                guard LearnedPreferenceStore.isLearningEnabled(in: defaults) else { throw CorrectionLearningError.learningDisabled }
                LearnedPreferenceStore.markReviewed(plan.batch.map(\.fingerprint), for: target, in: defaults)
                if !validated.accepted.isEmpty {
                    let merge = LearnedPreferenceStore.merge(validated.accepted, into: target, in: defaults)
                    added += merge.added.count
                    reinforced += merge.reinforced.count
                    if !merge.added.isEmpty || !merge.reinforced.isEmpty {
                        NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
                    }
                }
                requests += 1
                targets.append(target.displayName)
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
        return Dictionary(targets.map { ($0.storageKey, LearnedPreferenceStore.knownEvidence(for: $0, in: defaults)) },
                          uniquingKeysWith: { first, _ in first })
    }

    private func markLearned(_ files: [PendingFile]) {
        var stamps = FinishedFolderSettings.stamps(in: defaults)
        for file in files {
            stamps[file.id] = file.file.stamp(digest: documents[file.id].map { FinishedFolderScanner.digest($0.text) } ?? "")
            documents[file.id] = nil
        }
        FinishedFolderSettings.saveStamps(stamps, in: defaults)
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
