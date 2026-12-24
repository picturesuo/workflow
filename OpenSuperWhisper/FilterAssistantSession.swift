import Combine
import Foundation

/// One conversation that drafts a new filter. Saved filters and the global
/// selection change only through `save`.
@MainActor
final class FilterAssistantSession: ObservableObject {
    @Published var request = ""
    @Published var example = ""
    /// The editable proposal. Read-only while a request is in flight, so a
    /// late reply can never overwrite the user's own edits.
    @Published var proposal: FilterAssistantProposal?
    @Published var selectAfterSaving = true
    /// The icon the saved filter gets. A draft suggests one from its words
    /// until the person picks one themselves.
    @Published private(set) var symbol: String?
    private(set) var symbolIsPicked = false
    /// The built-in filter a new filter is asked to build on, from a
    /// built-in filter's page or New filter's Builds on.
    let basedOn: CleanupMode?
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

    init(
        basedOn: CleanupMode? = nil,
        destination: CleanupProviderDestination = CleanupProviderFactory.selectedDestination(),
        chatResolver: @escaping () throws -> any CleanupChatCompleting = { try CleanupProviderFactory.makeSelectedChat() },
        budgetProvider: @escaping () async -> BedrockBudgetStatus? = { await BedrockBudgetStatus.current() },
        defaults: UserDefaults = .standard
    ) {
        self.basedOn = basedOn
        self.destination = destination
        self.chatResolver = chatResolver
        self.budgetProvider = budgetProvider
        self.defaults = defaults
    }

    func pickSymbol(_ name: String) {
        symbol = FilterSymbol.validated(name)
        symbolIsPicked = symbol != nil
    }

    var userTurnCount: Int { messages.filter { $0.role == .user }.count }

    /// Sends the composer to the selected provider. Nothing leaves the Mac
    /// until this is called.
    func send() {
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
            FilterAssistantUsageStore.record(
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

    /// Saves the reviewed proposal as a new filter.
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
            symbol: symbol
        )
        do {
            try CustomCleanupFilterStore.upsert(filter, in: defaults)
            if selectAfterSaving {
                CustomCleanupFilterStore.select(.custom(newFilterID), in: defaults)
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
