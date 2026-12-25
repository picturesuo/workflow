import Foundation

struct BedrockCleanupConfiguration: Equatable {
    static let defaultRegion = "us-east-1"
    static let defaultModelID = "us.amazon.nova-micro-v1:0"
    static let defaultTimeout: TimeInterval = 3.0

    let region: String
    let modelID: String
    let timeout: TimeInterval

    init(
        region: String = defaultRegion,
        modelID: String = defaultModelID,
        timeout: TimeInterval = defaultTimeout
    ) {
        self.region = region
        self.modelID = modelID
        self.timeout = timeout
    }
}

enum BedrockCleanupError: LocalizedError, Equatable {
    case invalidConfiguration
    case invalidResponse
    case requestFailed(statusCode: Int, message: String)
    case emptyResponse
    case incompleteResponse
    case unsafeRewrite

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            "Bedrock region or model ID is invalid."
        case .invalidResponse:
            "Bedrock returned an invalid response."
        case .requestFailed(let statusCode, let message):
            "Bedrock request failed (HTTP \(statusCode)): \(message)"
        case .emptyResponse:
            "Bedrock returned no cleaned transcript."
        case .incompleteResponse:
            "Bedrock stopped before finishing the cleaned transcript."
        case .unsafeRewrite:
            "Bedrock changed the transcript too aggressively."
        }
    }
}

struct BedrockCleanupService: CleanupJSONRequesting {
    static let incompleteStopReasons: Set<String> = ["max_tokens", "guardrail_intervened", "content_filtered"]

    let providerID: CleanupProviderID = .bedrock
    let apiKey: String
    let configuration: BedrockCleanupConfiguration
    var session: URLSession = .cleanup
    var modelID: String { configuration.modelID }
    var timeout: TimeInterval { configuration.timeout }

    /// Where a cleanup request for `configuration` goes; nil for a region or
    /// model ID cleanup refuses.
    static func converseURL(_ configuration: BedrockCleanupConfiguration) -> URL? {
        let region = configuration.region.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelID = configuration.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let validRegionCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        guard !region.isEmpty,
              region.rangeOfCharacter(from: validRegionCharacters.inverted) == nil,
              !modelID.isEmpty,
              let encodedModelID = modelID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
        else { return nil }
        return URL(string: "https://bedrock-runtime.\(region).amazonaws.com/model/\(encodedModelID)/converse")
    }

    func request(for chat: ProviderChatRequest) throws -> URLRequest {
        let token = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, let url = Self.converseURL(configuration) else {
            throw BedrockCleanupError.invalidConfiguration
        }
        return post(chat, to: url, headers: ["Authorization": "Bearer \(token)"], body: try JSONEncoder().encode(
            ConverseRequest(
                system: [.init(text: chat.systemPrompt)],
                messages: chat.messages.map {
                    .init(role: $0.role.rawValue, content: [.init(text: $0.content)])
                },
                inferenceConfig: .init(maxTokens: chat.maxOutputTokens, temperature: 0)
            )
        ))
    }

    func read(_ body: Data) -> CleanupReply? {
        guard let decoded = try? JSONDecoder().decode(ConverseResponse.self, from: body) else { return nil }
        return CleanupReply(
            result: CleanupProviderResult(
                // A reply with no text is refused as empty, after its tokens are counted.
                text: decoded.output.message.content.first?.text ?? "",
                inputTokens: decoded.usage?.inputTokens,
                outputTokens: decoded.usage?.outputTokens,
                modelID: modelID
            ),
            isComplete: !Self.incompleteStopReasons.contains(decoded.stopReason ?? "")
        )
    }

    func failureMessage(statusCode: Int, body: Data) -> String {
        (try? JSONDecoder().decode(ServiceErrorResponse.self, from: body))?.message.map(ProviderErrorText.redacted)
            ?? HTTPURLResponse.localizedString(forStatusCode: statusCode)
    }

    /// Bedrock's failures name Bedrock in Settings.
    func error(for failure: OpenAIChatCleanupError) -> Error {
        switch failure {
        case .invalidConfiguration: BedrockCleanupError.invalidConfiguration
        case .requestFailed(let statusCode, let message):
            BedrockCleanupError.requestFailed(statusCode: statusCode, message: message)
        case .invalidResponse, .refused: BedrockCleanupError.invalidResponse
        case .emptyResponse: BedrockCleanupError.emptyResponse
        case .incompleteResponse: BedrockCleanupError.incompleteResponse
        case .unsafeRewrite: BedrockCleanupError.unsafeRewrite
        }
    }
}

private struct ConverseRequest: Encodable {
    struct Content: Encodable {
        let text: String
    }

    struct Message: Encodable {
        let role: String
        let content: [Content]
    }

    struct InferenceConfiguration: Encodable {
        let maxTokens: Int
        let temperature: Double
    }

    let system: [Content]
    let messages: [Message]
    let inferenceConfig: InferenceConfiguration
}

private struct ConverseResponse: Decodable {
    struct Output: Decodable {
        let message: Message
    }

    struct Message: Decodable {
        let content: [Content]
    }

    struct Content: Decodable {
        let text: String?
    }

    struct Usage: Decodable {
        let inputTokens: Int?
        let outputTokens: Int?
    }

    let output: Output
    let stopReason: String?
    let usage: Usage?
}

/// Bedrock service errors send `message`; errors from AWS's front door, such
/// as a rejected key, send `Message`.
private struct ServiceErrorResponse: Decodable {
    let message: String?

    private enum CodingKeys: String, CodingKey {
        case message
        case capitalizedMessage = "Message"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        message = try container.decodeIfPresent(String.self, forKey: .message)
            ?? container.decodeIfPresent(String.self, forKey: .capitalizedMessage)
    }
}
