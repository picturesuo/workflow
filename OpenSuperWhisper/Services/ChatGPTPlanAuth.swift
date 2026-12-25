import CryptoKit
import Foundation
import Security

/// Sign in with ChatGPT for plan usage, as OpenAI documents it for
/// open-source and locally hosted apps: a public client with PKCE in the
/// system browser, a callback on a 127.0.0.1 loopback port, and requests to
/// `https://api.openai.com/v1` paid from the person's ChatGPT plan.
enum ChatGPTPlan {
    static let issuer = "https://auth.openai.com"
    static let authorizeURL = URL(string: "https://auth.openai.com/api/accounts/authorize")!
    static let tokenURL = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
    static let revokeURL = URL(string: "https://auth.openai.com/api/accounts/oauth/revoke")!
    static let jwksURL = URL(string: "https://auth.openai.com/.well-known/jwks.json")!
    static let resource = "https://api.openai.com/v1"
    static let responsesURL = URL(string: "https://api.openai.com/v1/responses")!
    static let modelsURL = URL(string: "https://api.openai.com/v1/models")!

    /// The first sign-in registers this install with this entry point; the
    /// callback names the client ID to keep. Tokens are never requested
    /// with it.
    static let registrationClientID = "dynamic_agent_client"
    /// Granted only when the person allows the app to use their plan.
    static let planScope = "chatgpt.tokens.use.direct"
    static let scopes = ["openid", "profile", "email", "offline_access", "resource.invoke", planScope]
    static let agentName = AppIdentity.productName

    /// Only the port may change between sign-ins; scheme, host and path
    /// must match exactly, and `localhost` is not accepted.
    static let callbackPath = "/auth/callback"
    static let preferredPort: UInt16 = 1455

    static let manageUsageURL = URL(string: "https://chatgpt.com/settings/usage")!
    static let helpURL = URL(string: "https://help.openai.com/en/articles/20001542-using-your-chatgpt-plan-in-other-apps-and-sites")!

    static func redirectURI(port: UInt16) -> String {
        "http://127.0.0.1:\(port)\(callbackPath)"
    }
}

// MARK: - Session

/// The signed-in ChatGPT session, kept whole in one Keychain item. Its
/// descriptions never include a token, so printing or dumping it is safe.
struct ChatGPTPlanSession: Codable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var clientID: String
    var accessToken: String
    var refreshToken: String?
    var idToken: String?
    var expiresAt: Date
    var earliestRefreshAt: Date?
    var scopes: [String]
    /// The validated ID token's `sub`, the account's identity.
    var subject: String
    var email: String?

    var allowsPlanUsage: Bool { scopes.contains(ChatGPTPlan.planScope) }

    var description: String {
        "ChatGPTPlanSession(account: \(email ?? "unknown"), expires: \(expiresAt), scopes: \(scopes.joined(separator: " ")))"
    }

    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}

protocol ChatGPTPlanSessionStoring: AnyObject {
    func load() throws -> ChatGPTPlanSession?
    func save(_ session: ChatGPTPlanSession) throws
    func delete() throws
}

/// The production store: one Keychain item, readable only on this Mac
/// after first unlock, like WorkFlow's provider keys.
final class KeychainChatGPTPlanSessionStore: ChatGPTPlanSessionStoring {
    func load() throws -> ChatGPTPlanSession? {
        guard let json = try CleanupCredentialStore.loadChatGPTPlanSession() else { return nil }
        return try JSONDecoder().decode(ChatGPTPlanSession.self, from: Data(json.utf8))
    }

    func save(_ session: ChatGPTPlanSession) throws {
        let data = try JSONEncoder().encode(session)
        try CleanupCredentialStore.saveChatGPTPlanSession(String(decoding: data, as: UTF8.self))
    }

    func delete() throws {
        try CleanupCredentialStore.deleteChatGPTPlanSession()
    }
}

/// What is kept outside Keychain because it is not a credential: the host
/// ID, the client ID OpenAI issued to this install, the last account's
/// email for the sign-in page, and whether the next sign-in must ask for
/// consent again.
struct ChatGPTPlanIdentityStore {
    let defaults: UserDefaults

    private static let hostIDKey = "chatGPTPlanHostID"
    private static let clientIDKey = "chatGPTPlanClientID"
    private static let loginHintKey = "chatGPTPlanLoginHint"
    private static let needsConsentKey = "chatGPTPlanNeedsConsent"
    private static let welcomeShownKey = "chatGPTPlanWelcomeShown"

    /// A UUIDv4 URN chosen once per install and reused by every sign-in, so
    /// signing in again never registers a new host.
    var hostID: String {
        if let saved = defaults.string(forKey: Self.hostIDKey), !saved.isEmpty { return saved }
        let created = "urn:uuid:\(UUID().uuidString.lowercased())"
        defaults.set(created, forKey: Self.hostIDKey)
        return created
    }

    var clientID: String? {
        get { defaults.string(forKey: Self.clientIDKey).flatMap { $0.isEmpty ? nil : $0 } }
        nonmutating set { defaults.set(newValue, forKey: Self.clientIDKey) }
    }

    var loginHint: String? {
        get { defaults.string(forKey: Self.loginHintKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.loginHintKey) }
    }

    var needsConsent: Bool {
        get { defaults.bool(forKey: Self.needsConsentKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.needsConsentKey) }
    }

    var welcomeShown: Bool {
        get { defaults.bool(forKey: Self.welcomeShownKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.welcomeShownKey) }
    }
}

/// Why plan usage needs the person: its allowance ran out, OpenAI signed
/// WorkFlow out, or the account can't use its plan in other apps.
enum ChatGPTPlanAttention: Equatable {
    case usageLimitReached(since: Date)
    case signInAgain
    case notEligible
}

struct ChatGPTPlanAttentionStore {
    let defaults: UserDefaults

    private static let kindKey = "chatGPTPlanAttention"
    private static let dateKey = "chatGPTPlanAttentionDate"

    /// After the allowance runs out, plan requests pause this long before
    /// one tries again. OpenAI gives no reset time, so none is inferred; the
    /// pause only keeps every dictation from asking again.
    static let usageLimitPause: TimeInterval = 15 * 60

    var current: ChatGPTPlanAttention? {
        switch defaults.string(forKey: Self.kindKey) {
        case "usage_limit":
            return .usageLimitReached(since: defaults.object(forKey: Self.dateKey) as? Date ?? .distantPast)
        case "sign_in_again": return .signInAgain
        case "not_eligible": return .notEligible
        default: return nil
        }
    }

    func set(_ attention: ChatGPTPlanAttention?) {
        guard attention != current else { return }
        switch attention {
        case .usageLimitReached(let since):
            defaults.set("usage_limit", forKey: Self.kindKey)
            defaults.set(since, forKey: Self.dateKey)
        case .signInAgain:
            defaults.set("sign_in_again", forKey: Self.kindKey)
            defaults.removeObject(forKey: Self.dateKey)
        case .notEligible:
            defaults.set("not_eligible", forKey: Self.kindKey)
            defaults.removeObject(forKey: Self.dateKey)
        case nil:
            defaults.removeObject(forKey: Self.kindKey)
            defaults.removeObject(forKey: Self.dateKey)
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .chatGPTPlanDidChange, object: nil)
        }
    }

    /// Whether a plan request should wait instead of being sent.
    func isPaused(now: Date) -> Bool {
        if case .usageLimitReached(let since) = current {
            return now.timeIntervalSince(since) < Self.usageLimitPause
        }
        return false
    }
}

extension Notification.Name {
    static let chatGPTPlanDidChange = Notification.Name("chatGPTPlanDidChange")
}

// MARK: - Errors

enum ChatGPTPlanError: LocalizedError, Equatable {
    case notSignedIn
    case usageLimitReached
    case notEligible
    case signInAgain
    case temporarilyUnavailable
    case unsupportedCapability(param: String?)
    case notAllowed
    case requestFailed(statusCode: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            "Sign in with ChatGPT in Settings › AI first."
        case .usageLimitReached:
            "Your ChatGPT plan’s allowance for other apps is used up, so dictations keep their original transcript. Manage usage in ChatGPT shows when it comes back."
        case .notEligible:
            "This ChatGPT account can’t use its plan in other apps. It needs Go, Plus, Pro or Business, and a Business workspace admin must allow WorkFlow."
        case .signInAgain:
            "ChatGPT signed WorkFlow out. Sign in again in Settings › AI."
        case .temporarilyUnavailable:
            "ChatGPT plan usage is unavailable right now. Try again shortly."
        case .unsupportedCapability(let param):
            if let param, param.contains("reasoning") {
                "This model doesn’t accept a reasoning effort through your plan. Set Reasoning effort to Don’t send."
            } else {
                "This model doesn’t accept part of WorkFlow’s request through your plan\(param.map { " (\($0))" } ?? ""). Choose another model."
            }
        case .notAllowed:
            "OpenAI didn’t allow this request for WorkFlow’s sign-in. Disconnect, then sign in again."
        case .requestFailed(let statusCode, let message):
            "ChatGPT plan request failed (HTTP \(statusCode)): \(message)"
        }
    }

    /// Maps a Responses API error, before or during the stream, to what
    /// WorkFlow tells the person, from OpenAI's documented plan error codes.
    static func map(statusCode: Int?, code: String?, param: String?, message: String?) -> ChatGPTPlanError {
        switch code {
        case "subscription_sharing_usage_limit_exceeded": return .usageLimitReached
        case "subscription_sharing_user_not_eligible": return .notEligible
        case "subscription_sharing_invalid_user": return .signInAgain
        case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable": return .temporarilyUnavailable
        case "subscription_sharing_unsupported_capability": return .unsupportedCapability(param: param)
        case "subscription_sharing_route_not_supported", "chatpass_v2_scope_not_authorized",
             "chatpass_v2_invalid_authorization_context": return .notAllowed
        default: break
        }
        switch statusCode {
        case 401: return .signInAgain
        case 503: return .temporarilyUnavailable
        default:
            let status = statusCode ?? 0
            return .requestFailed(
                statusCode: status,
                message: ProviderErrorText.describe(statusCode: status, providerMessage: message)
            )
        }
    }
}

enum ChatGPTPlanSignInError: LocalizedError, Equatable {
    case declined
    case stateMismatch
    case missingCode
    case clientMismatch
    case planNotAllowed
    case invalidIDToken(String)
    case tokenExchangeFailed(String)
    case listenerFailed
    case timedOut

    var errorDescription: String? {
        switch self {
        case .declined: "Sign-in was cancelled in the browser."
        case .stateMismatch: "The sign-in reply didn’t match this request, so WorkFlow ignored it. Try again."
        case .missingCode: "The sign-in reply had no authorization code. Try again."
        case .clientMismatch: "The sign-in reply named a different app registration, so WorkFlow ignored it. Try again."
        case .planNotAllowed: "Plan usage wasn’t allowed. Sign in again and allow WorkFlow to use your ChatGPT plan."
        case .invalidIDToken(let reason): "OpenAI’s sign-in reply couldn’t be verified (\(reason)). Try again."
        case .tokenExchangeFailed(let reason): "Sign-in couldn’t finish: \(reason)"
        case .listenerFailed: "WorkFlow couldn’t open a sign-in port on this Mac."
        case .timedOut: "Sign-in didn’t finish. If OpenAI said your workspace restricts this app, ask its admin to allow WorkFlow or use a personal ChatGPT plan. Otherwise, try again."
        }
    }
}

// MARK: - PKCE and the authorize request

enum ChatGPTPlanPKCE {
    /// 32 random bytes as unpadded base64url: 43 characters.
    static func randomString(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        precondition(status == errSecSuccess, "No secure random bytes")
        return base64URL(Data(bytes))
    }

    /// S256: unpadded base64url of the verifier's SHA-256.
    static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecode(_ text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        return Data(base64Encoded: base64)
    }
}

/// One sign-in attempt: its URL and the values its callback and code
/// exchange are checked against. Each attempt gets a fresh state, nonce
/// and verifier.
struct ChatGPTPlanAuthorization: Equatable {
    let url: URL
    let redirectURI: String
    let state: String
    let nonce: String
    let verifier: String
    /// The client ID sent: the registration entry point the first time,
    /// then the ID OpenAI issued to this install.
    let clientID: String

    var isRegistration: Bool { clientID == ChatGPTPlan.registrationClientID }

    static func make(
        port: UInt16,
        hostID: String,
        issuedClientID: String?,
        idTokenHint: String?,
        loginHint: String?,
        forceConsent: Bool,
        state: String = ChatGPTPlanPKCE.randomString(),
        nonce: String = ChatGPTPlanPKCE.randomString(),
        verifier: String = ChatGPTPlanPKCE.randomString()
    ) -> ChatGPTPlanAuthorization {
        let clientID = issuedClientID ?? ChatGPTPlan.registrationClientID
        let redirectURI = ChatGPTPlan.redirectURI(port: port)
        var items = [URLQueryItem(name: "client_id", value: clientID)]
        if issuedClientID == nil {
            items.append(URLQueryItem(name: "agent_name_hint", value: ChatGPTPlan.agentName))
        }
        items.append(URLQueryItem(name: "ext_agent_host_id", value: hostID))
        if let idTokenHint, issuedClientID != nil {
            items.append(URLQueryItem(name: "id_token_hint", value: idTokenHint))
        } else if let loginHint, !loginHint.isEmpty {
            items.append(URLQueryItem(name: "login_hint", value: loginHint))
        }
        items += [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: ChatGPTPlan.scopes.joined(separator: " ")),
            URLQueryItem(name: "resource", value: ChatGPTPlan.resource),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "nonce", value: nonce),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: ChatGPTPlanPKCE.challenge(for: verifier)),
        ]
        if forceConsent {
            items.append(URLQueryItem(name: "prompt", value: "consent"))
        }
        var components = URLComponents(url: ChatGPTPlan.authorizeURL, resolvingAgainstBaseURL: false)!
        components.queryItems = items
        // URLComponents leaves `+`, `:` and `/` unescaped in queries; OpenAI
        // asks for every value to be URL-encoded.
        components.percentEncodedQuery = items.map { item in
            "\(formEncode(item.name))=\(formEncode(item.value ?? ""))"
        }.joined(separator: "&")
        return ChatGPTPlanAuthorization(
            url: components.url!,
            redirectURI: redirectURI,
            state: state,
            nonce: nonce,
            verifier: verifier,
            clientID: clientID
        )
    }

    /// Checks a callback's query against this attempt and returns the code
    /// to exchange and the client ID to exchange it with.
    func resolve(callback query: [String: String]) throws -> (code: String, clientID: String) {
        guard query["state"] == state else { throw ChatGPTPlanSignInError.stateMismatch }
        if let error = query["error"] {
            throw error == "access_denied" ? ChatGPTPlanSignInError.declined : ChatGPTPlanSignInError.tokenExchangeFailed(error)
        }
        guard let code = query["code"], !code.isEmpty else { throw ChatGPTPlanSignInError.missingCode }
        let returned = query["client_id"].flatMap { $0.isEmpty ? nil : $0 }
        let issued: String
        if isRegistration {
            guard let returned, returned != ChatGPTPlan.registrationClientID else {
                throw ChatGPTPlanSignInError.clientMismatch
            }
            issued = returned
        } else {
            if let returned, returned != clientID { throw ChatGPTPlanSignInError.clientMismatch }
            issued = clientID
        }
        if let scope = query["scope"], !Self.scopes(in: scope).contains(ChatGPTPlan.planScope) {
            throw ChatGPTPlanSignInError.planNotAllowed
        }
        return (code, issued)
    }

    static func scopes(in value: String) -> [String] {
        value.replacingOccurrences(of: "+", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
    }

    static func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

// MARK: - ID token

/// Checks an OpenAI ID token: RS256 signature against OpenAI's published
/// keys, issuer, audience (the issued client ID), expiry and, at sign-in,
/// the attempt's nonce.
enum ChatGPTPlanIDToken {
    struct Claims: Equatable {
        let subject: String
        let email: String?
    }

    static func validate(
        _ token: String,
        clientID: String,
        nonce: String?,
        keys: [String: SecKey],
        now: Date
    ) throws -> Claims {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3,
              let headerData = ChatGPTPlanPKCE.base64URLDecode(parts[0]),
              let payloadData = ChatGPTPlanPKCE.base64URLDecode(parts[1]),
              let signature = ChatGPTPlanPKCE.base64URLDecode(parts[2]),
              let header = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              let payload = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
            throw ChatGPTPlanSignInError.invalidIDToken("malformed")
        }
        guard header["alg"] as? String == "RS256" else { throw ChatGPTPlanSignInError.invalidIDToken("algorithm") }
        let key: SecKey?
        if let kid = header["kid"] as? String { key = keys[kid] } else { key = keys.count == 1 ? keys.values.first : nil }
        guard let key else { throw ChatGPTPlanSignInError.invalidIDToken("unknown key") }
        let signed = Data("\(parts[0]).\(parts[1])".utf8)
        guard SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, signed as CFData, signature as CFData, nil) else {
            throw ChatGPTPlanSignInError.invalidIDToken("signature")
        }
        guard payload["iss"] as? String == ChatGPTPlan.issuer else { throw ChatGPTPlanSignInError.invalidIDToken("issuer") }
        let audiences: [String] = (payload["aud"] as? [String]) ?? [(payload["aud"] as? String)].compactMap { $0 }
        guard audiences.contains(clientID) else { throw ChatGPTPlanSignInError.invalidIDToken("audience") }
        guard let exp = (payload["exp"] as? NSNumber)?.doubleValue,
              Date(timeIntervalSince1970: exp) > now else { throw ChatGPTPlanSignInError.invalidIDToken("expired") }
        if let nonce, payload["nonce"] as? String != nonce { throw ChatGPTPlanSignInError.invalidIDToken("nonce") }
        guard let subject = payload["sub"] as? String, !subject.isEmpty else {
            throw ChatGPTPlanSignInError.invalidIDToken("subject")
        }
        return Claims(subject: subject, email: payload["email"] as? String)
    }

    /// An RSA public key from a JWK's base64url modulus and exponent.
    static func publicKey(modulus: String, exponent: String) -> SecKey? {
        guard let n = ChatGPTPlanPKCE.base64URLDecode(modulus),
              let e = ChatGPTPlanPKCE.base64URLDecode(exponent) else { return nil }
        // PKCS#1 RSAPublicKey: SEQUENCE { INTEGER n, INTEGER e }.
        let der = derSequence(derInteger(n) + derInteger(e))
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        return SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil)
    }

    /// The RSA signing keys in a JWKS document, by key ID.
    static func keys(fromJWKS data: Data) -> [String: SecKey] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = object["keys"] as? [[String: Any]] else { return [:] }
        var keys: [String: SecKey] = [:]
        for entry in entries where entry["kty"] as? String == "RSA" && (entry["use"] as? String ?? "sig") == "sig" {
            guard let kid = entry["kid"] as? String,
                  let n = entry["n"] as? String, let e = entry["e"] as? String,
                  let key = publicKey(modulus: n, exponent: e) else { continue }
            keys[kid] = key
        }
        return keys
    }

    private static func derInteger(_ bytes: Data) -> Data {
        var value = Data(bytes.drop { $0 == 0 })
        if value.isEmpty { value = Data([0]) }
        if value.first! & 0x80 != 0 { value.insert(0, at: 0) }
        return Data([0x02]) + derLength(value.count) + value
    }

    private static func derSequence(_ content: Data) -> Data {
        Data([0x30]) + derLength(content.count) + content
    }

    private static func derLength(_ length: Int) -> Data {
        if length < 0x80 { return Data([UInt8(length)]) }
        var bytes: [UInt8] = []
        var remaining = length
        while remaining > 0 {
            bytes.insert(UInt8(remaining & 0xff), at: 0)
            remaining >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }
}

// MARK: - Account

/// The one ChatGPT plan sign-in: signs in, keeps the session in its store,
/// refreshes the access token one refresh at a time, and signs out.
/// Nothing here prints or logs a token.
final class ChatGPTPlanAccount: @unchecked Sendable {
    static let shared = ChatGPTPlanAccount(
        store: KeychainChatGPTPlanSessionStore(),
        defaults: .standard,
        session: ChatGPTPlanAccount.sharedSession
    )

    static let sharedSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    /// Refresh this long before expiry so a request never carries a token
    /// that lapses on the way.
    static let refreshMargin: TimeInterval = 60

    let identity: ChatGPTPlanIdentityStore
    let attention: ChatGPTPlanAttentionStore
    private let store: ChatGPTPlanSessionStoring
    private let session: URLSession
    private let now: () -> Date
    private let fetchKeys: () async throws -> [String: SecKey]

    private let lock = NSLock()
    /// Held across a store write and the cache update after it, so a
    /// refresh's check that its session is still stored and its save are one
    /// step that a removal can't fall between. Taken before `lock`, never inside it.
    private let storeLock = NSLock()
    private var cachedSession: ChatGPTPlanSession?
    private var hasLoaded = false
    private var refreshTask: Task<ChatGPTPlanSession, Error>?

    init(
        store: ChatGPTPlanSessionStoring,
        defaults: UserDefaults,
        session: URLSession,
        now: @escaping () -> Date = Date.init,
        fetchKeys: (() async throws -> [String: SecKey])? = nil
    ) {
        self.store = store
        self.identity = ChatGPTPlanIdentityStore(defaults: defaults)
        self.attention = ChatGPTPlanAttentionStore(defaults: defaults)
        self.session = session
        self.now = now
        self.fetchKeys = fetchKeys ?? {
            let (data, response) = try await session.data(from: ChatGPTPlan.jwksURL)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            return ChatGPTPlanIDToken.keys(fromJWKS: data)
        }
    }

    /// Where this account's own requests go; reads about the account, such
    /// as its model list, go there too.
    var urlSession: URLSession { session }

    /// This account's clock; plan requests time the allowance pause by it.
    var currentDate: Date { now() }

    /// The stored session, read from the store once and then kept in memory.
    var currentSession: ChatGPTPlanSession? {
        lock.withLock {
            if !hasLoaded {
                cachedSession = try? store.load()
                hasLoaded = true
            }
            return cachedSession
        }
    }

    var isSignedIn: Bool { currentSession?.allowsPlanUsage == true }

    /// Stores `session`, or removes the stored one when nil. With
    /// `expected`, does so only while `expected` is still the stored session,
    /// and says whether it did.
    @discardableResult
    private func keep(_ session: ChatGPTPlanSession?, replacing expected: ChatGPTPlanSession? = nil) throws -> Bool {
        let kept = try storeLock.withLock { () throws -> Bool in
            if let expected, !isStillStored(expected) { return false }
            if let session { try store.save(session) } else { try store.delete() }
            lock.withLock {
                cachedSession = session
                hasLoaded = true
            }
            return true
        }
        if kept {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .chatGPTPlanDidChange, object: nil)
            }
        }
        return kept
    }

    // MARK: Sign in

    /// Starts an attempt on `port`, reusing the issued client ID, the host
    /// ID, and the last ID token while it is still stored.
    func makeAuthorization(port: UInt16) -> ChatGPTPlanAuthorization {
        ChatGPTPlanAuthorization.make(
            port: port,
            hostID: identity.hostID,
            issuedClientID: identity.clientID,
            idTokenHint: currentSession?.idToken,
            loginHint: identity.loginHint,
            forceConsent: identity.needsConsent
        )
    }

    /// The whole browser sign-in: opens a loopback port, sends the person
    /// to OpenAI, waits for the callback, and finishes it.
    func signIn(
        open: @escaping (URL) -> Void,
        timeout: TimeInterval = 300
    ) async throws -> ChatGPTPlanSession {
        let listener = try await LoopbackCallbackListener.start(
            preferredPort: ChatGPTPlan.preferredPort,
            path: ChatGPTPlan.callbackPath
        )
        defer { listener.stop() }
        let attempt = makeAuthorization(port: listener.port)
        open(attempt.url)
        let query = try await listener.waitForCallback(timeout: timeout)
        return try await finishSignIn(attempt: attempt, callback: query)
    }

    /// Checks the callback, exchanges its code, verifies the ID token and
    /// stores the session.
    func finishSignIn(attempt: ChatGPTPlanAuthorization, callback: [String: String]) async throws -> ChatGPTPlanSession {
        let resolved: (code: String, clientID: String)
        do {
            resolved = try attempt.resolve(callback: callback)
        } catch ChatGPTPlanSignInError.declined {
            identity.needsConsent = true
            throw ChatGPTPlanSignInError.declined
        } catch ChatGPTPlanSignInError.planNotAllowed {
            identity.needsConsent = true
            throw ChatGPTPlanSignInError.planNotAllowed
        }
        if attempt.isRegistration {
            identity.clientID = resolved.clientID
        }
        let tokens: TokenResponse
        do {
            tokens = try await tokenRequest([
                "grant_type": "authorization_code",
                "client_id": resolved.clientID,
                "code": resolved.code,
                "code_verifier": attempt.verifier,
                "redirect_uri": attempt.redirectURI,
                "resource": ChatGPTPlan.resource,
            ])
        } catch TokenEndpointError.rejected(let code) {
            throw ChatGPTPlanSignInError.tokenExchangeFailed(code == "invalid_grant"
                ? "the sign-in code was refused. Try again."
                : "OpenAI answered \(code).")
        }
        let scopes = tokens.scope.map(ChatGPTPlanAuthorization.scopes(in:))
            ?? callback["scope"].map(ChatGPTPlanAuthorization.scopes(in:))
            ?? []
        guard scopes.contains(ChatGPTPlan.planScope) else {
            identity.needsConsent = true
            throw ChatGPTPlanSignInError.planNotAllowed
        }
        guard let idToken = tokens.idToken else { throw ChatGPTPlanSignInError.invalidIDToken("missing") }
        let claims = try ChatGPTPlanIDToken.validate(
            idToken,
            clientID: resolved.clientID,
            nonce: attempt.nonce,
            keys: try await fetchKeys(),
            now: now()
        )
        let signedIn = ChatGPTPlanSession(
            clientID: resolved.clientID,
            accessToken: tokens.accessToken,
            refreshToken: tokens.refreshToken,
            idToken: idToken,
            expiresAt: now().addingTimeInterval(TimeInterval(tokens.expiresIn ?? 3600)),
            earliestRefreshAt: tokens.earliestRefreshAt,
            scopes: scopes,
            subject: claims.subject,
            email: claims.email
        )
        try keep(signedIn)
        identity.needsConsent = false
        identity.loginHint = claims.email
        attention.set(nil)
        return signedIn
    }

    // MARK: Tokens

    /// An access token good for at least `refreshMargin`, refreshing first
    /// when needed. Throws `notSignedIn` or `signInAgain` when there is none.
    func validAccessToken() async throws -> String {
        guard let current = currentSession, current.allowsPlanUsage else { throw ChatGPTPlanError.notSignedIn }
        if current.expiresAt.timeIntervalSince(now()) > Self.refreshMargin {
            return current.accessToken
        }
        return try await refresh(from: current).accessToken
    }

    /// Refreshes after the API refused the current access token. A refresh
    /// that fails for good signs out and asks the person to sign in again.
    func refreshAfterRejection(of token: String) async throws -> String {
        guard let current = currentSession else { throw ChatGPTPlanError.notSignedIn }
        // Another request may have refreshed already.
        if current.accessToken != token { return current.accessToken }
        return try await refresh(from: current, ignoringEarliest: true).accessToken
    }

    /// One refresh at a time: the refresh token rotates, so two refreshes
    /// with the same token would make the second fail as reused. A caller's
    /// copy of the session may be stale, so the stored one decides: a newer
    /// access token is returned as it is, and a removed session is not
    /// refreshed.
    func refresh(from current: ChatGPTPlanSession, ignoringEarliest: Bool = false) async throws -> ChatGPTPlanSession {
        let result = try await joinOrStartRefresh(from: current, ignoringEarliest: ignoringEarliest)
        // A rejected token can join a refresh that kept it because it was too
        // early to refresh; that refresh has ended, so force one, once.
        if ignoringEarliest, result.accessToken == current.accessToken {
            return try await joinOrStartRefresh(from: result, ignoringEarliest: true)
        }
        return result
    }

    private func joinOrStartRefresh(from current: ChatGPTPlanSession, ignoringEarliest: Bool) async throws -> ChatGPTPlanSession {
        let task: Task<ChatGPTPlanSession, Error> = try lock.withLock {
            guard let latest = cachedSession else { throw ChatGPTPlanError.notSignedIn }
            if latest.accessToken != current.accessToken { return Task { () throws -> ChatGPTPlanSession in latest } }
            if let refreshTask { return refreshTask }
            let task = Task { try await self.performRefresh(from: latest, ignoringEarliest: ignoringEarliest) }
            refreshTask = task
            return task
        }
        return try await finish(task)
    }

    private func finish(_ task: Task<ChatGPTPlanSession, Error>) async throws -> ChatGPTPlanSession {
        defer { lock.withLock { if refreshTask == task { refreshTask = nil } } }
        return try await task.value
    }

    /// Whether `session`'s refresh token is still the stored one; a refresh
    /// that ends after a disconnect, or after another sign-in, changes
    /// nothing.
    private func isStillStored(_ session: ChatGPTPlanSession) -> Bool {
        lock.withLock { cachedSession?.refreshToken == session.refreshToken && cachedSession?.clientID == session.clientID }
    }

    private func performRefresh(from current: ChatGPTPlanSession, ignoringEarliest: Bool) async throws -> ChatGPTPlanSession {
        if !ignoringEarliest, let earliest = current.earliestRefreshAt, earliest > now(), current.expiresAt > now() {
            return current
        }
        guard let refreshToken = current.refreshToken else {
            try signOutIfStillStored(current)
            throw ChatGPTPlanError.signInAgain
        }
        let tokens: TokenResponse
        do {
            tokens = try await tokenRequest([
                "grant_type": "refresh_token",
                "client_id": current.clientID,
                "refresh_token": refreshToken,
                "resource": ChatGPTPlan.resource,
            ])
        } catch TokenEndpointError.rejected(let code) where Self.terminalRefreshErrors.contains(code) {
            try signOutIfStillStored(current)
            throw ChatGPTPlanError.signInAgain
        } catch TokenEndpointError.rejected("invalid_client") {
            // The registration itself is gone; the next sign-in registers again.
            if isStillStored(current) { identity.clientID = nil }
            try signOutIfStillStored(current)
            throw ChatGPTPlanError.signInAgain
        } catch TokenEndpointError.rejected(let code) {
            throw ChatGPTPlanError.requestFailed(statusCode: 400, message: "The sign-in refresh was refused (\(code)).")
        }
        var refreshed = current
        refreshed.accessToken = tokens.accessToken
        refreshed.refreshToken = tokens.refreshToken ?? current.refreshToken
        refreshed.expiresAt = now().addingTimeInterval(TimeInterval(tokens.expiresIn ?? 3600))
        refreshed.earliestRefreshAt = tokens.earliestRefreshAt
        if let scope = tokens.scope { refreshed.scopes = ChatGPTPlanAuthorization.scopes(in: scope) }
        if let idToken = tokens.idToken { refreshed.idToken = idToken }
        guard try keep(refreshed, replacing: current) else { throw ChatGPTPlanError.notSignedIn }
        guard refreshed.allowsPlanUsage else {
            try signOutLocally(needsSignIn: true)
            throw ChatGPTPlanError.signInAgain
        }
        return refreshed
    }

    private func signOutIfStillStored(_ session: ChatGPTPlanSession) throws {
        if try keep(nil, replacing: session) { attention.set(.signInAgain) }
    }

    static let terminalRefreshErrors: Set<String> = [
        "invalid_grant", "invalid_refresh_token", "token_expired",
        "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused",
    ]

    /// Forgets the tokens but keeps the host and client IDs, so the next
    /// sign-in is the same install.
    func signOutLocally(needsSignIn: Bool) throws {
        try keep(nil)
        attention.set(needsSignIn ? .signInAgain : nil)
    }

    // MARK: Disconnect

    enum DisconnectOutcome: Equatable {
        case revoked
        /// Signed out on this Mac; OpenAI's revocation could not be confirmed.
        case signedOutLocally
    }

    /// Removes the session from Keychain, then revokes its refresh token.
    /// A refresh in flight finishes first, so the token revoked is the last
    /// one OpenAI issued rather than one it has just replaced.
    @discardableResult
    func disconnect() async throws -> DisconnectOutcome {
        var waited: Task<ChatGPTPlanSession, Error>?
        while let pending = lock.withLock({ refreshTask }), pending != waited {
            waited = pending
            _ = try? await pending.value
        }
        let current = currentSession
        try signOutLocally(needsSignIn: false)
        var outcome = DisconnectOutcome.signedOutLocally
        if let current, let refreshToken = current.refreshToken {
            var request = URLRequest(url: ChatGPTPlan.revokeURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 10
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Self.formBody([
                "token": refreshToken,
                "token_type_hint": "refresh_token",
                "client_id": current.clientID,
            ])
            if let (_, response) = try? await session.data(for: request, delegate: RequestStaysWithItsServer.shared),
               (response as? HTTPURLResponse)?.statusCode == 200 {
                outcome = .revoked
            }
        }
        return outcome
    }

    // MARK: Token endpoint

    private enum TokenEndpointError: Error {
        case rejected(String)
    }

    private struct TokenResponse: Decodable {
        let accessToken: String
        let refreshToken: String?
        let idToken: String?
        let expiresIn: Int?
        let scope: String?
        let earliestRefreshAt: Date?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case idToken = "id_token"
            case expiresIn = "expires_in"
            case scope
            case earliestRefreshAt = "earliest_refresh_at"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            accessToken = try container.decode(String.self, forKey: .accessToken)
            refreshToken = try container.decodeIfPresent(String.self, forKey: .refreshToken)
            idToken = try container.decodeIfPresent(String.self, forKey: .idToken)
            expiresIn = try container.decodeIfPresent(Int.self, forKey: .expiresIn)
            scope = try container.decodeIfPresent(String.self, forKey: .scope)
            // OpenAI doesn't document this field's form; a Unix time is
            // read, and anything else is ignored rather than failing sign-in.
            if let seconds = try? container.decodeIfPresent(Double.self, forKey: .earliestRefreshAt) {
                earliestRefreshAt = Date(timeIntervalSince1970: seconds)
            } else {
                earliestRefreshAt = nil
            }
        }
    }

    private func tokenRequest(_ fields: [String: String]) async throws -> TokenResponse {
        var request = URLRequest(url: ChatGPTPlan.tokenURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Self.formBody(fields)
        let (data, response) = try await session.data(for: request, delegate: RequestStaysWithItsServer.shared)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else {
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let code = object["error"] as? String {
                throw TokenEndpointError.rejected(code)
            }
            if http.statusCode >= 500 { throw URLError(.badServerResponse) }
            throw TokenEndpointError.rejected("HTTP \(http.statusCode)")
        }
        guard let decoded = try? JSONDecoder().decode(TokenResponse.self, from: data) else {
            throw URLError(.cannotParseResponse)
        }
        return decoded
    }

    static func formBody(_ fields: [String: String]) -> Data {
        Data(fields.sorted { $0.key < $1.key }
            .map { "\(ChatGPTPlanAuthorization.formEncode($0.key))=\(ChatGPTPlanAuthorization.formEncode($0.value))" }
            .joined(separator: "&")
            .utf8)
    }
}
