import Foundation

/// Opens the selected cleanup provider's connection when a dictation starts,
/// so the cleanup request at its end does not wait for DNS, TCP and TLS.
///
/// The warm request is a HEAD to the host the cleanup request goes to, on
/// the same URLSession, which keeps the connection for it. It carries no
/// key, cookie, header of the user's or body, reads no Keychain item,
/// follows no redirect, and its answer (usually 403, 404 or 421) is ignored;
/// a failure only means the cleanup request opens its own connection, as it
/// always did.
enum CleanupConnectionWarmer {
    /// The warm request gives up after this long; nothing waits for it.
    static let timeout: TimeInterval = 5

    private static let lock = NSLock()
    private static var inFlight: [URL: URLSessionDataTask] = [:]

    /// The scheme and host of the selected provider's cleanup endpoint, as
    /// cleanup itself validates it. Nil for an address cleanup refuses and
    /// for a server on this Mac, which has no connection setup to save.
    static func origin(for providerID: CleanupProviderID, preferences: AppPreferences) -> URL? {
        let endpoint: URL?
        switch providerID {
        case .bedrock:
            endpoint = BedrockCleanupService.converseURL(BedrockCleanupConfiguration(
                region: preferences.bedrockRegion, modelID: preferences.bedrockModelID
            ))
        case .anthropic, .claudePlan:
            endpoint = AnthropicCleanupService.endpoint
        case .chatGPTPlan:
            endpoint = ChatGPTPlan.responsesURL
        case .openAI:
            endpoint = try? OpenAIChatCleanupService.endpointURL(providerID: .openAI, baseURL: OpenAIChatCleanupService.openAIBaseURL)
        case .openAICompatible:
            endpoint = try? OpenAIChatCleanupService.endpointURL(providerID: .openAICompatible, baseURL: preferences.openAICompatibleBaseURL)
        case .azureOpenAI:
            endpoint = try? OpenAIChatCleanupService.endpointURL(providerID: .azureOpenAI, baseURL: preferences.azureOpenAIEndpoint)
        case .ollama:
            endpoint = try? OpenAIChatCleanupService.endpointURL(providerID: .ollama, baseURL: preferences.ollamaBaseURL)
        }
        guard let endpoint, endpoint.scheme?.lowercased() == "https",
              let host = endpoint.host?.lowercased(), !isOnThisMac(host) else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.port = endpoint.port
        components.path = "/"
        return components.url
    }

    /// The session the provider's cleanup requests use; the warmed
    /// connection is kept only there.
    static func session(for providerID: CleanupProviderID) -> URLSession {
        switch providerID {
        case .bedrock: BedrockCleanupService.shared.session
        case .anthropic, .claudePlan: AnthropicCleanupService.sharedSession
        case .chatGPTPlan: ChatGPTPlanCleanupService.sharedSession
        case .openAI, .openAICompatible, .azureOpenAI, .ollama: OpenAIChatCleanupService.sharedSession
        }
    }

    /// Warms `providerID` if it is still the selected provider.
    static func warmIfSelected(_ providerID: CleanupProviderID) {
        guard CleanupProviderFactory.selectedProviderID() == providerID,
              let origin = origin(for: providerID, preferences: .shared) else { return }
        warm(origin, on: session(for: providerID))
    }

    /// Sends one warm request to `origin`, unless one is already on its way,
    /// so repeated presses never open more than one. Cleanup cancels one
    /// still on its way; see `cancelWarmUp(before:)`.
    static func warm(_ origin: URL, on session: URLSession, completion: (@Sendable () -> Void)? = nil) {
        var request = URLRequest(url: origin, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "HEAD"
        request.httpShouldHandleCookies = false
        let holder = TaskHolder()
        let task = session.dataTask(with: request) { _, _, _ in
            // A later warm-up to the same origin may have replaced this one.
            lock.withLock { if inFlight[origin] === holder.task { inFlight[origin] = nil } }
            completion?()
        }
        holder.task = task
        guard lock.withLock({ () -> Bool in
            guard inFlight[origin] == nil else { return false }
            inFlight[origin] = task
            return true
        }) else { return }
        task.priority = URLSessionTask.lowPriority
        task.delegate = NoRedirects.shared
        task.resume()
    }

    /// Cancels a warm-up still on its way to `url`'s origin. Cleanup calls
    /// this before it sends: a warm-up that has not finished by then is
    /// stalled, and URLSession queues a request behind a connection still
    /// being opened to the same origin rather than open another, so the
    /// cleanup request would wait for the warm-up's timeout.
    static func cancelWarmUp(before url: URL?) {
        guard let url, let host = url.host?.lowercased() else { return }
        var components = URLComponents()
        components.scheme = url.scheme?.lowercased()
        components.host = host
        components.port = url.port
        components.path = "/"
        guard let origin = components.url else { return }
        lock.withLock { inFlight[origin] }?.cancel()
    }

    private static func isOnThisMac(_ host: String) -> Bool {
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return bare == "localhost" || bare.hasSuffix(".localhost") || bare == "::1" || bare.hasPrefix("127.")
    }

    private final class TaskHolder: @unchecked Sendable {
        weak var task: URLSessionDataTask?
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        static let shared = NoRedirects()

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
