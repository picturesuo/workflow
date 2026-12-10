import Foundation

/// A model the signed-in ChatGPT account may use through its plan, as
/// `GET /v1/models` lists it.
struct ChatGPTPlanModel: Decodable, Equatable, Identifiable {
    let slug: String
    let displayName: String?
    let visibility: String?

    var id: String { slug }
    var title: String { displayName.flatMap { $0.isEmpty ? nil : $0 } ?? slug }

    enum CodingKeys: String, CodingKey {
        case slug
        case displayName = "display_name"
        case visibility
    }
}

/// Cleanup and bounded chat paid from the person's ChatGPT plan, through
/// the Responses API with the restrictions OpenAI documents for plan
/// usage: `store` false, a streamed reply, instructions in `instructions`,
/// history resent in `input`, and none of the fields plan usage rejects
/// (`max_output_tokens`, `temperature`, `metadata`, `user` and the rest).
final class ChatGPTPlanCleanupService: TranscriptCleanupProviding, CleanupChatCompleting {
    static let sharedSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: configuration)
    }()

    let providerID: CleanupProviderID = .chatGPTPlan
    let modelID: String
    let timeout: TimeInterval
    let reasoningEffort: OpenAIReasoningEffort
    private let account: ChatGPTPlanAccount
    private let session: URLSession
    private let now: () -> Date

    init(
        modelID: String,
        timeout: TimeInterval,
        reasoningEffort: OpenAIReasoningEffort,
        account: ChatGPTPlanAccount,
        session: URLSession? = nil
    ) {
        self.modelID = modelID
        self.timeout = timeout
        self.reasoningEffort = reasoningEffort
        self.account = account
        self.session = session ?? Self.sharedSession
        self.now = { account.currentDate }
    }

    func clean(
        transcript: String,
        systemPrompt: String,
        filter: CleanupFilterSnapshot = .builtIn(.everyday)
    ) async throws -> CleanupProviderResult {
        let raw = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            return CleanupProviderResult(text: "", inputTokens: 0, outputTokens: 0, modelID: modelID)
        }
        let result = try await complete(
            ProviderChatRequest(
                systemPrompt: systemPrompt,
                messages: [ProviderChatMessage(role: .user, content: CleanupPromptBuilder.userMessage(transcript: raw))],
                maxOutputTokens: CleanupTokenBudget.outputTokenLimit(for: raw, mode: filter.mode)
            )
        )
        do {
            let cleaned = try CleanupGuard.postprocess(
                result.text,
                source: raw,
                mode: filter.mode,
                allowsNumberFormatting: filter.allowsNumberFormatting
            )
            return CleanupProviderResult(
                text: cleaned,
                inputTokens: result.inputTokens,
                outputTokens: result.outputTokens,
                modelID: result.modelID
            )
        } catch CleanupGuardError.emptyResponse {
            throw OpenAIChatCleanupError.emptyResponse
        } catch CleanupGuardError.unsafeRewrite {
            throw OpenAIChatCleanupError.unsafeRewrite
        }
    }

    /// Plan usage takes no output token limit, so `maxOutputTokens` is not
    /// sent; a reply OpenAI ends early arrives as `response.incomplete`
    /// and is refused, and cleanup's guard checks the length of the rest.
    func complete(_ chat: ProviderChatRequest) async throws -> CleanupProviderResult {
        let model = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else {
            throw OpenAIChatCleanupError.invalidConfiguration("Choose a ChatGPT model in Settings › AI.")
        }
        if account.attention.isPaused(now: now()) {
            throw ChatGPTPlanError.usageLimitReached
        }
        do {
            let result = try await sendRetryingRefusedToken(chat, model: model)
            if account.attention.current != nil { account.attention.set(nil) }
            return result
        } catch let error as ChatGPTPlanError {
            switch error {
            case .usageLimitReached: account.attention.set(.usageLimitReached(since: now()))
            case .notEligible: account.attention.set(.notEligible)
            default: break
            }
            throw error
        }
    }

    /// A refused access token gets one refresh and one retry; a refresh
    /// that fails for good, or a second refusal, signs out.
    private func sendRetryingRefusedToken(_ chat: ProviderChatRequest, model: String) async throws -> CleanupProviderResult {
        let token = try await account.validAccessToken()
        do {
            return try await send(chat, model: model, token: token)
        } catch ChatGPTPlanError.signInAgain {
            let refreshed = try await account.refreshAfterRejection(of: token)
            do {
                return try await send(chat, model: model, token: refreshed)
            } catch ChatGPTPlanError.signInAgain {
                try? account.signOutLocally(needsSignIn: true)
                throw ChatGPTPlanError.signInAgain
            }
        }
    }

    static func requestBody(_ chat: ProviderChatRequest, model: String, reasoningEffort: OpenAIReasoningEffort) throws -> Data {
        try JSONEncoder().encode(
            ResponsesRequest(
                model: model,
                instructions: chat.systemPrompt,
                input: chat.messages.map { .init(role: $0.role.rawValue, content: $0.content) },
                stream: true,
                store: false,
                reasoning: reasoningEffort == .notSent ? nil : .init(effort: reasoningEffort.rawValue)
            )
        )
    }

    private func send(_ chat: ProviderChatRequest, model: String, token: String) async throws -> CleanupProviderResult {
        let timeout = max(timeout, chat.minimumTimeout)
        var request = URLRequest(url: ChatGPTPlan.responsesURL)
        request.httpMethod = "POST"
        request.timeoutInterval = max(0.5, timeout)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try Self.requestBody(chat, model: model, reasoningEffort: reasoningEffort)

        let session = session
        let preparedRequest = request
        CleanupConnectionWarmer.cancelWarmUp(before: preparedRequest.url)
        let reply = try await CleanupRetry.run(
            seconds: timeout,
            operation: { try await Self.stream(preparedRequest, session: session) },
            decide: { outcome in
                guard case .failure(let error) = outcome else { return .stop }
                return Self.isRetryable(error) ? .retry(serverWait: nil) : .stop
            }
        )
        return CleanupProviderResult(text: reply.text, inputTokens: reply.inputTokens, outputTokens: reply.outputTokens, modelID: model)
    }

    /// The stream reports a failed status as a mapped error, so the retry
    /// reads it there. A plan's own codes, such as a used-up allowance sent
    /// with 429, map to their own cases and are not retried.
    static func isRetryable(_ error: Error) -> Bool {
        switch error {
        case ChatGPTPlanError.temporarilyUnavailable:
            return true
        case ChatGPTPlanError.requestFailed(let statusCode, _):
            return CleanupRetry.isRetryable(statusCode: statusCode)
        default:
            return CleanupRetry.isTransient(error)
        }
    }

    struct StreamedReply: Sendable, Equatable {
        var text = ""
        var inputTokens: Int?
        var outputTokens: Int?
    }

    /// Reads the server-sent events of one streamed response. Only
    /// `response.completed` finishes it; a stream that ends without one is
    /// incomplete.
    static func stream(_ request: URLRequest, session: URLSession) async throws -> StreamedReply {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw OpenAIChatCleanupError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > 65_536 { break }
            }
            let error = ErrorFields(json: data)
            throw ChatGPTPlanError.map(statusCode: http.statusCode, code: error.code, param: error.param, message: error.message)
        }
        var reply = StreamedReply()
        var refused = false
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard payload != "[DONE]",
                  let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                  let type = object["type"] as? String else { continue }
            switch type {
            case "response.output_text.delta":
                reply.text += object["delta"] as? String ?? ""
            case "response.refusal.delta":
                refused = true
            case "response.completed":
                let usage = (object["response"] as? [String: Any])?["usage"] as? [String: Any]
                reply.inputTokens = (usage?["input_tokens"] as? NSNumber)?.intValue
                reply.outputTokens = (usage?["output_tokens"] as? NSNumber)?.intValue
                if refused && reply.text.isEmpty { throw OpenAIChatCleanupError.refused }
                return reply
            case "response.incomplete":
                throw OpenAIChatCleanupError.incompleteResponse
            case "response.failed":
                let failure = ((object["response"] as? [String: Any])?["error"] as? [String: Any]) ?? [:]
                throw ChatGPTPlanError.map(
                    statusCode: nil,
                    code: failure["code"] as? String,
                    param: failure["param"] as? String,
                    message: failure["message"] as? String
                )
            case "error":
                let failure = (object["error"] as? [String: Any]) ?? object
                throw ChatGPTPlanError.map(
                    statusCode: nil,
                    code: failure["code"] as? String,
                    param: failure["param"] as? String,
                    message: failure["message"] as? String
                )
            default:
                continue
            }
        }
        throw OpenAIChatCleanupError.incompleteResponse
    }

    /// The models this account may use, in OpenAI's order, without the
    /// ones it marks hidden.
    static func listModels(account: ChatGPTPlanAccount, session: URLSession? = nil) async throws -> [ChatGPTPlanModel] {
        let session = session ?? account.urlSession
        var token = try await account.validAccessToken()
        for attempt in 0..<2 {
            var request = URLRequest(url: ChatGPTPlan.modelsURL)
            request.timeoutInterval = 15
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw OpenAIChatCleanupError.invalidResponse }
            if http.statusCode == 401, attempt == 0 {
                token = try await account.refreshAfterRejection(of: token)
                continue
            }
            guard (200..<300).contains(http.statusCode) else {
                let error = ErrorFields(json: data)
                throw ChatGPTPlanError.map(statusCode: http.statusCode, code: error.code, param: error.param, message: error.message)
            }
            guard let decoded = try? JSONDecoder().decode(ModelList.self, from: data) else {
                throw OpenAIChatCleanupError.invalidResponse
            }
            return decoded.models.filter { $0.visibility == nil || $0.visibility == "list" }
        }
        throw ChatGPTPlanError.signInAgain
    }
}

private struct ModelList: Decodable {
    let models: [ChatGPTPlanModel]
}

/// The code, param and message of an error body in either form OpenAI
/// uses: `{"error": {...}}`, or `{"detail": "..."}` before a stream opens.
private struct ErrorFields {
    var code: String?
    var param: String?
    var message: String?

    init(json data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let error = object["error"] as? [String: Any] {
            code = error["code"] as? String
            param = error["param"] as? String
            message = error["message"] as? String
        } else if let detail = object["detail"] as? String {
            message = detail
        }
    }
}

private struct ResponsesRequest: Encodable {
    struct Message: Encodable {
        let role: String
        let content: String
    }

    struct Reasoning: Encodable {
        let effort: String
    }

    let model: String
    let instructions: String
    let input: [Message]
    let stream: Bool
    let store: Bool
    let reasoning: Reasoning?
}
