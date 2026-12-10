import SwiftUI

/// What the main window's content column shows: a History list, or one of
/// the writing pages the sidebar lists under Filters and Teach.
enum MainWindowPage: Hashable {
    case history(HistoryScope)
    /// Every filter as a card.
    case filters
    case auto
    case filter(CleanupFilterSelection)
    case newFilter
    case words
    case apps
    case learn

    var title: String {
        switch self {
        case .history(let scope): scope.title
        case .filters: "Filters"
        case .auto: WritingFilterPicker.autoTitle
        case .filter: "Filters"
        case .newFilter: "New filter"
        case .words: "Words"
        case .apps: "Apps"
        case .learn: "Learn"
        }
    }

    var historyScope: HistoryScope? {
        if case .history(let scope) = self { return scope }
        return nil
    }
}

/// Where a sidebar item, the menu bar or a filter menu sends the person: a
/// page of the main window, or Settings on one of its panes.
enum MainWindowRoute: Equatable {
    case page(MainWindowPage)
    /// Nil reopens the pane the person last viewed.
    case settings(SettingsPane?)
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

    private static func send(_ request: Request) {
        pending = request
        NotificationCenter.default.post(name: .openMainWindowPage, object: nil)
    }

    /// Hands the waiting request to one window.
    static func takeRequest() -> Request? {
        defer { pending = nil }
        return pending
    }

    static func take() -> MainWindowPage? {
        takeRequest()?.page
    }
}

/// Shows the requested page in the window that receives it.
struct OpenMainWindowPageRequests: ViewModifier {
    let open: (MainWindowRequest.Request) -> Void

    init(open: @escaping (MainWindowPage) -> Void) {
        self.open = { open($0.page) }
    }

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

/// What the overview's box hands to New filter: the words typed and the
/// writing dropped there. A new seed is a new New filter page.
struct NewFilterSeed: Equatable {
    let id = UUID()
    let request: String
    let example: DroppedWriting?
}
