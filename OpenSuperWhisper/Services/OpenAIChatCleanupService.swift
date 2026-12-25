import Foundation

enum OpenAIChatCleanupError: LocalizedError, Equatable {
    case invalidConfiguration(String)
    case invalidResponse
    case requestFailed(statusCode: Int, message: String)
    case emptyResponse
    case incompleteResponse
    case unsafeRewrite
    case refused

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message): message
        case .invalidResponse: "The cleanup provider returned an invalid response."
        case .requestFailed(let statusCode, let message): "Cleanup request failed (HTTP \(statusCode)): \(message)"
        case .emptyResponse: "The cleanup provider returned no transcript."
        case .incompleteResponse: "The cleanup provider stopped before finishing the transcript."
        case .unsafeRewrite: "The cleanup provider changed the transcript too aggressively."
        case .refused: "The cleanup provider declined to rewrite this text."
        }
    }
}

/// The `reasoning_effort` WorkFlow sends to OpenAI. Reasoning models think by
/// default, which costs time and tokens a short rewrite doesn't need; older
/// non-reasoning models reject the parameter, so it can be left out.
enum OpenAIReasoningEffort: String, CaseIterable, Identifiable {
    case none
    case minimal
    case low
    case notSent = "not_sent"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .none: "None (fastest)"
        case .minimal: "Minimal"
        case .low: "Low"
        case .notSent: "Don’t send (older models)"
        }
    }

    /// Whether the model may spend completion tokens on reasoning.
    var reasons: Bool { self == .minimal || self == .low }
}

final class OpenAIChatCleanupService: CleanupJSONRequesting {
    let providerID: CleanupProviderID
    let baseURL: String
    let modelID: String
    let apiKey: String?
    let timeout: TimeInterval
    /// Azure reasoning deployments (o-series, gpt-5 family) reject
    /// `temperature`; they get a low reasoning effort and extra completion
    /// headroom because reasoning tokens count against the completion limit.
    let usesReasoningParameters: Bool
    /// Direct OpenAI only.
    let reasoningEffort: OpenAIReasoningEffort
    let session: URLSession

    static let reasoningTokenHeadroom = 1_024
    /// How long Ollama keeps the model loaded after a cleanup. Its default
    /// is 5 minutes, so a dictation after a longer pause waited for the
    /// model to load again. A request's keep_alive also overrides the
    /// server's OLLAMA_KEEP_ALIVE.
    static let ollamaKeepAlive = "30m"
    static let openAIBaseURL = "https://api.openai.com/v1"
    /// OpenAI's models page lists GPT-6 Luna for cost-sensitive, high-volume
    /// work, with Chat Completions support and a `none` reasoning effort.
    static let recommendedOpenAIModelID = "gpt-6-luna"

    init(
        providerID: CleanupProviderID,
        baseURL: String,
        modelID: String,
        apiKey: String?,
        timeout: TimeInterval,
        usesReasoningParameters: Bool = false,
        reasoningEffort: OpenAIReasoningEffort = .notSent,
        session: URLSession = .cleanup
    ) {
        self.providerID = providerID
        self.baseURL = baseURL
        self.modelID = modelID
        self.apiKey = apiKey
        self.timeout = timeout
        self.usesReasoningParameters = usesReasoningParameters
        self.reasoningEffort = reasoningEffort
        self.session = session
    }

    static func isLocalBaseURL(_ value: String) -> Bool {
        guard let components = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme?.lowercased() == "http",
              let rawHost = components.host?.lowercased() else { return false }
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return ["localhost", "127.0.0.1", "::1"].contains(host)
    }

    /// Whether a request without a key is refused before anything is sent.
    private var requiresKey: Bool { providerID == .azureOpenAI || providerID == .openAI }

    /// OpenAI and Azure report `finish_reason`; Ollama reports `done_reason`.
    static let incompleteStopReasons: Set<String> = ["length", "content_filter"]

    func request(for chat: ProviderChatRequest) throws -> URLRequest {
        guard !model.isEmpty else {
            throw OpenAIChatCleanupError.invalidConfiguration(
                providerID == .azureOpenAI ? "Enter a deployment name first." : "Enter a model name first."
            )
        }
        let endpoint = try Self.endpointURL(providerID: providerID, baseURL: baseURL)
        let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty || !requiresKey else {
            throw CleanupProviderError.missingCredential(providerID.displayName)
        }
        let authorization = providerID == .azureOpenAI ? ["api-key": key] : ["Authorization": "Bearer \(key)"]
        return post(chat, to: endpoint, headers: key.isEmpty ? [:] : authorization, body: try body(for: chat))
    }

    private func body(for chat: ProviderChatRequest) throws -> Data {
        let messages = [ChatMessage(role: "system", content: chat.systemPrompt)]
            + chat.messages.map { ChatMessage(role: $0.role.rawValue, content: $0.content) }
        let maxTokens = chat.maxOutputTokens
        if providerID == .ollama {
            return try JSONEncoder().encode(
                OllamaRequest(
                    model: model,
                    messages: messages,
                    stream: false,
                    keepAlive: Self.ollamaKeepAlive,
                    options: .init(temperature: 0, numPredict: maxTokens)
                )
            )
        }
        var request = ChatCompletionsRequest(model: model, messages: messages)
        switch providerID {
        case .azureOpenAI:
            // The v1 API takes the deployment name as `model`. `max_tokens` is
            // deprecated there and rejected by reasoning models.
            request.temperature = usesReasoningParameters ? nil : 0
            request.maxCompletionTokens = usesReasoningParameters ? maxTokens + Self.reasoningTokenHeadroom : maxTokens
            request.reasoningEffort = usesReasoningParameters ? "low" : nil
        case .openAI:
            // Chat Completions: `max_tokens` is deprecated in favor of
            // `max_completion_tokens`, which also bounds reasoning tokens.
            request.temperature = reasoningEffort == .notSent ? 0 : nil
            request.maxCompletionTokens = reasoningEffort.reasons ? maxTokens + Self.reasoningTokenHeadroom : maxTokens
            request.reasoningEffort = reasoningEffort == .notSent ? nil : reasoningEffort.rawValue
        default:
            request.temperature = 0
            request.maxTokens = maxTokens
        }
        return try JSONEncoder().encode(request)
    }

    func read(_ body: Data) throws -> CleanupReply? {
        if providerID == .ollama {
            guard let decoded = try? JSONDecoder().decode(OllamaResponse.self, from: body) else { return nil }
            return reply(decoded.message.content, decoded.promptEvalCount, decoded.evalCount, stopReason: decoded.doneReason)
        }
        guard let decoded = try? JSONDecoder().decode(OpenAIResponse.self, from: body),
              let choice = decoded.choices.first else { return nil }
        // `content` is null when the model refuses; the refusal text itself
        // is not shown, since it can quote the transcript.
        if let refusal = choice.message.refusal, !refusal.isEmpty, (choice.message.content ?? "").isEmpty {
            throw OpenAIChatCleanupError.refused
        }
        return reply(
            choice.message.content, decoded.usage?.promptTokens, decoded.usage?.completionTokens,
            stopReason: choice.finishReason
        )
    }

    private func reply(_ text: String?, _ inputTokens: Int?, _ outputTokens: Int?, stopReason: String?) -> CleanupReply {
        CleanupReply(
            result: CleanupProviderResult(text: text ?? "", inputTokens: inputTokens, outputTokens: outputTokens, modelID: model),
            isComplete: !Self.incompleteStopReasons.contains(stopReason ?? "")
        )
    }

    /// Where `providerID`'s requests go for the saved `baseURL`; throws for
    /// an address cleanup refuses.
    static func endpointURL(providerID: CleanupProviderID, baseURL: String) throws -> URL {
        if providerID == .azureOpenAI {
            return try Self.azureChatCompletionsURL(endpoint: baseURL)
        }
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              components.host != nil,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            throw OpenAIChatCleanupError.invalidConfiguration("Enter a valid cleanup server URL.")
        }

        if scheme != "https" && !(scheme == "http" && isLocalBaseURL(trimmed)) {
            throw OpenAIChatCleanupError.invalidConfiguration("Remote cleanup servers must use HTTPS. Plain HTTP is allowed only on this Mac.")
        }

        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        let suffix = providerID == .ollama ? "/api/chat" : "/chat/completions"
        if !path.hasSuffix(suffix) { path += suffix }
        components.path = path
        guard let url = components.url else {
            throw OpenAIChatCleanupError.invalidConfiguration("Enter a valid cleanup server URL.")
        }
        return url
    }

    /// The scheme, host and port `providerID`'s requests go to, which is what
    /// a saved key belongs to: a changed path is still the same server.
    static func server(providerID: CleanupProviderID, baseURL: String) throws -> String {
        server(of: try endpointURL(providerID: providerID, baseURL: baseURL))
    }

    fileprivate static func server(of url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? ""
        let host = url.host(percentEncoded: true)?.lowercased() ?? ""
        let port = url.port == (scheme == "https" ? 443 : 80) ? nil : url.port
        return "\(scheme)://\(host)" + (port.map { ":\($0)" } ?? "")
    }
}

extension OpenAIChatCleanupService {
    static let azureEndpointHelp = "Enter your Azure resource endpoint, for example https://YOUR-RESOURCE.openai.azure.com."

    /// Builds the Azure OpenAI v1 chat completions URL from a resource
    /// endpoint. The v1 API needs no dated `api-version`, so dated deployment
    /// URLs and query strings are rejected rather than silently rewritten.
    static func azureChatCompletionsURL(endpoint: String) throws -> URL {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              components.host?.isEmpty == false,
              components.user == nil,
              components.password == nil,
              components.fragment == nil else {
            throw OpenAIChatCleanupError.invalidConfiguration(azureEndpointHelp)
        }
        guard components.scheme?.lowercased() == "https" else {
            throw OpenAIChatCleanupError.invalidConfiguration("Azure OpenAI endpoints must use HTTPS.")
        }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        guard components.query == nil, !path.lowercased().contains("/deployments/") else {
            throw OpenAIChatCleanupError.invalidConfiguration(
                "Use the resource endpoint only. WorkFlow calls the Azure OpenAI v1 API, so no deployment path or api-version is needed."
            )
        }
        let lowered = path.lowercased()
        if lowered.hasSuffix("/openai/v1/chat/completions") {
            // Already a full v1 chat completions URL.
        } else if lowered.hasSuffix("/openai/v1") {
            path += "/chat/completions"
        } else if lowered.hasSuffix("/openai") {
            path += "/v1/chat/completions"
        } else if lowered.isEmpty {
            path = "/openai/v1/chat/completions"
        } else {
            throw OpenAIChatCleanupError.invalidConfiguration(azureEndpointHelp)
        }
        components.path = path
        guard let url = components.url else {
            throw OpenAIChatCleanupError.invalidConfiguration(azureEndpointHelp)
        }
        return url
    }
}

/// A redirect to another server carries the request's headers along, so this
/// removes each that can hold a key, whatever URLSession drops by itself.
final class KeyStaysWithItsServer: NSObject, URLSessionTaskDelegate {
    static let shared = KeyStaysWithItsServer()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        var request = request
        if request.leavesServer(of: task) {
            for header in ["Authorization", "api-key", "x-api-key"] { request.setValue(nil, forHTTPHeaderField: header) }
        }
        completionHandler(request)
    }
}

/// For a request whose body is the secret, which a 307 or 308 sends along: a
/// redirect to another server is refused, so the redirect itself is the answer.
final class BodyStaysWithItsServer: NSObject, URLSessionTaskDelegate {
    static let shared = BodyStaysWithItsServer()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.leavesServer(of: task) ? nil : request)
    }
}

private extension URLRequest {
    /// Whether this redirect of `task` goes to a server other than its first.
    func leavesServer(of task: URLSessionTask) -> Bool {
        guard let first = task.originalRequest?.url, let next = url else { return true }
        return OpenAIChatCleanupService.server(of: next) != OpenAIChatCleanupService.server(of: first)
    }
}

private struct ChatMessage: Encodable {
    let role: String
    let content: String
}

private struct ReplyMessage: Decodable {
    let content: String?
    let refusal: String?
}

private struct ChatCompletionsRequest: Encodable {
    let model: String
    let messages: [ChatMessage]
    var temperature: Double?
    var maxTokens: Int?
    var maxCompletionTokens: Int?
    var reasoningEffort: String?

    enum CodingKeys: String, CodingKey {
        case model, messages, temperature
        case maxTokens = "max_tokens"
        case maxCompletionTokens = "max_completion_tokens"
        case reasoningEffort = "reasoning_effort"
    }
}

private struct OllamaRequest: Encodable {
    struct Options: Encodable {
        let temperature: Double
        let numPredict: Int

        enum CodingKeys: String, CodingKey {
            case temperature
            case numPredict = "num_predict"
        }
    }
    let model: String
    let messages: [ChatMessage]
    let stream: Bool
    let keepAlive: String
    let options: Options

    enum CodingKeys: String, CodingKey {
        case model, messages, stream, options
        case keepAlive = "keep_alive"
    }
}

private struct OpenAIResponse: Decodable {
    struct Choice: Decodable {
        let message: ReplyMessage
        let finishReason: String?
        enum CodingKeys: String, CodingKey {
            case message
            case finishReason = "finish_reason"
        }
    }
    struct Usage: Decodable {
        let promptTokens: Int?
        let completionTokens: Int?
        enum CodingKeys: String, CodingKey {
            case promptTokens = "prompt_tokens"
            case completionTokens = "completion_tokens"
        }
    }
    let choices: [Choice]
    let usage: Usage?
}

private struct OllamaResponse: Decodable {
    let message: ReplyMessage
    let promptEvalCount: Int?
    let evalCount: Int?
    let doneReason: String?
    enum CodingKeys: String, CodingKey {
        case message
        case promptEvalCount = "prompt_eval_count"
        case evalCount = "eval_count"
        case doneReason = "done_reason"
    }
}
