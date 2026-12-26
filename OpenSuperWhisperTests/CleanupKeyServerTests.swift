import AppKit
import Network
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

// The goal for every test here: WorkFlow sends a saved AI key only to the
// server it was saved for, also after a failed test, and what was dictated
// only to the server cleanup is set to. A person whose address never changed
// keeps working without typing the key again.

/// Keychain items kept in memory, with made-up keys.
private final class MemoryKeychain {
    private(set) var items: [String: SavedCleanupKey] = [:]
    var refusesServer = false

    static let service = "com.picturesuo.WorkFlow.cleanup"
    static let legacyService = "com.picturesuo.Chat.cleanup"

    var keychain: CleanupKeychain {
        CleanupKeychain(
            load: { [unowned self] in items["\($0)/\($1)"] },
            save: { [unowned self] in items["\($1)/\($2)"] = $0 },
            setServer: { [unowned self] server, service, account in
                if refusesServer { throw BedrockCredentialStoreError.keychain(errSecInteractionNotAllowed) }
                items["\(service)/\(account)"]?.server = server
            },
            delete: { [unowned self] in items["\($0)/\($1)"] = nil }
        )
    }

    subscript(account: CleanupCredentialAccount, service service: String = MemoryKeychain.service) -> SavedCleanupKey? {
        get { items["\(service)/\(account.rawValue)"] }
        set { items["\(service)/\(account.rawValue)"] = newValue }
    }

    func credentials() -> StoredCredentialStatus {
        StoredCredentialStatus(
            bedrock: { false },
            cleanup: { [keychain] in ((try? CleanupCredentialStore.loadAPIKey(for: $0, in: keychain)) ?? nil) != nil },
            cleanupServer: { [keychain] in (try? CleanupCredentialStore.loadAPIKey(for: $0, in: keychain))??.server },
            cleanupKeychain: keychain,
            chatGPTPlan: ChatGPTPlanStandIn.account()
        )
    }
}

@MainActor
class CleanupKeyServerCase: XCTestCase {
    private static let preferenceKeys = [
        "cleanupProviderID", "bedrockCleanupEnabled", "openAICompatibleBaseURL", "openAICompatibleModelID",
        "azureOpenAIEndpoint", "azureOpenAIDeployment", "chatGPTPlanModelID",
    ]
    private var savedPreferences: [String: Any] = [:]
    fileprivate let memory = MemoryKeychain()

    override func setUp() async throws {
        try await super.setUp()
        for key in Self.preferenceKeys { savedPreferences[key] = UserDefaults.standard.object(forKey: key) }
        let prefs = AppPreferences.shared
        prefs.bedrockCleanupEnabled = true
        prefs.openAICompatibleModelID = "fixture-model"
        prefs.openAICompatibleTimeoutSeconds = 5
        prefs.azureOpenAIDeployment = "fixture-deployment"
        prefs.azureOpenAITimeoutSeconds = 5
    }

    override func tearDown() async throws {
        AppPreferences.shared.fixed = FixedSettings()
        for key in Self.preferenceKeys {
            if let value = savedPreferences[key] { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        try await super.tearDown()
    }

    /// One dictation through the production pipeline and factory.
    fileprivate func dictate(session: URLSession? = nil, plan: ChatGPTPlanAccount? = nil) async -> TranscriptCleanupOutcome {
        var environment = CleanupProviderFactory.Environment.saved(in: memory.keychain)
        if let session { environment.session = session }
        if let plan { environment.chatGPTPlan = plan }
        environment.loadBedrockKey = { "made-up-a" }
        return await TranscriptCleanupPipeline(
            isEnabled: { true },
            providerResolver: { [environment] in try CleanupProviderFactory.makeSelected(environment: environment) },
            vocabularyProvider: { [] },
            bedrockBudgetProvider: { nil },
            filterProvider: { .builtIn(.everyday) },
            failureRecorder: { _ in }
        ).finalize("um send the report")
    }
}

// MARK: - Azure and the store

@MainActor
final class CleanupKeyServerTests: CleanupKeyServerCase {
    private var session: URLSession!
    private var sentKeys: [[String?]] {
        ProviderFixtureProtocol.requests.map { [$0.request.url?.host, $0.request.value(forHTTPHeaderField: "api-key")] }
    }

    override func setUp() async throws {
        try await super.setUp()
        ProviderFixtureProtocol.reset()
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 200, body: ProviderFixtureReplies.openAI("Send the report.")) }
        session = ProviderFixtureProtocol.session()
        AppPreferences.shared.cleanupProviderID = CleanupProviderID.azureOpenAI.rawValue
    }

    override func tearDown() async throws {
        session.invalidateAndCancel()
        ProviderFixtureProtocol.reset()
        try await super.tearDown()
    }

    func testAnAzureKeyGoesOnlyToTheResourceItWasSavedFor() async {
        let prefs = AppPreferences.shared
        memory[.azureOpenAI] = SavedCleanupKey(value: "made-up-a", server: "https://a.openai.azure.com")
        prefs.azureOpenAIEndpoint = "https://b.openai.azure.com"

        let changed = await dictate(session: session)
        XCTAssertEqual(changed.source, .rawFallback)
        XCTAssertEqual(sentKeys, [], "Resource B is sent nothing")

        // The same server under another spelling and path.
        prefs.azureOpenAIEndpoint = " HTTPS://A.openai.azure.com:443/openai/v1/ "
        let back = await dictate(session: session)
        XCTAssertEqual(back.source, .azureOpenAI)
        XCTAssertEqual(sentKeys, [["A.openai.azure.com", "made-up-a"]])
    }

    func testAnAzureKeySavedByAnOlderVersionKeepsWorkingAndStaysWithItsResource() async {
        let prefs = AppPreferences.shared
        memory[.azureOpenAI] = SavedCleanupKey(value: "made-up-a")
        prefs.azureOpenAIEndpoint = "https://a.openai.azure.com"

        let first = await dictate(session: session)
        XCTAssertEqual(first.source, .azureOpenAI)
        prefs.azureOpenAIEndpoint = "https://b.openai.azure.com"
        let changed = await dictate(session: session)
        XCTAssertEqual(changed.source, .rawFallback)
        XCTAssertEqual(sentKeys, [["a.openai.azure.com", "made-up-a"]])
    }

    /// A redirect to another server never carries dictated words, a saved key
    /// or a sign-in token there, for each request that holds one of them, and
    /// a redirect within the provider's own server is still followed. The
    /// stand-in carries every header along; macOS drops `Authorization` on any
    /// redirect.
    func testARedirectToAnotherServerIsNeverSentTheWordsOrTheKey() async {
        let prefs = AppPreferences.shared
        prefs.azureOpenAIEndpoint = "https://a.example"
        prefs.openAICompatibleBaseURL = "https://a.example/v1"
        prefs.ollamaBaseURL = "http://localhost:11434"
        prefs.chatGPTPlanModelID = "fixture-model"
        for account in [CleanupCredentialAccount.azureOpenAI, .openAICompatible] {
            memory[account] = SavedCleanupKey(value: "made-up-a", server: "https://a.example")
        }
        for account in [CleanupCredentialAccount.openAI, .anthropic, .claudePlan] { memory[account] = SavedCleanupKey(value: "made-up-a") }
        let plan = ChatGPTPlanStandIn.account(ChatGPTPlanStandIn.session(accessToken: "made-up-a"), session: session)
        func holds(_ words: String?, _ keyHeader: String?) -> (URLRequest, Data) -> Bool {
            { request, body in
                if let words, !String(decoding: body, as: UTF8.self).contains(words) { return false }
                guard let keyHeader else { return true }
                return request.value(forHTTPHeaderField: keyHeader)?.hasSuffix("made-up-a") == true
            }
        }

        let openAI = ProviderFixtureReplies.openAI("Send the report."), anthropic = ProviderFixtureReplies.anthropicText("Send the report.")
        let cleanups: [(provider: CleanupProviderID, server: String, keyHeader: String?, reply: String)] = [
            (.bedrock, "https://bedrock-runtime.us-east-1.amazonaws.com", "Authorization",
             #"{"output":{"message":{"content":[{"text":"Send the report."}]}},"stopReason":"end_turn"}"#),
            (.ollama, "http://localhost:11434", nil, #"{"message":{"content":"Send the report."},"done_reason":"stop"}"#),
            (.openAICompatible, "https://a.example", "Authorization", openAI),
            (.azureOpenAI, "https://a.example", "api-key", openAI),
            (.openAI, "https://api.openai.com", "Authorization", openAI),
            (.anthropic, "https://api.anthropic.com", "x-api-key", anthropic),
            (.claudePlan, "https://api.anthropic.com", "x-api-key", anthropic),
            (.chatGPTPlan, "https://api.openai.com", "Authorization", ChatGPTPlanTransportTests.stream("Send the report.")),
        ]
        XCTAssertEqual(Set(cleanups.map(\.provider)), Set(CleanupProviderID.allCases))
        for (provider, server, keyHeader, reply) in cleanups {
            prefs.cleanupProviderID = provider.rawValue
            await assertRedirectsStay(on: server, "\(provider) cleanup", reply: reply, isWhole: holds("send the report", keyHeader)) { isAnswered in
                let text = await dictate(session: session, plan: plan).text
                // Only the provider's reply ends in a period; the app's own tidied text does not.
                XCTAssertEqual(text, isAnswered ? "Send the report." : "Send the report", "\(provider) cleanup")
            }
        }
        await assertRedirectsStay(on: "https://api.openai.com", "ChatGPT plan model list", reply: #"{"models":[]}"#,
                                  isWhole: holds(nil, "Authorization")) { isAnswered in
            let models = try? await ChatGPTPlanCleanupService.listModels(account: plan)
            XCTAssertEqual(models, isAnswered ? [] : nil)
        }
        let found = ProviderFixtureReplies.anthropic([
            ["type": "web_search_tool_result", "content": []], ["type": "text", "text": "<name>Vercel</name>"],
        ])
        await assertRedirectsStay(on: "https://api.anthropic.com", "Name lookup", reply: found, isWhole: holds("Ask Versel.", "x-api-key")) { isAnswered in
            let name = try? await AnthropicNameSearch(session: session, timeout: 2).spelling(of: "Versel", in: "Ask Versel.", key: "made-up-a")
            XCTAssertEqual(name, isAnswered ? "Vercel" : nil)
        }
    }

    func testARefusedKeyNamesTheServerItIsFor() {
        AppPreferences.shared.azureOpenAIEndpoint = "https://b.openai.azure.com"
        for (server, name) in [("https://a.openai.azure.com", "a.openai.azure.com"), ("https://a.example:8443", "a.example:8443"),
                               ("", "another server")] {
            memory[.azureOpenAI] = SavedCleanupKey(value: "made-up-a", server: server)
            XCTAssertThrowsError(try CleanupProviderFactory.make(.azureOpenAI, environment: .saved(in: memory.keychain))) {
                XCTAssertEqual($0.localizedDescription, "The saved key is only for \(name). Enter this server’s key in Settings › AI.")
            }
        }
    }

    func testAnotherPortOrSchemeIsAnotherServer() throws {
        func server(_ address: String) throws -> String {
            try OpenAIChatCleanupService.server(providerID: .openAICompatible, baseURL: address)
        }
        XCTAssertEqual(try server("https://API.example.com/v1/"), "https://api.example.com")
        XCTAssertEqual(try server("https://api.example.com:443/v2"), "https://api.example.com")
        XCTAssertEqual(try server("https://api.example.com:8443/v1"), "https://api.example.com:8443")
        XCTAssertEqual(try server("http://localhost:1234/v1"), "http://localhost:1234")
        XCTAssertEqual(try server("https://localhost:1234/v1"), "https://localhost:1234")
    }

    /// Without the record a later address change would claim the key, so an
    /// old key waits, unsent, until its server can be recorded.
    func testAnOlderKeyIsNotUsedUntilItsServerIsRecorded() async {
        memory[.azureOpenAI] = SavedCleanupKey(value: "made-up-a")
        memory.refusesServer = true
        AppPreferences.shared.azureOpenAIEndpoint = "https://a.openai.azure.com"
        let refused = await dictate(session: session)
        XCTAssertEqual(refused.source, .rawFallback)
        XCTAssertEqual(sentKeys, [])

        memory.refusesServer = false
        let retried = await dictate(session: session)
        XCTAssertEqual(retried.source, .azureOpenAI)
        XCTAssertEqual(memory[.azureOpenAI]?.server, "https://a.openai.azure.com")
    }

    /// A half-typed address says nothing about whose key it is.
    func testAnOlderKeyFoundBesideAnUnusableAddressIsNeverSent() async {
        memory[.azureOpenAI] = SavedCleanupKey(value: "made-up-a")
        AppPreferences.shared.azureOpenAIEndpoint = "https://"
        _ = await dictate(session: session)
        AppPreferences.shared.azureOpenAIEndpoint = "https://b.openai.azure.com"
        _ = await dictate(session: session)
        XCTAssertEqual(sentKeys, [])
    }

    func testAKeyFromAnEarlierAppNameMovesWithItsServer() throws {
        AppPreferences.shared.openAICompatibleBaseURL = "https://a.example/v1"
        memory[.openAICompatible, service: MemoryKeychain.legacyService] = SavedCleanupKey(value: "made-up-a")
        let key = try CleanupCredentialStore.loadAPIKey(for: .openAICompatible, in: memory.keychain)
        XCTAssertEqual(key, SavedCleanupKey(value: "made-up-a", server: "https://a.example"))
        XCTAssertEqual(memory[.openAICompatible], key)
        XCTAssertNil(memory[.openAICompatible, service: MemoryKeychain.legacyService])
    }
}

// MARK: - Settings to the socket

/// Drives the real Settings › AI pane offscreen, then dictates. Requests go
/// through the app's own URLSession to two servers on this Mac.
@MainActor
final class CleanupKeyServerJourneyTests: CleanupKeyServerCase {
    private var a: LoopbackServer!
    private var b: LoopbackServer!
    private var window: NSWindow!
    private var suite = ""

    override func setUp() async throws {
        try await super.setUp()
        a = try LoopbackServer(picturePort: 28471)
        b = try LoopbackServer(picturePort: 28472)
        AppPreferences.shared.cleanupProviderID = CleanupProviderID.openAICompatible.rawValue
        AppPreferences.shared.openAICompatibleBaseURL = a.address
        suite = testSuiteName("CleanupKeyServerJourneyTests")
    }

    override func tearDown() async throws {
        window?.contentView = nil
        window = nil
        a.stop()
        b.stop()
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    func testChangingTheAddressAsksForThatServersKey() async throws {
        memory[.openAICompatible] = SavedCleanupKey(value: "made-up-a", server: a.server)
        try openSettings()
        XCTAssertTrue(texts().contains("Stored in Keychain"))
        picture("1-key-for-this-server")

        try type("https://b.example/v1", into: "Base URL")
        XCTAssertTrue(texts().contains("Saved key is only for \(a.name)"), "\(texts())")
        XCTAssertTrue(texts().contains { $0.hasPrefix("Add your OpenAI-compatible key below") }, "\(texts())")
        XCTAssertFalse(texts().contains("Stored in Keychain"))
        try press("Save API key and test the OpenAI-compatible connection")
        try await waitFor("Enter this server’s key first.")
        picture("2-asks-for-the-new-servers-key")

        try type(b.address, into: "Base URL")
        let outcome = await dictate()
        XCTAssertEqual(outcome.source, .openAICompatible, "A server on this Mac may need no key")
        XCTAssertEqual(b.authorizations, [nil], "B is reached without A's key")
        XCTAssertEqual(a.authorizations, [])
    }

    func testAFailedTestLeavesTheOldKeyWithItsServer() async throws {
        memory[.openAICompatible] = SavedCleanupKey(value: "made-up-a", server: a.server)
        try openSettings()
        try type(b.address, into: "Base URL")
        try type("made-up-b", into: "OpenAI-compatible API key")
        b.status = 401
        try press("Save API key and test the OpenAI-compatible connection")
        try await waitFor("Connection failed; the new key was not saved")
        picture("3-after-a-failed-test")
        XCTAssertEqual(memory[.openAICompatible], SavedCleanupKey(value: "made-up-a", server: a.server))

        _ = await dictate()
        XCTAssertEqual(b.authorizations, ["Bearer made-up-b", nil], "Only the test sent a key, the one typed for B")

        try type(a.address, into: "Base URL")
        let back = await dictate()
        XCTAssertEqual(back.source, .openAICompatible)
        XCTAssertEqual(a.authorizations, ["Bearer made-up-a"], "Back at A, its key works without typing it")
    }

    func testAPassedTestSavesTheKeyForTheNewServer() async throws {
        memory[.openAICompatible] = SavedCleanupKey(value: "made-up-a", server: a.server)
        try openSettings()
        try type(b.address, into: "Base URL")
        try type("made-up-b", into: "OpenAI-compatible API key")
        b.reply = "This is a WorkFlow connection test."
        try press("Save API key and test the OpenAI-compatible connection")
        try await waitFor("Connected")
        XCTAssertEqual(memory[.openAICompatible], SavedCleanupKey(value: "made-up-b", server: b.server))
        XCTAssertTrue(texts().contains("Stored in Keychain"), "\(texts())")

        b.reply = "Send the report."
        _ = await dictate()
        XCTAssertEqual(b.authorizations, ["Bearer made-up-b", "Bearer made-up-b"])
        XCTAssertEqual(a.authorizations, [])
    }

    func testAKeySavedByAnOlderVersionKeepsWorkingAtItsAddress() async throws {
        memory[.openAICompatible] = SavedCleanupKey(value: "made-up-a")
        try openSettings()
        XCTAssertTrue(texts().contains("Stored in Keychain"), "Nothing to type again")
        let first = await dictate()
        XCTAssertEqual(first.source, .openAICompatible)
        XCTAssertEqual(a.authorizations, ["Bearer made-up-a"])

        try type(b.address, into: "Base URL")
        _ = await dictate()
        XCTAssertEqual(b.authorizations, [nil], "The old key is not claimed by the new address")
    }

    func testARedirectToAnotherServerKeepsTheWordsAndSaysWhy() async throws {
        memory[.openAICompatible] = SavedCleanupKey(value: "made-up-a", server: a.server)
        a.redirect = "\(b.address)/chat/completions"
        let outcome = await dictate()
        XCTAssertEqual(outcome.text, "Send the report")
        XCTAssertEqual(a.authorizations, ["Bearer made-up-a"])

        try openSettings()
        try type("made-up-a", into: "OpenAI-compatible API key")
        try press("Save API key and test the OpenAI-compatible connection")
        try await waitFor("The server redirected to another one, which WorkFlow doesn’t follow.")
        picture("4-after-a-redirect")
        XCTAssertEqual(b.authorizations, [], "B is not reached")
    }

    // MARK: The pane

    private func openSettings() throws {
        let size = CGSize(width: 720, height: 2000)
        let view = NSHostingView(rootView: SettingsView(
            credentials: memory.credentials(), unsavedKeys: UnsavedKeys()
        )
            .environment(\.colorScheme, .light)
            .defaultAppStorage(try XCTUnwrap(UserDefaults(suiteName: suite))))
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = view
        view.frame = NSRect(origin: .zero, size: size)
        settle()
    }

    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertFalse(window.isVisible, "The pane stays offscreen")
    }

    private func texts() -> [String] {
        AccessibilityTree.withSwiftUITree { AccessibilityTree.texts(in: window.contentView as Any) }
    }

    /// Types into the field VoiceOver names `label`, through its editor.
    /// SwiftUI names the field only once its tree has been read.
    private func type(_ text: String, into label: String) throws {
        func fields(in view: NSView) -> [NSTextField] {
            (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields)
        }
        let content = try XCTUnwrap(window.contentView)
        let found = AccessibilityTree.withSwiftUITree { () -> NSTextField? in
            _ = AccessibilityTree.texts(in: content)
            settle()
            return fields(in: content).first { $0.isEditable && $0.accessibilityLabel() == label }
        }
        let field = try XCTUnwrap(found, "The \(label) field")
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        window.makeFirstResponder(nil)
        settle()
    }

    private func press(_ label: String) throws {
        let pressed = AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: window.contentView as Any) {
                HostedAction.read("accessibilityRole", of: $0) as? String == NSAccessibility.Role.button.rawValue
                    && HostedAction.spokenText(of: $0) == label
            }?.press()
        }
        XCTAssertEqual(pressed, true, "The \(label) button takes a press")
    }

    private func waitFor(_ status: String) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !texts().contains(where: { $0.contains(status) }) {
            guard Date() < deadline else { return XCTFail("No “\(status)” in \(texts())") }
            try await Task.sleep(nanoseconds: 50_000_000)
            settle()
        }
    }

    private func picture(_ name: String) {
        guard let directory = ProcessInfo.processInfo.environment["WORKFLOW_RENDER_DIR"], let view = window.contentView,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: directory).appendingPathComponent("key-server-\(name).png"))
    }
}

/// An HTTP server on 127.0.0.1 that records the key each request carried and
/// answers as a chat-completions service.
private final class LoopbackServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "cleanup-key-server")
    private let lock = NSLock()
    private let stopped = DispatchSemaphore(value: 0)
    private var heads: [[String: String]] = []
    var status = 200
    /// The cleaned text; cleanup refuses one that does not fit what was sent.
    var reply = "Send the report."
    /// Where every request is sent on to, when set.
    var redirect: String?

    /// The saved pictures show the port, so a run that saves them uses
    /// `picturePort`. Any other run takes a free one.
    init(picturePort: NWEndpoint.Port) throws {
        let savesPictures = ProcessInfo.processInfo.environment["WORKFLOW_RENDER_DIR"] != nil
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: savesPictures ? picturePort : .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [stopped] state in
            switch state {
            case .ready: ready.signal()
            case .cancelled: stopped.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            connection.start(queue: queue)
            receive(on: connection, Data())
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else { throw URLError(.cannotConnectToHost) }
    }

    var name: String { "127.0.0.1:\(listener.port?.rawValue ?? 0)" }
    var server: String { "http://\(name)" }
    var address: String { "\(server)/v1" }
    var authorizations: [String?] { lock.withLock { heads.map { $0["authorization"] } } }

    /// Returns once the port is free for the next test's server.
    func stop() {
        listener.cancel()
        XCTAssertEqual(stopped.wait(timeout: .now() + 5), .success)
    }

    private func receive(on connection: NWConnection, _ received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else { return connection.cancel() }
            let request = received + (data ?? Data())
            guard let end = request.range(of: Data("\r\n\r\n".utf8)) else {
                return isComplete ? connection.cancel() : receive(on: connection, request)
            }
            var head: [String: String] = [:]
            for line in String(decoding: request[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n").dropFirst() {
                let parts = line.split(separator: ":", maxSplits: 1)
                if parts.count == 2 { head[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces) }
            }
            guard request.distance(from: end.upperBound, to: request.endIndex) >= Int(head["content-length"] ?? "") ?? 0 else {
                return isComplete ? connection.cancel() : receive(on: connection, request)
            }
            lock.withLock { self.heads.append(head) }
            answer(on: connection)
        }
    }

    private func answer(on connection: NWConnection) {
        let body = status == 200 ? ProviderFixtureReplies.openAI(reply) : #"{"error":{"message":"Wrong key"}}"#
        let line = redirect.map { "307 Moved\r\nLocation: \($0)" } ?? "\(status) Fixture"
        let message = "HTTP/1.1 \(line)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        connection.send(content: Data(message.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}

// MARK: - macOS Keychain

/// The real Keychain calls, on a GitHub Actions runner only: they use
/// WorkFlow's own item, so on someone's Mac they would touch their key.
final class CleanupKeychainRunnerTests: XCTestCase {
    private let account = CleanupCredentialAccount.azureOpenAI
    private let service = "\(AppIdentity.bundleIdentifier).cleanup"

    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else {
            throw XCTSkip("Runs only on a GitHub Actions runner: it changes WorkFlow's own Keychain item")
        }
        try CleanupCredentialStore.deleteAPIKey(for: account)
    }

    override func tearDownWithError() throws {
        guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else { return }
        try CleanupCredentialStore.deleteAPIKey(for: account)
        UserDefaults.standard.removeObject(forKey: "azureOpenAIEndpoint")
    }

    func testKeychainKeepsTheKeyAndItsServerTogether() throws {
        let first = SavedCleanupKey(value: "made-up-a", server: "https://a.openai.azure.com")
        try CleanupCredentialStore.saveAPIKey(first, for: account)
        XCTAssertEqual(try CleanupCredentialStore.loadAPIKey(for: account), first)
        let second = SavedCleanupKey(value: "made-up-b", server: "https://b.openai.azure.com")
        try CleanupCredentialStore.saveAPIKey(second, for: account)
        XCTAssertEqual(try CleanupCredentialStore.loadAPIKey(for: account), second)
        try CleanupCredentialStore.deleteAPIKey(for: account)
        XCTAssertNil(try CleanupCredentialStore.loadAPIKey(for: account))
    }

    /// The item an older version wrote: these attributes and no server.
    func testAnOlderItemGetsItsServerAndKeepsItsKey() throws {
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.rawValue,
            kSecValueData as String: Data("made-up-a".utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
        AppPreferences.shared.azureOpenAIEndpoint = "https://a.openai.azure.com"
        let expected = SavedCleanupKey(value: "made-up-a", server: "https://a.openai.azure.com")
        XCTAssertEqual(try CleanupCredentialStore.loadAPIKey(for: account), expected)
        AppPreferences.shared.azureOpenAIEndpoint = "https://b.openai.azure.com"
        XCTAssertEqual(try CleanupCredentialStore.loadAPIKey(for: account), expected, "A later address does not claim it")
    }
}
