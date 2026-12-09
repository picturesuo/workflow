import AppKit
import Foundation

/// What Settings › AI shows about the ChatGPT plan sign-in, and the actions
/// on it: sign in through the browser, list the account's models, test,
/// and disconnect.
@MainActor
final class ChatGPTPlanSettingsModel: ObservableObject {
    enum Phase: Equatable {
        case signedOut
        case signingIn
        case signedIn(email: String?)
    }

    @Published private(set) var phase: Phase
    @Published private(set) var attention: ChatGPTPlanAttention?
    @Published private(set) var models: [ChatGPTPlanModel]
    @Published private(set) var isLoadingModels = false
    @Published private(set) var status = ""
    @Published private(set) var isTesting = false
    /// The one-time "You're using your ChatGPT plan" notice after the
    /// first sign-in.
    @Published var showsWelcome = false

    let account: ChatGPTPlanAccount
    private let session: URLSession?
    private let openURL: (URL) -> Void
    private let loadsModels: Bool
    private var signInTask: Task<Void, Never>?
    private var observer: NSObjectProtocol?

    /// - Parameters:
    ///   - models: a fixed list, for renders; nil reads the account's list.
    init(
        account: ChatGPTPlanAccount = .shared,
        models: [ChatGPTPlanModel]? = nil,
        session: URLSession? = nil,
        openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) {
        self.account = account
        self.session = session
        self.openURL = openURL
        self.models = models ?? []
        self.loadsModels = models == nil
        phase = Self.phase(of: account)
        attention = account.attention.current
        observer = NotificationCenter.default.addObserver(forName: .chatGPTPlanDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private static var kept: [ObjectIdentifier: ChatGPTPlanSettingsModel] = [:]

    /// The model Settings shows for `account`, the same one on every
    /// opening: a sign-in outlives the sheet, so a reopened pane still shows
    /// it waiting, with Cancel, and its welcome once it finishes.
    static func forSettings(
        account: ChatGPTPlanAccount,
        openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) -> ChatGPTPlanSettingsModel {
        let id = ObjectIdentifier(account)
        if let model = kept[id] { return model }
        let model = ChatGPTPlanSettingsModel(account: account, openURL: openURL)
        kept[id] = model
        return model
    }

    var isSignedIn: Bool {
        if case .signedIn = phase { return true }
        return false
    }

    private static func phase(of account: ChatGPTPlanAccount) -> Phase {
        guard let session = account.currentSession, session.allowsPlanUsage else { return .signedOut }
        return .signedIn(email: session.email)
    }

    func reload() {
        if phase != .signingIn { phase = Self.phase(of: account) }
        attention = account.attention.current
    }

    // MARK: Sign in

    /// Opens OpenAI's sign-in in the browser and waits for its reply. Once
    /// the session is stored, the plan becomes the AI in use - saved here,
    /// so it holds even if the pane that started the sign-in has closed -
    /// and `onSignedIn` runs.
    func signIn(onSignedIn: @escaping () -> Void = {}) {
        guard phase != .signingIn else { return }
        phase = .signingIn
        status = ""
        let account = account
        let openURL = openURL
        signInTask = Task { [weak self] in
            do {
                _ = try await account.signIn(open: { url in
                    Task { @MainActor in openURL(url) }
                })
                AppPreferences.shared.cleanupProviderID = CleanupProviderID.chatGPTPlan.rawValue
                NSApp.activate(ignoringOtherApps: true)
                guard let self else { return }
                self.phase = Self.phase(of: account)
                self.attention = account.attention.current
                if !account.identity.welcomeShown {
                    account.identity.welcomeShown = true
                    self.showsWelcome = true
                }
                onSignedIn()
                await self.loadModels()
            } catch {
                guard let self else { return }
                self.phase = Self.phase(of: account)
                if !(error is CancellationError) {
                    self.status = (error as? LocalizedError)?.errorDescription ?? "Sign-in didn’t finish."
                }
            }
        }
    }

    func cancelSignIn() {
        signInTask?.cancel()
        signInTask = nil
    }

    // MARK: Models

    /// Reads the account's models and keeps the chosen one when it is still
    /// listed; otherwise picks the first.
    func loadModels() async {
        guard loadsModels, isSignedIn else { return }
        isLoadingModels = true
        defer { isLoadingModels = false }
        do {
            let listed = try await ChatGPTPlanCleanupService.listModels(account: account, session: session)
            models = listed
            let chosen = AppPreferences.shared.chatGPTPlanModelID
            if !listed.contains(where: { $0.slug == chosen }), let first = listed.first {
                AppPreferences.shared.chatGPTPlanModelID = first.slug
                objectWillChange.send()
            }
        } catch {
            status = "Couldn’t list your models: \((error as? LocalizedError)?.errorDescription ?? "the request failed.")"
        }
        reload()
    }

    // MARK: Test

    func test() async {
        isTesting = true
        defer { isTesting = false }
        do {
            var environment = CleanupProviderFactory.Environment.keychain
            environment.chatGPTPlan = account
            environment.session = session
            let provider = try CleanupProviderFactory.make(.chatGPTPlan, environment: environment)
            let result = try await provider.clean(
                transcript: "Um, this is a \(AppIdentity.productName) connection test.",
                systemPrompt: CleanupPromptBuilder.baseSystemPrompt,
                filter: .builtIn(.everyday)
            )
            let tokenCount = (result.inputTokens ?? 0) + (result.outputTokens ?? 0)
            status = tokenCount > 0
                ? "Connected · \(tokenCount.formatted(.number)) tokens from your plan for this test."
                : "Connected through your ChatGPT plan."
        } catch {
            status = "Connection failed: \(AISettingsView.connectionFailureReason(error))"
        }
        reload()
    }

    /// Lets requests try again after the allowance ran out, before the
    /// pause ends on its own.
    func tryAgainNow() {
        account.attention.set(nil)
        attention = nil
    }

    // MARK: Disconnect

    func disconnect() async {
        do {
            let outcome = try await account.disconnect()
            status = outcome == .revoked
                ? "Disconnected. WorkFlow removed your ChatGPT sign-in from Keychain."
                : "Signed out on this Mac. OpenAI couldn’t be reached to end the sign-in; you can also end it in ChatGPT under Security, Login connections."
        } catch {
            status = "Couldn’t remove the sign-in: \(error.localizedDescription)"
        }
        models = loadsModels ? [] : models
        reload()
    }
}
