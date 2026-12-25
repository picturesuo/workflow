import Combine
import Foundation

/// One conversation that drafts a new filter or improves a saved one. Saved
/// filters and the global selection change only through `save`.
@MainActor
final class FilterAssistantSession: ObservableObject {
    enum Target: Equatable {
        case new
        /// The filter as it was when the conversation started.
        case existing(CustomCleanupFilter)
    }

    struct Entry: Identifiable, Equatable {
        enum Role: Equatable { case user, assistant }
        let id = UUID()
        let role: Role
        let text: String
    }

    let target: Target
    @Published var request = ""
    @Published var example = ""
    @Published var context = ""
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
    @Published private(set) var entries: [Entry] = []
    @Published private(set) var isGenerating = false
    @Published private(set) var errorMessage: String?
    /// Set when the saved target was edited or deleted elsewhere.
    @Published private(set) var hasSaveConflict = false

    let destination: CleanupProviderDestination
    private let chatResolver: () throws -> any CleanupChatCompleting
    private let budgetProvider: () async -> BedrockBudgetStatus?
    private let defaults: UserDefaults
    private var messages: [ProviderChatMessage] = []
    private var lastSentExample = ""
    private var lastSentContext = ""
    private var generationID: UUID?
    private var generationTask: Task<Void, Never>?
    private let newFilterID = UUID()

    init(
        target: Target,
        basedOn: CleanupMode? = nil,
        destination: CleanupProviderDestination = CleanupProviderFactory.selectedDestination(),
        chatResolver: @escaping () throws -> any CleanupChatCompleting = { try CleanupProviderFactory.makeSelectedChat() },
        budgetProvider: @escaping () async -> BedrockBudgetStatus? = { await BedrockBudgetStatus.current() },
        defaults: UserDefaults = .standard
    ) {
        self.target = target
        self.basedOn = basedOn
        if case .existing(let filter) = target, let picked = filter.symbol {
            symbol = picked
            symbolIsPicked = true
        }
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

    var canSend: Bool {
        !isGenerating && userTurnCount < FilterAssistantPrompt.maximumUserTurns
            && !(request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                 && example.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    /// Sends the composer to the selected provider. Nothing leaves the Mac
    /// until this is called.
    func send() {
        guard !isGenerating else { return }
        let request = request.trimmingCharacters(in: .whitespacesAndNewlines)
        let example = example.trimmingCharacters(in: .whitespacesAndNewlines)
        let context = context.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            guard !request.isEmpty || !example.isEmpty else { throw FilterAssistantError.emptyRequest }
            guard request.count <= FilterAssistantPrompt.maximumRequestLength else { throw FilterAssistantError.requestTooLong }
            guard example.count <= FilterAssistantPrompt.maximumExampleLength else { throw FilterAssistantError.exampleTooLong }
            guard context.count <= FilterAssistantPrompt.maximumContextLength else { throw FilterAssistantError.contextTooLong }
            guard userTurnCount < FilterAssistantPrompt.maximumUserTurns else { throw FilterAssistantError.conversationTooLong }
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        // The example and class are sent once, then again only when changed.
        let existing: CustomCleanupFilter? = if case .existing(let filter) = target { filter } else { nil }
        let content = FilterAssistantPrompt.userMessage(
            request: Self.request(request, basedOn: proposal == nil && messages.isEmpty ? basedOn : nil),
            example: example == lastSentExample ? nil : example,
            context: context == lastSentContext ? nil : context,
            currentDraft: proposal,
            existingFilter: existing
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
        let summary = request.isEmpty ? "Match the style of my example." : request
        // What a reply that leaves out digits or trigger phrases keeps.
        let baseline = proposal ?? existing.map {
            FilterAssistantProposal(
                name: $0.name, baseMode: $0.baseMode, instructions: $0.instructions,
                writesDigits: $0.writesDigits, triggers: $0.triggers
            )
        }
        generationTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.generate(chatRequest, keeping: baseline)
            guard self.generationID == id, !Task.isCancelled else { return }
            self.generationID = nil
            self.generationTask = nil
            self.isGenerating = false
            switch outcome {
            case .success(let (raw, reply)):
                self.messages = outgoing + [ProviderChatMessage(role: .assistant, content: raw)]
                self.lastSentExample = example
                self.lastSentContext = context
                self.entries.append(Entry(role: .user, text: summary))
                self.entries.append(Entry(role: .assistant, text: reply.message))
                if let proposal = reply.proposal {
                    self.proposal = proposal
                    if !self.symbolIsPicked {
                        self.symbol = FilterSymbol.suggested(
                            name: proposal.name, instructions: proposal.instructions, baseMode: proposal.baseMode
                        )
                    }
                    self.hasSaveConflict = false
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
        case success((String, FilterAssistantReply))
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

    func startOver() {
        cancelGeneration()
        messages = []
        entries = []
        proposal = nil
        lastSentExample = ""
        lastSentContext = ""
        errorMessage = nil
        hasSaveConflict = false
    }

    var saveTitle: String {
        if case .existing = target, !hasSaveConflict { return "Update filter" }
        return "Save filter"
    }

    /// Saves the reviewed proposal. Updating requires the saved filter to be
    /// unchanged since the conversation began; otherwise the user chooses to
    /// save a new filter instead.
    @discardableResult
    func save() -> CustomCleanupFilter? {
        guard let proposal, !isGenerating else { return nil }
        var id = newFilterID
        // A draft never proposes Use in rules, so an update keeps the filter's own.
        var useIn: [FilterUseRule] = []
        if case .existing(let original) = target, !hasSaveConflict {
            let current = CustomCleanupFilterStore.load(from: defaults).first { $0.id == original.id }
            guard current == original else {
                hasSaveConflict = true
                errorMessage = current == nil
                    ? "This filter was deleted while you were drafting. Save the draft as a new filter instead."
                    : "This filter was edited elsewhere while you were drafting. Save the draft as a new filter instead."
                return nil
            }
            id = original.id
            useIn = original.useIn
        }
        let filter = CustomCleanupFilter(
            id: id,
            name: proposal.name,
            baseMode: proposal.baseMode,
            instructions: proposal.instructions,
            writesDigits: proposal.writesDigits,
            triggers: proposal.triggers,
            symbol: symbol,
            useIn: useIn,
            // A draft rewrites how the filter writes, not how it pastes.
            pasteStyle: { if case .existing(let original) = target { original.pasteStyle } else { nil } }()
        )
        do {
            try CustomCleanupFilterStore.upsert(filter, in: defaults)
            if selectAfterSaving {
                CustomCleanupFilterStore.select(.custom(id), in: defaults)
            }
            NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
            errorMessage = nil
            return CustomCleanupFilterStore.load(from: defaults).first { $0.id == id }
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }
}

/// Records a short spoken request for the assistant composer with the local
/// speech model. It never runs transcript cleanup, writes History, touches the
/// clipboard, or pastes; the text goes only to `onTranscript`.
@MainActor
final class FilterAssistantVoiceInput: ObservableObject {
    enum State: Equatable {
        case idle
        case recording
        case transcribing
    }

    struct Dependencies {
        var start: (UUID, @escaping (String?) -> Void) -> Bool
        var stop: (UUID) async -> URL?
        var cancel: (UUID) -> Void
        var transcribe: (URL) async throws -> String
        var modelLoading: AnyPublisher<Bool, Never>
        var removeFile: (URL) -> Void
        var captureStopped: AnyPublisher<UUID, Never>
        var endedForFullDisk: (UUID) -> Bool = { _ in false }

        @MainActor static var live: Dependencies { recording(on: .shared, transcribing: .shared) }

        @MainActor static func recording(on recorder: AudioRecorder, transcribing service: TranscriptionService) -> Dependencies {
            Dependencies(
                start: { id, completion in recorder.startRecording(sessionID: id, completion: completion) },
                stop: { id in await recorder.stopRecording(sessionID: id, belongsInHistory: false) },
                cancel: { id in recorder.cancelRecording(sessionID: id) },
                transcribe: { url in
                    try await service.transcribeAudio(url: url, settings: Settings(), lane: .live)
                },
                modelLoading: service.$isLoading.eraseToAnyPublisher(),
                removeFile: { url in try? FileManager.default.removeItem(at: url) },
                captureStopped: recorder.captureStopped.eraseToAnyPublisher(),
                endedForFullDisk: recorder.endedForFullDisk
            )
        }
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var errorMessage: String?
    @Published private(set) var isModelLoading = false
    var onTranscript: (String) -> Void = { _ in }

    private let dependencies: Dependencies
    private var sessionID: UUID?
    private var transcriptionTask: Task<Void, Never>?
    private var loadingSubscription: AnyCancellable?
    private var captureStoppedSubscription: AnyCancellable?

    init(dependencies: Dependencies? = nil) {
        let dependencies = dependencies ?? .live
        self.dependencies = dependencies
        loadingSubscription = dependencies.modelLoading
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in self?.isModelLoading = value }
        captureStoppedSubscription = dependencies.captureStopped
            .receive(on: DispatchQueue.main)
            .sink { [weak self] id in
                guard let self, self.sessionID == id else { return }
                self.stop()
            }
    }

    func start() {
        guard state == .idle else { return }
        guard !isModelLoading else {
            errorMessage = "The speech model is still loading. Type your request, or try the microphone again shortly."
            return
        }
        let id = UUID()
        errorMessage = nil
        let started = dependencies.start(id) { [weak self] failure in
            guard let failure else { return }
            Task { @MainActor in
                guard let self, self.sessionID == id else { return }
                self.sessionID = nil
                self.state = .idle
                self.errorMessage = failure
            }
        }
        guard started else {
            errorMessage = "The microphone is busy with another recording."
            return
        }
        sessionID = id
        state = .recording
    }

    func stop() {
        guard state == .recording, let id = sessionID else { return }
        state = .transcribing
        let diskIsFull = dependencies.endedForFullDisk(id)
        // The recorder is stopped and its audio removed even if this object
        // is gone by the time the task runs: a recording left running would
        // keep the microphone and leave its file in the recorder's folder.
        transcriptionTask = Task { [weak self, dependencies] in
            let url = await dependencies.stop(id)
            guard let self, self.sessionID == id else {
                if let url { dependencies.removeFile(url) }
                return
            }
            defer {
                if self.sessionID == id {
                    // Whatever was heard, this is why the request ended.
                    if diskIsFull { self.errorMessage = AudioRecorder.diskFullMessage }
                    self.sessionID = nil
                    self.state = .idle
                    self.transcriptionTask = nil
                }
            }
            guard let url else {
                self.errorMessage = "That recording was too short. Try again."
                return
            }
            defer { self.dependencies.removeFile(url) }
            do {
                let text = try await self.dependencies.transcribe(url)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard self.sessionID == id, !Task.isCancelled else { return }
                if text.isEmpty {
                    self.errorMessage = "No speech was detected. Try again."
                } else {
                    self.onTranscript(text)
                }
            } catch {
                guard self.sessionID == id else { return }
                self.errorMessage = "The local speech model could not transcribe that. Your typed text is unchanged."
            }
        }
    }

    /// Releases the microphone and discards any audio or pending text.
    func cancel() {
        guard let id = sessionID else { return }
        sessionID = nil
        if state == .recording {
            dependencies.cancel(id)
        }
        transcriptionTask?.cancel()
        transcriptionTask = nil
        state = .idle
    }
}
