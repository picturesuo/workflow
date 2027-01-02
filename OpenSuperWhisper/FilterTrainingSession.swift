import Combine
import Foundation

/// The filter a Train card trains, as the requests need it.
struct FilterTrainingTarget: Equatable, Sendable {
    let learning: LearningTarget
    let name: String
    /// The saved filter's own instructions, sent as its current rules; nil
    /// for a built-in filter.
    let written: String?

    var key: String { learning.storageKey }
}

/// Finished work to train from: a file, read when its turn comes, or text
/// already in hand, pasted or read when it was dropped.
struct FinishedWork: Equatable, Sendable {
    enum Content: Equatable, Sendable {
        case file(URL)
        case text(String)
    }

    let name: String
    let content: Content

    static func file(_ url: URL) -> FinishedWork {
        FinishedWork(name: url.lastPathComponent, content: .file(url))
    }
}

/// Trains one filter from finished files at a time. For each file it reads
/// the text on this Mac, teaches Auto its sentences as counts, runs Learn's
/// matching for that filter only, and, with the person's yes, sends the
/// file's first parts to the filter assistant for rules they review. It
/// keeps what each file taught and never the file.
@MainActor
final class FilterTrainingSession: ObservableObject {
    /// The question asked before finished work first goes to a provider
    /// that is not on this Mac.
    struct Ask: Equatable {
        let target: FilterTrainingTarget
        let destination: CleanupProviderDestination
        let works: [FinishedWork]
    }

    enum Answer {
        /// Send the files' parts, and remember the yes for this provider.
        case send
        /// Match dictations only; asked again next time.
        case matchOnly
        case cancel
    }

    struct Activity: Equatable {
        let targetKey: String
        let targetName: String
        var fileName: String
        var step: String
        var index: Int
        var count: Int
    }

    @Published private(set) var ask: Ask?
    @Published private(set) var activity: Activity?
    /// What the latest import or change on each filter could not do, by
    /// `LearningTarget.storageKey`.
    @Published private(set) var notices: [String: [String]] = [:]
    /// Changes whenever the files or rules change, so cards reload them.
    @Published private(set) var revision = 0

    /// Learn's matching sends at most this many classification requests per file.
    static let maximumLearnRequests = 3

    private let destinationProvider: () -> CleanupProviderDestination
    private let chatResolver: () throws -> any CleanupChatCompleting
    private let budgetProvider: () async -> BedrockBudgetStatus?
    private let candidateProvider: () async throws -> [CorrectionCandidate]
    private let filterProvider: () -> [CustomCleanupFilter]
    private let now: () -> Date
    private let defaults: UserDefaults
    private let autoStore: AutoLearnedStore
    private var generationID: UUID?
    private var task: Task<Void, Never>?

    init(
        destinationProvider: @escaping () -> CleanupProviderDestination = { CleanupProviderFactory.selectedDestination() },
        chatResolver: @escaping () throws -> any CleanupChatCompleting = { try CleanupProviderFactory.makeSelectedChat() },
        budgetProvider: @escaping () async -> BedrockBudgetStatus? = { await BedrockBudgetStatus.current() },
        candidateProvider: @escaping () async throws -> [CorrectionCandidate] = {
            try await RecordingStore.shared.learningCandidates()
        },
        filterProvider: (() -> [CustomCleanupFilter])? = nil,
        now: @escaping () -> Date = { Date() },
        defaults: UserDefaults = .standard,
        autoStore: AutoLearnedStore = .shared
    ) {
        self.autoStore = autoStore
        self.destinationProvider = destinationProvider
        self.chatResolver = chatResolver
        self.budgetProvider = budgetProvider
        self.candidateProvider = candidateProvider
        self.filterProvider = filterProvider ?? { CustomCleanupFilterStore.load(from: defaults) }
        self.now = now
        self.defaults = defaults
    }

    var destination: CleanupProviderDestination { destinationProvider() }

    var isLearningEnabled: Bool { LearnedPreferenceStore.isLearningEnabled(in: defaults) }

    var isBusy: Bool { activity != nil }

    /// True when finished work goes to this provider without asking: it
    /// runs on this Mac, or the person said yes to it.
    func sendsWithoutAsking(to destination: CleanupProviderDestination) -> Bool {
        destination.isOnThisMac || FilterTrainingStore.isSendApproved(for: destination, in: defaults)
    }

    /// Takes back the yes for the selected provider; the next import asks.
    func askBeforeSending() {
        FilterTrainingStore.revokeSending(to: destinationProvider(), in: defaults)
        revision += 1
    }

    /// A target's files, newest first.
    func files(for target: FilterTrainingTarget) -> [TrainedFile] {
        FilterTrainingStore.files(for: target.learning, in: defaults).reversed()
    }

    // MARK: Import

    /// Trains the filter from these files. Before finished work first goes
    /// to a provider that is not on this Mac, it asks instead.
    func importFiles(_ urls: [URL], into target: FilterTrainingTarget) {
        var seen = Set<URL>()
        importWork(urls.filter { seen.insert($0.standardizedFileURL).inserted }.map(FinishedWork.file), into: target)
    }

    /// Trains a filter just saved from a filter file on the files the file listed.
    func train(_ saved: CustomCleanupFilter, from files: [URL]) {
        importFiles(files, into: FilterTrainingTarget(learning: .filter(saved), name: saved.name, written: saved.instructions))
    }

    /// Trains the filter from finished work, files or text, with the same
    /// question first as `importFiles`.
    func importWork(_ works: [FinishedWork], into target: FilterTrainingTarget) {
        guard !works.isEmpty else { return }
        // The cards turn Import off meanwhile and say why; a saved filter
        // file's files arrive without a card, so they are named instead of dropped.
        guard !isBusy, ask == nil else {
            notices[target.key] = [
                "WorkFlow didn’t train from \(works.map(\.name).joined(separator: ", ")). Choose \(works.count == 1 ? "it" : "them") again here."
            ]
            return
        }
        guard isLearningEnabled else {
            notices[target.key] = [FilterTrainingError.learningDisabled.localizedDescription]
            return
        }
        let destination = destinationProvider()
        if sendsWithoutAsking(to: destination) {
            start(works, into: target, sendsParts: true)
        } else {
            notices[target.key] = nil
            ask = Ask(target: target, destination: destination, works: works)
        }
    }

    func answer(_ answer: Answer) {
        guard let ask else { return }
        self.ask = nil
        switch answer {
        case .send:
            FilterTrainingStore.approveSending(to: ask.destination, in: defaults)
            start(ask.works, into: ask.target, sendsParts: true)
        case .matchOnly:
            start(ask.works, into: ask.target, sendsParts: false)
        case .cancel:
            break
        }
    }

    /// Stops the import. Files already finished keep what they taught; the
    /// file in progress keeps nothing.
    func cancel() {
        guard let activity else { return }
        generationID = nil
        task?.cancel()
        task = nil
        self.activity = nil
        forgetForAuto(activity.fileName, targetKey: activity.targetKey)
        notices[activity.targetKey, default: []].append("Cancelled. Nothing was kept from \(activity.fileName).")
    }

    private func start(_ works: [FinishedWork], into target: FilterTrainingTarget, sendsParts: Bool) {
        let id = UUID()
        generationID = id
        notices[target.key] = nil
        activity = Activity(targetKey: target.key, targetName: target.name, fileName: works[0].name, step: "Reading", index: 1, count: works.count)
        task = Task { [weak self] in
            guard let self else { return }
            var candidates: [CorrectionCandidate] = []
            do {
                candidates = try await self.candidateProvider()
            } catch {
                self.notices[target.key, default: []].append("History could not be read, so no dictations were matched.")
            }
            for (offset, work) in works.enumerated() {
                guard self.generationID == id, !Task.isCancelled else { return }
                self.activity?.index = offset + 1
                self.activity?.fileName = work.name
                let notice = await self.train(work, into: target, candidates: candidates, sendsParts: sendsParts, generation: id)
                guard self.generationID == id, !Task.isCancelled else { return }
                if let notice { self.notices[target.key, default: []].append(notice) }
            }
            self.generationID = nil
            self.task = nil
            self.activity = nil
        }
    }

    private func step(_ text: String, _ generation: UUID) {
        guard generationID == generation else { return }
        activity?.step = text
    }

    /// Trains from one file; returns what to tell the person, if anything.
    /// Every request finishes before anything is kept, so a failure or a
    /// cancel leaves the filter as it was.
    private func train(
        _ work: FinishedWork,
        into target: FilterTrainingTarget,
        candidates: [CorrectionCandidate],
        sendsParts: Bool,
        generation: UUID
    ) async -> String? {
        let name = LearnedPreference.sourceFileName(work.name) ?? "Untitled"
        guard !FilterTrainingStore.files(for: target.learning, in: defaults).contains(where: { $0.name == name }) else {
            return FilterTrainingError.alreadyImported(name).localizedDescription
        }
        let text: String
        switch work.content {
        case .text(let value):
            text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        case .file(let url):
            step("Reading", generation)
            let limit = CorrectionLearningSession.maximumLoadedCharacters
            let read = await Task.detached(priority: .userInitiated) {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                return Result { try DocumentTextExtractor.text(from: url, maximumCharacters: limit) }
            }.value
            switch read {
            case .success(let value): text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            case .failure(let error): return (error as? LocalizedError)?.errorDescription ?? "\(name) could not be read."
            }
        }
        // Auto learns on this Mac from the text alone, so it keeps what it
        // learned even when the provider steps below fail.
        let bag = await Task.detached(priority: .userInitiated) { AutoCountBag(finishedText: text) }.value
        guard generationID == generation, !Task.isCancelled else { return nil }
        autoStore.add(AutoLearnedSource(label: target.learning.autoLabel, kind: .file, name: name, date: now(), bag: bag))

        do {
            // Learn's matching, for this filter only.
            step("Matching your dictations", generation)
            let document = String(text.prefix(CorrectionAligner.maximumDocumentLength))
            let known = [target.key: LearnedPreferenceStore.knownEvidence(for: target.learning, in: defaults)]
            let filters = filterProvider()
            let learning = target.learning
            let maximumEdits = Self.maximumLearnRequests * CorrectionLearningPrompt.maximumEdits
            let plan = await Task.detached(priority: .userInitiated) {
                CorrectionLearningPlan.make(
                    document: document,
                    candidates: candidates,
                    filters: filters,
                    fallbackMode: learning.mode,
                    knownEvidence: known,
                    maximumEdits: maximumEdits,
                    onlyTarget: learning
                )
            }.value
            try Task.checkCancellation()
            let matched = plan.dictations.filter { $0.scope.target == learning }.count
            var accepted: [LearnedPreference] = []
            var reviewed: [String] = []
            if plan.target == learning {
                for start in stride(from: 0, to: plan.batch.count, by: CorrectionLearningPrompt.maximumEdits) {
                    let batch = Array(plan.batch[start..<min(start + CorrectionLearningPrompt.maximumEdits, plan.batch.count)])
                    let validated = try await CorrectionLearningRequest.send(
                        batch, for: learning, chatResolver: chatResolver, budgetProvider: budgetProvider, defaults: defaults
                    )
                    accepted += validated.accepted
                    reviewed += batch.map(\.fingerprint)
                }
            }

            // The file itself, in parts, for rules to review.
            var proposals: [String] = []
            var parts: [String] = []
            var unusableParts = 0
            var withheldFrom: String?
            let provider: (any CleanupChatCompleting)? = try sendsParts ? chatResolver() : nil
            if provider != nil {
                // The ask, or the yes, covered the provider selected at Import;
                // one switched to since, mid-import or while the ask waited,
                // gets no file text without its own yes.
                let destination = destinationProvider()
                if destination.providerID != provider?.providerID || !sendsWithoutAsking(to: destination) {
                    withheldFrom = destination.summary
                }
            }
            if let provider, withheldFrom == nil {
                parts = FilterTrainingPrompt.parts(of: text)
                let existing = FilterTrainingStore.files(for: learning, in: defaults).flatMap(\.rules).map(\.text)
                let current = (target.written.map { [$0] } ?? []) + TypedRuleStore.rules(for: learning, in: defaults)
                    + FilterTrainingStore.files(for: learning, in: defaults)
                    .flatMap(\.approvedRules).map(\.text)
                for (index, part) in parts.enumerated() {
                    step("Finding rules, part \(index + 1) of \(parts.count)", generation)
                    if provider.providerID == .bedrock, let budget = await budgetProvider(), budget.isExhausted {
                        throw FilterTrainingError.budgetReached
                    }
                    try Task.checkCancellation()
                    let result = try await provider.complete(FilterTrainingPrompt.request(
                        target: learning, currentRules: current, part: part, number: index + 1, of: parts.count
                    ))
                    ProviderUsageStore.record(
                        providerID: provider.providerID,
                        modelID: result.modelID,
                        inputTokens: result.inputTokens,
                        outputTokens: result.outputTokens,
                        in: defaults
                    )
                    try Task.checkCancellation()
                    guard let rules = try? FilterTrainingPrompt.parse(result.text, part: part) else {
                        unusableParts += 1
                        continue
                    }
                    for rule in rules where !(existing + proposals).contains(where: { $0.caseInsensitiveCompare(rule) == .orderedSame })
                        && target.written?.localizedCaseInsensitiveContains(rule) != true {
                        proposals.append(rule)
                    }
                }
                proposals = Array(proposals.prefix(FilterTrainingStore.maximumProposalsPerFile))
            }

            guard generationID == generation, !Task.isCancelled else { return nil }
            // Learning switched off mid-flight keeps nothing.
            guard isLearningEnabled else {
                forgetForAuto(name, targetKey: target.key)
                return FilterTrainingError.learningDisabled.localizedDescription + " Nothing was kept from \(name)."
            }
            LearnedPreferenceStore.markReviewed(reviewed, for: learning, in: defaults)
            let contributions = merge(accepted, into: learning, fileName: name)
            let file = TrainedFile(
                targetKey: target.key,
                name: name,
                importedAt: now(),
                characters: text.count,
                partsSent: parts.count,
                matchedDictations: matched,
                contributions: contributions,
                reviewed: reviewed,
                rules: proposals.map { TrainedRule(text: $0, status: .proposed) }
            )
            let evicted = try FilterTrainingStore.add(file, in: defaults)
            changed()
            var notes: [String] = []
            if let withheldFrom {
                notes.append("\(name) was not sent to \(withheldFrom), which you haven’t said yes to, so it only matched your dictations. Remove it and import it again to send it.")
            }
            if unusableParts > 0 {
                notes.append(unusableParts == parts.count
                    ? "\(name): the provider's replies were not usable, so it proposed no rules. Remove the file and import it again to retry."
                    : "\(name): \(unusableParts) of \(parts.count) parts got no usable reply.")
            }
            if let evicted {
                forgetForAuto(evicted, targetKey: target.key)
                notes.append("A filter keeps \(FilterTrainingStore.maximumFilesPerTarget) files, so \(evicted) and what it taught were removed.")
            }
            return notes.isEmpty ? nil : notes.joined(separator: " ")
        } catch is CancellationError {
            return nil
        } catch let error as URLError where error.code == .cancelled {
            return nil
        } catch let error as URLError where error.code == .timedOut {
            return "\(name): the provider did not answer in time. Only Auto learned from it."
        } catch {
            let description = (error as? LocalizedError)?.errorDescription ?? "The request failed."
            return "\(name): " + String(description.prefix(300)) + " Only Auto learned from it."
        }
    }

    /// Merges what the file's dictations taught, named with the file, and
    /// returns exactly what it added to each preference.
    private func merge(_ accepted: [LearnedPreference], into target: LearningTarget, fileName: String) -> [TrainedContribution] {
        guard !accepted.isEmpty else { return [] }
        let before = Dictionary(
            LearnedPreferenceStore.preferences(for: target, in: defaults).map { ($0.key, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let named = accepted.map { preference in
            var named = preference
            named.sourceFileNames = LearnedPreference.sourceFileNames(preference.sourceFileNames, adding: [fileName])
            return named
        }
        LearnedPreferenceStore.merge(named, into: target, in: defaults)
        return LearnedPreferenceStore.preferences(for: target, in: defaults).compactMap { preference in
            let earlier = before[preference.key]
            let evidence = preference.evidence.filter { !(earlier?.evidence.contains($0) ?? false) }
            guard !evidence.isEmpty else { return nil }
            return TrainedContribution(
                preferenceKey: preference.key,
                evidence: evidence,
                recordingIDs: preference.sourceRecordingIDs.filter { !(earlier?.sourceRecordingIDs.contains($0) ?? false) },
                addedFileName: preference.sourceFileNames.contains(fileName) && !(earlier?.sourceFileNames.contains(fileName) ?? false)
            )
        }
    }

    // MARK: Review

    func approve(_ rule: TrainedRule, in target: FilterTrainingTarget) {
        do {
            try FilterTrainingStore.approve(rule.id, in: defaults)
            notices[target.key] = nil
        } catch {
            notices[target.key] = [error.localizedDescription]
        }
        changed()
    }

    func approveAll(in file: TrainedFile, target: FilterTrainingTarget) {
        for rule in file.proposedRules {
            do {
                try FilterTrainingStore.approve(rule.id, in: defaults)
            } catch {
                notices[target.key] = [error.localizedDescription]
                break
            }
        }
        changed()
    }

    /// Dismisses a proposed rule, or removes an approved one.
    func removeRule(_ rule: TrainedRule) {
        FilterTrainingStore.removeRule(rule.id, in: defaults)
        changed()
    }

    /// Removes the file and everything it taught, Auto included.
    func remove(_ file: TrainedFile) {
        FilterTrainingStore.remove(file.id, in: defaults)
        forgetForAuto(file.name, targetKey: file.targetKey)
        changed()
    }

    private func forgetForAuto(_ fileName: String, targetKey: String) {
        autoStore.removeFile(
            named: LearnedPreference.sourceFileName(fileName) ?? "Untitled",
            label: LearningTarget.autoLabel(storageKey: targetKey)
        )
    }

    private func changed() {
        revision += 1
        NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
    }
}
