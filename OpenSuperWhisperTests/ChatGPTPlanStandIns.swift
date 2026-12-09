import Foundation
import Security
@testable import OpenSuperWhisper

/// Keeps a ChatGPT plan session in memory in place of Keychain, and counts
/// what was asked of it.
final class InMemoryChatGPTPlanSessionStore: ChatGPTPlanSessionStoring {
    var stored: ChatGPTPlanSession?
    private(set) var saves = 0
    private(set) var deletes = 0

    init(_ stored: ChatGPTPlanSession? = nil) {
        self.stored = stored
    }

    func load() throws -> ChatGPTPlanSession? { stored }

    func save(_ session: ChatGPTPlanSession) throws {
        saves += 1
        stored = session
    }

    func delete() throws {
        deletes += 1
        stored = nil
    }
}

/// An RSA key pair standing in for OpenAI's ID token signing key.
struct ChatGPTPlanSigningKey {
    let kid: String
    let privateKey: SecKey
    let publicKey: SecKey

    init(kid: String = "fixture-key") throws {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
        ]
        var error: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
              let publicKey = SecKeyCopyPublicKey(privateKey) else {
            throw error!.takeRetainedValue() as Error
        }
        self.kid = kid
        self.privateKey = privateKey
        self.publicKey = publicKey
    }

    /// A signed RS256 JWT with these claims.
    func idToken(_ claims: [String: Any], header: [String: Any]? = nil) throws -> String {
        let header = header ?? ["alg": "RS256", "typ": "JWT", "kid": kid]
        let encodedHeader = ChatGPTPlanPKCE.base64URL(try JSONSerialization.data(withJSONObject: header))
        let encodedPayload = ChatGPTPlanPKCE.base64URL(try JSONSerialization.data(withJSONObject: claims))
        let signed = Data("\(encodedHeader).\(encodedPayload)".utf8)
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256, signed as CFData, &error) else {
            throw error!.takeRetainedValue() as Error
        }
        return "\(encodedHeader).\(encodedPayload).\(ChatGPTPlanPKCE.base64URL(signature as Data))"
    }

    /// This key as a JWKS document, the way OpenAI publishes its keys.
    func jwks() throws -> Data {
        var error: Unmanaged<CFError>?
        guard let der = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            throw error!.takeRetainedValue() as Error
        }
        let (modulus, exponent) = try Self.rsaPublicKeyIntegers(der)
        return try JSONSerialization.data(withJSONObject: ["keys": [[
            "kty": "RSA", "use": "sig", "alg": "RS256", "kid": kid,
            "n": ChatGPTPlanPKCE.base64URL(modulus), "e": ChatGPTPlanPKCE.base64URL(exponent),
        ]]])
    }

    /// The two integers of a PKCS#1 RSAPublicKey, without leading zeros.
    private static func rsaPublicKeyIntegers(_ der: Data) throws -> (Data, Data) {
        var bytes = [UInt8](der)
        func length() -> Int {
            let first = Int(bytes.removeFirst())
            guard first & 0x80 != 0 else { return first }
            return (0..<(first & 0x7f)).reduce(0) { value, _ in (value << 8) | Int(bytes.removeFirst()) }
        }
        func integer() -> Data {
            precondition(bytes.removeFirst() == 0x02)
            let count = length()
            let value = Data(bytes.prefix(count).drop { $0 == 0 })
            bytes.removeFirst(count)
            return value
        }
        guard bytes.removeFirst() == 0x30 else { throw URLError(.cannotDecodeContentData) }
        _ = length()
        return (integer(), integer())
    }
}

enum ChatGPTPlanStandIn {
    static let clientID = "app_fixture_issued_client"
    static let email = "dana@example.com"

    /// A signed-in session whose access token is good for an hour.
    static func session(
        accessToken: String = "fixture-access-1",
        refreshToken: String? = "fixture-refresh-1",
        expiresAt: Date = Date().addingTimeInterval(3600),
        scopes: [String] = ChatGPTPlan.scopes
    ) -> ChatGPTPlanSession {
        ChatGPTPlanSession(
            clientID: clientID,
            accessToken: accessToken,
            refreshToken: refreshToken,
            idToken: "fixture.id.token",
            expiresAt: expiresAt,
            earliestRefreshAt: nil,
            scopes: scopes,
            subject: "user-fixture",
            email: email
        )
    }

    /// An account kept in memory and in its own preferences suite, whose
    /// requests go through `session`.
    static func account(
        _ stored: ChatGPTPlanSession? = nil,
        store: InMemoryChatGPTPlanSessionStore? = nil,
        defaults: UserDefaults? = nil,
        session: URLSession = ChatGPTPlanRenderProtocol.session(),
        now: @escaping () -> Date = Date.init,
        keys: [String: SecKey] = [:]
    ) -> ChatGPTPlanAccount {
        ChatGPTPlanAccount(
            store: store ?? InMemoryChatGPTPlanSessionStore(stored),
            defaults: defaults ?? UserDefaults(suiteName: "ChatGPTPlanStandIn.\(UUID().uuidString)")!,
            session: session,
            now: now,
            fetchKeys: { keys }
        )
    }
}

/// Answers a rendered Settings sheet's one ChatGPT request, the model list,
/// with a fixed list, and refuses everything else, so a render never
/// reaches OpenAI.
final class ChatGPTPlanRenderProtocol: URLProtocol {
    static let models = #"{"models":[{"slug":"gpt-6-mini","display_name":"GPT-6 mini","visibility":"list"},{"slug":"gpt-6","display_name":"GPT-6","visibility":"list"}]}"#

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ChatGPTPlanRenderProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard request.url == ChatGPTPlan.modelsURL else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.models.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
