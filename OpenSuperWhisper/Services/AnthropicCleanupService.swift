import Foundation

/// Cleanup and bounded chat through Anthropic's Messages API with the user's
/// own Anthropic API key, either a pay-per-use key or one from the Console
/// organization a Claude plan's monthly API credits go to.
final class AnthropicCleanupService: CleanupJSONRequesting {
    static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    /// The current dated API version. It removes `temperature`, `top_p`, and
    /// `top_k`, which WorkFlow does not send.
    static let apiVersion = "2026-10-21"
    /// Anthropic's models overview lists Claude Haiku 5.5 as its fastest model.
    static let recommendedModelID = "claude-haiku-5-5"

    let providerID: CleanupProviderID
    let modelID: String
    let apiKey: String
    let timeout: TimeInterval
    let session: URLSession

    init(
        providerID: CleanupProviderID = .anthropic,
        modelID: String,
        apiKey: String,
        timeout: TimeInterval,
        session: URLSession = .cleanup
    ) {
        self.providerID = providerID
        self.modelID = modelID
        self.apiKey = apiKey
        self.timeout = timeout
        self.session = session
    }

    /// Stop reasons that mean the reply is the whole answer. `max_tokens`,
    /// `model_context_window_exceeded`, `pause_turn`, and `tool_use` all
    /// leave a reply that reads as a shorter rewrite.
    static let completeStopReasons: Set<String> = ["end_turn", "stop_sequence"]

    /// Claude Haiku 5.5 documents that extended thinking can be turned off; the
    /// other Claude 5 models reject `thinking.type=disabled` with HTTP 400, so
    /// the parameter is omitted for any other model and the provider's default
    /// thinking applies.
    static func disablesThinking(for model: String) -> Bool {
        model == recommendedModelID
    }

    /// Claude Haiku 5.5 starts new paragraphs, but only inside the text one
    /// request holds. On ten made-up long dictations it kept 17 breaks in parts
    /// of 900 characters and 4 in parts of 600, and Amazon Nova Micro cleaned
    /// fewer words at 900. Whether Haiku cleans as many at 900 is not settled.
    var partCharacterLimit: Int {
        model == Self.recommendedModelID ? 900 : TranscriptChunker.defaultCharacterLimit
    }

    /// On the same ten dictations, three tries each, Haiku 5.5's parts sent
    /// while talking pasted sooner than today's parts of 900 on 23 of 30 at
    /// 1200 characters, and on 16 of 30 at 900, which also left 5 corrections
    /// in. Today's parts of 1200 sent at the release were slower than 900.
    var earlyPartCharacterLimit: Int {
        model == Self.recommendedModelID ? 1200 : partCharacterLimit
    }

    func request(for chat: ProviderChatRequest) throws -> URLRequest {
        guard !model.isEmpty else {
            throw OpenAIChatCleanupError.invalidConfiguration("Enter a model name first.")
        }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw CleanupProviderError.missingCredential(providerID.displayName)
        }
        let headers = ["x-api-key": key, "anthropic-version": Self.apiVersion]
        return post(chat, to: Self.endpoint, headers: headers, body: try JSONEncoder().encode(
            MessagesRequest(
                model: model,
                maxTokens: chat.maxOutputTokens,
                system: chat.systemPrompt,
                messages: chat.messages.map { .init(role: $0.role.rawValue, content: $0.content) },
                thinking: Self.disablesThinking(for: model) ? .init(type: "disabled") : nil
            )
        ))
    }

    func read(_ body: Data) throws -> CleanupReply? {
        guard let decoded = try? JSONDecoder().decode(MessagesResponse.self, from: body) else { return nil }
        if decoded.stopReason == "refusal" {
            throw OpenAIChatCleanupError.refused
        }
        // A reply can hold several text blocks, plus thinking blocks that are
        // not part of the answer.
        let text = decoded.content
            .filter { $0.type == "text" }
            .compactMap(\.text)
            .joined()
        let usage = decoded.usage
        let inputTokens = usage.flatMap { usage -> Int? in
            guard let input = usage.inputTokens else { return nil }
            return input + (usage.cacheCreationInputTokens ?? 0) + (usage.cacheReadInputTokens ?? 0)
        }
        return CleanupReply(
            result: CleanupProviderResult(
                text: text,
                inputTokens: inputTokens,
                outputTokens: usage?.outputTokens,
                modelID: model
            ),
            isComplete: Self.completeStopReasons.contains(decoded.stopReason ?? "")
        )
    }
}

private struct MessagesRequest: Encodable {
    struct Message: Encodable {
        let role: String
        let content: String
    }

    struct Thinking: Encodable {
        let type: String
    }

    let model: String
    let maxTokens: Int
    let system: String
    let messages: [Message]
    let thinking: Thinking?

    enum CodingKeys: String, CodingKey {
        case model, system, messages, thinking
        case maxTokens = "max_tokens"
    }
}

private struct MessagesResponse: Decodable {
    struct Content: Decodable {
        let type: String
        let text: String?
    }

    struct Usage: Decodable {
        let inputTokens: Int?
        let outputTokens: Int?
        let cacheCreationInputTokens: Int?
        let cacheReadInputTokens: Int?

        enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
            case cacheCreationInputTokens = "cache_creation_input_tokens"
            case cacheReadInputTokens = "cache_read_input_tokens"
        }
    }

    let content: [Content]
    let stopReason: String?
    let usage: Usage?

    enum CodingKeys: String, CodingKey {
        case content, usage
        case stopReason = "stop_reason"
    }
}
