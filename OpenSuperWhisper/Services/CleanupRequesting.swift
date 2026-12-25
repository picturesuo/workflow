import Foundation

/// One provider's answer to one chat request, before cleanup checks it.
struct CleanupReply {
    let result: CleanupProviderResult
    /// False when the provider stopped before the end. Such a reply reads as
    /// a valid but shorter rewrite and would drop the end of the dictation.
    var isComplete = true
}

/// The path every provider's cleanup takes: one prompt out, one reply back,
/// one check of the rewrite.
protocol CleanupRequesting: TranscriptCleanupProviding, CleanupChatCompleting {
    var modelID: String { get }
    func reply(to chat: ProviderChatRequest) async throws -> CleanupReply
    /// The error this provider reports for a failure all of them share.
    func error(for failure: OpenAIChatCleanupError) -> Error
}

extension CleanupRequesting {
    var model: String { modelID.trimmingCharacters(in: .whitespacesAndNewlines) }

    func error(for failure: OpenAIChatCleanupError) -> Error { failure }

    func clean(
        transcript: String,
        systemPrompt: String,
        filter: CleanupFilterSnapshot = .builtIn(.everyday)
    ) async throws -> CleanupProviderResult {
        let raw = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            return CleanupProviderResult(text: "", inputTokens: 0, outputTokens: 0, modelID: modelID)
        }
        let reply = try await reply(
            to: ProviderChatRequest(
                systemPrompt: systemPrompt,
                messages: [ProviderChatMessage(role: .user, content: CleanupPromptBuilder.userMessage(transcript: raw))],
                maxOutputTokens: CleanupTokenBudget.outputTokenLimit(for: raw, mode: filter.mode)
            )
        )
        // Before any check: the provider bills a reply WorkFlow then refuses.
        ProviderUsageStore.record(
            .cleanup,
            providerID: providerID,
            modelID: reply.result.modelID,
            inputTokens: reply.result.inputTokens,
            outputTokens: reply.result.outputTokens
        )
        guard reply.isComplete else { throw error(for: .incompleteResponse) }
        do {
            return CleanupProviderResult(
                text: try CleanupGuard.postprocess(
                    reply.result.text,
                    source: raw,
                    mode: filter.mode,
                    allowsNumberFormatting: filter.allowsNumberFormatting
                ),
                inputTokens: reply.result.inputTokens,
                outputTokens: reply.result.outputTokens,
                modelID: reply.result.modelID
            )
        } catch CleanupGuardError.emptyResponse {
            throw error(for: .emptyResponse)
        } catch CleanupGuardError.unsafeRewrite {
            throw error(for: .unsafeRewrite)
        }
    }

    func complete(_ chat: ProviderChatRequest) async throws -> CleanupProviderResult {
        try await reply(to: chat).result
    }

    func seconds(for chat: ProviderChatRequest) -> TimeInterval {
        max(timeout, chat.minimumTimeout)
    }

    func post(_ chat: ProviderChatRequest, to url: URL, headers: [String: String], body: Data) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = max(0.5, seconds(for: chat))
        request.allHTTPHeaderFields = headers
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }
}

/// A provider that answers with one JSON body: it says what to send and how
/// to read the answer, and the sending is shared.
protocol CleanupJSONRequesting: CleanupRequesting {
    var session: URLSession { get }
    func request(for chat: ProviderChatRequest) throws -> URLRequest
    /// Nil when the body is not a reply this provider documents.
    func read(_ body: Data) throws -> CleanupReply?
    func failureMessage(statusCode: Int, body: Data) -> String
}

extension CleanupJSONRequesting {
    func reply(to chat: ProviderChatRequest) async throws -> CleanupReply {
        let request = try request(for: chat)
        CleanupConnectionWarmer.cancelWarmUp(before: request.url)
        let answer = try await CleanupRetry.data(
            for: request, session: session, seconds: seconds(for: chat), delegate: RequestStaysWithItsServer.shared
        )
        guard let http = answer.response as? HTTPURLResponse else { throw error(for: .invalidResponse) }
        guard (200..<300).contains(http.statusCode) else {
            throw error(for: .requestFailed(
                statusCode: http.statusCode,
                message: failureMessage(statusCode: http.statusCode, body: answer.data)
            ))
        }
        guard let reply = try read(answer.data) else { throw error(for: .invalidResponse) }
        return reply
    }

    func failureMessage(statusCode: Int, body: Data) -> String {
        let message = (try? JSONDecoder().decode(ServiceErrorEnvelope.self, from: body))?.error.message
        return ProviderErrorText.describe(statusCode: statusCode, providerMessage: message)
    }
}

private struct ServiceErrorEnvelope: Decodable {
    struct ServiceError: Decodable { let message: String }
    let error: ServiceError
}

extension URLSession {
    /// Carries every provider's cleanup requests, and the connection
    /// CleanupConnectionWarmer opens for the next one.
    static let cleanup: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: configuration)
    }()
}
