import SwiftUI

// MARK: - AI

/// Settings › AI: whether dictations are cleaned up, where cleanup, Draft and
/// Learn run, and what WorkFlow estimates they cost. Plans the person already
/// pays for come first: a ChatGPT plan through Sign in with ChatGPT, and a
/// Claude plan's monthly API credits through a key. Pay-per-use providers
/// follow, with the monthly estimated-cost stop and this month's usage.
struct AISettingsView: View {
    @ObservedObject var viewModel: SettingsViewModel
    @ObservedObject var chatGPTPlan: ChatGPTPlanSettingsModel
    @Environment(\.colorScheme) private var colorScheme

    /// The provider in use, saved as it changes.
    @State private var providerID: CleanupProviderID
    /// The pay-per-use provider whose fields show, in use or not.
    @State private var payPerUseID: CleanupProviderID
    @State private var ollamaBaseURL: String
    @State private var ollamaModelID: String
    @State private var ollamaTimeout: Double
    @State private var compatibleBaseURL: String
    @State private var compatibleModelID: String
    @State private var compatibleTimeout: Double
    @State private var azureEndpoint: String
    @State private var azureDeployment: String
    @State private var azureTimeout: Double
    @State private var azureReasoningDeployment: Bool
    @State private var openAIModelID: String
    @State private var openAIReasoningEffort: OpenAIReasoningEffort
    @State private var openAITimeout: Double
    @State private var anthropicModelID: String
    @State private var anthropicTimeout: Double
    @State private var chatGPTModelID: String
    @State private var chatGPTReasoningEffort: OpenAIReasoningEffort
    @State private var chatGPTTimeout: Double
    @State private var claudePlanModelID: String
    @State private var claudePlanTimeout: Double
    /// Keys typed but not yet saved; each is saved only after its test passes.
    @State private var enteredKeys: [CleanupCredentialAccount: String] = [:]
    /// The last test or key result, shown under the provider it is about.
    @State private var providerStatus = ""
    @State private var statusProvider: CleanupProviderID?
    @State private var testingProvider: CleanupProviderID?
    @State private var showsUsage = false
    @State private var keyPendingRemoval: CleanupProviderID?
    @State private var confirmsDisconnect = false

    init(
        viewModel: SettingsViewModel,
        chatGPTPlan: ChatGPTPlanSettingsModel
    ) {
        self.viewModel = viewModel
        self.chatGPTPlan = chatGPTPlan
        let prefs = AppPreferences.shared
        let selected = CleanupProviderID(rawValue: prefs.cleanupProviderID) ?? .bedrock
        _providerID = State(initialValue: selected)
        _payPerUseID = State(initialValue: selected.isPlan ? .bedrock : selected)
        _ollamaBaseURL = State(initialValue: prefs.ollamaBaseURL)
        _ollamaModelID = State(initialValue: prefs.ollamaModelID)
        _ollamaTimeout = State(initialValue: prefs.ollamaTimeoutSeconds)
        _compatibleBaseURL = State(initialValue: prefs.openAICompatibleBaseURL)
        _compatibleModelID = State(initialValue: prefs.openAICompatibleModelID)
        _compatibleTimeout = State(initialValue: prefs.openAICompatibleTimeoutSeconds)
        _azureEndpoint = State(initialValue: prefs.azureOpenAIEndpoint)
        _azureDeployment = State(initialValue: prefs.azureOpenAIDeployment)
        _azureTimeout = State(initialValue: prefs.azureOpenAITimeoutSeconds)
        _azureReasoningDeployment = State(initialValue: prefs.azureOpenAIReasoningDeployment)
        _openAIModelID = State(initialValue: prefs.openAIModelID)
        _openAIReasoningEffort = State(initialValue: OpenAIReasoningEffort(rawValue: prefs.openAIReasoningEffort) ?? .none)
        _openAITimeout = State(initialValue: prefs.openAITimeoutSeconds)
        _anthropicModelID = State(initialValue: prefs.anthropicModelID)
        _anthropicTimeout = State(initialValue: prefs.anthropicTimeoutSeconds)
        _chatGPTModelID = State(initialValue: prefs.chatGPTPlanModelID)
        _chatGPTReasoningEffort = State(initialValue: OpenAIReasoningEffort(rawValue: prefs.chatGPTPlanReasoningEffort) ?? .none)
        _chatGPTTimeout = State(initialValue: prefs.chatGPTPlanTimeoutSeconds)
        _claudePlanModelID = State(initialValue: prefs.claudePlanModelID)
        _claudePlanTimeout = State(initialValue: prefs.claudePlanTimeoutSeconds)
    }

    /// "Amazon Bedrock · Nova Micro", naming the priced model plainly.
    static func summary(of destination: CleanupProviderDestination) -> String {
        if destination.providerID == .bedrock, BedrockPricing.supports(modelID: destination.model) {
            return "Amazon Bedrock · Nova Micro"
        }
        return destination.summary
    }

    static let claudeBillingURL = URL(string: "https://claude.ai/settings/billing")!
    static let claudeKeysURL = URL(string: "https://platform.claude.com/settings/keys")!
    static let claudeCreditsHelpURL = URL(string: "https://support.claude.com/en/articles/17154008-monthly-api-credits-for-max-ultra-and-team-plans")!

    var body: some View {
        paneContent
            .confirmationDialog(
                removeKeyDialogTitle,
                isPresented: removeKeyBinding,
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

    /// The pane plus preference persistence, split across `paneContent`,
    /// `planPersistence` and `providerPersistence` so no single view
    /// expression exceeds the Swift type-checker's budget - the CI
    /// toolchain's solver (Xcode 26.6) is stricter than a local one.
    private var paneContent: some View {
        planPersistence
            .onChange(of: openAIModelID) { _, value in AppPreferences.shared.openAIModelID = value }
            .onChange(of: openAIReasoningEffort) { _, value in AppPreferences.shared.openAIReasoningEffort = value.rawValue }
            .onChange(of: openAITimeout) { _, value in AppPreferences.shared.openAITimeoutSeconds = value }
            .onChange(of: anthropicModelID) { _, value in AppPreferences.shared.anthropicModelID = value }
            .onChange(of: anthropicTimeout) { _, value in AppPreferences.shared.anthropicTimeoutSeconds = value }
    }

    private var planPersistence: some View {
        providerPersistence
            .onChange(of: chatGPTModelID) { _, value in AppPreferences.shared.chatGPTPlanModelID = value }
            .onChange(of: chatGPTReasoningEffort) { _, value in AppPreferences.shared.chatGPTPlanReasoningEffort = value.rawValue }
            .onChange(of: chatGPTTimeout) { _, value in AppPreferences.shared.chatGPTPlanTimeoutSeconds = value }
            .onChange(of: claudePlanModelID) { _, value in AppPreferences.shared.claudePlanModelID = value }
            .onChange(of: claudePlanTimeout) { _, value in AppPreferences.shared.claudePlanTimeoutSeconds = value }
            .onChange(of: chatGPTPlan.models) { _, _ in chatGPTModelID = AppPreferences.shared.chatGPTPlanModelID }
    }

    private var providerPersistence: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsPaneHeader(
                title: "AI",
                subtitle: "Cleanup, Draft and Learn use the AI you pick here. A plan you already pay for comes first."
            )
            cleanupSwitch
            plansGroup
            payPerUseGroup
            if let lastError = viewModel.bedrockLastErrorMessage {
                lastErrorGroup(lastError)
            }
            costGroup
        }
        .task {
            await viewModel.refreshBedrockUsage()
            await chatGPTPlan.loadModels()
        }
        .onReceive(NotificationCenter.default.publisher(for: RecordingStore.recordingsDidUpdateNotification)) { _ in
            Task { await viewModel.refreshBedrockUsage() }
        }
        .onChange(of: providerID) { _, value in
            AppPreferences.shared.cleanupProviderID = value.rawValue
        }
        .onChange(of: chatGPTPlan.phase) { _, phase in
            // The sign-in saves the plan as the provider in use, possibly
            // after this pane opened (it may have been started from an
            // earlier Settings sheet), so the pane takes it from there.
            if case .signedIn = phase,
               let saved = CleanupProviderID(rawValue: AppPreferences.shared.cleanupProviderID) {
                providerID = saved
            }
        }
        .onChange(of: payPerUseID) { _, value in
            // Picking a pay-per-use provider while another one is in use
            // switches to it, as the single picker always did; while a plan
            // is in use, it only shows that provider's fields.
            if !providerID.isPlan { providerID = value }
            clearStatus()
        }
        .onChange(of: ollamaBaseURL) { _, value in AppPreferences.shared.ollamaBaseURL = value }
        .onChange(of: ollamaModelID) { _, value in AppPreferences.shared.ollamaModelID = value }
        .onChange(of: ollamaTimeout) { _, value in AppPreferences.shared.ollamaTimeoutSeconds = value }
        .onChange(of: compatibleBaseURL) { _, value in AppPreferences.shared.openAICompatibleBaseURL = value }
        .onChange(of: compatibleModelID) { _, value in AppPreferences.shared.openAICompatibleModelID = value }
        .onChange(of: compatibleTimeout) { _, value in AppPreferences.shared.openAICompatibleTimeoutSeconds = value }
        .onChange(of: azureEndpoint) { _, value in AppPreferences.shared.azureOpenAIEndpoint = value }
        .onChange(of: azureDeployment) { _, value in AppPreferences.shared.azureOpenAIDeployment = value }
        .onChange(of: azureTimeout) { _, value in AppPreferences.shared.azureOpenAITimeoutSeconds = value }
        .onChange(of: azureReasoningDeployment) { _, value in AppPreferences.shared.azureOpenAIReasoningDeployment = value }
    }

    private var removeKeyBinding: Binding<Bool> {
        Binding(
            get: { keyPendingRemoval != nil },
            set: { if !$0 { keyPendingRemoval = nil } }
        )
    }

    private var removeKeyDialogTitle: String {
        let provider = keyPendingRemoval?.displayName ?? ""
        return "Remove the \(provider) key from Keychain?"
    }

    // MARK: Cleanup

    private var destination: CleanupProviderDestination {
        CleanupProviderFactory.selectedDestination()
    }

    private var hasKeyForSelectedProvider: Bool {
        switch destination.providerID {
        case .openAICompatible:
            hasKeyForItsServer(.openAICompatible) || OpenAIChatCleanupService.isLocalBaseURL(compatibleBaseURL)
        case .azureOpenAI:
            hasKeyForItsServer(.azureOpenAI)
        default:
            viewModel.hasStoredKey(for: destination.providerID)
        }
    }

    private func hasKeyForItsServer(_ account: CleanupCredentialAccount) -> Bool {
        viewModel.storedCleanupKeys.contains(account) && otherServer(of: account) == nil
    }

    /// The name of the server a stored key is for when the address in the
    /// field is another one. Reads the field, not the preference, which
    /// changes only after this view has redrawn.
    private func otherServer(of account: CleanupCredentialAccount) -> String? {
        guard viewModel.storedCleanupKeys.contains(account) else { return nil }
        let typed = account == .azureOpenAI
            ? try? OpenAIChatCleanupService.server(providerID: .azureOpenAI, baseURL: azureEndpoint)
            : try? OpenAIChatCleanupService.server(providerID: .openAICompatible, baseURL: compatibleBaseURL)
        let saved = viewModel.cleanupKeyServers[account] ?? SavedCleanupKey.unknownServer
        return saved == typed ? nil : CleanupProviderFactory.serverName(saved)
    }

    /// The master switch. The plans and providers sit right below it, so a
    /// missing key or sign-in is said here and fixed there.
    private var cleanupSwitch: some View {
        SettingsGroup {
            SettingsRow(
                title: "AI cleanup",
                detail: viewModel.bedrockCleanupEnabled
                    ? "Runs on \(Self.summary(of: destination))."
                    : "Off: dictations are pasted as recognized, with your vocabulary applied. Filters need cleanup on."
            ) {
                Toggle("AI cleanup", isOn: $viewModel.bedrockCleanupEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .accessibilityLabel("AI cleanup")
                    .accessibilityHint("Rewrites new dictations with the filter in use")
            }
            if viewModel.bedrockCleanupEnabled, !hasKeyForSelectedProvider {
                SettingsDivider()
                SettingsNotice(
                    title: destination.providerID == .chatGPTPlan
                        ? "Sign in below to use your ChatGPT plan"
                        : "Add your \(destination.providerID.displayName) key below",
                    detail: "Until then, dictations keep their original transcript."
                ) {
                    EmptyView()
                }
            }
        }
    }

    // MARK: Plans

    private var plansGroup: some View {
        SettingsGroup(
            title: "Your plans",
            footer: "These draw on a plan you already pay for. Claude plan credits can also use credits bought for the linked organization. Audio never leaves this Mac. Cleanup sends only transcript text, the filter’s and app’s rules, and your 50 newest vocabulary spellings, with their Heard as words."
        ) {
            chatGPTPlanSection
            SettingsDivider()
            claudePlanSection
        }
    }

    @ViewBuilder
    private var chatGPTPlanSection: some View {
        planHeader(
            .chatGPTPlan,
            symbol: "bubble.left.and.text.bubble.right",
            detail: chatGPTPlan.isSignedIn
                ? "Using ChatGPT plan. Requests count against its allowance for other apps."
                : "Go, Plus, Pro or Business. Sign in with ChatGPT; no key to copy.",
            isReady: chatGPTPlan.isSignedIn
        )
        if let attention = chatGPTPlan.attention {
            SettingsDivider()
            chatGPTAttentionNotice(attention)
        }
        SettingsDivider()
        switch chatGPTPlan.phase {
        case .signedOut:
            SettingsRow(
                title: "Sign in",
                detail: "Opens OpenAI in your browser. WorkFlow keeps the sign-in in Keychain and never sees your password."
            ) {
                HStack(spacing: WFSpace.sm) {
                    SettingsWebLink("Learn more", destination: ChatGPTPlan.helpURL)
                    continueWithChatGPTButton
                }
            }
        case .signingIn:
            SettingsRow(title: "Waiting for your browser…", detail: "Finish signing in to ChatGPT there, then come back.") {
                HStack(spacing: WFSpace.sm) {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { chatGPTPlan.cancelSignIn() }
                }
            }
        case .signedIn(let email):
            SettingsRow(title: "Account", detail: email ?? "Signed in with ChatGPT") {
                SettingsWebLink("Manage usage", destination: ChatGPTPlan.manageUsageURL)
            }
            SettingsDivider()
            chatGPTModelRow
            SettingsDivider()
            SettingsRow(
                title: "Reasoning effort",
                detail: "None answers fastest. If a model refuses it, choose Don’t send."
            ) {
                Picker("ChatGPT reasoning effort", selection: $chatGPTReasoningEffort) {
                    ForEach(OpenAIReasoningEffort.allCases) { effort in
                        Text(effort.displayName).tag(effort)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }
            SettingsDivider()
            timeoutRow(value: $chatGPTTimeout, range: 1...60)
            SettingsDivider()
            HStack(spacing: WFSpace.sm) {
                testButton(
                    title: "Test",
                    isTesting: chatGPTPlan.isTesting,
                    accessibility: chatGPTPlan.isTesting ? "Testing your ChatGPT plan" : "Test cleanup with your ChatGPT plan"
                ) { Task { await chatGPTPlan.test() } }
                Spacer(minLength: 0)
                Button("Disconnect…", role: .destructive) { confirmsDisconnect = true }
                    .accessibilityLabel("Disconnect your ChatGPT plan")
            }
            .controlSize(.regular)
            .settingsRowPadding()
        }
        if !chatGPTPlan.status.isEmpty {
            statusText(chatGPTPlan.status)
        }
    }

    private var continueWithChatGPTButton: some View {
        Button {
            chatGPTPlan.signIn()
        } label: {
            Text("Continue with ChatGPT")
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.regular)
        .accessibilityHint("Opens OpenAI’s sign-in page in your browser")
    }

    @ViewBuilder
    private var chatGPTModelRow: some View {
        SettingsRow(title: "Model", detail: chatGPTModelDetail) {
            if chatGPTPlan.models.isEmpty {
                if chatGPTPlan.isLoadingModels {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Load models") { Task { await chatGPTPlan.loadModels() } }
                }
            } else {
                Picker("ChatGPT model", selection: $chatGPTModelID) {
                    ForEach(chatGPTPlan.models) { model in
                        Text(model.title).tag(model.slug)
                    }
                    if !chatGPTModelID.isEmpty, !chatGPTPlan.models.contains(where: { $0.slug == chatGPTModelID }) {
                        Text(chatGPTModelID).tag(chatGPTModelID)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }
        }
    }

    private var chatGPTModelDetail: String {
        chatGPTPlan.models.isEmpty
            ? "The models your account may use appear here."
            : "Models your ChatGPT account may use, in OpenAI’s order."
    }

    @ViewBuilder
    private func chatGPTAttentionNotice(_ attention: ChatGPTPlanAttention) -> some View {
        switch attention {
        case .usageLimitReached:
            SettingsNotice(
                title: "Your plan’s allowance is used up",
                detail: "Dictations keep their original transcript until it comes back. WorkFlow tries again after 15 minutes."
            ) {
                SettingsLinkButton(title: "Try now") { chatGPTPlan.tryAgainNow() }
            }
        case .signInAgain:
            SettingsNotice(
                title: "Sign in to ChatGPT again",
                detail: "ChatGPT ended WorkFlow’s sign-in. Until you sign in, dictations keep their original transcript."
            ) {
                EmptyView()
            }
        case .notEligible:
            SettingsNotice(
                title: "This account can’t use its plan here",
                detail: "Plan usage in other apps needs Go, Plus, Pro or Business. On Business, a workspace admin must allow WorkFlow."
            ) {
                SettingsWebLink("Learn more", destination: ChatGPTPlan.helpURL)
            }
        }
    }

    @ViewBuilder
    private var claudePlanSection: some View {
        planHeader(
            .claudePlan,
            symbol: "key",
            detail: "Max, Ultra and Team include monthly API credits. Claude sign-ins work only in Anthropic’s own apps, so WorkFlow uses a key from your plan’s credits.",
            isReady: viewModel.hasStoredKey(for: .claudePlan)
        )
        SettingsDivider()
        VStack(alignment: .leading, spacing: 8) {
            setupStep(1, "Link a Claude Console organization to your plan: on claude.ai, Settings › Billing › API credits › Link organization. Team owners use Organization settings › Billing.") {
                SettingsWebLink("Open billing", destination: Self.claudeBillingURL)
            }
            setupStep(2, "In that organization, create an API key. Only keys from the linked organization use the credits.") {
                SettingsWebLink("Open Console keys", destination: Self.claudeKeysURL)
            }
            setupStep(3, "Paste the key below and choose Save & Test. It’s saved to Keychain only after the test passes.") {
                SettingsWebLink("Plan terms", destination: Self.claudeCreditsHelpURL)
            }
        }
        .settingsRowPadding()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Claude plan credits setup")
        SettingsDivider()
        keyRow(
            title: "Claude plan credits key",
            prompt: "Key from the linked organization",
            text: enteredKey(for: .claudePlan),
            isStored: viewModel.hasStoredKey(for: .claudePlan),
            accessibilityLabel: "Claude plan credits API key",
            link: nil
        )
        SettingsDivider()
        textRow(
            "Model",
            detail: "Claude Haiku 5.5 is recommended. Any Messages API model ID works; credits pay API prices, so a small model lasts longest.",
            prompt: AnthropicCleanupService.recommendedModelID,
            text: $claudePlanModelID,
            width: 240,
            accessibilityLabel: "Claude plan credits model"
        )
        SettingsDivider()
        timeoutRow(value: $claudePlanTimeout, range: 1...60)
        SettingsDivider()
        actionsRow(
            for: .claudePlan,
            testTitle: "Save & Test",
            testAccessibility: testingProvider == .claudePlan ? "Testing Claude plan credits" : "Save the key and test Claude plan credits",
            canRemoveKey: viewModel.hasStoredKey(for: .claudePlan)
        ) { EmptyView() }
        if statusProvider == .claudePlan, !providerStatus.isEmpty {
            statusText(providerStatus)
        }
    }

    private func setupStep<Link: View>(_ number: Int, _ text: String, @ViewBuilder link: () -> Link) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number)")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 14, alignment: .trailing)
            Text(text)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            link()
        }
    }

    /// A plan's name, what it covers, and whether it is the AI in use.
    private func planHeader(_ plan: CleanupProviderID, symbol: String, detail: String, isReady: Bool) -> some View {
        HStack(alignment: .center, spacing: WFSpace.md) {
            Image(systemName: symbol)
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(plan.displayName)
                    .font(.system(size: 13, weight: .semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            useControl(plan, isReady: isReady)
        }
        .settingsRowPadding()
    }

    /// "In use" for the provider in use; otherwise a Use button, which a
    /// plan offers only once it is signed in or has a key.
    @ViewBuilder
    private func useControl(_ provider: CleanupProviderID, isReady: Bool) -> some View {
        if providerID == provider {
            Label("In use", systemImage: "checkmark.circle.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(ThemePalette.ink(colorScheme))
                .fixedSize()
                .accessibilityLabel("\(provider.displayName) is in use")
        } else {
            Button("Use") { providerID = provider }
                .disabled(!isReady)
                .fixedSize()
                .accessibilityLabel("Use \(provider.displayName)")
                .help(isReady ? "Use \(provider.displayName) for cleanup, Draft and Learn" : "Set it up first")
        }
    }

    // MARK: Pay per use

    private var payPerUseGroup: some View {
        SettingsGroup(
            title: "Pay per use",
            footer: "Billed by the provider for each request. Keys are kept in macOS Keychain and remote providers must use HTTPS."
        ) {
            SettingsRow(title: "Provider", detail: providerDetail(payPerUseID)) {
                HStack(spacing: WFSpace.sm) {
                    Picker("Cleanup provider", selection: $payPerUseID) {
                        ForEach(CleanupProviderID.pickerOrder) { provider in
                            Text(provider.displayName).tag(provider)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    if providerID.isPlan {
                        useControl(payPerUseID, isReady: true)
                    }
                }
            }
            SettingsDivider()
            switch payPerUseID {
            case .bedrock: bedrockFields
            case .ollama: ollamaFields
            case .openAICompatible: compatibleFields
            case .azureOpenAI: azureFields
            case .openAI: openAIFields
            case .anthropic: anthropicFields
            case .chatGPTPlan, .claudePlan: EmptyView()
            }
            let status = payPerUseID == .bedrock ? viewModel.bedrockStatus : (statusProvider == payPerUseID ? providerStatus : "")
            if !status.isEmpty {
                statusText(status)
            }
        }
    }

    private func providerDetail(_ provider: CleanupProviderID) -> String {
        switch provider {
        case .bedrock: "On your AWS account, with a monthly estimated-cost stop. Nova Micro is the low-cost choice. For cleaner text, Claude Haiku 5.5 under Anthropic is recommended."
        case .ollama: "Runs on this Mac. No account, key, or API bill."
        case .openAICompatible: "OpenRouter, LM Studio, or any other chat-completions service."
        case .azureOpenAI: "A chat deployment in your Azure OpenAI or Microsoft Foundry resource."
        case .openAI: "Your own OpenAI API key, billed to your OpenAI account."
        case .anthropic: "Recommended, with Claude Haiku 5.5. Your own API key, billed to your Anthropic account."
        case .chatGPTPlan, .claudePlan: ""
        }
    }

    private var bedrockFields: some View {
        Group {
            keyRow(
                title: "API key",
                prompt: "Bedrock API key",
                text: $viewModel.bedrockAPIKeyInput,
                isStored: viewModel.hasBedrockAPIKey,
                accessibilityLabel: "Amazon Bedrock API key",
                link: ("Create a key", URL(string: "https://console.aws.amazon.com/bedrock/home#/api-keys")!)
            )
            SettingsDivider()
            textRow("Region", prompt: "us-east-1", text: $viewModel.bedrockRegion, width: 160)
            SettingsDivider()
            textRow(
                "Model",
                detail: BedrockPricing.supports(modelID: viewModel.bedrockModelID) ? "Nova Micro, with a verified price." : nil,
                prompt: "Model ID",
                text: $viewModel.bedrockModelID,
                width: 240
            )
            SettingsDivider()
            timeoutRow(value: $viewModel.bedrockTimeoutSeconds, range: 0.5...20)
            SettingsDivider()
            HStack(spacing: WFSpace.sm) {
                testButton(
                    title: "Save & Test",
                    isTesting: viewModel.isTestingBedrock,
                    accessibility: viewModel.isTestingBedrock ? "Testing Amazon Bedrock connection" : "Save API key and test Amazon Bedrock"
                ) { Task { await viewModel.saveAndTestBedrock() } }
                Button("Restore Defaults") { viewModel.restoreBedrockDefaults() }
                    .help("Nova Micro in us-east-1 with a 3-second timeout")
                Spacer(minLength: 0)
                if viewModel.hasBedrockAPIKey {
                    Button("Remove Key…", role: .destructive) { keyPendingRemoval = .bedrock }
                }
            }
            .controlSize(.regular)
            .settingsRowPadding()
        }
    }

    private var ollamaFields: some View {
        Group {
            SettingsRow(title: "Setup", detail: "Install Ollama, then run `ollama pull \(ollamaModelID)` once in Terminal.") {
                SettingsWebLink("Get Ollama", destination: URL(string: "https://ollama.com/download/mac")!)
            }
            SettingsDivider()
            textRow("Server", prompt: "http://localhost:11434", text: $ollamaBaseURL, width: 240)
            SettingsDivider()
            textRow("Model", prompt: "llama3.2:3b", text: $ollamaModelID, width: 240)
            SettingsDivider()
            timeoutRow(value: $ollamaTimeout, range: 1...60)
            SettingsDivider()
            actionsRow(
                for: .ollama,
                testTitle: "Test Ollama",
                testAccessibility: testingProvider == .ollama ? "Testing Ollama" : "Test Ollama on this Mac",
                canRemoveKey: false
            ) { EmptyView() }
        }
    }

    private var compatibleFields: some View {
        Group {
            textRow("Base URL", prompt: "https://api.example.com/v1", text: $compatibleBaseURL, width: 240)
            SettingsDivider()
            textRow(
                "Model",
                detail: "Required: the model ID your service lists. For OpenAI itself, choose OpenAI above for a checked setup.",
                prompt: "Provider model ID",
                text: $compatibleModelID,
                width: 240,
                accessibilityLabel: "OpenAI-compatible model"
            )
            SettingsDivider()
            keyRow(
                title: "API key",
                prompt: "API key",
                text: enteredKey(for: .openAICompatible),
                isStored: hasKeyForItsServer(.openAICompatible),
                otherServer: otherServer(of: .openAICompatible),
                accessibilityLabel: "OpenAI-compatible API key",
                link: nil
            )
            SettingsDivider()
            timeoutRow(value: $compatibleTimeout, range: 1...60)
            SettingsDivider()
            actionsRow(
                for: .openAICompatible,
                testTitle: "Save & Test",
                testAccessibility: testingProvider == .openAICompatible ? "Testing the OpenAI-compatible connection" : "Save API key and test the OpenAI-compatible connection",
                canRemoveKey: viewModel.hasStoredKey(for: .openAICompatible)
            ) { EmptyView() }
        }
    }

    private var azureFields: some View {
        Group {
            SettingsRow(title: "Foundry", detail: "Usage bills to your Azure subscription; whether credits apply is up to Microsoft.") {
                SettingsWebLink("Open Foundry", destination: URL(string: "https://ai.azure.com")!)
            }
            SettingsDivider()
            textRow("Endpoint", prompt: "https://YOUR-RESOURCE.openai.azure.com", text: $azureEndpoint, width: 240, accessibilityLabel: "Azure OpenAI endpoint")
            SettingsDivider()
            textRow("Deployment", prompt: "Your deployment name", text: $azureDeployment, width: 240, accessibilityLabel: "Azure OpenAI deployment name")
            SettingsDivider()
            keyRow(
                title: "API key",
                prompt: "Azure OpenAI API key",
                text: enteredKey(for: .azureOpenAI),
                isStored: hasKeyForItsServer(.azureOpenAI),
                otherServer: otherServer(of: .azureOpenAI),
                accessibilityLabel: "Azure OpenAI API key",
                link: nil
            )
            SettingsDivider()
            SettingsToggleRow(
                title: "Reasoning deployment",
                detail: "For o-series or GPT-5, which reject temperature; WorkFlow sends a low reasoning effort instead.",
                isOn: $azureReasoningDeployment
            )
            SettingsDivider()
            timeoutRow(value: $azureTimeout, range: 1...60)
            SettingsDivider()
            actionsRow(
                for: .azureOpenAI,
                testTitle: "Save & Test",
                testAccessibility: testingProvider == .azureOpenAI ? "Testing Azure OpenAI connection" : "Save API key and test Azure OpenAI",
                canRemoveKey: viewModel.hasStoredKey(for: .azureOpenAI)
            ) { EmptyView() }
        }
    }

    private var openAIFields: some View {
        Group {
            keyRow(
                title: "API key",
                prompt: "OpenAI API key",
                text: enteredKey(for: .openAI),
                isStored: viewModel.hasStoredKey(for: .openAI),
                accessibilityLabel: "OpenAI API key",
                link: ("Create a key", URL(string: "https://platform.openai.com/api-keys")!)
            )
            SettingsDivider()
            textRow(
                "Model",
                detail: "Any Chat Completions model ID.",
                prompt: OpenAIChatCleanupService.recommendedOpenAIModelID,
                text: $openAIModelID,
                width: 240,
                accessibilityLabel: "OpenAI model"
            )
            SettingsDivider()
            SettingsRow(
                title: "Reasoning effort",
                detail: "None answers fastest. Older models such as GPT-4.1 reject it; choose Don’t send."
            ) {
                Picker("OpenAI reasoning effort", selection: $openAIReasoningEffort) {
                    ForEach(OpenAIReasoningEffort.allCases) { effort in
                        Text(effort.displayName).tag(effort)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }
            SettingsDivider()
            timeoutRow(value: $openAITimeout, range: 1...60)
            SettingsDivider()
            actionsRow(
                for: .openAI,
                testTitle: "Save & Test",
                testAccessibility: testingProvider == .openAI ? "Testing OpenAI connection" : "Save API key and test OpenAI",
                canRemoveKey: viewModel.hasStoredKey(for: .openAI)
            ) { EmptyView() }
        }
    }

    private var anthropicFields: some View {
        Group {
            keyRow(
                title: "API key",
                prompt: "Anthropic API key",
                text: enteredKey(for: .anthropic),
                isStored: viewModel.hasStoredKey(for: .anthropic),
                accessibilityLabel: "Anthropic API key",
                link: ("Create a key", Self.claudeKeysURL)
            )
            SettingsDivider()
            textRow(
                "Model",
                detail: "Any Messages API model ID. Claude Haiku 5.5 turns extended thinking off; other models keep their default and it counts toward the token limit.",
                prompt: AnthropicCleanupService.recommendedModelID,
                text: $anthropicModelID,
                width: 240,
                accessibilityLabel: "Anthropic model"
            )
            SettingsDivider()
            timeoutRow(value: $anthropicTimeout, range: 1...60)
            SettingsDivider()
            actionsRow(
                for: .anthropic,
                testTitle: "Save & Test",
                testAccessibility: testingProvider == .anthropic ? "Testing Anthropic connection" : "Save API key and test Anthropic",
                canRemoveKey: viewModel.hasStoredKey(for: .anthropic)
            ) { EmptyView() }
        }
    }

    // MARK: Rows

    private func enteredKey(for account: CleanupCredentialAccount) -> Binding<String> {
        Binding(
            get: { enteredKeys[account] ?? "" },
            set: { enteredKeys[account] = $0 }
        )
    }

    private func keyRow(
        title: String,
        prompt: String,
        text: Binding<String>,
        isStored: Bool,
        otherServer: String? = nil,
        accessibilityLabel: String,
        link: (String, URL)?
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: WFSpace.md) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13))
                if isStored {
                    Label("Stored in Keychain", systemImage: "lock.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let otherServer {
                    Label("Saved key is only for \(otherServer)", systemImage: "lock.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let link {
                    SettingsWebLink(link.0, destination: link.1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            SecureField(isStored ? "Enter a new key to replace it" : otherServer != nil ? "Enter this server’s key" : prompt, text: text)
                .textFieldStyle(.roundedBorder)
                .frame(width: 240)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityHint("Saved to macOS Keychain only after a successful connection test")
        }
        .settingsRowPadding()
    }

    private func textRow(
        _ title: String,
        detail: String? = nil,
        prompt: String,
        text: Binding<String>,
        width: CGFloat,
        accessibilityLabel: String? = nil
    ) -> some View {
        SettingsRow(title: title, detail: detail) {
            TextField(prompt, text: text)
                .textFieldStyle(.roundedBorder)
                .frame(width: width)
                .accessibilityLabel(accessibilityLabel ?? title)
        }
    }

    private func timeoutRow(value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        SettingsRow(title: "Timeout", detail: "A slower reply keeps your original transcript.") {
            Stepper(value: value, in: range, step: 0.5) {
                Text("\(value.wrappedValue, specifier: "%.1f") s")
                    .font(.callout.monospacedDigit())
            }
            .fixedSize()
            .accessibilityLabel("Timeout")
            .accessibilityValue("\(String(format: "%.1f", value.wrappedValue)) seconds")
        }
    }

    private func testButton(title: String, isTesting: Bool, accessibility: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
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
        .disabled(isTesting)
        .accessibilityLabel(accessibility)
    }

    private func actionsRow<Extra: View>(
        for provider: CleanupProviderID,
        testTitle: String,
        testAccessibility: String,
        canRemoveKey: Bool,
        @ViewBuilder extra: () -> Extra
    ) -> some View {
        HStack(spacing: WFSpace.sm) {
            testButton(title: testTitle, isTesting: testingProvider == provider, accessibility: testAccessibility) {
                Task { await testProvider(provider) }
            }
            extra()
            Spacer(minLength: 0)
            if canRemoveKey {
                Button("Remove Key…", role: .destructive) { keyPendingRemoval = provider }
            }
        }
        .controlSize(.regular)
        .settingsRowPadding()
    }

    private func statusText(_ status: String) -> some View {
        Text(status)
            .font(.caption)
            .foregroundStyle(status.localizedCaseInsensitiveContains("failed") || status.localizedCaseInsensitiveContains("couldn’t")
                             ? ThemePalette.caution(colorScheme) : Color.secondary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
            .accessibilityLabel("Connection status: \(status)")
    }

    private func clearStatus() {
        providerStatus = ""
        statusProvider = nil
    }

    // MARK: Last error

    private func lastErrorGroup(_ message: String) -> some View {
        SettingsGroup {
            SettingsNotice(
                title: "The last cleanup request didn’t finish",
                detail: message == TranscriptCleanupPipeline.safeFailureMessage
                    ? "That dictation kept its original transcript. A test above checks the connection."
                    : message
            ) {
                if let date = viewModel.bedrockLastErrorDate {
                    Text(date.formatted(.relative(presentation: .named)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
        }
    }

    // MARK: Cost

    private var costGroup: some View {
        let usage = viewModel.bedrockUsageSummary
        let limit = viewModel.bedrockMonthlyBudgetUSD
        let spent = usage.estimatedCostUSD
        let stopEnabled = viewModel.bedrockMonthlyBudgetEnabled
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Estimated cost")
                    .font(WFType.sectionLabel)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if providerID == .bedrock {
                    SettingsWebLink("AWS pricing", destination: BedrockPricing.pricingURL)
                } else if providerID == .chatGPTPlan {
                    SettingsWebLink("Manage usage", destination: ChatGPTPlan.manageUsageURL)
                }
            }
            .padding(.horizontal, WFSpace.md)
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(BedrockPricing.formatUSD(spent))
                            .font(.system(size: 28, weight: .semibold).monospacedDigit())
                        Text("this month")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if stopEnabled {
                            Text("of \(BedrockPricing.formatUSD(limit))")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Estimated cost this month: \(BedrockPricing.formatUSD(spent))\(stopEnabled ? " of a \(BedrockPricing.formatUSD(limit)) stop" : "")")
                    if stopEnabled {
                        ProgressView(value: min(spent, limit), total: max(limit, 0.0001))
                            .tint(spent >= limit ? ThemePalette.caution(colorScheme) : ThemePalette.ink(colorScheme))
                            .accessibilityHidden(true)
                        Text(spent >= limit
                             ? "Stop reached: Bedrock requests pause until next month."
                             : "\(BedrockPricing.formatUSD(max(0, limit - spent))) left before Bedrock requests pause.")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(spent >= limit ? ThemePalette.caution(colorScheme) : Color.secondary)
                    }
                }
                .settingsRowPadding()
                .padding(.vertical, 4)
                SettingsDivider()
                SettingsRow(
                    title: "Monthly stop",
                    detail: "At this estimate, Bedrock cleanup, filter drafting, and Learn pause until next month, and dictations keep their original transcript. It’s an estimate, not a billing cap."
                ) {
                    HStack(spacing: WFSpace.sm) {
                        if stopEnabled {
                            Stepper(value: $viewModel.bedrockMonthlyBudgetUSD, in: 0.05...10, step: 0.05) {
                                Text(BedrockPricing.formatUSD(viewModel.bedrockMonthlyBudgetUSD))
                                    .font(.callout.monospacedDigit())
                            }
                            .fixedSize()
                            .accessibilityLabel("Stop amount")
                            .accessibilityValue(BedrockPricing.formatUSD(viewModel.bedrockMonthlyBudgetUSD))
                        }
                        Toggle("Monthly stop", isOn: $viewModel.bedrockMonthlyBudgetEnabled)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .labelsHidden()
                            .accessibilityLabel("Monthly estimated-cost stop")
                            .accessibilityHint("Pauses Bedrock requests when this month’s estimate reaches the amount")
                    }
                }
                if providerID == .bedrock, !BedrockPricing.supports(modelID: viewModel.bedrockModelID) {
                    SettingsDivider()
                    SettingsNotice(
                        title: "No verified price for this model",
                        detail: "WorkFlow can’t estimate it, so the stop can’t apply. Restore Defaults switches to Nova Micro."
                    ) { EmptyView() }
                }
                SettingsDivider()
                SettingsDisclosureRow(
                    title: "Usage this month",
                    detail: "\(countLabel(usage.cleanedDictations, singular: "dictation", plural: "dictations")) cleaned · \((usage.inputTokens + usage.outputTokens).formatted(.number)) tokens",
                    isExpanded: $showsUsage
                )
                if showsUsage {
                    usageDetails(usage)
                }
            }
            .settingsSurface()
            Text(costFooter)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, WFSpace.md)
        }
    }

    private var costFooter: String {
        switch providerID {
        case .bedrock:
            "Estimated from token counts at the AWS price checked \(BedrockPricing.asOfDate). Your AWS bill is authoritative."
        case .ollama:
            "Ollama runs on this Mac, so cleanup has no API cost. The stop applies only to Amazon Bedrock."
        case .chatGPTPlan:
            "Your ChatGPT plan pays for these requests from its allowance, not a bill; WorkFlow counts their tokens. The stop applies only to Amazon Bedrock."
        case .claudePlan:
            "Your Claude plan’s monthly API credits pay for these requests at API prices; WorkFlow counts tokens but doesn’t price them. The stop applies only to Amazon Bedrock."
        case .openAICompatible, .azureOpenAI, .openAI, .anthropic:
            "WorkFlow counts tokens for \(providerID.displayName) but doesn’t estimate its prices; usage bills to your account. The stop applies only to Amazon Bedrock."
        }
    }

    @ViewBuilder
    private func usageDetails(_ usage: BedrockUsageSummary) -> some View {
        SettingsDivider()
        valueRow("Cleaned", "\(usage.cleanedDictations)")
        SettingsDivider()
        valueRow("Kept the original transcript", "\(usage.fallbackDictations)",
                 detail: "Cleanup didn’t finish, or the stop was reached.")
        if usage.localCleanedDictations > 0 {
            SettingsDivider()
            valueRow("Cleaned on this Mac", "\(usage.localCleanedDictations)")
        }
        if usage.filterDraftRequests > 0 {
            SettingsDivider()
            valueRow("Filter drafts", "\(usage.filterDraftRequests)")
        }
        SettingsDivider()
        valueRow("Tokens", "\(usage.inputTokens.formatted(.number)) in · \(usage.outputTokens.formatted(.number)) out")
        if usage.unpricedDictations > 0 {
            SettingsDivider()
            SettingsNotice(
                title: "\(countLabel(usage.unpricedDictations, singular: "request", plural: "requests")) without a price",
                detail: "They used a provider or model WorkFlow can’t price, so they aren’t in the total."
            ) { EmptyView() }
        }
    }

    private func valueRow(_ title: String, _ value: String, detail: String? = nil) -> some View {
        SettingsRow(title: title, detail: detail) {
            Text(value)
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Connection test

    @MainActor
    private func testProvider(_ provider: CleanupProviderID) async {
        testingProvider = provider
        statusProvider = provider
        defer { testingProvider = nil }
        let account = provider.credentialAccount
        let enteredKey = account.map { (enteredKeys[$0] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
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
                    setKeyState(stored: true, server: testedKey.server, for: account)
                } catch {
                    providerStatus = "Connected, but the key could not be saved: \(error.localizedDescription)"
                    return
                }
            }
            let tokenCount = (result.inputTokens ?? 0) + (result.outputTokens ?? 0)
            providerStatus = tokenCount > 0 ? "Connected · \(tokenCount.formatted(.number)) tokens for this test." : "Connected successfully."
        } catch {
            let reason = Self.connectionFailureReason(error)
            if account != nil, !enteredKey.isEmpty {
                providerStatus = "Connection failed; the new key was not saved: \(reason)"
            } else {
                providerStatus = "Connection failed: \(reason)"
            }
        }
    }

    static func connectionFailureReason(_ error: Error) -> String {
        if let error = error as? URLError, error.code == .timedOut {
            return "No reply within the timeout. Dictations would keep their original transcript."
        }
        return (error as? LocalizedError)?.errorDescription ?? "The request failed."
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
            setKeyState(stored: false, for: account)
            providerStatus = "API key removed from Keychain."
        } catch {
            providerStatus = error.localizedDescription
        }
    }

    /// Clears the entry field and records whether a key is stored, and for
    /// which server.
    private func setKeyState(stored: Bool, server: String? = nil, for account: CleanupCredentialAccount) {
        enteredKeys[account] = nil
        viewModel.cleanupKeyServers[account] = server
        if stored {
            viewModel.storedCleanupKeys.insert(account)
        } else {
            viewModel.storedCleanupKeys.remove(account)
        }
    }
}
