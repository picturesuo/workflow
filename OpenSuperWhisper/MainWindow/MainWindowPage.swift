import SwiftUI

/// What the main window's content column shows: a History list, one of the
/// writing pages the sidebar lists under Filters and Teach, or Settings.
enum MainWindowPage: Hashable {
    case history(HistoryScope)
    /// Every filter as a card.
    case filters
    case auto
    case filter(CleanupFilterSelection)
    case newFilter
    case words
    case learn
    case settings

    var title: String {
        switch self {
        case .history(let scope): scope.title
        case .filters: "Filters"
        case .auto: WritingFilterPreferences.autoTitle
        case .filter: "Filters"
        case .newFilter: "New filter"
        case .words: "Words"
        case .learn: "Learn"
        case .settings: "Settings"
        }
    }

    var historyScope: HistoryScope? {
        if case .history(let scope) = self { return scope }
        return nil
    }
}

/// Where a sidebar item, the menu bar or a filter menu sends the person: a
/// page of the main window, or Settings at one of its groups.
enum MainWindowRoute: Equatable {
    case page(MainWindowPage)
    /// Nil opens it at the top.
    case settings(SettingsPageGroup?)
}

/// The one route into the main window's pages from outside it: the menu
/// bar's Manage Filters, Learn and Start Meeting Recording, and filter
/// menus' Manage Filters.
@MainActor
enum MainWindowRequest {
    struct Request: Equatable {
        let page: MainWindowPage
        /// Meetings opens with its name field focused, ready to start.
        var focusesMeetingName = false
        var newFilterSeed: NewFilterSeed? = nil
    }

    /// Waits until a main window shows it, so a request made before that
    /// window exists (a menu-bar-only launch) is not lost.
    private static var pending: Request?

    static func open(_ page: MainWindowPage) {
        send(Request(page: page))
    }

    /// Meetings with its name field focused, where one click on Start
    /// meeting records.
    static func startMeeting() {
        send(Request(page: .history(.meetings), focusesMeetingName: true))
    }

    /// New filter showing an opened filter file for review, or why it was refused.
    static func review(_ opening: AgentFilterOpening) {
        send(Request(page: .newFilter, newFilterSeed: NewFilterSeed(basedOn: nil, agentFile: opening)))
    }

    private static func send(_ request: Request) {
        pending = request
        NotificationCenter.default.post(name: .openMainWindowPage, object: nil)
    }

    /// Hands the waiting request to one window.
    static func takeRequest() -> Request? {
        defer { pending = nil }
        return pending
    }
}

/// Shows the requested page in the window that receives it.
struct OpenMainWindowPageRequests: ViewModifier {
    let open: (MainWindowRequest.Request) -> Void

    init(request: @escaping (MainWindowRequest.Request) -> Void) {
        open = request
    }

    func body(content: Content) -> some View {
        content
            .onAppear(perform: presentPendingRequest)
            .onReceive(NotificationCenter.default.publisher(for: .openMainWindowPage)) { _ in presentPendingRequest() }
    }

    private func presentPendingRequest() {
        guard let request = MainWindowRequest.takeRequest() else { return }
        open(request)
    }
}

/// What a filter page hands to New filter: the built-in it builds on, or
/// the saved filter it copies; or what an opened filter file proposes. A
/// new seed is a new New filter page.
struct NewFilterSeed: Equatable {
    let id = UUID()
    let basedOn: CleanupMode?
    var copying: CustomCleanupFilter? = nil
    var agentFile: AgentFilterOpening? = nil
}

/// Whether the open page holds filter work that leaving it would lose. Each
/// view that holds some adds its own with `unsavedFilterWork`.
struct UnsavedFilterWork: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = nextValue() || value }
}

extension View {
    func unsavedFilterWork(_ isUnsaved: Bool) -> some View {
        // preference(key:value:) would replace what the views inside report.
        transformPreference(UnsavedFilterWork.self) { $0 = $0 || isUnsaved }
    }
}
