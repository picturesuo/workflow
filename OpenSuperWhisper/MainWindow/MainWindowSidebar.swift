import SwiftUI

// MARK: - Panes

/// The main window's three panes and the widths at which the side panes
/// give their room to History.
enum MainWindowPanes {
    static let sidebarWidth: CGFloat = 200
    /// The inspector's width until the person drags its edge.
    static let inspectorWidth: CGFloat = 300
    /// The widths a drag of the inspector's edge can leave it at.
    static let inspectorWidthRange: ClosedRange<CGFloat> = 240...420
    /// A drag that would leave the inspector narrower than this hides it.
    static let inspectorHideWidth: CGFloat = 200
    /// The inspector's width, kept across launches.
    static let inspectorWidthKey = "mainWindowInspectorWidth"
    /// Whether the person wants the inspector, kept across launches.
    static let inspectorShownKey = "mainWindowInspectorShown"
    /// The size the window opens at.
    static let opening = CGSize(width: 980, height: 680)
    static let minimum = CGSize(width: 440, height: 460)
    /// Below this window width the inspector is hidden.
    static let inspectorMinimumWindowWidth: CGFloat = 760
    /// Below this window width the sidebar is hidden too.
    static let sidebarMinimumWindowWidth: CGFloat = 700

    /// Set once a window saved before the panes existed has been widened, so
    /// a window the person narrows later stays as they left it.
    static let savedFrameWidenedKey = "mainWindowSavedFrameWidenedForPanes"

    /// A window frame saved before the panes existed is too narrow for the
    /// inspector; it opens once at the opening size, keeping its top edge
    /// and a taller saved height, on the same screen. Nil leaves it alone.
    static func widenedFrame(_ frame: CGRect, within visible: CGRect) -> CGRect? {
        guard frame.width < inspectorMinimumWindowWidth else { return nil }
        let width = min(opening.width, visible.width)
        let height = min(max(frame.height, opening.height), visible.height)
        let x = min(max(frame.minX, visible.minX), visible.maxX - width)
        let y = min(max(frame.maxY - height, visible.minY), visible.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    struct Visibility: Equatable {
        var sidebar: Bool
        var inspector: Bool
    }

    /// Which side panes a window of `width` shows. The inspector also
    /// stays hidden while the person has closed it.
    static func visibility(width: CGFloat, inspectorRequested: Bool = true) -> Visibility {
        Visibility(
            sidebar: width >= sidebarMinimumWindowWidth,
            inspector: inspectorRequested && width >= inspectorMinimumWindowWidth
        )
    }

    /// History's room beside the sidebar and a default inspector in the
    /// narrowest window that shows the inspector. A wider inspector never
    /// takes more than this from History.
    static let historyMinimumWidth = inspectorMinimumWindowWidth - sidebarWidth - inspectorWidth - 2

    /// The inspector's drawn width: the kept `width`, within the drag range,
    /// and narrow enough to leave History its room in a window of
    /// `windowWidth`.
    static func inspectorWidth(_ width: CGFloat, windowWidth: CGFloat) -> CGFloat {
        let sidebar = visibility(width: windowWidth).sidebar ? sidebarWidth + 1 : 0
        let room = windowWidth - sidebar - 1 - historyMinimumWidth
        let kept = min(max(width, inspectorWidthRange.lowerBound), inspectorWidthRange.upperBound)
        return max(min(kept, room), inspectorWidthRange.lowerBound)
    }

    /// Where a drag of the inspector's left edge leaves it.
    enum InspectorDrag: Equatable {
        case shown(width: CGFloat)
        case hidden
    }

    /// A drag that began with the inspector `startWidth` wide (0 when hidden,
    /// for a drag from the window's right edge) and moved `translation`
    /// points right. Left widens the inspector; under `inspectorHideWidth` it
    /// hides, and between that and the range it holds at the narrowest.
    static func inspectorDrag(startWidth: CGFloat, translation: CGFloat, windowWidth: CGFloat) -> InspectorDrag {
        let proposed = startWidth - translation
        guard proposed >= inspectorHideWidth else { return .hidden }
        return .shown(width: inspectorWidth(proposed, windowWidth: windowWidth))
    }
}

/// Which list the History column shows.
enum HistoryScope: Hashable {
    case all
    case meetings

    var recordingMode: RecordingMode? {
        switch self {
        case .all: nil
        case .meetings: .meeting
        }
    }

    var title: String {
        switch self {
        case .all: "History"
        case .meetings: "Meetings"
        }
    }

    var symbol: String {
        switch self {
        case .all: "clock.arrow.circlepath"
        case .meetings: "person.2"
        }
    }

    func countLabel(_ count: Int) -> String {
        switch self {
        case .all: count == 1 ? "1 dictation" : "\(count) dictations"
        case .meetings: count == 1 ? "1 meeting" : "\(count) meetings"
        }
    }
}

/// How many recordings each list holds, for the sidebar and the title.
struct HistoryCounts: Equatable {
    var all = 0
    var meetings = 0

    func count(for scope: HistoryScope) -> Int {
        switch scope {
        case .all: all
        case .meetings: meetings
        }
    }
}

// MARK: - Sidebar

/// Everything the sidebar can open: History's lists and the writing
/// pages in the window, the time saved and Settings in the Settings sheet.
enum SidebarDestination: Hashable {
    case scope(HistoryScope)
    case filters
    case auto
    case builtIn(CleanupMode)
    case custom(UUID)
    case newFilter
    case words
    case apps
    case learn
    case timeSaved
    case settings

    var route: MainWindowRoute {
        switch self {
        case .scope(let scope): .page(.history(scope))
        case .filters: .page(.filters)
        case .auto: .page(.auto)
        case .builtIn(let mode): .page(.filter(.builtIn(mode)))
        case .custom(let id): .page(.filter(.custom(id)))
        case .newFilter: .page(.newFilter)
        case .words: .page(.words)
        case .apps: .page(.apps)
        case .learn: .page(.learn)
        case .timeSaved: .settings(.dictation)
        case .settings: .settings(nil)
        }
    }
}

struct MainWindowSidebar: View {
    let page: MainWindowPage
    let counts: HistoryCounts
    let customFilters: [CustomCleanupFilter]
    let learnBadge: Int
    let speaking: SpeakingPresentation
    let onOpen: (SidebarDestination) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            // The traffic lights sit in this band.
            Color.clear.frame(height: WFChrome.titleBarHeight)
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    section("Library")
                    item(.scope(.all), HistoryScope.all.title, HistoryScope.all.symbol,
                         count: counts.all, isSelected: page == .history(.all))
                    item(.scope(.meetings), HistoryScope.meetings.title, HistoryScope.meetings.symbol,
                         count: counts.meetings, isSelected: page == .history(.meetings))

                    filtersHeading {
                        Button { onOpen(.newFilter) } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: FilterSymbol.weight))
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help("New filter")
                        .accessibilityLabel("New filter")
                    }
                    item(.auto, WritingFilterPicker.autoTitle, FilterSymbol.auto, isSelected: page == .auto)
                    ForEach(FilterSymbol.sidebarModes) { mode in
                        item(.builtIn(mode), mode.displayName, FilterSymbol.symbol(for: mode),
                             isSelected: page == .filter(.builtIn(mode)))
                    }
                    ForEach(customFilters) { filter in
                        item(.custom(filter.id), filter.name, FilterSymbol.symbol(for: filter),
                             isSelected: page == .filter(.custom(filter.id)))
                    }

                    section("Teach")
                    item(.words, "Words", "character.book.closed", isSelected: page == .words)
                    item(.apps, "Apps", "square.grid.2x2", isSelected: page == .apps)
                    item(.learn, "Learn", "doc.text.magnifyingglass", badge: learnBadge, isSelected: page == .learn)
                }
                .padding(.horizontal, WFSpace.sm)
                .padding(.bottom, WFSpace.md)
            }
            .scrollIndicators(.never)

            VStack(alignment: .leading, spacing: WFSpace.sm) {
                SpeakingSummaryStrip(presentation: speaking) { onOpen(.timeSaved) }
                item(.settings, "Settings", "gearshape")
            }
            .padding(.horizontal, WFSpace.sm)
            .padding(.bottom, WFSpace.sm)
        }
        .frame(width: MainWindowPanes.sidebarWidth)
        .frame(maxHeight: .infinity)
        .background(ThemePalette.sidebarBackground(colorScheme))
    }

    /// The Filters heading opens the overview of every filter; its + opens
    /// New filter.
    private func filtersHeading<Accessory: View>(@ViewBuilder accessory: () -> Accessory) -> some View {
        let isSelected = page == .filters
        return HStack(spacing: 0) {
            Button { onOpen(.filters) } label: {
                Text("Filters")
                    .font(.caption.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Show every filter")
            .accessibilityLabel("Filters")
            .accessibilityHint("Shows every filter")
            .accessibilityAddTraits(isSelected ? [.isHeader, .isSelected] : .isHeader)
            accessory()
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.top, WFSpace.md)
        .padding(.bottom, 3)
    }

    private func section(_ title: String) -> some View {
        section(title) { EmptyView() }
    }

    private func section<Accessory: View>(_ title: String, @ViewBuilder accessory: () -> Accessory) -> some View {
        HStack(spacing: 0) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            accessory()
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.top, WFSpace.md)
        .padding(.bottom, 3)
    }

    private func item(
        _ destination: SidebarDestination, _ title: String, _ symbol: String,
        count: Int? = nil, badge: Int = 0, isSelected: Bool = false
    ) -> some View {
        Button { onOpen(destination) } label: {
            SidebarRowLabel(title: title, symbol: symbol, count: count, badge: badge, isSelected: isSelected)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(badge > 0 ? "\(title), \(FinishedFolderCard.waitingDescription(badge))" : title)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .help(Self.help(for: destination, title: title))
    }

    static func help(for destination: SidebarDestination, title: String) -> String {
        switch destination {
        case .scope: "Show \(title)"
        case .filters: "Show every filter"
        case .auto: "How Auto picks a filter"
        case .builtIn, .custom: "\(title) filter"
        case .newFilter: "New filter"
        case .words: "Personal vocabulary"
        case .apps: "Rules for each app"
        case .learn: "Learn from finished writing"
        case .timeSaved: "Time saved"
        case .settings: "Settings"
        }
    }
}

/// One sidebar row: a symbol, a title, and a count or badge.
private struct SidebarRowLabel: View {
    let title: String
    let symbol: String
    var count: Int?
    var badge = 0
    var isSelected = false
    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: FilterSymbol.weight))
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                .frame(width: 18)
            Text(title)
                .font(.callout.weight(isSelected ? .medium : .regular))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if badge > 0 {
                CountBadge(count: badge)
            } else if let count, count > 0 {
                Text("\(count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected
                      ? ThemePalette.rowSelection(colorScheme)
                      : isHovered ? ThemePalette.panelSurface(colorScheme) : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .onHover { isHovered = $0 }
    }
}

extension ThemePalette {
    /// Behind the main window's sidebar: the grouped-content gray in light
    /// mode and the raised card gray in dark mode, so it sits apart from
    /// History in both.
    static func sidebarBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? cardBackground(.dark) : windowBackground(.light)
    }
}
