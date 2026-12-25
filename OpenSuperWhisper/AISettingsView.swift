import SwiftUI

/// The Settings page's AI group: whether dictations are cleaned up, the
/// provider that cleans them, what only that provider asks for, and the
/// monthly stop.
struct AISettingsSection: View {
    @ObservedObject var viewModel: SettingsViewModel
    /// Keys typed but not yet saved; each is saved only after its test passes.
    @ObservedObject var unsavedKeys: UnsavedKeys
    @ObservedObject var chatGPTPlan: ChatGPTPlanSettingsModel
    @Environment(\.settingsPageIsNarrow) private var isNarrow

    @State private var providerID: CleanupProviderID
    @State private var ollamaModelID: String
    @State private var compatibleBaseURL: String
    @State private var compatibleModelID: String
    @State private var azureEndpoint: String
    @State private var azureDeployment: String
    @State private var azureReasoningDeployment: Bool
    @State private var chatGPTModelID: String
    /// The last test or key result, shown under the provider it is about.
    @State private var providerStatus = ""
    @State private var statusProvider: CleanupProviderID?
    @State private var testingProvider: CleanupProviderID?
    @State private var keyPendingRemoval: CleanupProviderID?
    @State private var confirmsDisconnect = false

    init(viewModel: SettingsViewModel, unsavedKeys: UnsavedKeys, chatGPTPlan: ChatGPTPlanSettingsModel) {
        self.viewModel = viewModel
        self.unsavedKeys = unsavedKeys
        self.chatGPTPlan = chatGPTPlan
        let prefs = AppPreferences.shared
        _providerID = State(initialValue: CleanupProviderID(rawValue: prefs.cleanupProviderID) ?? .bedrock)
        _ollamaModelID = State(initialValue: prefs.ollamaModelID)
        _compatibleBaseURL = State(initialValue: prefs.openAICompatibleBaseURL)
        _compatibleModelID = State(initialValue: prefs.openAICompatibleModelID)
        _azureEndpoint = State(initialValue: prefs.azureOpenAIEndpoint)
        _azureDeployment = State(initialValue: prefs.azureOpenAIDeployment)
        _azureReasoningDeployment = State(initialValue: prefs.azureOpenAIReasoningDeployment)
        _chatGPTModelID = State(initialValue: prefs.chatGPTPlanModelID)
    }

    var body: some View {
        SettingsPageSection(group: .ai) {
            SettingsPageToggle(
                "AI cleanup",
                hint: viewModel.bedrockCleanupEnabled
                    ? "Runs on \(CleanupConnection.summary(of: CleanupProviderFactory.selectedDestination()))."
                    : "Off: dictations paste as heard. Filters need cleanup on.",
                isOn: $viewModel.bedrockCleanupEnabled
            )
            SettingsPagePicker("Provider", selection: provider) {
                ForEach(CleanupProviderID.pickerOrder) { Text($0.displayName).tag($0) }
            }
            if viewModel.bedrockCleanupEnabled, !isReady {
                SettingsPageNotice(
                    title: providerID == .chatGPTPlan
                        ? "Sign in below to use your ChatGPT plan"
                        : "Add your \(providerID.displayName) key below",
                    detail: "Until then, dictations keep their original transcript."
                ) { EmptyView() }
            }
            providerRows
            if !status.isEmpty { SettingsPageStatus(status) }
            if let lastError = viewModel.bedrockLastErrorMessage { lastErrorNotice(lastError) }
            SettingsPagePicker("Monthly stop", hint: monthlyStopHint, selection: $viewModel.monthlyStop) {
                ForEach(viewModel.monthlyStop.choices, id: \.self) { Text($0.title).tag($0) }
            }
            SettingsPageNote("Audio never leaves this Mac. Cleanup sends only transcript text, the filter’s and app’s rules, and your 50 newest vocabulary spellings, with their Heard as words.")
        }
        .task {
            await viewModel.refreshBedrockUsage()
            await chatGPTPlan.loadModels()
        }
        .onReceive(NotificationCenter.default.publisher(for: RecordingStore.recordingsDidUpdateNotification)) { _ in
            Task { await viewModel.refreshBedrockUsage() }
        }
        .onChange(of: chatGPTPlan.phase) { _, phase in
            // The sign-in saves the plan as the provider in use, possibly
            // after the page that started it was left and opened again.
            if case .signedIn = phase,
               let saved = CleanupProviderID(rawValue: AppPreferences.shared.cleanupProviderID) {
                providerID = saved
            }
        }
        .onChange(of: chatGPTPlan.models) { _, _ in chatGPTModelID = AppPreferences.shared.chatGPTPlanModelID }
        .confirmationDialog(
            "Remove the \(keyPendingRemoval?.displayName ?? "") key from Keychain?",
            isPresented: Binding(get: { keyPendingRemoval != nil }, set: { if !$0 { keyPendingRemoval = nil } }),
            titleVisibility: .visible,
            presenting: keyPendingRemoval
        ) { provider in
            Button("Remove Key", role: .destructive) { removeKey(for: provider) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Cleanup with this provider stops until you add a key again. Dictations keep their original transcript.")
        }
        .confirmationDialog("Disconnect your ChatGPT plan?", isPresented: $confirmsDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { Task { await chatGPTPlan.disconnect() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("WorkFlow ends its sign-in and removes it from Keychain. Dictations keep their original transcript until you sign in again or pick other AI.")
        }
        .alert("You’re using your ChatGPT plan", isPresented: $chatGPTPlan.showsWelcome) {
            Button("Got it") {}
        } message: {
            Text("Cleanup, Draft and Learn now draw from your ChatGPT plan’s allowance. Manage usage in ChatGPT shows what’s left.")
        }
    }

    // MARK: Saved values

    private var provider: Binding<CleanupProviderID> {
        Binding(get: { providerID }, set: { picked in
            AppPreferences.shared.cleanupProviderID = picked.rawValue
            providerID = picked
            providerStatus = ""
            statusProvider = nil
        })
    }

    /// `field`, saved as it changes.
    private func saving<Value>(
        _ field: Binding<Value>, to preference: ReferenceWritableKeyPath<AppPreferences, Value>
    ) -> Binding<Value> {
        Binding(get: { field.wrappedValue }, set: { value in
            AppPreferences.shared[keyPath: preference] = value
            field.wrappedValue = value
        })
    }

    // MARK: Keys

    /// Whether the provider in use has the key or sign-in it needs.
    private var isReady: Bool {
        switch providerID {
        case .openAICompatible:
            hasKeyForItsServer(.openAICompatible) || OpenAIChatCleanupService.isLocalBaseURL(compatibleBaseURL)
        case .azureOpenAI:
            hasKeyForItsServer(.azureOpenAI)
        default:
            viewModel.hasStoredKey(for: providerID)
        }
    }

    private func hasKeyForItsServer(_ account: CleanupCredentialAccount) -> Bool {
        viewModel.storedCleanupKeys.contains(account) && otherServer(of: account) == nil
    }

    /// The name of the server a stored key is for when the address in the
    /// field is another one.
    private func otherServer(of account: CleanupCredentialAccount) -> String? {
        guard account.hasTypedServer, viewModel.storedCleanupKeys.contains(account) else { return nil }
        let typed = account == .azureOpenAI
            ? try? OpenAIChatCleanupService.server(providerID: .azureOpenAI, baseURL: azureEndpoint)
            : try? OpenAIChatCleanupService.server(providerID: .openAICompatible, baseURL: compatibleBaseURL)
        let saved = viewModel.cleanupKeyServers[account] ?? SavedCleanupKey.unknownServer
        return saved == typed ? nil : CleanupProviderFactory.serverName(saved)
    }

    private func enteredKey(for account: CleanupCredentialAccount) -> Binding<String> {
        Binding(get: { unsavedKeys.cleanup[account] ?? "" }, set: { unsavedKeys.cleanup[account] = $0 })
    }

    // MARK: The provider in use

    @ViewBuilder
    private var providerRows: some View {
        switch providerID {
        case .bedrock:
            keyRow(
                "Amazon Bedrock", text: $unsavedKeys.bedrock,
                link: ("Create a key", URL(string: "https://console.aws.amazon.com/bedrock/home#/api-keys")!),
                testName: "Save API key and test Amazon Bedrock"
            )
        case .chatGPTPlan:
            chatGPTRows
        case .claudePlan:
            keyRow(
                "Claude plan credits", text: enteredKey(for: .claudePlan),
                link: ("How to get a key from your plan", CleanupConnection.claudeCreditsHelpURL),
                testName: "Save the key and test Claude plan credits"
            )
        case .openAI:
            keyRow(
                "OpenAI", text: enteredKey(for: .openAI),
                link: ("Create a key", URL(string: "https://platform.openai.com/api-keys")!),
                testName: "Save API key and test OpenAI"
            )
        case .anthropic:
            keyRow(
                "Anthropic", text: enteredKey(for: .anthropic),
                link: ("Create a key", URL(string: "https://platform.claude.com/settings/keys")!),
                testName: "Save API key and test Anthropic"
            )
        case .azureOpenAI:
            textRow(
                "Endpoint", prompt: "https://YOUR-RESOURCE.openai.azure.com",
                text: saving($azureEndpoint, to: \.azureOpenAIEndpoint), name: "Azure OpenAI endpoint"
            )
            textRow(
                "Deployment", prompt: "Your deployment name",
                text: saving($azureDeployment, to: \.azureOpenAIDeployment), name: "Azure OpenAI deployment name"
            )
            keyRow("Azure OpenAI", text: enteredKey(for: .azureOpenAI), testName: "Save API key and test Azure OpenAI")
            SettingsPageToggle(
                "Reasoning deployment", hint: "Turn on for o-series or GPT-5.",
                isOn: saving($azureReasoningDeployment, to: \.azureOpenAIReasoningDeployment)
            )
        case .ollama:
            SettingsPageRow(title: "Model", isWide: true) {
                HStack(spacing: WFSpace.xs) {
                    Text("Run `ollama pull \(ollamaModelID)` once in Terminal.")
                    SettingsPageLink("Get Ollama", destination: URL(string: "https://ollama.com/download/mac")!)
                }
            } control: {
                HStack(spacing: WFSpace.sm) {
                    textField("llama3.2:3b", text: saving($ollamaModelID, to: \.ollamaModelID), name: "Ollama model")
                    testButton("Test Ollama", name: "Test Ollama on this Mac")
                }
            }
        case .openAICompatible:
            textRow(
                "Base URL", prompt: "https://api.example.com/v1",
                text: saving($compatibleBaseURL, to: \.openAICompatibleBaseURL), name: "Base URL"
            )
            textRow(
                "Model", hint: "The model ID your service lists.", prompt: "Model ID",
                text: saving($compatibleModelID, to: \.openAICompatibleModelID), name: "OpenAI-compatible model"
            )
            keyRow(
                "OpenAI-compatible", text: enteredKey(for: .openAICompatible),
                testName: "Save API key and test the OpenAI-compatible connection"
            )
        }
    }

    private var status: String {
        switch providerID {
        case .bedrock: viewModel.bedrockStatus
        case .chatGPTPlan: chatGPTPlan.status
        default: statusProvider == providerID ? providerStatus : ""
        }
    }

    @ViewBuilder
    private var chatGPTRows: some View {
        if let attention = chatGPTPlan.attention { chatGPTAttentionNotice(attention) }
        switch chatGPTPlan.phase {
        case .signedOut:
            SettingsPageRow("Account", hint: "Go, Plus, Pro or Business. No key to copy.") {
                Button("Continue with ChatGPT") { chatGPTPlan.signIn() }
                    .buttonStyle(.borderedProminent)
                    .accessibilityHint("Opens OpenAI’s sign-in page in your browser")
            }
        case .signingIn:
            SettingsPageRow("Waiting for your browser…", hint: "Finish signing in to ChatGPT there, then come back.") {
                HStack(spacing: WFSpace.sm) {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { chatGPTPlan.cancelSignIn() }
                        .accessibilityLabel("Cancel the ChatGPT sign-in")
                }
            }
        case .signedIn(let email):
            SettingsPageRow(title: "Account", isWide: true) {
                Text(email ?? "Signed in with ChatGPT")
            } control: {
                HStack(spacing: WFSpace.sm) {
                    SettingsPageLink("Manage usage", destination: ChatGPTPlan.manageUsageURL)
                    Button(chatGPTPlan.isTesting ? "Testing…" : "Test") { Task { await chatGPTPlan.test() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(chatGPTPlan.isTesting)
                        .accessibilityLabel("Test cleanup with your ChatGPT plan")
                    Button("Disconnect…") { confirmsDisconnect = true }
                        .accessibilityLabel("Disconnect your ChatGPT plan")
                }
                .fixedSize()
            }
            if !chatGPTPlan.models.isEmpty {
                SettingsPagePicker("Model", selection: saving($chatGPTModelID, to: \.chatGPTPlanModelID)) {
                    ForEach(chatGPTPlan.models) { Text($0.title).tag($0.slug) }
                    if !chatGPTModelID.isEmpty, !chatGPTPlan.models.contains(where: { $0.slug == chatGPTModelID }) {
                        Text(chatGPTModelID).tag(chatGPTModelID)
                    }
                }
            } else {
                SettingsPageRow("Model", hint: "The models your account may use appear here.") {
                    if chatGPTPlan.isLoadingModels {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Load models") { Task { await chatGPTPlan.loadModels() } }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func chatGPTAttentionNotice(_ attention: ChatGPTPlanAttention) -> some View {
        switch attention {
        case .usageLimitReached:
            SettingsPageNotice(
                title: "Your plan’s allowance is used up",
                detail: "Dictations keep their original transcript until it comes back. WorkFlow tries again after 15 minutes."
            ) {
                Button("Try now") { chatGPTPlan.tryAgainNow() }
            }
        case .signInAgain:
            SettingsPageNotice(
                title: "Sign in to ChatGPT again",
                detail: "ChatGPT ended WorkFlow’s sign-in. Until you sign in, dictations keep their original transcript."
            ) { EmptyView() }
        case .notEligible:
            SettingsPageNotice(
                title: "This account can’t use its plan here",
                detail: "Plan usage in other apps needs Go, Plus, Pro or Business. On Business, a workspace admin must allow WorkFlow."
            ) {
                SettingsPageLink("Learn more", destination: ChatGPTPlan.helpURL)
            }
        }
    }

    private func lastErrorNotice(_ message: String) -> some View {
        SettingsPageNotice(
            title: "The last cleanup request didn’t finish",
            detail: message == TranscriptCleanupPipeline.safeFailureMessage
                ? "That dictation kept its original transcript."
                : message
        ) {
            if let date = viewModel.bedrockLastErrorDate {
                Text(date.formatted(.relative(presentation: .named)))
                    .font(.system(size: SettingsPageStyle.hintSize))
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
    }

    private var monthlyStopHint: String {
        let stop = viewModel.monthlyStop
        let spent = viewModel.bedrockUsageSummary.estimatedCostUSD
        guard providerID == .bedrock else { return "Applies only to Amazon Bedrock." }
        guard stop.isOn else { return "\(BedrockPricing.formatUSD(spent)) this month. An estimate, not a billing cap." }
        return "\(BedrockPricing.formatUSD(spent)) of \(stop.title) this month. "
            + (spent >= stop.amount ? "Bedrock is paused until next month." : "An estimate, not a billing cap.")
    }

    // MARK: Rows

    /// The key of the provider in use, with the test that saves it.
    private func keyRow(
        _ providerName: String, text: Binding<String>, link: (title: String, url: URL)? = nil, testName: String
    ) -> some View {
        let otherServer = providerID.credentialAccount.flatMap(otherServer(of:))
        let isStored = viewModel.hasStoredKey(for: providerID)
        let prompt = !isStored ? "\(providerName) API key"
            : otherServer == nil ? "Enter a new key to replace it" : "Enter this server’s key"
        return SettingsPageRow(title: "API key", isWide: true) {
            if let otherServer {
                Label("Saved key is only for \(otherServer)", systemImage: "lock.fill")
            } else if isStored {
                Label("Stored in Keychain", systemImage: "lock.fill")
            } else if let link {
                SettingsPageLink(link.title, destination: link.url)
            }
        } control: {
            HStack(spacing: WFSpace.sm) {
                SecureField(prompt, text: text)
                    .settingsPageField(isNarrow: isNarrow)
                    .accessibilityLabel("\(providerName) API key")
                    .accessibilityHint("Saved to macOS Keychain only after a successful connection test")
                testButton("Save & Test", name: testName)
                if isStored {
                    Button("Remove Key…") { keyPendingRemoval = providerID }
                        .fixedSize()
                        .accessibilityLabel("Remove the \(providerName) key")
                }
            }
        }
    }

    private func textRow(
        _ title: String, hint: String? = nil, prompt: String, text: Binding<String>, name: String
    ) -> some View {
        SettingsPageRow(title, hint: hint, isWide: true) { textField(prompt, text: text, name: name) }
    }

    private func textField(_ prompt: String, text: Binding<String>, name: String) -> some View {
        TextField(prompt, text: text)
            .settingsPageField(isNarrow: isNarrow)
            .accessibilityLabel(name)
    }

    /// Tests the provider in use, saving a typed key once it works.
    private func testButton(_ title: String, name: String) -> some View {
        let isTesting = providerID == .bedrock ? viewModel.isTestingBedrock : testingProvider == providerID
        return Button {
            let provider = providerID
            Task {
                if provider == .bedrock {
                    await viewModel.saveAndTestBedrock()
                } else {
                    await testProvider(provider)
                }
            }
        } label: {
            if isTesting {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Testing…")
                }
            } else {
                Text(title)
            }
        }
        .buttonStyle(.borderedProminent)
        .fixedSize()
        .disabled(isTesting)
        .accessibilityLabel(isTesting ? "Testing \(providerID.displayName)" : name)
    }

    // MARK: Connection test

    @MainActor
    private func testProvider(_ provider: CleanupProviderID) async {
        testingProvider = provider
        statusProvider = provider
        defer { testingProvider = nil }
        let account = provider.credentialAccount
        let enteredKey = account.map { (unsavedKeys.cleanup[$0] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        // The server is read before the test, so the key is saved for the one
        // it was tested against even if the address changes meanwhile.
        let testedKey = SavedCleanupKey(value: enteredKey, server: account.flatMap(CleanupProviderFactory.server(for:)))
        do {
            // The same factory dictation uses, offered the key being tested.
            // The fields above write their preferences as they change.
            var environment = CleanupProviderFactory.Environment.saved(in: viewModel.cleanupKeychain)
            if !enteredKey.isEmpty {
                environment.loadCleanupKey = { _ in testedKey }
            }
            let cleanupProvider: any TranscriptCleanupProviding
            do {
                cleanupProvider = try CleanupProviderFactory.make(provider, environment: environment)
            } catch CleanupProviderError.missingCredential {
                providerStatus = "Enter an API key first."
                return
            } catch CleanupProviderError.keyForAnotherServer {
                providerStatus = "Enter this server’s key first."
                return
            }

            let result = try await cleanupProvider.clean(
                transcript: "Um, this is a \(AppIdentity.productName) connection test.",
                systemPrompt: CleanupPromptBuilder.baseSystemPrompt,
                filter: .builtIn(.everyday)
            )
            if let account, !enteredKey.isEmpty {
                do {
                    try CleanupCredentialStore.saveAPIKey(testedKey, for: account, in: viewModel.cleanupKeychain)
                    unsavedKeys.forget(enteredKey, for: account)
                    viewModel.keyDidChange(account, isStored: true, server: testedKey.server)
                } catch {
                    providerStatus = "Connected, but the key could not be saved: \(error.localizedDescription)"
                    return
                }
            }
            let tokenCount = (result.inputTokens ?? 0) + (result.outputTokens ?? 0)
            providerStatus = tokenCount > 0 ? "Connected · \(tokenCount.formatted(.number)) tokens for this test." : "Connected successfully."
        } catch {
            let reason = CleanupConnection.failureReason(error)
            if account != nil, !enteredKey.isEmpty {
                providerStatus = "Connection failed; the new key was not saved: \(reason)"
            } else {
                providerStatus = "Connection failed: \(reason)"
            }
        }
    }

    private func removeKey(for provider: CleanupProviderID) {
        if provider == .bedrock {
            viewModel.clearBedrockCredential()
            return
        }
        guard let account = provider.credentialAccount else { return }
        statusProvider = provider
        do {
            try CleanupCredentialStore.deleteAPIKey(for: account, in: viewModel.cleanupKeychain)
            viewModel.keyDidChange(account, isStored: false)
            providerStatus = "API key removed from Keychain."
        } catch {
            providerStatus = error.localizedDescription
        }
    }
}

/// Words about a cleanup connection that Settings and the ChatGPT plan's own
/// test share.
enum CleanupConnection {
    static let claudeCreditsHelpURL = URL(string: "https://support.claude.com/en/articles/17154008-monthly-api-credits-for-max-ultra-and-team-plans")!

    /// "Amazon Bedrock · Nova Micro", naming the priced model plainly.
    static func summary(of destination: CleanupProviderDestination) -> String {
        if destination.providerID == .bedrock, BedrockPricing.supports(modelID: destination.model) {
            return "Amazon Bedrock · Nova Micro"
        }
        return destination.summary
    }

    static func failureReason(_ error: Error) -> String {
        if let error = error as? URLError, error.code == .timedOut {
            return "No reply within the timeout. Dictations would keep their original transcript."
        }
        return (error as? LocalizedError)?.errorDescription ?? "The request failed."
    }
}

private extension View {
    /// A text field at the page's one width, or as wide as a narrow page has.
    func settingsPageField(isNarrow: Bool) -> some View {
        textFieldStyle(.roundedBorder)
            .frame(minWidth: 100, maxWidth: isNarrow ? .infinity : SettingsPageStyle.fieldWidth)
    }
}
