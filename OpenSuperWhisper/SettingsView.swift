import SwiftUI

/// The Settings page's groups, in the order they are drawn.
enum SettingsPageGroup: String, CaseIterable, Identifiable {
    case shortcut
    case dictation
    case capsule
    case startup
    case ai
    case storage
    case month

    var id: String { rawValue }

    var title: String {
        switch self {
        case .shortcut: "Shortcut"
        case .dictation: "Dictation"
        case .capsule: "Recording capsule"
        case .startup: "Startup"
        case .ai: "AI"
        case .storage: "Storage"
        case .month: "This month"
        }
    }
}

/// The one route into Settings from outside a main window: Command-comma and
/// the menu bar ask here. A window's own Settings items open it in that window.
@MainActor
enum SettingsRequest {
    /// Waits until a main window shows it, so a request made before that
    /// window exists (a menu-bar-only launch) is not lost.
    private static var isPending = false

    static func open() {
        isPending = true
        NotificationCenter.default.post(name: .openSettings, object: nil)
    }

    /// Hands the waiting request to one window.
    static func take() -> Bool {
        defer { isPending = false }
        return isPending
    }
}

/// Opens Settings in the window that takes the request.
struct OpenSettingsRequests: ViewModifier {
    let open: () -> Void

    init(open: @escaping () -> Void) {
        self.open = open
    }

    func body(content: Content) -> some View {
        content
            .onAppear(perform: presentPendingRequest)
            .onReceive(NotificationCenter.default.publisher(for: .openSettings)) { _ in presentPendingRequest() }
    }

    private func presentPendingRequest() {
        if SettingsRequest.take() { open() }
    }
}

/// Settings: one page of the main window, holding every setting.
struct SettingsView: View {
    @StateObject private var viewModel: SettingsViewModel
    @StateObject private var chatGPTPlan: ChatGPTPlanSettingsModel
    @ObservedObject private var permissionsManager: PermissionsManager
    /// The group to bring into view, cleared once it is.
    @Binding private var target: SettingsPageGroup?
    @Environment(\.colorScheme) private var colorScheme

    /// - Parameters:
    ///   - unsavedKeys: kept by the window, so a typed key outlives this page.
    ///   - chatGPTPlan: nil shows the sign-in `credentials` names.
    init(
        target: Binding<SettingsPageGroup?> = .constant(nil),
        permissionsManager: PermissionsManager,
        credentials: StoredCredentialStatus = .keychain,
        unsavedKeys: UnsavedKeys,
        chatGPTPlan: ChatGPTPlanSettingsModel? = nil
    ) {
        _target = target
        _permissionsManager = ObservedObject(wrappedValue: permissionsManager)
        _chatGPTPlan = StateObject(wrappedValue: chatGPTPlan ?? .forSettings(account: credentials.chatGPTPlan))
        _viewModel = StateObject(wrappedValue: SettingsViewModel(credentials: credentials, unsavedKeys: unsavedKeys))
    }

    var body: some View {
        GeometryReader { page in
            ScrollViewReader { scroller in
                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        ShortcutSettingsSection(viewModel: viewModel, permissionsManager: permissionsManager)
                        DictationSettingsSection(viewModel: viewModel)
                        CapsuleSettingsSection()
                        StartupSettingsSection(viewModel: viewModel)
                        AISettingsSection(viewModel: viewModel, unsavedKeys: viewModel.unsavedKeys, chatGPTPlan: chatGPTPlan)
                        StorageSettingsSection(viewModel: viewModel)
                        MonthSettingsSection(viewModel: viewModel)
                    }
                    .frame(maxWidth: SettingsPageStyle.maximumWidth, alignment: .leading)
                    .padding(.horizontal, HistoryRow.horizontalPadding)
                    .padding(.top, WFSpace.lg)
                    .padding(.bottom, WFSpace.xl)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .task(id: target) {
                    guard let target else { return }
                    scroller.scrollTo(target, anchor: .top)
                    self.target = nil
                }
            }
            .environment(\.settingsPageIsNarrow, page.size.width < SettingsPageStyle.stackingWidth)
        }
        .background(ThemePalette.contentBackground(colorScheme))
        .tint(ThemePalette.controlTint)
    }
}
