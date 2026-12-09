import SwiftUI

/// The three places a setting can live. Filters, words, apps and learning
/// live in the main window; Settings keeps how dictation runs, the AI
/// provider and its cost, and what is stored on this Mac.
enum SettingsPane: String, CaseIterable, Identifiable {
    case dictation
    case ai
    case storage

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dictation: "Dictation"
        case .ai: "AI"
        case .storage: "Storage"
        }
    }

    var symbol: String {
        switch self {
        case .dictation: "mic"
        case .ai: "sparkles"
        case .storage: "internaldrive"
        }
    }
}

/// The one route into Settings: Cmd+, the menu bar, and the sidebar's
/// Settings and Time saved items all ask for Settings here.
@MainActor
enum SettingsRequest {
    struct Request: Equatable {
        /// Nil reopens the pane the person last viewed.
        let pane: SettingsPane?
    }

    /// Waits until a main window shows it, so a request made before that
    /// window exists (a menu-bar-only launch) is not lost.
    private static var pending: Request?

    static func open(pane: SettingsPane? = nil) {
        pending = Request(pane: pane)
        NotificationCenter.default.post(name: .openSettings, object: nil)
    }

    /// Hands the waiting request to one window.
    static func take() -> Request? {
        defer { pending = nil }
        return pending
    }
}

/// Presents Settings on the requested pane, or on the last one viewed.
struct OpenSettingsRequests: ViewModifier {
    @Binding var isPresented: Bool
    @Binding var pane: SettingsPane

    func body(content: Content) -> some View {
        content
            .onAppear(perform: presentPendingRequest)
            .onReceive(NotificationCenter.default.publisher(for: .openSettings)) { _ in presentPendingRequest() }
    }

    private func presentPendingRequest() {
        guard let request = SettingsRequest.take() else { return }
        if let requested = request.pane { pane = requested }
        isPresented = true
    }
}

struct SettingsView: View {
    @StateObject private var viewModel: SettingsViewModel
    @StateObject private var permissionsManager = PermissionsManager()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Binding private var selection: SettingsPane
    @StateObject private var chatGPTPlan: ChatGPTPlanSettingsModel
    @State private var previousModelURL: URL?
    private let fixedSize: CGSize?

    /// - Parameter chatGPTPlan: nil shows the sign-in `credentials` names.
    init(
        selection: Binding<SettingsPane>,
        credentials: StoredCredentialStatus = .keychain,
        size: CGSize? = nil,
        chatGPTPlan: ChatGPTPlanSettingsModel? = nil
    ) {
        _selection = selection
        _chatGPTPlan = StateObject(wrappedValue: chatGPTPlan ?? .forSettings(account: credentials.chatGPTPlan))
        _viewModel = StateObject(wrappedValue: SettingsViewModel(credentials: credentials))
        fixedSize = size
    }

    private var sheetSize: CGSize {
        if let fixedSize { return fixedSize }
        let visibleFrame = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        let width = min(720, visibleFrame.width - 40)
        let height = min(660, visibleFrame.height - 60)
        return CGSize(width: width, height: height)
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsPaneBar(selection: $selection)
                .padding(.top, WFSpace.lg)
                .padding(.bottom, WFSpace.md)
                .frame(maxWidth: .infinity)
            hairline
            ScrollView {
                pane
                    .frame(maxWidth: 620, alignment: .leading)
                    .padding(.horizontal, 28)
                    .padding(.top, 22)
                    .padding(.bottom, 28)
                    .frame(maxWidth: .infinity)
            }
            .id(selection)
            hairline
            footer
        }
        .frame(width: sheetSize.width, height: sheetSize.height)
        .background(ThemePalette.windowBackground(colorScheme))
        .tint(ThemePalette.controlTint)
        .onAppear {
            previousModelURL = viewModel.selectedModelURL
            if viewModel.selectedEngine == "fluidaudio" {
                viewModel.initializeFluidAudioModels()
            }
        }
        .onChange(of: viewModel.selectedEngine) { _, newEngine in
            if newEngine == "fluidaudio" {
                viewModel.initializeFluidAudioModels()
            }
        }
        .onChange(of: viewModel.fluidAudioModelVersion) { _, _ in
            Task { @MainActor in
                TranscriptionService.shared.reloadEngine()
            }
        }
        .onChange(of: viewModel.selectedModelURL) { _, newURL in
            if viewModel.selectedEngine == "whisper", let modelPath = newURL?.path {
                Task { @MainActor in
                    TranscriptionService.shared.reloadModel(with: modelPath)
                }
            }
        }
    }

    @ViewBuilder
    private var pane: some View {
        switch selection {
        case .dictation:
            DictationSettingsView(viewModel: viewModel, permissionsManager: permissionsManager)
        case .ai:
            AISettingsView(viewModel: viewModel, chatGPTPlan: chatGPTPlan)
        case .storage:
            StorageSettingsView(viewModel: viewModel)
        }
    }

    private var hairline: some View {
        Rectangle()
            .fill(ThemePalette.hairline(colorScheme))
            .frame(height: 1)
    }

    private var footer: some View {
        HStack {
            Link(destination: URL(string: "https://github.com/picturesuo/WorkFlow")!) {
                Label("WorkFlow on GitHub", systemImage: "star")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            Spacer()
            Button("Done") {
                if viewModel.selectedEngine == "whisper" {
                    if viewModel.selectedModelURL != previousModelURL, let modelPath = viewModel.selectedModelURL?.path {
                        TranscriptionService.shared.reloadModel(with: modelPath)
                    }
                }
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, WFSpace.md)
    }
}
