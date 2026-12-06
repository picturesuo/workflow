import Foundation

/// Opens the selected cleanup provider's connection when a dictation starts,
/// so the cleanup request at its end does not wait for DNS, TCP and TLS.
///
/// The warm request is a HEAD to the provider's origin on the same URLSession
/// the cleanup request uses, which keeps the connection for it. It carries no
/// key, header of the user's or body, reads no Keychain item, and its answer
/// (usually 403, 404 or 421) is ignored; a failure only means the cleanup
/// request opens its own connection, as it always did.
enum CleanupConnectionWarmer {
    /// The warm request gives up after this long; nothing waits for it.
    static let timeout: TimeInterval = 5

    /// Where the selected provider's cleanup requests go, as an origin with
    /// no path. Nil for a server on this Mac, which has no setup to save, and
    /// for an address cleanup would refuse anyway.
    static func origin(for providerID: CleanupProviderID, preferences: AppPreferences) -> URL? {
        switch providerID {
        case .bedrock:
            let region = preferences.bedrockRegion.trimmingCharacters(in: .whitespacesAndNewlines)
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
            guard !region.isEmpty, region.rangeOfCharacter(from: allowed.inverted) == nil else { return nil }
            return URL(string: "https://bedrock-runtime.\(region).amazonaws.com/")
        case .anthropic:
            return httpsOrigin(of: AnthropicCleanupService.endpoint.absoluteString)
        case .openAI:
            return httpsOrigin(of: OpenAIChatCleanupService.openAIBaseURL)
        case .openAICompatible:
            return httpsOrigin(of: preferences.openAICompatibleBaseURL)
        case .azureOpenAI:
            return httpsOrigin(of: preferences.azureOpenAIEndpoint)
        case .ollama:
            return httpsOrigin(of: preferences.ollamaBaseURL)
        }
    }

    /// The session the provider's cleanup requests use; the warmed
    /// connection is kept only there.
    static func session(for providerID: CleanupProviderID) -> URLSession {
        switch providerID {
        case .bedrock: BedrockCleanupService.shared.session
        case .anthropic: AnthropicCleanupService.sharedSession
        case .openAI, .openAICompatible, .azureOpenAI, .ollama: OpenAIChatCleanupService.sharedSession
        }
    }

    /// Warms the selected provider, off the calling thread.
    static func warmSelected() {
        Task.detached(priority: .utility) {
            let providerID = CleanupProviderFactory.selectedProviderID()
            guard let origin = origin(for: providerID, preferences: .shared) else { return }
            warm(origin, on: session(for: providerID))
        }
    }

    static func warm(_ origin: URL, on session: URLSession, completion: (@Sendable () -> Void)? = nil) {
        var request = URLRequest(url: origin, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "HEAD"
        session.dataTask(with: request) { _, _, _ in completion?() }.resume()
    }

    /// Only HTTPS: plain HTTP is allowed for cleanup only on this Mac.
    private static func httpsOrigin(of value: String) -> URL? {
        guard var components = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty else { return nil }
        components.user = nil
        components.password = nil
        components.path = "/"
        components.query = nil
        components.fragment = nil
        return components.url
    }
}
