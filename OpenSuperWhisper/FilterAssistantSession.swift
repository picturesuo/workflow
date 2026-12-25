import Combine
import Foundation

/// One conversation that drafts a new filter, from nothing or as a copy of a
/// saved one. Only `save` changes saved filters, and nothing here changes
/// which filter dictations use or Auto: Use on the filter's page does.
@MainActor
final class FilterAssistantSession: ObservableObject {
    @Published var request = ""
    @Published var example = ""
    /// The editable proposal. Read-only while a request is in flight, so a
    /// late reply can never overwrite the user's own edits.
    @Published var proposal: FilterAssistantProposal?
    /// The icon the saved filter gets. A draft suggests one from its words
    /// until the person picks one themselves.
    @Published private(set) var symbol: String?
    private(set) var symbolIsPicked = false
    /// The built-in filter a new filter is asked to build on, from a
    /// built-in filter's page or New filter's Builds on.
    let basedOn: CleanupMode?
    /// The saved filter this drafts a copy of.
    let source: CustomCleanupFilter?
    @Published private(set) var isGenerating = false
    @Published private(set) var errorMessage: String?

    let destination: CleanupProviderDestination
    private let chatResolver: () throws -> any CleanupChatCompleting
    private let budgetProvider: () async -> BedrockBudgetStatus?
    private let defaults: UserDefaults
    private var messages: [ProviderChatMessage] = []
    private var lastSentExample = ""
    private var generationID: UUID?
    private var generationTask: Task<Void, Never>?
    private let newFilterID = UUID()
    /// The copy as it opened; nil for a draft from nothing.
    private let openingProposal: FilterAssistantProposal?

    init(
        basedOn: CleanupMode? = nil,
        copying source: CustomCleanupFilter? = nil,
        destination: CleanupProviderDestination = CleanupProviderFactory.selectedDestination(),
        chatResolver: @escaping () throws -> any CleanupChatCompleting = { try CleanupProviderFactory.makeSelectedChat() },
        budgetProvider: @escaping () async -> BedrockBudgetStatus? = { await BedrockBudgetStatus.current() },
        defaults: UserDefaults = .standard
    ) {
        self.basedOn = basedOn
        self.source = source
        openingProposal = source.map { source in
            // A phrase can pick only one filter, so Auto's words stay with
            // the original.
            FilterAssistantProposal(
                name: CustomCleanupFilterStore.copyName(of: source.name, among: CustomCleanupFilterStore.load(from: defaults)),
                baseMode: source.baseMode, instructions: source.instructions, writesDigits: source.writesDigits
            )
        }
        self.destination = destination
        self.chatResolver = chatResolver
        self.budgetProvider = budgetProvider
        self.defaults = defaults
        proposal = openingProposal
        symbol = source?.symbol
        symbolIsPicked = source?.symbol != nil
    }

    func pickSymbol(_ name: String) {
        symbol = FilterSymbol.validated(name)
        symbolIsPicked = symbol != nil
    }

    /// Whether leaving would lose a draft, or one on its way. A copy nobody
    /// changed can be made again.
    var hasUnsavedWork: Bool {
        isGenerating || proposal != openingProposal || symbol != source?.symbol
    }

    var userTurnCount: Int { messages.filter { $0.role == .user }.count }

    /// Sends the composer to the selected provider. Nothing leaves the Mac
    /// until this is called. `onDraft` runs once the reply is the draft, never
    /// after a failure or a stop.
    func send(onDraft: @escaping () -> Void = {}) {
        guard !isGenerating else { return }
        let request = request.trimmingCharacters(in: .whitespacesAndNewlines)
        let example = example.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            guard !request.isEmpty || !example.isEmpty else { throw FilterAssistantError.emptyRequest }
            guard request.count <= FilterAssistantPrompt.maximumRequestLength else { throw FilterAssistantError.requestTooLong }
            guard example.count <= FilterAssistantPrompt.maximumExampleLength else { throw FilterAssistantError.exampleTooLong }
            guard userTurnCount < FilterAssistantPrompt.maximumUserTurns else { throw FilterAssistantError.conversationTooLong }
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        // The example is sent once, then again only when changed.
        let content = FilterAssistantPrompt.userMessage(
            request: Self.request(request, basedOn: proposal == nil && messages.isEmpty ? basedOn : nil),
            example: example == lastSentExample ? nil : example,
            currentDraft: proposal
        )
        let outgoing = messages + [ProviderChatMessage(role: .user, content: content)]
        guard outgoing.reduce(0, { $0 + $1.content.count }) <= FilterAssistantPrompt.maximumConversationLength else {
            errorMessage = FilterAssistantError.conversationTooLong.localizedDescription
            return
        }

        let id = UUID()
        generationID = id
        isGenerating = true
        errorMessage = nil
        let chatRequest = ProviderChatRequest(
            systemPrompt: FilterAssistantPrompt.systemPrompt,
            messages: outgoing,
            maxOutputTokens: FilterAssistantPrompt.maximumOutputTokens,
            minimumTimeout: FilterAssistantPrompt.minimumTimeout
        )
        // What a reply that leaves out digits or trigger phrases keeps.
        let baseline = proposal
        generationTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.generate(chatRequest, keeping: baseline)
            guard self.generationID == id, !Task.isCancelled else { return }
            self.generationID = nil
            self.generationTask = nil
            self.isGenerating = false
            switch outcome {
            case .success(let (raw, proposal)):
                self.messages = outgoing + [ProviderChatMessage(role: .assistant, content: raw)]
                self.lastSentExample = example
                self.proposal = proposal
                if !self.symbolIsPicked {
                    self.symbol = FilterSymbol.suggested(
                        name: proposal.name, instructions: proposal.instructions, baseMode: proposal.baseMode
                    )
                }
                self.request = ""
                onDraft()
            case .failure(let message):
                self.errorMessage = message
            }
        }
    }

    /// The first request from a built-in's page names the built-in, so the
    /// draft is a new filter that builds on it.
    static func request(_ request: String, basedOn: CleanupMode?) -> String {
        guard let basedOn else { return request }
        let start = "Make a new filter that builds on the built-in \(basedOn.displayName) filter."
        return request.isEmpty ? start : start + " " + request
    }

    private enum Outcome {
        case success((String, FilterAssistantProposal))
        case failure(String)
    }

    private func generate(_ chatRequest: ProviderChatRequest, keeping baseline: FilterAssistantProposal?) async -> Outcome {
        do {
            let provider = try chatResolver()
            if provider.providerID == .bedrock, let budget = await budgetProvider(), budget.isExhausted {
                throw FilterAssistantError.budgetReached
            }
            try Task.checkCancellation()
            let result = try await provider.complete(chatRequest)
            // Billed tokens are recorded even when the reply is unusable or stale.
            ProviderUsageStore.record(
                .drafting,
                providerID: provider.providerID,
                modelID: result.modelID,
                inputTokens: result.inputTokens,
                outputTokens: result.outputTokens,
                in: defaults
            )
            guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw FilterAssistantError.malformedResponse
            }
            return .success((result.text, try FilterAssistantPrompt.parse(result.text, keeping: baseline)))
        } catch is CancellationError {
            return .failure("Cancelled.")
        } catch let error as URLError where error.code == .timedOut {
            return .failure("The provider did not answer in time. Your draft is unchanged; try again.")
        } catch let error as URLError where error.code == .cancelled {
            return .failure("Cancelled.")
        } catch {
            return .failure(Self.safeMessage(for: error))
        }
    }

    /// Provider errors are shown as their own short descriptions; nothing the
    /// user typed or pasted is echoed into an error.
    private static func safeMessage(for error: Error) -> String {
        let description = (error as? LocalizedError)?.errorDescription ?? "The request failed."
        return String(description.prefix(300))
    }

    func cancelGeneration() {
        guard isGenerating else { return }
        generationID = nil
        generationTask?.cancel()
        generationTask = nil
        isGenerating = false
        errorMessage = "Cancelled. Your draft is unchanged."
    }

    /// Saves the reviewed proposal as a new filter. A copy also takes the
    /// original's paste style and every rule kept outside its instructions.
    @discardableResult
    func save() -> CustomCleanupFilter? {
        guard let proposal, !isGenerating else { return nil }
        let filter = CustomCleanupFilter(
            id: newFilterID,
            name: proposal.name,
            baseMode: proposal.baseMode,
            instructions: proposal.instructions,
            writesDigits: proposal.writesDigits,
            triggers: proposal.triggers,
            symbol: symbol,
            // As it is now: the original's page saves a typed font or size
            // only once it closes, after this copy opened.
            pasteStyle: source.flatMap { source in
                CustomCleanupFilterStore.load(from: defaults).first { $0.id == source.id }?.pasteStyle
            }
        )
        do {
            try CustomCleanupFilterStore.upsert(filter, in: defaults)
            if let source {
                CustomCleanupFilterStore.copyRules(of: source.id, to: newFilterID, in: defaults)
            }
            NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
            errorMessage = nil
            return CustomCleanupFilterStore.load(from: defaults).first { $0.id == newFilterID }
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }
}
