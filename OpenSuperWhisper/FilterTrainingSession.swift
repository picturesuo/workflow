import Combine
import Foundation

/// Finished work to teach from: a file, read when its turn comes, or text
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

/// Teaches one filter from finished work. With the person's yes, it sends the
/// first parts of each document to the provider that yes named, for rules
/// that wait for Keep or Skip, and teaches Auto its sentences as counts on
/// this Mac. It never keeps the document.
@MainActor
final class FilterTrainingSession: ObservableObject {
    /// The question asked before finished work first goes to a provider
    /// that is not on this Mac.
    struct Ask: Equatable {
        let target: LearningTarget
        let destination: CleanupProviderDestination
        let works: [FinishedWork]
    }

    enum Answer {
        /// Send the parts, and remember the yes for this provider.
        case send
        case cancel
    }

    struct Activity: Equatable {
        let target: LearningTarget
        var workName: String
        var step: String
    }

    /// A document that was read and answered for, and how many rules it
    /// suggested.
    struct Taught: Equatable {
        let id = UUID()
        let target: LearningTarget
        let workName: String
        let suggestions: Int
    }

    @Published private(set) var ask: Ask?
    @Published private(set) var activity: Activity?
    @Published private(set) var taught: Taught?
    /// What the latest work on each filter could not do, by
    /// `LearningTarget.storageKey`.
    @Published private(set) var notices: [String: [String]] = [:]

    private let destinationProvider: () -> CleanupProviderDestination
    private let chatResolver: () throws -> any CleanupChatCompleting
    private let budgetProvider: () async -> BedrockBudgetStatus?
    private let now: () -> Date
    private let defaults: UserDefaults
    private let autoStore: AutoLearnedStore
    private var generationID: UUID?
    private var task: Task<Void, Never>?

    init(
        destinationProvider: @escaping () -> CleanupProviderDestination = { CleanupProviderFactory.selectedDestination() },
        chatResolver: @escaping () throws -> any CleanupChatCompleting = { try CleanupProviderFactory.makeSelectedChat() },
        budgetProvider: @escaping () async -> BedrockBudgetStatus? = { await BedrockBudgetStatus.current() },
        now: @escaping () -> Date = { Date() },
        defaults: UserDefaults = .standard,
        autoStore: AutoLearnedStore = .shared
    ) {
        self.destinationProvider = destinationProvider
        self.chatResolver = chatResolver
        self.budgetProvider = budgetProvider
        self.now = now
        self.defaults = defaults
        self.autoStore = autoStore
    }

    var destination: CleanupProviderDestination { destinationProvider() }

    var isBusy: Bool { activity != nil }

    /// True when finished work goes to this provider without asking: it
    /// runs on this Mac, or the person said yes to it.
    func sendsWithoutAsking(to destination: CleanupProviderDestination) -> Bool {
        destination.isOnThisMac || FilterTrainingConsent.isSendApproved(for: destination, in: defaults)
    }

    /// Takes back the yes for the selected provider; the next work asks.
    func askBeforeSending() {
        objectWillChange.send()
        FilterTrainingConsent.revokeSending(to: destinationProvider(), in: defaults)
    }

    /// Teaches a filter from finished work. Before it first goes to a
    /// provider that is not on this Mac, it asks instead.
    func teach(_ target: LearningTarget, from works: [FinishedWork]) {
        guard !works.isEmpty else { return }
        // Learn turns its button off meanwhile; a filter file's list arrives
        // without a page, so its files are named instead of dropped.
        guard !isBusy, ask == nil else {
            notices[target.storageKey] = [
                "WorkFlow didn’t learn from \(works.map(\.name).joined(separator: ", ")). Choose \(works.count == 1 ? "it" : "them") again here."
            ]
            return
        }
        let destination = destinationProvider()
        notices[target.storageKey] = nil
        if sendsWithoutAsking(to: destination) {
            start(works, for: target)
        } else {
            ask = Ask(target: target, destination: destination, works: works)
        }
    }

    func answer(_ answer: Answer) {
        guard let ask else { return }
        self.ask = nil
        guard answer == .send else { return }
        guard destinationProvider() == ask.destination else {
            notices[ask.target.storageKey] = ["The provider or model changed, so nothing was sent. Choose the writing and try again."]
            return
        }
        FilterTrainingConsent.approveSending(to: ask.destination, in: defaults)
        start(ask.works, for: ask.target)
    }

    /// Stops. Work already finished keeps what it taught; the one in
    /// progress keeps nothing.
    func cancel() {
        guard let activity else { return }
        generationID = nil
        task?.cancel()
        task = nil
        self.activity = nil
        notices[activity.target.storageKey, default: []].append("Cancelled. Nothing was kept from \(activity.workName).")
    }

    private func start(_ works: [FinishedWork], for target: LearningTarget) {
        // The yes covers the provider selected now, so every part goes to
        // this one, whatever is picked meanwhile.
        let chat = Result { try chatResolver() }
        let id = UUID()
        generationID = id
        activity = Activity(target: target, workName: works[0].name, step: "Reading")
        task = Task { [weak self] in
            for work in works {
                guard let self, self.generationID == id else { return }
                self.activity = Activity(target: target, workName: work.name, step: "Reading")
                let notice = await self.teach(target, from: work, with: chat, generation: id)
                guard self.generationID == id else { return }
                if let notice { self.notices[target.storageKey, default: []].append(notice) }
            }
            self?.generationID = nil
            self?.task = nil
            self?.activity = nil
        }
    }

    /// Returns what to tell the person, if anything. Every request finishes
    /// before anything is kept, so a cancel leaves the filter as it was.
    private func teach(
        _ target: LearningTarget,
        from work: FinishedWork,
        with chat: Result<any CleanupChatCompleting, Error>,
        generation: UUID
    ) async -> String? {
        let name = Self.sourceName(work.name)
        let text: String
        switch work.content {
        case .text(let value):
            text = String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(FilterTrainingPrompt.maximumCharacters))
        case .file(let url):
            switch await Self.read(url) {
            case .success(let value): text = value
            case .failure(let error): return (error as? LocalizedError)?.errorDescription ?? "\(name) could not be read."
            }
        }
        let bag = await Task.detached(priority: .userInitiated) { AutoCountBag(finishedText: text) }.value
        let suggested: Result<(rules: [String], note: String?), Error>
        do {
            suggested = .success(try await suggestions(for: target, name: name, text: text, from: try chat.get(), generation: generation))
        } catch {
            suggested = .failure(error)
        }
        guard generationID == generation,
              target.filterID == nil || !FilterRules.rules(for: target, in: defaults).isEmpty else { return nil }
        // Auto learns on this Mac from the text alone, so it keeps what it
        // learned even when the provider failed.
        autoStore.add(AutoLearnedSource(label: target.autoLabel, kind: .file, name: name, date: now(), bag: bag))
        switch suggested {
        case .success(let found):
            let added = FilterRules.suggest(found.rules, for: target, in: defaults)
            taught = Taught(target: target, workName: work.name, suggestions: added)
            return found.note
        case .failure(let error as URLError) where error.code == .timedOut:
            return "\(name): the provider did not answer in time. Only Auto learned from it."
        case .failure(let error):
            let description = (error as? LocalizedError)?.errorDescription ?? "The request failed."
            return "\(name): " + String(description.prefix(300)) + " Only Auto learned from it."
        }
    }

    private func suggestions(
        for target: LearningTarget,
        name: String,
        text: String,
        from provider: any CleanupChatCompleting,
        generation: UUID
    ) async throws -> (rules: [String], note: String?) {
        let current = FilterRules.rules(for: target, in: defaults)
        let parts = FilterTrainingPrompt.parts(of: text)
        var found: [String] = []
        var unusable = 0
        for (index, part) in parts.enumerated() {
            guard generationID == generation else { throw CancellationError() }
            activity?.step = "Finding rules, part \(index + 1) of \(parts.count)"
            if provider.providerID == .bedrock, let budget = await budgetProvider(), budget.isExhausted {
                throw FilterTrainingError.budgetReached
            }
            try Task.checkCancellation()
            let result = try await provider.complete(FilterTrainingPrompt.request(
                target: target, currentRules: current, part: part, number: index + 1, of: parts.count
            ))
            ProviderUsageStore.record(
                providerID: provider.providerID,
                modelID: result.modelID,
                inputTokens: result.inputTokens,
                outputTokens: result.outputTokens,
                in: defaults
            )
            guard let rules = try? FilterTrainingPrompt.parse(result.text, part: part) else {
                unusable += 1
                continue
            }
            found += rules.filter { !FilterRules.contains($0, in: current + found) }
        }
        let note: String? = switch unusable {
        case 0: nil
        case parts.count: "\(name): the provider's replies were not usable, so it suggested no rules."
        default: "\(name): \(unusable) of \(parts.count) parts got no usable reply."
        }
        return (Array(found.prefix(FilterTrainingPrompt.maximumRulesPerFile)), note)
    }

    // MARK: Reading

    /// The start of a file's text, read on this Mac off the main thread. A
    /// long file is cut to what is taught from, never refused.
    static func read(_ url: URL) async -> Result<String, Error> {
        await Task.detached(priority: .userInitiated) {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            return Result {
                let text = try DocumentTextExtractor.leadingText(from: url, characters: FilterTrainingPrompt.maximumCharacters)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { throw DocumentTextExtractor.ExtractionError.noText(url.lastPathComponent) }
                return text
            }
        }.value
    }

    static let maximumNameLength = 80

    /// A document's name on one line, for the list of what Auto learned from.
    static func sourceName(_ name: String) -> String {
        let name = (name as NSString).lastPathComponent
            .split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "Untitled" : String(name.prefix(maximumNameLength))
    }
}
