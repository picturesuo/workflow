import Combine
import Foundation
import Network
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

// Sign in with ChatGPT plan usage, as OpenAI documents it for open-source
// and local apps (developers.openai.com/siwc/token-sharing-open-source),
// and the Responses transport with its plan restrictions. OpenAI is a
// URLProtocol fixture, Keychain an in-memory store, and the ID token is
// signed with a key generated here. Nothing reaches the network.

// MARK: - Sign-in

final class ChatGPTPlanSignInTests: XCTestCase {
    private var session: URLSession!
    private var defaults: UserDefaults!
    private var suite: String!
    private var store: InMemoryChatGPTPlanSessionStore!
    private var key: ChatGPTPlanSigningKey!

    override func setUpWithError() throws {
        ProviderFixtureProtocol.reset()
        session = ProviderFixtureProtocol.session()
        suite = "ChatGPTPlanSignInTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        store = InMemoryChatGPTPlanSessionStore()
        key = try ChatGPTPlanSigningKey()
    }

    override func tearDown() {
        session.invalidateAndCancel()
        ProviderFixtureProtocol.reset()
        defaults.removePersistentDomain(forName: suite)
    }

    private func account(now: Date = Date()) -> ChatGPTPlanAccount {
        ChatGPTPlanAccount(store: store, defaults: defaults, session: session, now: { now }, fetchKeys: { [key] in [key!.kid: key!.publicKey] })
    }

    private func query(_ url: URL) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }

    private func idToken(audience: Any = ChatGPTPlanStandIn.clientID, nonce: String, expires: Date = Date().addingTimeInterval(600),
                         issuer: String = ChatGPTPlan.issuer) throws -> String {
        try key.idToken([
            "iss": issuer, "aud": audience, "sub": "user-fixture", "email": ChatGPTPlanStandIn.email,
            "nonce": nonce, "exp": Int(expires.timeIntervalSince1970), "iat": Int(Date().timeIntervalSince1970),
        ])
    }

    private func tokenReply(nonce: String, scope: String = ChatGPTPlan.scopes.joined(separator: " "), access: String = "fixture-access-1",
                            refresh: String = "fixture-refresh-1") throws -> String {
        let object: [String: Any] = [
            "access_token": access, "refresh_token": refresh, "id_token": try idToken(nonce: nonce),
            "token_type": "Bearer", "expires_in": 3600, "scope": scope,
        ]
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func form(_ body: Data) -> [String: String] {
        var components = URLComponents()
        components.percentEncodedQuery = String(decoding: body, as: UTF8.self)
        return Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }

    /// The documented first authorize request: the registration client ID,
    /// the app's name, the install's host ID, the plan scopes and resource,
    /// a loopback redirect, and a fresh S256 challenge.
    func testFirstSignInRegistersThisInstall() {
        let attempt = account().makeAuthorization(port: 1455)
        let items = query(attempt.url)
        XCTAssertEqual(attempt.url.host, "auth.openai.com")
        XCTAssertEqual(attempt.url.path, "/api/accounts/authorize")
        XCTAssertEqual(items["client_id"], "dynamic_agent_client")
        XCTAssertEqual(items["agent_name_hint"], "WorkFlow")
        XCTAssertEqual(items["response_type"], "code")
        XCTAssertEqual(items["redirect_uri"], "http://127.0.0.1:1455/auth/callback")
        XCTAssertEqual(items["scope"], "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct")
        XCTAssertEqual(items["resource"], "https://api.openai.com/v1")
        XCTAssertEqual(items["code_challenge_method"], "S256")
        XCTAssertEqual(items["code_challenge"], ChatGPTPlanPKCE.challenge(for: attempt.verifier))
        XCTAssertEqual(items["state"], attempt.state)
        XCTAssertEqual(items["nonce"], attempt.nonce)
        XCTAssertNil(items["prompt"])
        XCTAssertNil(items["id_token_hint"])
        let hostID = try? XCTUnwrap(items["ext_agent_host_id"])
        XCTAssertNotNil(hostID?.range(of: #"^urn:uuid:[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"#, options: .regularExpression),
                        "A lowercase UUIDv4 URN")
        XCTAssertFalse(attempt.url.absoluteString.contains("+"), "Spaces are percent-encoded, as OpenAI asks")

        let again = account().makeAuthorization(port: 1455)
        XCTAssertEqual(query(again.url)["ext_agent_host_id"], items["ext_agent_host_id"], "The host ID is kept per install")
        XCTAssertNotEqual(again.state, attempt.state)
        XCTAssertNotEqual(again.nonce, attempt.nonce)
        XCTAssertNotEqual(again.verifier, attempt.verifier)
    }

    /// RFC 7636 appendix B.
    func testPKCEChallengeMatchesTheRFCExample() {
        XCTAssertEqual(ChatGPTPlanPKCE.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
                       "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let verifier = ChatGPTPlanPKCE.randomString()
        XCTAssertEqual(verifier.count, 43)
        XCTAssertNil(verifier.range(of: "[^A-Za-z0-9_-]", options: .regularExpression))
    }

    func testFinishedSignInStoresTheSessionAndReusesTheIssuedClient() async throws {
        let account = account()
        let attempt = account.makeAuthorization(port: 1455)
        ProviderFixtureProtocol.handler = { [self] request, _ in
            .http(status: 200, body: (try? tokenReply(nonce: attempt.nonce)) ?? "")
        }
        let signedIn = try await account.finishSignIn(attempt: attempt, callback: [
            "code": "fixture-code", "state": attempt.state, "client_id": ChatGPTPlanStandIn.clientID,
            "scope": ChatGPTPlan.scopes.joined(separator: " "),
        ])

        let sent = try XCTUnwrap(ProviderFixtureProtocol.requests.first)
        XCTAssertEqual(sent.request.url, ChatGPTPlan.tokenURL)
        XCTAssertEqual(sent.request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
        XCTAssertEqual(form(sent.body), [
            "grant_type": "authorization_code", "client_id": ChatGPTPlanStandIn.clientID, "code": "fixture-code",
            "code_verifier": attempt.verifier, "redirect_uri": "http://127.0.0.1:1455/auth/callback",
            "resource": "https://api.openai.com/v1",
        ], "The code is exchanged with the issued client ID, never dynamic_agent_client")
        XCTAssertEqual(store.stored, signedIn)
        XCTAssertEqual(signedIn.accessToken, "fixture-access-1")
        XCTAssertEqual(signedIn.email, ChatGPTPlanStandIn.email)
        XCTAssertTrue(account.isSignedIn)

        let next = query(account.makeAuthorization(port: 1455).url)
        XCTAssertEqual(next["client_id"], ChatGPTPlanStandIn.clientID)
        XCTAssertNil(next["agent_name_hint"])
        XCTAssertEqual(next["id_token_hint"], signedIn.idToken)
    }

    func testCallbacksThatDoNotMatchTheAttemptAreRefused() {
        let attempt = ChatGPTPlanAuthorization.make(port: 1455, hostID: "urn:uuid:fixture", issuedClientID: nil,
                                                    idTokenHint: nil, loginHint: nil, forceConsent: false)
        let good = ["code": "c", "state": attempt.state, "client_id": ChatGPTPlanStandIn.clientID]
        let cases: [(String, [String: String], ChatGPTPlanSignInError)] = [
            ("another state", good.merging(["state": "forged"]) { $1 }, .stateMismatch),
            ("declined", ["state": attempt.state, "error": "access_denied"], .declined),
            ("no code", ["state": attempt.state, "client_id": ChatGPTPlanStandIn.clientID], .missingCode),
            ("no issued client", ["code": "c", "state": attempt.state], .clientMismatch),
            ("registration client echoed", good.merging(["client_id": "dynamic_agent_client"]) { $1 }, .clientMismatch),
            ("plan scope refused", good.merging(["scope": "openid profile email offline_access"]) { $1 }, .planNotAllowed),
        ]
        for (name, callback, expected) in cases {
            XCTAssertThrowsError(try attempt.resolve(callback: callback), name) { error in
                XCTAssertEqual(error as? ChatGPTPlanSignInError, expected, name)
            }
        }
        let issued = ChatGPTPlanAuthorization.make(port: 1455, hostID: "urn:uuid:fixture", issuedClientID: ChatGPTPlanStandIn.clientID,
                                                   idTokenHint: nil, loginHint: nil, forceConsent: false)
        XCTAssertThrowsError(try issued.resolve(callback: ["code": "c", "state": issued.state, "client_id": "app_other"])) { error in
            XCTAssertEqual(error as? ChatGPTPlanSignInError, .clientMismatch)
        }
    }

    func testDecliningAsksForConsentNextTime() async {
        let account = account()
        let attempt = account.makeAuthorization(port: 1455)
        do {
            _ = try await account.finishSignIn(attempt: attempt, callback: ["state": attempt.state, "error": "access_denied"])
            XCTFail("A decline is not a sign-in")
        } catch {
            XCTAssertEqual(error as? ChatGPTPlanSignInError, .declined)
        }
        XCTAssertTrue(ProviderFixtureProtocol.requests.isEmpty, "Nothing is exchanged")
        XCTAssertEqual(query(account.makeAuthorization(port: 1455).url)["prompt"], "consent")
        XCTAssertNil(store.stored)
    }

    func testTokensWithoutThePlanScopeAreNotKept() async throws {
        let account = account()
        let attempt = account.makeAuthorization(port: 1455)
        ProviderFixtureProtocol.handler = { [self] _, _ in
            .http(status: 200, body: (try? tokenReply(nonce: attempt.nonce, scope: "openid profile email offline_access")) ?? "")
        }
        do {
            _ = try await account.finishSignIn(attempt: attempt, callback: ["code": "c", "state": attempt.state, "client_id": ChatGPTPlanStandIn.clientID])
            XCTFail("Tokens without plan usage are refused")
        } catch {
            XCTAssertEqual(error as? ChatGPTPlanSignInError, .planNotAllowed)
        }
        XCTAssertNil(store.stored)
        XCTAssertFalse(account.isSignedIn)
    }

    func testIDTokenIsCheckedBeforeTheSessionIsKept() throws {
        let keys = [key.kid: key.publicKey]
        let now = Date()
        XCTAssertEqual(try ChatGPTPlanIDToken.validate(try idToken(nonce: "n"), clientID: ChatGPTPlanStandIn.clientID, nonce: "n", keys: keys, now: now),
                       .init(subject: "user-fixture", email: ChatGPTPlanStandIn.email))
        XCTAssertNoThrow(try ChatGPTPlanIDToken.validate(try idToken(audience: ["other", ChatGPTPlanStandIn.clientID], nonce: "n"),
                                                         clientID: ChatGPTPlanStandIn.clientID, nonce: "n", keys: keys, now: now))
        let other = try ChatGPTPlanSigningKey(kid: key.kid)
        let forged = try other.idToken(["iss": ChatGPTPlan.issuer, "aud": ChatGPTPlanStandIn.clientID, "sub": "x", "nonce": "n",
                                        "exp": Int(now.timeIntervalSince1970) + 600])
        let cases: [(String, String, String)] = [
            ("signature", forged, "signature"),
            ("issuer", try idToken(nonce: "n", issuer: "https://auth.example.com"), "issuer"),
            ("audience", try idToken(audience: "app_other", nonce: "n"), "audience"),
            ("expired", try idToken(nonce: "n", expires: now.addingTimeInterval(-1)), "expired"),
            ("nonce", try idToken(nonce: "replayed"), "nonce"),
            ("algorithm", try key.idToken(["iss": ChatGPTPlan.issuer], header: ["alg": "none", "kid": key.kid]), "algorithm"),
            ("malformed", "not-a-jwt", "malformed"),
        ]
        for (name, token, reason) in cases {
            XCTAssertThrowsError(try ChatGPTPlanIDToken.validate(token, clientID: ChatGPTPlanStandIn.clientID, nonce: "n", keys: keys, now: now), name) { error in
                XCTAssertEqual(error as? ChatGPTPlanSignInError, .invalidIDToken(reason), name)
            }
        }
    }

    /// OpenAI's keys arrive as a JWKS document of base64url modulus and
    /// exponent; a key built from one verifies a token the matching
    /// private key signed.
    func testKeysReadFromAJWKSDocumentVerifyTokens() throws {
        let keys = ChatGPTPlanIDToken.keys(fromJWKS: try key.jwks())
        XCTAssertEqual(Array(keys.keys), [key.kid])
        XCTAssertNoThrow(try ChatGPTPlanIDToken.validate(try idToken(nonce: "n"), clientID: ChatGPTPlanStandIn.clientID,
                                                         nonce: "n", keys: keys, now: Date()))
    }

    /// The real loopback listener: bound to 127.0.0.1 only, it answers the
    /// callback path once with the return page and anything else with 404.
    func testLoopbackListenerHandsOverTheCallbackQueryOnce() async throws {
        let listener = try await LoopbackCallbackListener.start(preferredPort: 0, path: "/auth/callback")
        defer { listener.stop() }
        let plain = URLSession(configuration: .ephemeral)
        let base = "http://127.0.0.1:\(listener.port)"

        let (_, missing) = try await plain.data(from: URL(string: "\(base)/favicon.ico")!)
        XCTAssertEqual((missing as? HTTPURLResponse)?.statusCode, 404)

        async let waited = listener.waitForCallback(timeout: 5)
        let (page, response) = try await plain.data(from: URL(string: "\(base)/auth/callback?code=abc&state=s%2B1&scope=openid+email")!)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: page, as: UTF8.self).contains("Back to WorkFlow"))
        let callback = try await waited
        XCTAssertEqual(callback["code"], "abc")
        XCTAssertEqual(callback["state"], "s+1")
        XCTAssertEqual(ChatGPTPlanAuthorization.scopes(in: callback["scope"] ?? ""), ["openid", "email"])
    }

    /// Review finding: closing Settings during a sign-in lost the attempt.
    /// The reopened pane showed signed out with no Cancel, and a sign-in
    /// finished afterwards skipped the switch to the plan and the welcome.
    /// Each Settings opening asks forSettings for its model, so this opens it
    /// twice around one browser sign-in through the real loopback listener,
    /// with the second pane open while the sign-in finishes.
    @MainActor
    func testSignInStartedBeforeSettingsReopensFinishesInTheReopenedPane() async throws {
        let savedProvider = UserDefaults.standard.object(forKey: "cleanupProviderID")
        defer {
            if let savedProvider { UserDefaults.standard.set(savedProvider, forKey: "cleanupProviderID") }
            else { UserDefaults.standard.removeObject(forKey: "cleanupProviderID") }
        }
        AppPreferences.shared.cleanupProviderID = CleanupProviderID.bedrock.rawValue
        let account = account()
        var authorize: URL?
        let browserOpened = expectation(description: "OpenAI's sign-in opened")
        let first = ChatGPTPlanSettingsModel.forSettings(account: account) { url in
            authorize = url
            browserOpened.fulfill()
        }
        first.signIn()
        await fulfillment(of: [browserOpened], timeout: 5)

        let reopened = ChatGPTPlanSettingsModel.forSettings(account: account)
        XCTAssertEqual(reopened.phase, .signingIn, "The reopened pane shows the sign-in still waiting, with Cancel")
        let size = CGSize(width: 720, height: 1400)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        let pane = NSHostingView(rootView: SettingsView(
            selection: .constant(.ai),
            credentials: StoredCredentialStatus(bedrock: { true }, cleanup: { _ in false }, chatGPTPlan: account),
            size: size, chatGPTPlan: reopened
        ))
        window.contentView = pane
        pane.frame = NSRect(origin: .zero, size: size)
        pane.layoutSubtreeIfNeeded()
        settle(pane)
        // While Bedrock is in use, picking another pay-per-use provider
        // switches to it, so the picker here drives the real pane.
        try pick(.openAI, in: pane)
        XCTAssertEqual(AppPreferences.shared.cleanupProviderID, CleanupProviderID.openAI.rawValue)

        let sent = query(try XCTUnwrap(authorize))
        let nonce = try XCTUnwrap(sent["nonce"])
        ProviderFixtureProtocol.handler = { [self] _, _ in .http(status: 200, body: (try? tokenReply(nonce: nonce)) ?? "") }
        let signedIn = expectation(description: "The reopened pane shows the account")
        let watch = reopened.$phase.sink { if $0 == .signedIn(email: ChatGPTPlanStandIn.email) { signedIn.fulfill() } }
        defer { watch.cancel() }
        var callback = URLComponents(string: try XCTUnwrap(sent["redirect_uri"]))!
        callback.queryItems = [
            .init(name: "code", value: "fixture-code"), .init(name: "state", value: sent["state"]),
            .init(name: "client_id", value: ChatGPTPlanStandIn.clientID),
            .init(name: "scope", value: ChatGPTPlan.scopes.joined(separator: " ")),
        ]
        _ = try await URLSession(configuration: .ephemeral).data(from: try XCTUnwrap(callback.url))
        await fulfillment(of: [signedIn], timeout: 5)

        XCTAssertEqual(AppPreferences.shared.cleanupProviderID, CleanupProviderID.chatGPTPlan.rawValue)
        XCTAssertTrue(reopened.showsWelcome, "The reopened pane shows the one-time welcome")
        // With the plan in use, picking a pay-per-use provider in the pane
        // only shows its fields; a pane still holding Bedrock as in use
        // would switch cleanup to it, away from the plan just signed in.
        try pick(.anthropic, in: pane)
        XCTAssertEqual(AppPreferences.shared.cleanupProviderID, CleanupProviderID.chatGPTPlan.rawValue,
                       "The reopened pane treats the plan as in use")
        XCTAssertEqual(store.stored?.accessToken, "fixture-access-1")
    }

    /// Lets SwiftUI apply pending state changes and their onChange actions,
    /// which it does on later turns of the main run loop.
    @MainActor
    private func settle(_ view: NSView) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        view.layoutSubtreeIfNeeded()
    }

    /// Chooses `provider` in the AI pane's pay-per-use picker, as a click would.
    @MainActor
    private func pick(_ provider: CleanupProviderID, in pane: NSView) throws {
        let picker = try XCTUnwrap(popUpButtons(in: pane).first { $0.itemTitles.contains(provider.displayName) })
        let index = picker.indexOfItem(withTitle: provider.displayName)
        // SwiftUI's picker listens to its menu items, not the button's action.
        picker.menu?.performActionForItem(at: index)
        settle(pane)
    }

    private func popUpButtons(in view: NSView) -> [NSPopUpButton] {
        (view as? NSPopUpButton).map { [$0] } ?? view.subviews.flatMap(popUpButtons(in:))
    }

    func testLoopbackListenerTimesOut() async throws {
        let listener = try await LoopbackCallbackListener.start(preferredPort: 0, path: "/auth/callback")
        defer { listener.stop() }
        do {
            _ = try await listener.waitForCallback(timeout: 0.1)
            XCTFail("No callback arrived")
        } catch {
            XCTAssertEqual(error as? ChatGPTPlanSignInError, .timedOut)
        }
    }

    func testTakenPreferredPortFallsBackToAnotherLoopbackPort() async throws {
        let first = try await LoopbackCallbackListener.start(preferredPort: 0, path: "/auth/callback")
        defer { first.stop() }
        let second = try await LoopbackCallbackListener.start(preferredPort: first.port, path: "/auth/callback")
        defer { second.stop() }
        XCTAssertNotEqual(second.port, first.port)
        XCTAssertNotEqual(second.port, 0)
    }

    func testSessionNeverPrintsItsTokens() {
        let session = ChatGPTPlanStandIn.session(accessToken: "secret-access", refreshToken: "secret-refresh")
        for text in [String(describing: session), String(reflecting: session), "\(session)", String(describing: Mirror(reflecting: session).children.map(\.value))] {
            XCTAssertFalse(text.contains("secret-access"), text)
            XCTAssertFalse(text.contains("secret-refresh"), text)
        }
    }
}

// MARK: - Refresh and disconnect

final class ChatGPTPlanTokenTests: XCTestCase {
    private var session: URLSession!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        ProviderFixtureProtocol.reset()
        session = ProviderFixtureProtocol.session()
        suite = "ChatGPTPlanTokenTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        session.invalidateAndCancel()
        ProviderFixtureProtocol.reset()
        defaults.removePersistentDomain(forName: suite)
    }

    private func account(_ store: InMemoryChatGPTPlanSessionStore) -> ChatGPTPlanAccount {
        ChatGPTPlanStandIn.account(store: store, defaults: defaults, session: session)
    }

    private func form(_ body: Data) -> [String: String] {
        var components = URLComponents()
        components.percentEncodedQuery = String(decoding: body, as: UTF8.self)
        return Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }

    private static let rotated = #"{"access_token":"fixture-access-2","refresh_token":"fixture-refresh-2","expires_in":3600,"scope":"openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"}"#

    func testExpiringTokenIsRefreshedAndTheRotatedRefreshTokenKept() async throws {
        let store = InMemoryChatGPTPlanSessionStore(ChatGPTPlanStandIn.session(expiresAt: Date().addingTimeInterval(30)))
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 200, body: Self.rotated) }
        let token = try await account(store).validAccessToken()
        XCTAssertEqual(token, "fixture-access-2")
        XCTAssertEqual(store.stored?.refreshToken, "fixture-refresh-2")
        XCTAssertEqual(form(try XCTUnwrap(ProviderFixtureProtocol.requests.first).body), [
            "grant_type": "refresh_token", "client_id": ChatGPTPlanStandIn.clientID,
            "refresh_token": "fixture-refresh-1", "resource": "https://api.openai.com/v1",
        ])
    }

    func testFreshTokenIsUsedWithoutARefresh() async throws {
        let store = InMemoryChatGPTPlanSessionStore(ChatGPTPlanStandIn.session())
        let token = try await account(store).validAccessToken()
        XCTAssertEqual(token, "fixture-access-1")
        XCTAssertTrue(ProviderFixtureProtocol.requests.isEmpty)
    }

    /// A refresh token rotates, so two requests that both need a refresh
    /// share one; a second refresh with the same token would be "reused".
    func testConcurrentRequestsShareOneRefresh() async throws {
        let store = InMemoryChatGPTPlanSessionStore(ChatGPTPlanStandIn.session(expiresAt: Date().addingTimeInterval(-1)))
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 200, body: Self.rotated) }
        let account = account(store)
        async let first = account.validAccessToken()
        async let second = account.validAccessToken()
        async let third = account.validAccessToken()
        let tokens = try await [first, second, third]
        XCTAssertEqual(tokens, Array(repeating: "fixture-access-2", count: 3))
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 1)
    }

    func testTerminalRefreshErrorsSignOutAndAskToSignInAgain() async throws {
        for code in ChatGPTPlanAccount.terminalRefreshErrors.sorted() + ["invalid_client"] {
            ProviderFixtureProtocol.reset()
            defaults.removePersistentDomain(forName: suite)
            defaults.set(ChatGPTPlanStandIn.clientID, forKey: "chatGPTPlanClientID")
            let store = InMemoryChatGPTPlanSessionStore(ChatGPTPlanStandIn.session(expiresAt: Date().addingTimeInterval(-1)))
            ProviderFixtureProtocol.handler = { _, _ in .http(status: 400, body: #"{"error":"\#(code)"}"#) }
            let account = account(store)
            do {
                _ = try await account.validAccessToken()
                XCTFail(code)
            } catch {
                XCTAssertEqual(error as? ChatGPTPlanError, .signInAgain, code)
            }
            XCTAssertNil(store.stored, code)
            XCTAssertEqual(account.attention.current, .signInAgain, code)
            XCTAssertEqual(account.identity.clientID == nil, code == "invalid_client", "\(code): only an invalid client registers again")
        }
    }

    func testNetworkFailureDuringRefreshKeepsTheSignIn() async throws {
        let store = InMemoryChatGPTPlanSessionStore(ChatGPTPlanStandIn.session(expiresAt: Date().addingTimeInterval(-1)))
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 503, body: "upstream unavailable") }
        let account = account(store)
        do {
            _ = try await account.validAccessToken()
            XCTFail("A failed refresh is an error")
        } catch {
            XCTAssertNotEqual(error as? ChatGPTPlanError, .signInAgain)
        }
        XCTAssertEqual(store.stored?.refreshToken, "fixture-refresh-1", "A passing outage never signs the person out")
        XCTAssertNil(account.attention.current)
    }

    /// Review finding: a request holding an older copy of the session must
    /// not refresh again with the refresh token the first refresh replaced;
    /// OpenAI answers that with refresh_token_reused, which signs out.
    func testLateRequestsUseTheRotatedTokenInsteadOfRefreshingAgain() async throws {
        let store = InMemoryChatGPTPlanSessionStore(ChatGPTPlanStandIn.session(expiresAt: Date().addingTimeInterval(-1)))
        ProviderFixtureProtocol.handler = { [self] _, body in
            form(body)["refresh_token"] == "fixture-refresh-1"
                ? .http(status: 200, body: Self.rotated)
                : .http(status: 400, body: #"{"error":"refresh_token_reused"}"#)
        }
        let account = account(store)
        let tokens = try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0..<12 {
                group.addTask {
                    for _ in 0..<index { await Task.yield() }
                    return try await account.validAccessToken()
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        XCTAssertEqual(Set(tokens), ["fixture-access-2"])
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 1)
        XCTAssertEqual(store.stored?.refreshToken, "fixture-refresh-2")
        let afterRejection = try await account.refreshAfterRejection(of: "fixture-access-1")
        XCTAssertEqual(afterRejection, "fixture-access-2", "A request refused with the old token takes the new one")
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 1)

        // A caller that read the session before the rotation refreshes from
        // that copy after the refresh has ended.
        let replaced = ChatGPTPlanStandIn.session(expiresAt: Date().addingTimeInterval(-1))
        let fromOldCopy = try await account.refresh(from: replaced)
        XCTAssertEqual(fromOldCopy.accessToken, "fixture-access-2")
        let forcedFromOldCopy = try await account.refresh(from: replaced, ignoringEarliest: true)
        XCTAssertEqual(forcedFromOldCopy.accessToken, "fixture-access-2")
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 1, "The replaced refresh token is never sent again")
        XCTAssertEqual(store.stored?.refreshToken, "fixture-refresh-2")
    }

    /// Review finding: a refresh still in flight when the person disconnects
    /// must not save the session back.
    func testRefreshThatEndsAfterDisconnectKeepsTheSessionRemoved() async throws {
        let store = InMemoryChatGPTPlanSessionStore(ChatGPTPlanStandIn.session(expiresAt: Date().addingTimeInterval(-1)))
        let release = DispatchSemaphore(value: 0)
        let refreshArrived = expectation(description: "refresh request sent")
        ProviderFixtureProtocol.handler = { _, _ in
            refreshArrived.fulfill()
            release.wait()
            return .http(status: 200, body: Self.rotated)
        }
        let account = account(store)
        let refreshing = Task { try await account.validAccessToken() }
        await fulfillment(of: [refreshArrived], timeout: 5)
        // The local removal is the step the race is about; disconnect's
        // revoke would wait behind this held reply on URLSession's one
        // protocol thread.
        try account.signOutLocally(needsSignIn: false)
        release.signal()
        do {
            _ = try await refreshing.value
            XCTFail("A refresh that ends after disconnect gives no token")
        } catch {
            XCTAssertEqual(error as? ChatGPTPlanError, .notSignedIn)
        }
        XCTAssertNil(store.stored)
        XCTAssertFalse(account.isSignedIn)
    }

    /// Review finding: disconnecting while a refresh is in flight must revoke
    /// the refresh token that refresh brings back, not the one it replaced.
    func testDisconnectDuringARefreshRevokesTheTokenItBringsBack() async throws {
        let store = InMemoryChatGPTPlanSessionStore(ChatGPTPlanStandIn.session(expiresAt: Date().addingTimeInterval(-1)))
        let refreshArrived = expectation(description: "refresh request sent")
        let earlyRevoke = expectation(description: "revoke sent while the refresh is unanswered")
        earlyRevoke.isInverted = true
        HeldRefreshProtocol.start(refreshArrived: refreshArrived, revokeSent: earlyRevoke)
        let held = HeldRefreshProtocol.session()
        defer { held.invalidateAndCancel() }
        let account = ChatGPTPlanStandIn.account(store: store, defaults: defaults, session: held)
        let refreshing = Task { try await account.validAccessToken() }
        await fulfillment(of: [refreshArrived], timeout: 5)
        let disconnecting = Task { try await account.disconnect() }
        await fulfillment(of: [earlyRevoke], timeout: 0.5)
        HeldRefreshProtocol.answerRefresh(Self.rotated)
        _ = try? await refreshing.value
        let outcome = try await disconnecting.value
        XCTAssertEqual(outcome, .revoked)
        XCTAssertEqual(HeldRefreshProtocol.revoked.map { form($0)["token"] }, ["fixture-refresh-2"])
        XCTAssertNil(store.stored)
        XCTAssertFalse(account.isSignedIn)
    }

    func testDisconnectRevokesTheRefreshTokenThenForgetsTheSession() async throws {
        defaults.set(ChatGPTPlanStandIn.clientID, forKey: "chatGPTPlanClientID")
        let store = InMemoryChatGPTPlanSessionStore(ChatGPTPlanStandIn.session())
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 200, body: "") }
        let account = account(store)
        let hostID = account.identity.hostID
        let outcome = try await account.disconnect()
        XCTAssertEqual(outcome, .revoked)
        let sent = try XCTUnwrap(ProviderFixtureProtocol.requests.first)
        XCTAssertEqual(sent.request.url, ChatGPTPlan.revokeURL)
        XCTAssertEqual(form(sent.body), ["token": "fixture-refresh-1", "token_type_hint": "refresh_token", "client_id": ChatGPTPlanStandIn.clientID])
        XCTAssertNil(store.stored)
        XCTAssertEqual(store.deletes, 1)
        XCTAssertFalse(account.isSignedIn)
        XCTAssertNil(account.attention.current, "A chosen disconnect asks nothing of the person")
        XCTAssertEqual(account.identity.hostID, hostID, "The install keeps its host ID")
        XCTAssertEqual(account.identity.clientID, ChatGPTPlanStandIn.clientID, "and its issued client ID")
    }

    /// A redirect to another server never carries the refresh token, sign-in
    /// code or code verifier there: every chain of up to three redirects over
    /// four addresses, for each request that holds one of them.
    @MainActor
    func testARedirectToAnotherServerIsNeverSentASignInSecret() async {
        let signingIn = account(InMemoryChatGPTPlanSessionStore())
        let attempt = signingIn.makeAuthorization(port: 1455)
        let sends: [(name: String, first: URL, secrets: [String: String], send: () async -> Void)] = [
            ("Sign-in", ChatGPTPlan.tokenURL, ["code": "fixture-code", "code_verifier": attempt.verifier], {
                _ = try? await signingIn.finishSignIn(attempt: attempt, callback: [
                    "code": "fixture-code", "state": attempt.state, "client_id": ChatGPTPlanStandIn.clientID,
                ])
            }),
            ("Refresh", ChatGPTPlan.tokenURL, ["refresh_token": "fixture-refresh-1"], { [self] in
                let expired = ChatGPTPlanStandIn.session(expiresAt: .distantPast)
                _ = try? await account(InMemoryChatGPTPlanSessionStore(expired)).validAccessToken()
            }),
            ("Disconnect", ChatGPTPlan.revokeURL, ["token": "fixture-refresh-1"], { [self] in
                _ = try? await account(InMemoryChatGPTPlanSessionStore(ChatGPTPlanStandIn.session())).disconnect()
            }),
        ]
        let own = "https://auth.openai.com/moved"
        let addresses = [own, "https://b.example/moved", "https://auth.openai.com.b.example/moved", "https://auth.openai.com:8443/moved"]
        let chains = addresses.flatMap { first in
            [[first]] + addresses.flatMap { second in [[first, second]] + addresses.map { [first, second, $0] } }
        }
        for (name, first, secrets, send) in sends {
            for chain in chains {
                ProviderFixtureProtocol.reset()
                ProviderFixtureProtocol.handler = { _, _ in
                    let step = ProviderFixtureProtocol.requests.count
                    return step > chain.count ? .http(status: 200, body: Self.rotated) : .redirect(to: chain[step - 1])
                }
                await send()
                let arrived = ProviderFixtureProtocol.requests
                XCTAssertEqual(arrived.map { $0.request.url?.absoluteString }, [first.absoluteString] + chain.prefix { $0 == own },
                               "\(name) stops before another server on \(chain)")
                XCTAssertEqual(arrived.map { form($0.body).filter { secrets.keys.contains($0.key) } },
                               Array(repeating: secrets, count: arrived.count), "\(name) holds its secret on \(chain)")
            }
        }
    }

    func testDisconnectStillForgetsTheSessionWhenOpenAIIsUnreachable() async throws {
        let store = InMemoryChatGPTPlanSessionStore(ChatGPTPlanStandIn.session())
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 500, body: "") }
        let outcome = try await account(store).disconnect()
        XCTAssertEqual(outcome, .signedOutLocally)
        XCTAssertNil(store.stored)
    }
}

/// Keeps the token endpoint's reply until `answerRefresh` without blocking
/// the one thread URLSession starts URL protocols on, so a revoke can go out
/// while a refresh is unanswered; answers each revoke with 200 and keeps its body.
private final class HeldRefreshProtocol: URLProtocol {
    private static var heldRefresh: HeldRefreshProtocol?
    private static var refreshArrived: XCTestExpectation?
    private static var revokeSent: XCTestExpectation?
    private(set) static var revoked: [Data] = []

    static func start(refreshArrived: XCTestExpectation, revokeSent: XCTestExpectation) {
        heldRefresh = nil
        revoked = []
        self.refreshArrived = refreshArrived
        self.revokeSent = revokeSent
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HeldRefreshProtocol.self]
        return URLSession(configuration: configuration)
    }

    static func answerRefresh(_ body: String) {
        revokeSent = nil
        heldRefresh?.answer(status: 200, body: body)
        heldRefresh = nil
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if request.url == ChatGPTPlan.tokenURL {
            Self.heldRefresh = self
            Self.refreshArrived?.fulfill()
            return
        }
        Self.revoked.append(ProviderFixtureProtocol.body(of: request))
        Self.revokeSent?.fulfill()
        answer(status: 200, body: "")
    }

    override func stopLoading() {}

    private func answer(status: Int, body: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

// MARK: - Responses transport

final class ChatGPTPlanTransportTests: XCTestCase {
    private var session: URLSession!
    private var defaults: UserDefaults!
    private var suite: String!
    private var saved: [String: Any?] = [:]
    private let preferenceKeys = ["cleanupProviderID", "chatGPTPlanModelID", "chatGPTPlanReasoningEffort", "chatGPTPlanTimeoutSeconds",
                                  "claudePlanModelID", "claudePlanTimeoutSeconds"]

    override func setUp() {
        ProviderFixtureProtocol.reset()
        session = ProviderFixtureProtocol.session()
        suite = "ChatGPTPlanTransportTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        for key in preferenceKeys { saved[key] = UserDefaults.standard.object(forKey: key) }
        AppPreferences.shared.cleanupProviderID = CleanupProviderID.chatGPTPlan.rawValue
        AppPreferences.shared.chatGPTPlanModelID = "gpt-6-mini"
        AppPreferences.shared.chatGPTPlanReasoningEffort = OpenAIReasoningEffort.none.rawValue
        AppPreferences.shared.chatGPTPlanTimeoutSeconds = 2
    }

    override func tearDown() {
        for key in preferenceKeys {
            if let value = saved[key] ?? nil { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        session.invalidateAndCancel()
        ProviderFixtureProtocol.reset()
        defaults.removePersistentDomain(forName: suite)
    }

    /// The stored sign-in's token expires an hour after the account's own
    /// clock, not the wall clock, so a test set at a fixed date sends its
    /// request instead of refreshing a token that date has outlived.
    private func account(_ store: InMemoryChatGPTPlanSessionStore? = nil,
                         now: Date = Date()) -> ChatGPTPlanAccount {
        ChatGPTPlanStandIn.account(
            store: store ?? InMemoryChatGPTPlanSessionStore(ChatGPTPlanStandIn.session(expiresAt: now.addingTimeInterval(3600))),
            defaults: defaults, session: session, now: { now }
        )
    }

    private func environment(_ account: ChatGPTPlanAccount, keys: [CleanupCredentialAccount: String] = [:]) -> CleanupProviderFactory.Environment {
        CleanupProviderFactory.Environment(
            loadBedrockKey: { XCTFail("Bedrock's key must not be read"); return nil },
            loadCleanupKey: { keys[$0].map { SavedCleanupKey(value: $0) } },
            session: session,
            chatGPTPlan: account
        )
    }

    private func pipeline(_ environment: CleanupProviderFactory.Environment) -> (TranscriptCleanupPipeline, () -> [String?]) {
        var failures: [String?] = []
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { true },
            providerResolver: { try CleanupProviderFactory.makeSelected(environment: environment) },
            vocabularyProvider: { [] },
            appRuleProvider: { _ in nil },
            bedrockBudgetProvider: { XCTFail("Only Bedrock reads the Bedrock stop"); return nil },
            filterProvider: { .builtIn(.everyday) },
            failureRecorder: { failures.append($0) }
        )
        return (pipeline, { failures })
    }

    /// A streamed Responses reply, as server-sent events.
    static func stream(_ text: String, input: Int = 41, output: Int = 9) -> String {
        let pieces = [String(text.prefix(text.count / 2)), String(text.dropFirst(text.count / 2))]
        var events = [#"event: response.created"#, #"data: {"type":"response.created","response":{"id":"resp_fixture"}}"#, ""]
        for piece in pieces {
            let delta = String(decoding: try! JSONSerialization.data(withJSONObject: ["type": "response.output_text.delta", "delta": piece]), as: UTF8.self)
            events += ["event: response.output_text.delta", "data: \(delta)", ""]
        }
        events += ["event: response.completed",
                   #"data: {"type":"response.completed","response":{"id":"resp_fixture","usage":{"input_tokens":\#(input),"output_tokens":\#(output)}}}"#, ""]
        return events.joined(separator: "\n")
    }

    static func planError(_ code: String, status: Int) -> ProviderFixtureProtocol.Reply {
        .http(status: status, body: #"{"error":{"type":"invalid_request_error","code":"\#(code)","message":"fixture \#(code)","param":null}}"#)
    }

    func testCleanupSendsTheDocumentedPlanRequest() async throws {
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 200, body: Self.stream("Send the report to Dana by Friday."),
                                                          headers: ["Content-Type": "text/event-stream"]) }
        let (pipeline, failures) = pipeline(environment(account()))
        let outcome = await pipeline.finalize("um send the report to dana by friday")

        XCTAssertEqual(outcome.text, "Send the report to Dana by Friday.")
        XCTAssertEqual(outcome.source, .chatGPTPlan)
        XCTAssertEqual(outcome.inputTokens, 41)
        XCTAssertEqual(outcome.outputTokens, 9)
        XCTAssertEqual(outcome.modelID, "gpt-6-mini")
        XCTAssertEqual(failures(), [nil])

        let sent = try XCTUnwrap(ProviderFixtureProtocol.requests.first)
        XCTAssertEqual(sent.request.url?.absoluteString, "https://api.openai.com/v1/responses")
        XCTAssertEqual(sent.request.httpMethod, "POST")
        XCTAssertEqual(sent.request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-access-1")
        XCTAssertEqual(sent.request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
        let json = ProviderFixtureProtocol.json(sent.body)
        XCTAssertEqual(Set(json.keys), ["model", "instructions", "input", "stream", "store", "reasoning"])
        XCTAssertEqual(json["model"] as? String, "gpt-6-mini")
        XCTAssertEqual(json["store"] as? Bool, false)
        XCTAssertEqual(json["stream"] as? Bool, true)
        XCTAssertFalse((json["instructions"] as? String ?? "").isEmpty, "The system prompt travels as instructions")
        let input = try XCTUnwrap(json["input"] as? [[String: Any]])
        XCTAssertEqual(input.map { $0["role"] as? String }, ["user"])
        XCTAssertEqual((json["reasoning"] as? [String: Any])?["effort"] as? String, "none")
        for field in ["max_output_tokens", "temperature", "top_p", "metadata", "user", "truncation", "previous_response_id",
                      "background", "conversation", "prompt_cache_retention", "safety_identifier"] {
            XCTAssertNil(json[field], "\(field) is refused for plan usage")
        }
    }

    /// "All 8 providers stay": the plan's Test in Settings still reaches it.
    @MainActor
    func testSettingsTestReachesThePlanAndReportsItsTokens() async {
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 200, body: Self.stream("This is a WorkFlow connection test."),
                                                          headers: ["Content-Type": "text/event-stream"]) }
        let model = ChatGPTPlanSettingsModel(account: account(), models: [], session: session)
        await model.test()

        XCTAssertEqual(model.status, "Connected · 50 tokens from your plan for this test.")
        XCTAssertEqual(ProviderFixtureProtocol.requests.map { $0.request.url?.absoluteString }, ["https://api.openai.com/v1/responses"])
    }

    func testNotSentReasoningOmitsTheField() throws {
        let body = try ChatGPTPlanCleanupService.requestBody(
            ProviderChatRequest(systemPrompt: "s", messages: [ProviderChatMessage(role: .user, content: "u"),
                                                              ProviderChatMessage(role: .assistant, content: "a"),
                                                              ProviderChatMessage(role: .user, content: "u2")], maxOutputTokens: 50),
            model: "gpt-6", reasoningEffort: .notSent
        )
        let json = ProviderFixtureProtocol.json(body)
        XCTAssertNil(json["reasoning"])
        XCTAssertNil(json["max_output_tokens"], "A chat's token limit is never sent to plan usage")
        XCTAssertEqual((json["input"] as? [[String: Any]])?.map { $0["role"] as? String }, ["user", "assistant", "user"],
                       "History is resent in input; previous_response_id is never used")
    }

    func testPlanErrorsKeepTheOriginalTranscriptAndTellSettings() async throws {
        let spoken = "um send the report to dana by friday"
        let cases: [(String, ProviderFixtureProtocol.Reply, ChatGPTPlanAttention?)] = [
            ("allowance used up", Self.planError("subscription_sharing_usage_limit_exceeded", status: 429), .usageLimitReached(since: Date(timeIntervalSince1970: 1_800_000_000))),
            ("not eligible", Self.planError("subscription_sharing_user_not_eligible", status: 403), .notEligible),
            ("usage unavailable", Self.planError("subscription_sharing_usage_unavailable", status: 503), nil),
            ("unsupported capability", Self.planError("subscription_sharing_unsupported_capability", status: 400), nil),
            ("detail before the stream", .http(status: 500, body: #"{"detail":"Internal error"}"#), nil),
            ("allowance used up mid-stream", .http(status: 200, body: "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Send\"}\n\ndata: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"subscription_sharing_usage_limit_exceeded\",\"message\":\"x\"}}}\n\n"), .usageLimitReached(since: Date(timeIntervalSince1970: 1_800_000_000))),
            ("failed in the stream", .http(status: 200, body: "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"server_error\",\"message\":\"x\"}}}\n\n"), nil),
            ("incomplete", .http(status: 200, body: "data: {\"type\":\"response.incomplete\",\"response\":{}}\n\n"), nil),
            ("stream ended early", .http(status: 200, body: "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Send the\"}\n\n"), nil),
        ]
        for (name, reply, attention) in cases {
            ProviderFixtureProtocol.reset()
            defaults.removePersistentDomain(forName: suite)
            ProviderFixtureProtocol.handler = { _, _ in reply }
            let account = account(now: Date(timeIntervalSince1970: 1_800_000_000))
            let (pipeline, failures) = pipeline(environment(account))
            let outcome = await pipeline.finalize(spoken)
            XCTAssertEqual(outcome.text, "Send the report to dana by friday", name)
            XCTAssertEqual(outcome.source, .rawFallback, name)
            XCTAssertEqual(failures(), [TranscriptCleanupPipeline.safeFailureMessage], name)
            // A 503 or 500 before the stream, or a reply that cannot be used,
            // gets one second try. A used-up allowance or a refused account
            // would only be refused again.
            let askedAgain = ["usage unavailable", "detail before the stream", "failed in the stream", "incomplete", "stream ended early"]
            let tries = askedAgain.contains(name) ? 2 : 1
            XCTAssertEqual(ProviderFixtureProtocol.requests.map { $0.request.url }, Array(repeating: ChatGPTPlan.responsesURL, count: tries),
                           "\(name) reaches the Responses API \(tries) times, with no token refresh first")
            XCTAssertEqual(account.attention.current, attention, name)
            XCTAssertTrue(account.isSignedIn, "\(name) keeps the sign-in")
        }
    }

    func testUsedUpAllowancePausesRequestsForFifteenMinutes() async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        defaults.removePersistentDomain(forName: suite)
        ProviderFixtureProtocol.handler = { _, _ in Self.planError("subscription_sharing_usage_limit_exceeded", status: 429) }
        _ = await pipeline(environment(account(now: start))).0.finalize("first dictation")
        XCTAssertEqual(ProviderFixtureProtocol.requests.map { $0.request.url }, [ChatGPTPlan.responsesURL])

        let paused = await pipeline(environment(account(now: start.addingTimeInterval(14 * 60)))).0.finalize("second dictation")
        XCTAssertEqual(paused.text, "second dictation")
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 1, "Within the pause nothing is sent")

        ProviderFixtureProtocol.handler = { _, _ in .http(status: 200, body: Self.stream("Third dictation.")) }
        let later = account(now: start.addingTimeInterval(16 * 60))
        let resumed = await pipeline(environment(later)).0.finalize("third dictation")
        XCTAssertEqual(resumed.text, "Third dictation.")
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 2)
        XCTAssertNil(later.attention.current, "A reply that goes through clears the notice")
    }

    func testRefusedTokenIsRefreshedOnceThenRetried() async throws {
        ProviderFixtureProtocol.handler = { request, _ in
            if request.url == ChatGPTPlan.tokenURL {
                return .http(status: 200, body: #"{"access_token":"fixture-access-2","refresh_token":"fixture-refresh-2","expires_in":3600}"#)
            }
            return request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-access-2"
                ? .http(status: 200, body: Self.stream("Send it."))
                : .http(status: 401, body: #"{"error":{"code":null,"message":"expired"}}"#)
        }
        let store = InMemoryChatGPTPlanSessionStore(ChatGPTPlanStandIn.session())
        let outcome = await pipeline(environment(account(store))).0.finalize("send it")
        XCTAssertEqual(outcome.text, "Send it.")
        XCTAssertEqual(ProviderFixtureProtocol.requests.map { $0.request.url?.path }, ["/v1/responses", "/api/accounts/oauth/token", "/v1/responses"])
        XCTAssertEqual(store.stored?.refreshToken, "fixture-refresh-2")
    }

    func testInvalidUserSignsOutAndAsksToSignInAgain() async throws {
        ProviderFixtureProtocol.handler = { request, _ in
            request.url == ChatGPTPlan.tokenURL
                ? .http(status: 400, body: #"{"error":"refresh_token_invalidated"}"#)
                : Self.planError("subscription_sharing_invalid_user", status: 401)
        }
        let store = InMemoryChatGPTPlanSessionStore(ChatGPTPlanStandIn.session())
        let account = account(store)
        let outcome = await pipeline(environment(account)).0.finalize("send it")
        XCTAssertEqual(outcome.text, "send it")
        XCTAssertNil(store.stored)
        XCTAssertEqual(account.attention.current, .signInAgain)
    }

    func testSignedOutPlanSendsNothingAndKeepsTheTranscript() async throws {
        let account = account(InMemoryChatGPTPlanSessionStore())
        XCTAssertThrowsError(try CleanupProviderFactory.makeSelectedChat(environment: environment(account))) { error in
            XCTAssertEqual(error as? ChatGPTPlanError, .notSignedIn)
        }
        let outcome = await pipeline(environment(account)).0.finalize("send it")
        XCTAssertEqual(outcome.text, "send it")
        XCTAssertTrue(ProviderFixtureProtocol.requests.isEmpty)
    }

    /// Draft and Learn ask the selected provider for a bounded chat;
    /// with the plan selected, that chat goes to the plan too.
    @MainActor
    func testCreateWithAIDraftsThroughThePlan() async throws {
        let draft = #"{"message":"Here is a filter.","filter":{"name":"Standup notes","base_mode":"writing","instructions":"Write short bullet points.","digits":false}}"#
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 200, body: Self.stream(draft)) }
        let env = environment(account())
        let assistant = FilterAssistantSession(
            target: .new,
            destination: CleanupProviderFactory.selectedDestination(),
            chatResolver: { try CleanupProviderFactory.makeSelectedChat(environment: env) },
            budgetProvider: { XCTFail("Only Bedrock reads the Bedrock stop"); return nil },
            defaults: defaults
        )
        assistant.request = "Short bullet points for standup."
        let answered = expectation(description: "the assistant finished its reply")
        let watch = assistant.$isGenerating.dropFirst().filter { !$0 }.sink { _ in answered.fulfill() }
        defer { watch.cancel() }
        assistant.send()
        await fulfillment(of: [answered], timeout: 5)
        XCTAssertNil(assistant.errorMessage)
        XCTAssertEqual(assistant.proposal?.name, "Standup notes")
        let sent = try XCTUnwrap(ProviderFixtureProtocol.requests.first)
        XCTAssertEqual(sent.request.url, ChatGPTPlan.responsesURL)
        XCTAssertEqual(ProviderFixtureProtocol.json(sent.body)["instructions"] as? String, FilterAssistantPrompt.systemPrompt)
    }

    func testModelListKeepsOpenAIsOrderAndDropsHiddenModels() async throws {
        ProviderFixtureProtocol.handler = { _, _ in
            .http(status: 200, body: #"{"models":[{"slug":"gpt-6-mini","display_name":"GPT-6 mini","visibility":"list"},{"slug":"internal","display_name":"Internal","visibility":"hide"},{"slug":"gpt-6","display_name":"GPT-6","visibility":"list"}]}"#)
        }
        let models = try await ChatGPTPlanCleanupService.listModels(account: account())
        XCTAssertEqual(models.map(\.slug), ["gpt-6-mini", "gpt-6"])
        XCTAssertEqual(models.map(\.title), ["GPT-6 mini", "GPT-6"])
        let sent = try XCTUnwrap(ProviderFixtureProtocol.requests.first)
        XCTAssertEqual(sent.request.url, ChatGPTPlan.modelsURL)
        XCTAssertEqual(sent.request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-access-1")
    }

    /// Claude plan credits use a key from the plan's linked Console
    /// organization, kept under its own Keychain account and sent as
    /// Anthropic's x-api-key.
    func testClaudePlanCreditsUseTheirOwnKeyOnTheMessagesAPI() async throws {
        let planKey = ["sk", "ant", "api03", "PLANfixture" + String(repeating: "3", count: 20)].joined(separator: "-")
        AppPreferences.shared.cleanupProviderID = CleanupProviderID.claudePlan.rawValue
        AppPreferences.shared.claudePlanModelID = "claude-haiku-5-5"
        AppPreferences.shared.claudePlanTimeoutSeconds = 2
        var read: [CleanupCredentialAccount] = []
        let env = CleanupProviderFactory.Environment(
            loadBedrockKey: { XCTFail("Bedrock's key must not be read"); return nil },
            loadCleanupKey: { read.append($0); return SavedCleanupKey(value: $0 == .claudePlan ? planKey : "another-provider-key") },
            session: session,
            chatGPTPlan: account()
        )
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 200, body: ProviderFixtureReplies.anthropicText("Send the report.")) }
        let outcome = await pipeline(env).0.finalize("send the report")
        XCTAssertEqual(outcome.text, "Send the report.")
        XCTAssertEqual(outcome.source, .claudePlan)
        XCTAssertEqual(read, [.claudePlan])
        let sent = try XCTUnwrap(ProviderFixtureProtocol.requests.first)
        XCTAssertEqual(sent.request.url, AnthropicCleanupService.endpoint)
        XCTAssertEqual(sent.request.value(forHTTPHeaderField: "x-api-key"), planKey)
        XCTAssertEqual(ProviderFixtureProtocol.json(sent.body)["model"] as? String, "claude-haiku-5-5")
        XCTAssertEqual(CleanupCredentialAccount.claudePlan.rawValue, "claude-plan", "Its own Keychain account, apart from the pay-per-use Anthropic key")
    }
}
