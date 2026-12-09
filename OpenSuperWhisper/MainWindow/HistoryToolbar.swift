import SwiftUI

/// The main window's toolbar over History and the inspector: the list's
/// title and count, then search, the filter chip, the record control, More
/// and the inspector toggle, the way a unified macOS toolbar reads.
struct HistoryToolbar<FilterChip: View, RecordControl: View>: View {
    let title: String
    let subtitle: String
    /// Room before the title: the traffic lights when the sidebar is hidden.
    let leadingInset: CGFloat
    let search: HistorySearch
    let more: [MoreMenuItem]
    let onMore: (MoreMenuItem.Action) -> Void
    /// Shows the inspector toggle when given.
    var inspectorToggle: (isShown: Bool, toggle: () -> Void)?
    /// More's Microphone submenu, so a microphone can be chosen from a
    /// second place beside the record button.
    var microphoneMenu: AnyView?
    /// Files waiting to be learned from, shown on More while the sidebar,
    /// which otherwise shows them, is hidden.
    var moreBadge = 0
    @ViewBuilder let filterChip: () -> FilterChip
    @ViewBuilder let recordControl: () -> RecordControl

    static var height: CGFloat { WFChrome.titleBarHeight }

    private func titleBlock(showingCount: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.headline)
                .lineLimit(1)
            if showingCount {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
    }

    var body: some View {
        HStack(spacing: WFSpace.sm) {
            // The count, then the title, gives way whole rather than being
            // cut to a partial word or a lone ellipsis. VoiceOver hears the
            // heading and its count at every width, drawn or not, since
            // nothing else in a narrow window says the count.
            ViewThatFits(in: .horizontal) {
                titleBlock(showingCount: true)
                    .fixedSize(horizontal: true, vertical: false)
                titleBlock(showingCount: false)
                    .fixedSize(horizontal: true, vertical: false)
                Color.clear.frame(width: 0, height: 0)
            }
            .layoutPriority(-1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(subtitle)
            .accessibilityAddTraits(.isHeader)

            Spacer(minLength: WFSpace.xs)

            HistorySearchField(search: search)
                .frame(minWidth: 110, idealWidth: 180, maxWidth: 200)

            filterChip()
            // Only fixed-width controls follow the record button, so its
            // timer and status words grow to the left and never move it.
            recordControl()

            HStack(spacing: 2) {
                Menu {
                    ForEach(more) { item in
                        if item.action == .deleteAll { Divider() }
                        if item.action == .settings, let microphoneMenu {
                            Menu("Microphone") { microphoneMenu }
                        }
                        Button(item.title, role: item.action == .deleteAll ? .destructive : nil) { onMore(item.action) }
                            .badge(item.badge)
                            .disabled(!item.isEnabled)
                    }
                } label: {
                    ToolbarGlyph(systemImage: "ellipsis.circle")
                }
                .frame(width: 28, height: 28)
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .menuIndicator(.hidden)
                .tint(.secondary)
                .fixedSize()
                // AppKit draws a menu's label as a one-color image, which
                // would lose the badge's fill; the badge sits above the menu.
                .overlay(alignment: .topTrailing) {
                    if moreBadge > 0 {
                        CountBadge(count: moreBadge)
                            .scaleEffect(0.8)
                            .offset(x: 3, y: -2)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .help(moreBadge > 0 ? "More · \(FinishedFolderCard.waitingDescription(moreBadge))" : "More")
                .accessibilityLabel("More History actions")
                .accessibilityValue(moreBadge > 0 ? FinishedFolderCard.waitingDescription(moreBadge) : "")

                if let inspectorToggle {
                    ToolbarIconButton(
                        systemImage: "sidebar.right",
                        help: inspectorToggle.isShown ? "Hide the inspector" : "Show the inspector",
                        accessibilityLabel: inspectorToggle.isShown ? "Hide inspector" : "Show inspector",
                        tint: inspectorToggle.isShown ? .primary : .secondary,
                        action: inspectorToggle.toggle
                    )
                }
            }
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, WFSpace.md)
        .frame(height: Self.height)
    }
}

/// One item of the toolbar's More menu.
struct MoreMenuItem: Identifiable, Equatable {
    enum Action: Equatable { case startMeeting, settings, deleteAll }

    let title: String
    let action: Action
    let isEnabled: Bool
    var badge = 0

    var id: String { title }

    /// The More menu, in order. Meetings are occasional, so they start here;
    /// Settings is here too for a window too narrow for the sidebar, with
    /// the count of files waiting to be learned from that the sidebar's
    /// Settings row would show.
    static func items(canStartMeeting: Bool, canDeleteAll: Bool, learnBadge: Int = 0) -> [MoreMenuItem] {
        [
            MoreMenuItem(title: "Start Meeting Recording…", action: .startMeeting, isEnabled: canStartMeeting),
            MoreMenuItem(title: "Settings…", action: .settings, isEnabled: true, badge: learnBadge),
            MoreMenuItem(title: "Delete All Recordings…", action: .deleteAll, isEnabled: canDeleteAll),
        ]
    }

    /// A meeting can start only when neither a meeting nor a dictation is
    /// using the microphone.
    static func meetingAvailable(isMeetingBusy: Bool, dictationState: RecordingState) -> Bool {
        !isMeetingBusy && dictationState == .idle
    }
}

/// The toolbar's search field. Only this view observes the typed text.
struct HistorySearchField: View {
    @ObservedObject var search: HistorySearch

    var body: some View {
        SearchField(text: $search.text, prompt: "Search History")
            .onChange(of: search.text) { _, query in search.textChanged(query) }
    }
}

// MARK: - Filter chip

/// The filter future dictations use, as a chip with its symbol; its menu
/// chooses another, as the menu bar's Dictation Mode does.
struct ToolbarFilterChip: View {
    /// A narrow window shows the symbol alone; the name stays in the menu,
    /// the tooltip and VoiceOver.
    var showsTitle = true
    let onOpenSettings: () -> Void
    private var writingFilter = WritingFilterPreferences()

    init(showsTitle: Bool = true, onOpenSettings: @escaping () -> Void) {
        self.showsTitle = showsTitle
        self.onOpenSettings = onOpenSettings
    }

    enum Choice: Hashable {
        case auto
        case filter(CleanupFilterSelection)
    }

    private var choice: Binding<Choice> {
        Binding(
            get: { writingFilter.isAuto ? .auto : .filter(writingFilter.selection) },
            set: { value in
                switch value {
                case .auto: writingFilter.autoBinding.wrappedValue = true
                case .filter(let filter): writingFilter.selectionBinding.wrappedValue = filter
                }
            }
        )
    }

    var title: String {
        writingFilter.isAuto ? WritingFilterPicker.autoTitle : writingFilter.name(of: writingFilter.selection)
    }

    var symbol: String {
        writingFilter.isAuto
            ? FilterSymbol.auto
            : FilterSymbol.symbol(for: writingFilter.selection, filters: writingFilter.filters)
    }

    var body: some View {
        FilterChipButton(
            title: title,
            showsTitle: showsTitle,
            symbol: symbol,
            filters: writingFilter.filters,
            isAuto: writingFilter.isAuto,
            selection: writingFilter.selection,
            fallback: writingFilter.autoFallback,
            fallbackName: writingFilter.name(of: writingFilter.autoFallback),
            onChoose: { choice.wrappedValue = $0.map(Choice.filter) ?? .auto },
            onOpenSettings: onOpenSettings
        )
        .fixedSize()
        .help(writingFilter.selectionDescription)
        .accessibilityLabel("Filter")
        .accessibilityValue(title)
        .accessibilityHint("Changes how AI cleanup rewrites future dictations")
    }
}

/// The filter chip's native pull-down. It lists the same items as the menu
/// bar's Dictation Mode menu, each with its filter's symbol, so a long
/// collection becomes one level of submenus there and here alike.
private struct FilterChipButton: NSViewRepresentable {
    let title: String
    let showsTitle: Bool
    let symbol: String
    let filters: [CustomCleanupFilter]
    let isAuto: Bool
    let selection: CleanupFilterSelection
    let fallback: CleanupFilterSelection
    let fallbackName: String
    let onChoose: (CleanupFilterSelection?) -> Void
    let onOpenSettings: () -> Void

    @MainActor
    final class Coordinator: NSObject {
        var onChoose: (CleanupFilterSelection?) -> Void = { _ in }
        var onOpenSettings: () -> Void = {}

        @objc func select(_ sender: NSMenuItem) {
            guard let tag = sender.representedObject as? String,
                  let selection = CleanupFilterSelection(tag: tag) else { return }
            onChoose(selection)
        }

        @objc func selectAuto() { onChoose(nil) }

        @objc func manage() { onOpenSettings() }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: true)
        button.bezelStyle = .push
        button.controlSize = .regular
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.onChoose = onChoose
        context.coordinator.onOpenSettings = onOpenSettings
        let menu = NSMenu()
        menu.autoenablesItems = false
        // A pull-down shows its first item as the button's title.
        let titleItem = NSMenuItem(title: showsTitle ? title : "", action: nil, keyEquivalent: "")
        titleItem.image = Self.image(symbol)
        menu.addItem(titleItem)
        DictationModeMenu.populate(
            menu,
            filters: filters,
            isAuto: isAuto,
            selection: selection,
            fallback: fallback,
            fallbackName: fallbackName,
            target: context.coordinator,
            select: #selector(Coordinator.select(_:)),
            selectAuto: #selector(Coordinator.selectAuto),
            manage: #selector(Coordinator.manage)
        )
        Self.addSymbols(to: menu.items.dropFirst(), filters: filters, selectAuto: #selector(Coordinator.selectAuto))
        button.menu = menu
        button.imagePosition = showsTitle ? .imageLeading : .imageOnly
        button.setAccessibilityValue(title)
    }

    private static func addSymbols(to items: some Sequence<NSMenuItem>, filters: [CustomCleanupFilter], selectAuto: Selector) {
        for item in items {
            if item.action == selectAuto {
                item.image = image(FilterSymbol.auto)
            } else if let tag = item.representedObject as? String, let selection = CleanupFilterSelection(tag: tag) {
                item.image = image(FilterSymbol.symbol(for: selection, filters: filters))
            }
            if let submenu = item.submenu {
                addSymbols(to: submenu.items, filters: filters, selectAuto: selectAuto)
            }
        }
    }

    private static func image(_ symbol: String) -> NSImage? {
        NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .regular))
    }
}

// MARK: - Record control

/// The toolbar's record control: what dictation is doing in a few words,
/// a timer while recording, and a 30 pt record button whose menu chooses
/// the microphone. Only this view ticks while recording; History and the
/// rest of the window do not depend on elapsed time.
struct ToolbarRecordControl: View {
    @ObservedObject var viewModel: ContentViewModel
    @ObservedObject var transcriptionService: TranscriptionService
    @ObservedObject var transcriptionQueue: TranscriptionQueue
    @ObservedObject var microphoneService: MicrophoneService
    @ObservedObject var meetingController: MeetingSessionController
    let shortcut: String

    var status: DictationStatus {
        DictationStatus.current(
            meetingSaving: meetingController.isSaving,
            meetingRecording: meetingController.isRecording,
            meetingConnecting: meetingController.isConnecting,
            dictationState: viewModel.state,
            isRecording: viewModel.isRecording,
            isLoadingModel: transcriptionService.isLoading,
            isProcessing: transcriptionService.isTranscribing || transcriptionQueue.isProcessing,
            hasMicrophone: !microphoneService.availableMicrophones.isEmpty
        )
    }

    var body: some View {
        let status = status
        if status.isRecording, let startedAt = viewModel.recordingStartedAt {
            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                control(.recording(max(0, context.date.timeIntervalSince(startedAt))))
            }
        } else if case .meeting = status, let startedAt = meetingController.startedAt {
            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                control(.meeting(max(0, context.date.timeIntervalSince(startedAt))))
            }
        } else {
            control(status)
        }
    }

    private func control(_ status: DictationStatus) -> some View {
        RecordControlView(
            status: status,
            shortcut: shortcut,
            microphones: microphoneService.availableMicrophones,
            currentMicrophoneID: microphoneService.currentMicrophone?.id,
            onSelectMicrophone: { microphoneService.selectMicrophone($0) }
        ) {
            if meetingController.isRecording {
                Task { await meetingController.stop() }
            } else if viewModel.isRecording {
                viewModel.startDecoding()
            } else {
                viewModel.startRecording()
            }
        }
    }
}

/// The record control for one status, independent of services, so tests
/// render and press it directly.
struct RecordControlView: View {
    let status: DictationStatus
    let shortcut: String
    var microphones: [MicrophoneService.AudioDevice] = []
    var currentMicrophoneID: String?
    var onSelectMicrophone: (MicrophoneService.AudioDevice) -> Void = { _ in }
    let onRecord: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    static let metrics = WFRecordControl.Metrics.toolbar

    var body: some View {
        HStack(spacing: 6) {
            if let label = status.toolbarLabel {
                statusLabel(label)
            }
            HStack(spacing: 2) {
                Button(action: onRecord) {
                    LiveRecordButtonFace(phase: status.recordPhase, metrics: Self.metrics)
                }
                .buttonStyle(.borderless)
                .disabled(!status.canActivate)
                .help(status.recordAccessibilityLabel)
                .accessibilityLabel(status.recordAccessibilityLabel)
                .accessibilityHint(status.recordAccessibilityHint(shortcut: shortcut))
                .contextMenu { microphoneItems }

                MicrophoneMenu(microphones: microphones, currentID: currentMicrophoneID, onSelect: onSelectMicrophone)
            }
        }
        // The record button follows the meter, and its arc turns, only
        // while this window can be seen.
        .tracksWindowOnScreen()
    }

    @ViewBuilder
    private var microphoneItems: some View {
        MicrophoneMenu.items(microphones: microphones, currentID: currentMicrophoneID, onSelect: onSelectMicrophone)
    }

    /// A short state before the button: the timer while recording, or what
    /// keeps the button from starting. Recording adds only a small
    /// vermilion dot, the one accent while it listens.
    private func statusLabel(_ text: String) -> some View {
        HStack(spacing: 5) {
            if status.recordPhase.isLive {
                Circle()
                    .fill(ThemePalette.signal(colorScheme))
                    .frame(width: 6, height: 6)
            } else if status == .noMicrophone {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 11, weight: FilterSymbol.weight))
                    .foregroundStyle(ThemePalette.caution(colorScheme))
            }
            Text(text)
                .font(.callout.monospacedDigit())
                .foregroundStyle(status.recordPhase.isLive ? Color.primary : Color.secondary)
                .lineLimit(1)
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel(status.title)
        .accessibilityValue(text)
    }
}

/// The microphone menu at the record button's side, as in QuickTime's recorder.
struct MicrophoneMenu: View {
    let microphones: [MicrophoneService.AudioDevice]
    let currentID: String?
    let onSelect: (MicrophoneService.AudioDevice) -> Void

    private var currentName: String? {
        microphones.first { $0.id == currentID }?.displayName
    }

    /// The menu's items: the built-in input, then the others.
    @ViewBuilder
    static func items(microphones: [MicrophoneService.AudioDevice], currentID: String?,
                      onSelect: @escaping (MicrophoneService.AudioDevice) -> Void) -> some View {
        if microphones.isEmpty {
            Text("No microphones available")
        } else {
            Picker("Microphone", selection: Binding(
                get: { currentID ?? "" },
                set: { id in
                    if let microphone = microphones.first(where: { $0.id == id }) { onSelect(microphone) }
                }
            )) {
                Section {
                    ForEach(microphones.filter(\.isBuiltIn)) { Text($0.displayName).tag($0.id) }
                }
                Section {
                    ForEach(microphones.filter { !$0.isBuiltIn }) { Text($0.displayName).tag($0.id) }
                }
            }
            .pickerStyle(.inline)
        }
    }

    var body: some View {
        MicrophonePullDown(microphones: microphones, currentID: currentID, onSelect: onSelect)
            .frame(width: 24, height: 22)
            .help(currentName.map { "Microphone: \($0)" } ?? "Choose a microphone")
            .accessibilityLabel("Microphone")
            .accessibilityValue(currentName ?? "None")
    }
}

/// SwiftUI lays a view out by its alignment rectangle, and a pull-down's
/// insets make its frame wider than its slot, reaching under the record
/// button; this borderless one draws only a chevron, so it needs none.
private final class ChevronPopUpButton: NSPopUpButton {
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }
    override var intrinsicContentSize: NSSize { NSSize(width: 24, height: 22) }
}

/// More's Microphone submenu. It observes the microphones itself, so a
/// device change redraws only this menu.
struct MoreMicrophoneItems: View {
    @ObservedObject var microphoneService: MicrophoneService

    var body: some View {
        MicrophoneMenu.items(microphones: microphoneService.availableMicrophones,
                             currentID: microphoneService.currentMicrophone?.id,
                             onSelect: { microphoneService.selectMicrophone($0) })
    }
}

/// The microphone menu as a native borderless pull-down: a chevron, or a
/// crossed-out microphone when there is none, that lists the inputs with
/// the built-in one first.
private struct MicrophonePullDown: NSViewRepresentable {
    let microphones: [MicrophoneService.AudioDevice]
    let currentID: String?
    let onSelect: (MicrophoneService.AudioDevice) -> Void

    @MainActor
    final class Coordinator: NSObject {
        var microphones: [MicrophoneService.AudioDevice] = []
        var onSelect: (MicrophoneService.AudioDevice) -> Void = { _ in }

        @objc func select(_ sender: NSMenuItem) {
            guard let id = sender.representedObject as? String,
                  let microphone = microphones.first(where: { $0.id == id }) else { return }
            onSelect(microphone)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = ChevronPopUpButton(frame: .zero, pullsDown: true)
        button.isBordered = false
        button.imagePosition = .imageOnly
        (button.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        button.contentTintColor = .secondaryLabelColor
        return button
    }


    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.microphones = microphones
        context.coordinator.onSelect = onSelect
        let menu = NSMenu()
        menu.autoenablesItems = false
        // A pull-down shows its first item as the button's face.
        let face = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let symbol = microphones.isEmpty ? "mic.slash" : "chevron.down"
        face.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: microphones.isEmpty ? 11 : 9, weight: .semibold))
        menu.addItem(face)
        if microphones.isEmpty {
            let none = NSMenuItem(title: "No microphones available", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        } else {
            let builtIn = microphones.filter(\.isBuiltIn)
            let others = microphones.filter { !$0.isBuiltIn }
            for group in [builtIn, others] where !group.isEmpty {
                if menu.items.count > 1 { menu.addItem(.separator()) }
                for microphone in group {
                    let item = NSMenuItem(title: microphone.displayName, action: #selector(Coordinator.select(_:)), keyEquivalent: "")
                    item.target = context.coordinator
                    item.representedObject = microphone.id
                    item.state = microphone.id == currentID ? .on : .off
                    menu.addItem(item)
                }
            }
        }
        button.menu = menu
    }
}
