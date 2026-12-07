import Foundation

struct BedrockCleanupConfiguration: Equatable {
    static let defaultRegion = "us-east-1"
    static let legacyOnDemandModelID = "amazon.nova-micro-v1:0"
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

struct BedrockCleanupResponse: Equatable {
    let text: String
    let inputTokens: Int?
    let outputTokens: Int?
}

final class BedrockCleanupService {
    static let shared = BedrockCleanupService()

    static let systemPrompt = CleanupPromptBuilder.baseSystemPrompt

    /// Also carries the connection CleanupConnectionWarmer opens.
    let session: URLSession

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.waitsForConnectivity = false
            configuration.httpMaximumConnectionsPerHost = 2
            self.session = URLSession(configuration: configuration)
        }
    }

    func clean(
        transcript: String,
        apiKey: String,
        configuration: BedrockCleanupConfiguration,
        systemPrompt: String = BedrockCleanupService.systemPrompt,
        filter: CleanupFilterSnapshot = .builtIn(.everyday)
    ) async throws -> BedrockCleanupResponse {
        let cleanupMode = filter.mode
        let raw = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            return BedrockCleanupResponse(text: "", inputTokens: 0, outputTokens: 0)
        }

        let (response, stopReason) = try await send(
            ProviderChatRequest(
                systemPrompt: systemPrompt,
                messages: [ProviderChatMessage(role: .user, content: CleanupPromptBuilder.userMessage(transcript: raw))],
                maxOutputTokens: CleanupTokenBudget.outputTokenLimit(for: raw, mode: cleanupMode)
            ),
            apiKey: apiKey,
            configuration: configuration
        )
        // A reply cut off at the token limit or by a content filter reads as
        // a valid but shorter rewrite and would drop the end of the dictation.
        guard !Self.incompleteStopReasons.contains(stopReason ?? "") else {
            throw BedrockCleanupError.incompleteResponse
        }

        let cleaned: String
        do {
            cleaned = try CleanupGuard.postprocess(
                response.text,
                source: raw,
                mode: cleanupMode,
                allowsNumberFormatting: filter.allowsNumberFormatting
            )
        } catch CleanupGuardError.emptyResponse {
            throw BedrockCleanupError.emptyResponse
        } catch CleanupGuardError.unsafeRewrite {
            throw BedrockCleanupError.unsafeRewrite
        }
        if cleaned.isEmpty {
            return BedrockCleanupResponse(
                text: "",
                inputTokens: response.inputTokens,
                outputTokens: response.outputTokens
            )
        }

        return BedrockCleanupResponse(
            text: cleaned,
            inputTokens: response.inputTokens,
            outputTokens: response.outputTokens
        )
    }

    static let incompleteStopReasons: Set<String> = ["max_tokens", "guardrail_intervened", "content_filtered"]

    /// Sends one Converse request and returns the raw reply text, unvalidated.
    func complete(
        _ chat: ProviderChatRequest,
        apiKey: String,
        configuration: BedrockCleanupConfiguration
    ) async throws -> BedrockCleanupResponse {
        try await send(chat, apiKey: apiKey, configuration: configuration).response
    }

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

    private func send(
        _ chat: ProviderChatRequest,
        apiKey: String,
        configuration: BedrockCleanupConfiguration
    ) async throws -> (response: BedrockCleanupResponse, stopReason: String?) {
        let token = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, let url = Self.converseURL(configuration) else {
            throw BedrockCleanupError.invalidConfiguration
        }

        let body = ConverseRequest(
            system: [.init(text: chat.systemPrompt)],
            messages: chat.messages.map {
                .init(role: $0.role.rawValue, content: [.init(text: $0.content)])
            },
            inferenceConfig: .init(maxTokens: chat.maxOutputTokens, temperature: 0)
        )

        let timeout = max(configuration.timeout, chat.minimumTimeout)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = max(0.5, timeout)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(body)

        let session = session
        let preparedRequest = request
        CleanupConnectionWarmer.cancelWarmUp(before: preparedRequest.url)
        let result = try await CleanupDeadline.run(seconds: timeout) {
            let (data, response) = try await session.data(for: preparedRequest)
            return CleanupHTTPResponse(data: data, response: response)
        }
        guard let httpResponse = result.response as? HTTPURLResponse else {
            throw BedrockCleanupError.invalidResponse
        }

        guard (200..<300).contains(httpResponse.statusCode) else {
            let serviceError = try? JSONDecoder().decode(ServiceErrorResponse.self, from: result.data)
            let message = serviceError?.message.map(ProviderErrorText.redacted)
                ?? HTTPURLResponse.localizedString(forStatusCode: httpResponse.statusCode)
            throw BedrockCleanupError.requestFailed(statusCode: httpResponse.statusCode, message: message)
        }

        guard let decoded = try? JSONDecoder().decode(ConverseResponse.self, from: result.data),
              let text = decoded.output.message.content.first?.text else {
            throw BedrockCleanupError.invalidResponse
        }
        let response = BedrockCleanupResponse(
            text: text,
            inputTokens: decoded.usage?.inputTokens,
            outputTokens: decoded.usage?.outputTokens
        )
        return (response, decoded.stopReason)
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
