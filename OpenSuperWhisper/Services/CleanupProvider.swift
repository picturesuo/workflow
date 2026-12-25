import Foundation

enum CleanupProviderID: String, CaseIterable, Codable, Identifiable {
    case bedrock
    case ollama
    case openAICompatible = "openai_compatible"
    case azureOpenAI = "azure_openai"
    case openAI = "openai"
    case anthropic
    /// The person's ChatGPT plan, through Sign in with ChatGPT.
    case chatGPTPlan = "chatgpt_plan"
    /// The monthly API credits a Claude plan gives one linked Console
    /// organization, through a key created there.
    case claudePlan = "claude_plan"

    var id: String { rawValue }

    /// Plans the person already pays for, which Settings › AI lists first.
    static let plans: [CleanupProviderID] = [.chatGPTPlan, .claudePlan]

    /// The order the pay-per-use picker lists the rest in.
    static let pickerOrder: [CleanupProviderID] = [.bedrock, .openAI, .anthropic, .azureOpenAI, .ollama, .openAICompatible]

    var isPlan: Bool { Self.plans.contains(self) }

    var displayName: String {
        switch self {
        case .bedrock: "Amazon Bedrock"
        case .ollama: "Ollama (local, free)"
        case .openAICompatible: "OpenAI-compatible"
        case .azureOpenAI: "Azure OpenAI"
        case .openAI: "OpenAI"
        case .anthropic: "Anthropic"
        case .chatGPTPlan: "ChatGPT plan"
        case .claudePlan: "Claude plan credits"
        }
    }

    /// The Keychain account that holds this provider's own key, if it uses one.
    var credentialAccount: CleanupCredentialAccount? {
        switch self {
        case .bedrock, .ollama, .chatGPTPlan: nil
        case .openAICompatible: .openAICompatible
        case .azureOpenAI: .azureOpenAI
        case .openAI: .openAI
        case .anthropic: .anthropic
        case .claudePlan: .claudePlan
        }
    }

    var outcomeSource: TranscriptCleanupOutcome.Source {
        switch self {
        case .bedrock: .bedrock
        case .ollama: .ollama
        case .openAICompatible: .openAICompatible
        case .azureOpenAI: .azureOpenAI
        case .openAI: .openAI
        case .anthropic: .anthropic
        case .chatGPTPlan: .chatGPTPlan
        case .claudePlan: .claudePlan
        }
    }
}

struct CleanupProviderResult: Equatable {
    let text: String
    let inputTokens: Int?
    let outputTokens: Int?
    let modelID: String
}

/// One bounded chat turn sent through a cleanup provider's existing
/// credentials, endpoint validation, and timeout. Transcript cleanup and
/// filter drafting share this transport; each caller validates its own output.
struct ProviderChatMessage: Equatable, Sendable {
    enum Role: String, Sendable {
        case user
        case assistant
    }

    let role: Role
    let content: String
}

struct ProviderChatRequest: Equatable, Sendable {
    let systemPrompt: String
    let messages: [ProviderChatMessage]
    let maxOutputTokens: Int
    /// Raises, never lowers, the provider's configured timeout.
    var minimumTimeout: TimeInterval = 0
}

protocol CleanupChatCompleting {
    var providerID: CleanupProviderID { get }
    /// Returns the provider's raw reply text, unvalidated.
    func complete(_ request: ProviderChatRequest) async throws -> CleanupProviderResult
}

protocol TranscriptCleanupProviding {
    var providerID: CleanupProviderID { get }
    /// The longest one part may take, in seconds, second try included.
    var timeout: TimeInterval { get }
    func clean(
        transcript: String,
        systemPrompt: String,
        filter: CleanupFilterSnapshot
    ) async throws -> CleanupProviderResult
}

extension TranscriptCleanupProviding {
    /// For a provider without a timeout setting of its own.
    var timeout: TimeInterval { BedrockCleanupConfiguration.defaultTimeout }
}

enum CleanupProviderError: LocalizedError, Equatable {
    case missingCredential(String)
    /// The saved key belongs to `server`, not to the address in use.
    case keyForAnotherServer(server: String)
    case invalidConfiguration(String)

    var errorDescription: String? {
        switch self {
        case .missingCredential(let provider):
            "No \(provider) API key is stored."
        case .keyForAnotherServer(let server):
            "The saved key is only for \(CleanupProviderFactory.serverName(server)). Enter this server’s key in Settings › AI."
        case .invalidConfiguration(let message):
            message
        }
    }
}

struct BedrockCleanupProvider: TranscriptCleanupProviding, CleanupChatCompleting {
    let providerID: CleanupProviderID = .bedrock
    let service: BedrockCleanupService
    let apiKey: String
    let configuration: BedrockCleanupConfiguration
    var timeout: TimeInterval { configuration.timeout }

    func clean(
        transcript: String,
        systemPrompt: String,
        filter: CleanupFilterSnapshot
    ) async throws -> CleanupProviderResult {
        let response = try await service.clean(
            transcript: transcript,
            apiKey: apiKey,
            configuration: configuration,
            systemPrompt: systemPrompt,
            filter: filter
        )
        return CleanupProviderResult(
            text: response.text,
            inputTokens: response.inputTokens,
            outputTokens: response.outputTokens,
            modelID: configuration.modelID
        )
    }

    func complete(_ request: ProviderChatRequest) async throws -> CleanupProviderResult {
        let response = try await service.complete(request, apiKey: apiKey, configuration: configuration)
        return CleanupProviderResult(
            text: response.text,
            inputTokens: response.inputTokens,
            outputTokens: response.outputTokens,
            modelID: configuration.modelID
        )
    }
}

enum CleanupProviderFactory {
    /// What the factory reads besides preferences. Production loads keys from
    /// Keychain and uses each service's own session; tests substitute
    /// synthetic keys and a fixture session so no real key or network is used.
    struct Environment {
        var loadBedrockKey: () throws -> String?
        var loadCleanupKey: (CleanupCredentialAccount) throws -> SavedCleanupKey?
        var session: URLSession?
        var bedrockService: BedrockCleanupService
        var chatGPTPlan: ChatGPTPlanAccount = .shared

        static let keychain = saved(in: .system)

        static func saved(in keychain: CleanupKeychain) -> Environment {
            Environment(
                loadBedrockKey: { try BedrockCredentialStore.loadAPIKey() },
                loadCleanupKey: { try CleanupCredentialStore.loadAPIKey(for: $0, in: keychain) },
                session: nil,
                bedrockService: .shared,
                chatGPTPlan: .shared
            )
        }
    }

    static func makeSelected(environment: Environment = .keychain) throws -> any TranscriptCleanupProviding {
        try make(selectedProviderID(), environment: environment)
    }

    /// The same selected provider and stored credential, for bounded requests
    /// that are not transcript cleanup. There is no fallback to another provider.
    static func makeSelectedChat(environment: Environment = .keychain) throws -> any CleanupChatCompleting {
        try make(selectedProviderID(), environment: environment)
    }

    static func selectedProviderID() -> CleanupProviderID {
        CleanupProviderID(rawValue: AppPreferences.shared.cleanupProviderID) ?? .bedrock
    }

    /// Where a request to the selected provider goes, without loading a key.
    static func selectedDestination() -> CleanupProviderDestination {
        let prefs = AppPreferences.shared
        let providerID = selectedProviderID()
        switch providerID {
        case .bedrock:
            return CleanupProviderDestination(providerID: providerID, model: prefs.bedrockModelID, isOnThisMac: false)
        case .ollama:
            return CleanupProviderDestination(
                providerID: providerID,
                model: prefs.ollamaModelID,
                isOnThisMac: OpenAIChatCleanupService.isLocalBaseURL(prefs.ollamaBaseURL),
                server: prefs.ollamaBaseURL
            )
        case .openAICompatible:
            return CleanupProviderDestination(
                providerID: providerID,
                model: prefs.openAICompatibleModelID,
                isOnThisMac: OpenAIChatCleanupService.isLocalBaseURL(prefs.openAICompatibleBaseURL),
                server: prefs.openAICompatibleBaseURL
            )
        case .azureOpenAI:
            return CleanupProviderDestination(providerID: providerID, model: prefs.azureOpenAIDeployment, isOnThisMac: false)
        case .openAI:
            return CleanupProviderDestination(providerID: providerID, model: prefs.openAIModelID, isOnThisMac: false)
        case .anthropic:
            return CleanupProviderDestination(providerID: providerID, model: prefs.anthropicModelID, isOnThisMac: false)
        case .chatGPTPlan:
            return CleanupProviderDestination(providerID: providerID, model: prefs.chatGPTPlanModelID, isOnThisMac: false)
        case .claudePlan:
            return CleanupProviderDestination(providerID: providerID, model: prefs.claudePlanModelID, isOnThisMac: false)
        }
    }

    /// Builds one provider from the current preferences and its own key.
    /// Save & Test passes an environment that offers the key being tested.
    static func make(
        _ providerID: CleanupProviderID,
        environment: Environment = .keychain
    ) throws -> any TranscriptCleanupProviding & CleanupChatCompleting {
        let prefs = AppPreferences.shared

        switch providerID {
        case .bedrock:
            guard let apiKey = try environment.loadBedrockKey(), !apiKey.isEmpty else {
                throw CleanupProviderError.missingCredential("Bedrock")
            }
            return BedrockCleanupProvider(
                service: environment.bedrockService,
                apiKey: apiKey,
                configuration: BedrockCleanupConfiguration(
                    region: prefs.bedrockRegion,
                    modelID: prefs.bedrockModelID,
                    timeout: prefs.bedrockTimeoutSeconds
                )
            )
        case .ollama:
            return OpenAIChatCleanupService(
                providerID: .ollama,
                baseURL: prefs.ollamaBaseURL,
                modelID: prefs.ollamaModelID,
                apiKey: nil,
                timeout: prefs.ollamaTimeoutSeconds,
                session: environment.session
            )
        case .openAICompatible:
            // Read once, so the address checked against the key is the one
            // the key goes to even while Settings changes it.
            let baseURL = prefs.openAICompatibleBaseURL
            // A server on this Mac may need no key, so there another server's
            // key is left out instead of refused.
            let apiKey: String?
            do {
                apiKey = try requiredKey(.openAICompatible, sentTo: baseURL, environment: environment)
            } catch let error as CleanupProviderError {
                guard OpenAIChatCleanupService.isLocalBaseURL(baseURL) else { throw error }
                apiKey = nil
            }
            return OpenAIChatCleanupService(
                providerID: .openAICompatible,
                baseURL: baseURL,
                modelID: prefs.openAICompatibleModelID,
                apiKey: apiKey,
                timeout: prefs.openAICompatibleTimeoutSeconds,
                session: environment.session
            )
        case .azureOpenAI:
            let endpoint = prefs.azureOpenAIEndpoint
            return OpenAIChatCleanupService(
                providerID: .azureOpenAI,
                baseURL: endpoint,
                modelID: prefs.azureOpenAIDeployment,
                apiKey: try requiredKey(.azureOpenAI, sentTo: endpoint, environment: environment),
                timeout: prefs.azureOpenAITimeoutSeconds,
                usesReasoningParameters: prefs.azureOpenAIReasoningDeployment,
                session: environment.session
            )
        case .openAI:
            return OpenAIChatCleanupService(
                providerID: .openAI,
                baseURL: OpenAIChatCleanupService.openAIBaseURL,
                modelID: prefs.openAIModelID,
                apiKey: try requiredKey(.openAI, environment: environment),
                timeout: prefs.openAITimeoutSeconds,
                reasoningEffort: OpenAIReasoningEffort(rawValue: prefs.openAIReasoningEffort) ?? .none,
                session: environment.session
            )
        case .anthropic:
            return AnthropicCleanupService(
                modelID: prefs.anthropicModelID,
                apiKey: try requiredKey(.anthropic, environment: environment),
                timeout: prefs.anthropicTimeoutSeconds,
                session: environment.session
            )
        case .chatGPTPlan:
            guard environment.chatGPTPlan.isSignedIn else { throw ChatGPTPlanError.notSignedIn }
            return ChatGPTPlanCleanupService(
                modelID: prefs.chatGPTPlanModelID,
                timeout: prefs.chatGPTPlanTimeoutSeconds,
                reasoningEffort: OpenAIReasoningEffort(rawValue: prefs.chatGPTPlanReasoningEffort) ?? .none,
                account: environment.chatGPTPlan,
                session: environment.session
            )
        case .claudePlan:
            return AnthropicCleanupService(
                providerID: .claudePlan,
                modelID: prefs.claudePlanModelID,
                apiKey: try requiredKey(.claudePlan, environment: environment),
                timeout: prefs.claudePlanTimeoutSeconds,
                session: environment.session
            )
        }
    }

    /// `baseURL` is the address the person typed, for a provider that has one.
    private static func requiredKey(
        _ providerID: CleanupProviderID,
        sentTo baseURL: String? = nil,
        environment: Environment
    ) throws -> String {
        guard let account = providerID.credentialAccount,
              let key = try environment.loadCleanupKey(account) else {
            throw CleanupProviderError.missingCredential(providerID.displayName)
        }
        let apiKey = key.value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else { throw CleanupProviderError.missingCredential(providerID.displayName) }
        if let baseURL {
            // Throws for an address cleanup refuses, before any key is used.
            let server = try OpenAIChatCleanupService.server(providerID: providerID, baseURL: baseURL)
            guard key.server == server else {
                throw CleanupProviderError.keyForAnotherServer(server: key.server ?? SavedCleanupKey.unknownServer)
            }
        }
        return apiKey
    }

    /// The server the account's saved address points at now; nil for a
    /// provider with a fixed address and for an address cleanup refuses.
    static func server(for account: CleanupCredentialAccount) -> String? {
        switch account {
        case .openAICompatible:
            try? OpenAIChatCleanupService.server(providerID: .openAICompatible, baseURL: AppPreferences.shared.openAICompatibleBaseURL)
        case .azureOpenAI:
            try? OpenAIChatCleanupService.server(providerID: .azureOpenAI, baseURL: AppPreferences.shared.azureOpenAIEndpoint)
        case .openAI, .anthropic, .claudePlan:
            nil
        }
    }

    /// How a key's server reads in Settings: its host, and its port if given.
    static func serverName(_ server: String) -> String {
        guard let url = URL(string: server), let host = url.host else { return "another server" }
        return url.port.map { "\(host):\($0)" } ?? host
    }
}

struct CleanupProviderDestination: Equatable {
    let providerID: CleanupProviderID
    let model: String
    let isOnThisMac: Bool
    /// The address the person typed for a provider that has one (Ollama and
    /// OpenAI-compatible); nil for the others.
    var server: String? = nil

    var summary: String {
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = providerID == .ollama ? "Ollama" : providerID.displayName
        return model.isEmpty ? name : "\(name) · \(model)"
    }
}
