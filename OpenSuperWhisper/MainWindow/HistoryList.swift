import AppKit
import SwiftUI

/// The History list. It observes the history, the applied query and the
/// live dictation itself, so a page, a keystroke or a recorder tick
/// re-renders only the list.
struct HistoryList: View {
    @ObservedObject var history: RecordingHistoryModel
    @ObservedObject var search: HistorySearch
    @ObservedObject var live: LiveDictation
    var scope = HistoryScope.all
    @Binding var selection: UUID?
    let regenerationFilters: [CustomCleanupFilter]
    let shortcut: String
    let onDelete: (Recording) -> Void
    @FocusState private var isFocused: Bool

    private static let topAnchor = "history-list-top"

    /// Only the list of every recording shows a dictation being recorded.
    private var livePhase: LiveDictation.Phase? {
        scope == .all && search.debounced.isEmpty ? live.phase : nil
    }

    var body: some View {
        if history.recordings.isEmpty && livePhase == nil {
            Group {
                if history.isInitialLoading {
                    ProgressView("Loading history…")
                } else if let error = history.errorMessage {
                    HistoryLoadError(message: error, onRetry: { history.loadMore() })
                } else {
                    HistoryEmptyState(scope: scope, isSearching: !search.debounced.isEmpty, query: search.debounced,
                                      shortcut: shortcut)
                }
            }
            .padding(WFSpace.xl)
        } else {
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                            Color.clear.frame(height: 0).id(Self.topAnchor).accessibilityHidden(true)
                            if let livePhase {
                                LiveDictationRow(phase: livePhase)
                                    .padding(.top, WFSpace.xs)
                            }
                            ForEach(history.days) { day in
                                Section {
                                    ForEach(day.recordings) { recording in
                                        row(recording)
                                            .id(recording.id)
                                            .onAppear {
                                                if recording.id == history.recordings.last?.id {
                                                    history.loadMore()
                                                }
                                            }
                                        if recording.id != day.recordings.last?.id {
                                            HistoryRowSeparator()
                                        }
                                    }
                                } header: {
                                    HistoryDayHeader(title: day.title)
                                }
                            }

                            if history.isLoadingMore {
                                ProgressView()
                                    .controlSize(.small)
                                    .frame(maxWidth: .infinity)
                                    .padding(WFSpace.md)
                            }
                        }
                        .padding(.bottom, WFSpace.sm)
                    }
                    // A new query's results start at the top once they arrive.
                    // Scroll to the top of the list, not to the first row: a
                    // row scrolled to the top would sit under the pinned day header.
                    .onChange(of: history.shownQuery) { _, _ in
                        proxy.scrollTo(Self.topAnchor, anchor: .top)
                    }
                    .focusable()
                    .focused($isFocused)
                    .focusEffectDisabled()
                    .onKeyPress(.upArrow) { move(by: -1, proxy: proxy) }
                    .onKeyPress(.downArrow) { move(by: 1, proxy: proxy) }
                }
                if let error = history.errorMessage {
                    HistoryLoadError(message: error, onRetry: { history.loadMore() }, compact: true)
                }
            }
            .onAppear(perform: keepSelection)
            .onChange(of: SelectionAnchor(history.recordings, selection: selection)) { _, _ in keepSelection() }
        }
    }

    private func row(_ recording: Recording) -> some View {
        RecordingRow(
            recording: recording,
            searchQuery: search.debounced,
            isSelected: selection == recording.id,
            onSelect: {
                selection = recording.id
                isFocused = true
            },
            onDelete: { onDelete(recording) },
            onRegenerate: {
                Task { await TranscriptionQueue.shared.requeueRecording(recording) }
            },
            onRegenerateWith: { selection in
                Task { await TranscriptionQueue.shared.requeueRecording(recording, with: selection) }
            },
            regenerationFilters: regenerationFilters
        )
    }

    /// The inspector always has a row to show: the first one, until the
    /// person picks another that is still in the list.
    private func keepSelection() {
        let recordings = history.recordings
        if let selection, recordings.contains(where: { $0.id == selection }) { return }
        selection = recordings.first?.id
    }

    private func move(by step: Int, proxy: ScrollViewProxy) -> KeyPress.Result {
        let recordings = history.recordings
        guard !recordings.isEmpty else { return .ignored }
        let current = selection.flatMap { id in recordings.firstIndex { $0.id == id } }
        let next = current.map { min(max($0 + step, 0), recordings.count - 1) } ?? 0
        let id = recordings[next].id
        selection = id
        proxy.scrollTo(id)
        return .handled
    }
}

/// A link's symbol tucked against its words.
private struct InlineLinkLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}

private struct HistoryInspectorShownKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// Whether the inspector shows beside History; without it a row offers
    /// its whole text itself.
    var historyInspectorShown: Bool {
        get { self[HistoryInspectorShownKey.self] }
        set { self[HistoryInspectorShownKey.self] = newValue }
    }
}

/// What the selection depends on: whether the selected row is still
/// listed, and the first row to fall back on.
struct SelectionAnchor: Equatable {
    let first: UUID?
    let isSelectionListed: Bool

    init(_ recordings: [Recording], selection: UUID?) {
        first = recordings.first?.id
        isSelectionListed = selection.map { id in recordings.contains { $0.id == id } } ?? false
    }
}

// MARK: - Live row

/// History's first row while this window records a dictation: Listening
/// with its time, then Transcribing, until the saved row takes its place.
struct LiveDictationRow: View {
    let phase: LiveDictation.Phase
    @Environment(\.colorScheme) private var colorScheme

    var title: String {
        switch phase {
        case .connecting: "Connecting microphone…"
        case .listening: "Listening"
        case .transcribing: "Transcribing…"
        }
    }

    var detail: String {
        switch phase {
        case .connecting: "Recording starts when your microphone is ready"
        case .listening: "Click stop in the toolbar when you’re finished"
        case .transcribing: "Your words appear here in a moment"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: HistoryRow.iconSpacing) {
            indicator
                .frame(width: HistoryRow.iconSize, height: HistoryRow.iconSize)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.body.weight(.medium))
                    if case .listening(let since) = phase {
                        WFTimeline(.periodic(from: since, by: 1)) { date in
                            Text(WFTime.clock(max(0, date.timeIntervalSince(since))))
                                .font(.body.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Text(detail)
                    .font(WFType.meta)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, HistoryRow.horizontalPadding)
        .padding(.vertical, 10)
        .background {
            RoundedRectangle(cornerRadius: WFRadius.panel, style: .continuous)
                .fill(ThemePalette.panelSurface(colorScheme))
                .padding(.horizontal, WFSpace.sm)
                .padding(.vertical, 2)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityHint(detail)
    }

    @ViewBuilder
    private var indicator: some View {
        switch phase {
        case .listening:
            Circle()
                .fill(ThemePalette.signal(colorScheme))
                .frame(width: 8, height: 8)
        case .connecting, .transcribing:
            ProgressView().controlSize(.small).scaleEffect(0.7)
        }
    }
}

// MARK: - Rows

/// A History row with the shared audio player and pasteboard behind its
/// actions.
struct RecordingRow: View {
    let recording: Recording
    let searchQuery: String
    var isSelected = false
    var onSelect: () -> Void = {}
    let onDelete: () -> Void
    let onRegenerate: () -> Void
    var onRegenerateWith: ((CleanupFilterSelection) -> Void)?
    var regenerationFilters: [CustomCleanupFilter] = []
    /// Asks the disk, so a redraw never calls it.
    var findAudio: (Recording) -> URL? = { $0.playableAudioURL }
    private let audioRecorder = AudioRecorder.shared
    @Environment(\.transcriptPasteboard) private var pasteboardName
    @State private var isPlaying = false
    @State private var audioURL: URL?

    /// What a row's audio file depends on: compression renames it, and a
    /// transcription that ends has moved it into History.
    private struct AudioKey: Equatable {
        let fileName: String
        let sourceFileURL: String?
        let status: RecordingStatus
    }

    var body: some View {
        // Audio kept at its temporary path after a failed move still plays;
        // a row with no audio left offers neither playback nor Regenerate.
        HistoryRow(
            recording: recording,
            searchQuery: searchQuery,
            isPlaying: isPlaying,
            hasAudio: audioURL != nil,
            onPlay: {
                if isPlaying {
                    audioRecorder.stopPlaying()
                } else {
                    audioURL = findAudio(recording)
                    audioRecorder.playHistoryRecording(recording, in: .shared)
                }
            },
            onCopy: {
                let pasteboard = NSPasteboard(name: pasteboardName)
                pasteboard.clearContents()
                pasteboard.setString(recording.transcription, forType: .string)
            },
            onDelete: onDelete,
            onRegenerate: onRegenerate,
            onRegenerateWith: onRegenerateWith,
            regenerationFilters: regenerationFilters,
            isSelected: isSelected,
            onSelect: onSelect
        )
        .onChange(of: AudioKey(fileName: recording.fileName, sourceFileURL: recording.sourceFileURL,
                               status: recording.status), initial: true) {
            audioURL = findAudio(recording)
        }
        .onReceive(
            audioRecorder.$isPlaying.combineLatest(audioRecorder.$currentlyPlayingURL)
                .map { playing, url in playing && url != nil && url == audioURL }
                .removeDuplicates()
        ) { isPlaying = $0 }
    }
}

/// One History entry, independent of audio services, so rendering and action
/// tests can exercise the real UI without opening devices or touching history.
/// It reads as a line in a mail list: the app's icon, up to three lines of
/// the words, and the time, with the filter that wrote them under the words.
struct HistoryRow: View {
    let recording: Recording
    let searchQuery: String
    let isPlaying: Bool
    var hasAudio = true
    let onPlay: () -> Void
    let onCopy: () -> Void
    let onDelete: () -> Void
    let onRegenerate: () -> Void
    /// Regenerates with a filter picked by hand; the row offers no
    /// "Regenerate with" menu without it.
    var onRegenerateWith: ((CleanupFilterSelection) -> Void)?
    var regenerationFilters: [CustomCleanupFilter] = []
    var isSelected = false
    var onSelect: () -> Void = {}
    @State private var isHovered = false
    @Environment(\.historyInspectorShown) private var inspectorShown
    @State private var isExpanded = false
    @State private var foldedText: FoldedText?
    @State private var fullHeight: CGFloat = 0
    private let typingWPM = SpeakingEfficiency.defaultTypingWPM
    @Environment(\.colorScheme) private var colorScheme

    static let horizontalPadding: CGFloat = 16
    static let iconSize: CGFloat = 20
    static let iconSpacing: CGFloat = 10
    /// Where the words start, after the app icon.
    static var textLeadingInset: CGFloat { horizontalPadding + iconSize + iconSpacing }
    static let textLineLimit = 3
    /// A row draws at most three lines, so it lays out only the start of a
    /// long text.
    static let shownCharacterLimit = 1_000
    /// Behind a search match: amber soft enough that the words keep their
    /// own color in light and dark mode.
    static let highlight = BrandPalette.amber.opacity(0.45)

    private var actions: HistoryRowActions {
        HistoryRowActions(recording: recording, hasAudio: hasAudio, isPlaying: isPlaying)
    }

    var facts: DictationFacts {
        DictationFacts(recording: recording, hasAudio: hasAudio, typingWPM: typingWPM, savedFilters: regenerationFilters)
    }

    private var isPending: Bool { actions.isPending }

    private var isRegenerating: Bool {
        recording.isRegeneration && isPending
    }

    private var statusText: String {
        switch recording.status {
        case .pending: "In queue…"
        case .converting: "Converting…"
        case .transcribing: "Transcribing…"
        case .completed: ""
        case .failed: "Failed"
        }
    }

    static func displayText(for recording: Recording) -> String {
        if recording.transcription.isEmpty || recording.transcription == "Starting transcription..." || recording.transcription == "In queue..." {
            return ""
        }
        return recording.transcription
    }

    private var displayText: String { Self.displayText(for: recording) }

    /// A failed row's message without the "Failed to transcribe: " prefix,
    /// which the row's title already says. Display only.
    static func failureDetail(_ text: String) -> String {
        let prefix = "Failed to transcribe: "
        return text.hasPrefix(prefix) ? String(text.dropFirst(prefix.count)) : text
    }

    /// Shown in place of an app icon: meetings and imported files have no
    /// app, and a dictation's app may be unknown or uninstalled.
    static func fallbackSymbol(for recording: Recording) -> String {
        if recording.mode == .meeting { return "person.2" }
        if recording.sourceFileName != nil { return "waveform" }
        return "mic"
    }

    /// A row's words: the start of a long text, or all of it once expanded,
    /// with every match marked either way.
    static func rowText(_ text: String, query: String, expanded: Bool) -> AttributedString {
        highlighted(text, query: query, limit: expanded ? nil : shownCharacterLimit)
    }

    /// The first `limit` characters of `text` with every match of `query`
    /// marked; an expanded row passes no limit.
    static func highlighted(_ text: String, query: String, limit: Int? = shownCharacterLimit) -> AttributedString {
        let shown = limit.map { String(text.prefix($0)) } ?? text
        var attributed = AttributedString(shown)
        guard !query.isEmpty else { return attributed }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var start = shown.startIndex
        while let range = shown.range(of: query, options: options, range: start..<shown.endIndex) {
            if let marked = Range(range, in: attributed) {
                attributed[marked].backgroundColor = highlight
            }
            start = range.upperBound
        }
        return attributed
    }

    // The inspector and tests read the same words.
    var cleanupBadgeLabel: String? { facts.cleanupBadgeLabel }
    var cleanupBadgeHelp: String { facts.cleanupBadgeHelp }
    var speakingBadgeLabel: String? { facts.speakingBadgeLabel }
    var speakingBadgeHelp: String { facts.speakingBadgeHelp }
    var filterChoiceLabel: String? { facts.filterChoiceLabel }

    private func perform(_ action: HistoryRowAction) {
        switch action {
        case .play: onPlay()
        case .copy: onCopy()
        case .regenerate: onRegenerate()
        case .delete: onDelete()
        }
    }

    private var itemActions: HistoryItemActions {
        HistoryItemActions(
            hasAudio: hasAudio, play: onPlay, copy: onCopy, regenerate: onRegenerate,
            regenerateWith: onRegenerateWith, delete: onDelete
        )
    }

    @ViewBuilder
    private var actionMenuItems: some View {
        ForEach([HistoryRowAction.play, .copy, .regenerate], id: \.self) { action in
            Button { perform(action) } label: {
                Label(actions.title(action), systemImage: actions.systemImage(action))
            }
            .disabled(!actions.isEnabled(action))
        }
        if onRegenerateWith != nil, recording.mode == .dictation {
            Menu {
                RegenerateMenuItems(recording: recording, filters: regenerationFilters, actions: itemActions)
            } label: {
                Label("Regenerate With", systemImage: "wand.and.stars")
            }
            .disabled(!actions.isEnabled(.regenerate))
        }
        Divider()
        Button(role: .destructive) { perform(.delete) } label: {
            Label(actions.title(.delete), systemImage: actions.systemImage(.delete))
        }
    }

    /// The row's buttons show while it is pointed at or selected; the
    /// context menu and VoiceOver offer every action at all times.
    private var showsButtons: Bool { isHovered || isSelected || isPlaying }

    private var rowActions: some View {
        HStack(spacing: 0) {
            ForEach(actions.visible, id: \.self) { action in
                Button { perform(action) } label: {
                    ToolbarGlyph(
                        systemImage: actions.systemImage(action),
                        tint: action == .play ? ThemePalette.signal(colorScheme) : .secondary,
                        size: 22,
                        symbolSize: 11
                    )
                }
                .buttonStyle(.borderless)
                .disabled(!actions.isEnabled(action))
                .help(actions.title(action))
                .accessibilityLabel(actions.title(action))
            }
            Menu { actionMenuItems } label: {
                ToolbarGlyph(systemImage: "ellipsis", size: 22, symbolSize: 11)
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .tint(.secondary)
            .fixedSize()
            .help("More actions")
            .accessibilityLabel("More actions")
        }
        .frame(height: 22)
        .fixedSize()
    }

    private var time: some View {
        Text(recording.timestamp.formatted(date: .omitted, time: .shortened))
            .font(WFType.meta)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
    }

    private var progressLabel: some View {
        HStack(spacing: 6) {
            if recording.status == .pending {
                // Waiting is not work in progress: a still clock, not a spinner.
                Image(systemName: "clock").font(.system(size: 11)).frame(width: 12, height: 12)
            } else {
                ProgressView().controlSize(.small).scaleEffect(0.6).frame(width: 12, height: 12)
            }
            Text(isRegenerating ? "Updating transcription · \(statusText)" : statusText)
            if recording.status != .pending {
                Text("\(Int(recording.progress * 100))%")
                    .monospacedDigit()
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }

    /// What the row is about: the words, or the state of a row that has
    /// none yet.
    @ViewBuilder
    private var content: some View {
        if recording.mode == .meeting {
            Text(recording.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Meeting")
                .font(.body.weight(.semibold))
                .lineLimit(1)
        }

        if isPending {
            if !isRegenerating, let name = recording.sourceFileName {
                Text(name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
            }
            progressLabel
        }

        if recording.status == .failed {
            VStack(alignment: .leading, spacing: 2) {
                Label("Transcription failed", systemImage: "exclamationmark.triangle.fill")
                    .font(.body.weight(.medium))
                    .foregroundStyle(ThemePalette.signalText(colorScheme))
                if !recording.transcription.isEmpty {
                    Text(Self.failureDetail(recording.transcription))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .accessibilityLabel(recording.transcription)
                }
            }
        } else if !displayText.isEmpty {
            if inspectorShown {
                transcript(Text(Self.highlighted(displayText, query: searchQuery)))
                    .lineLimit(Self.textLineLimit)
                    .truncationMode(.tail)
                    .accessibilityLabel(displayText)
            } else {
                expandableTranscript
            }
        } else if !isPending {
            Text("No speech detected")
                .font(.body)
                .foregroundStyle(.secondary)
        }
    }

    private func transcript(_ text: Text) -> some View {
        text
            .font(WFType.transcript)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Keeps the width rule's answer, not the width: a width in state would
    /// redraw every row at each step of a window resize.
    private struct FoldedText: Equatable {
        let height: CGFloat
        let isTooLong: Bool
    }

    /// Whether `text` is cut off at `width` points whatever its words are.
    /// Body characters average over 3 points, so three lines hold fewer
    /// characters than the column is points wide.
    nonisolated static func cannotFit(_ text: String, width: CGFloat) -> Bool {
        !text.dropFirst(Int(min(CGFloat(shownCharacterLimit), width))).isEmpty
    }

    /// With no inspector beside History, the row itself is the only place
    /// to read a long dictation, so it offers its whole text, selectable.
    private var expandableTranscript: some View {
        let displayText = displayText
        return VStack(alignment: .leading, spacing: 4) {
            transcript(Text(Self.rowText(displayText, query: searchQuery, expanded: isExpanded)))
                .lineLimit(isExpanded ? nil : Self.textLineLimit)
                .truncationMode(.tail)
                .textSelection(.enabled)
                .accessibilityLabel(displayText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: FoldedText.self) {
                    FoldedText(height: $0.size.height, isTooLong: Self.cannotFit(displayText, width: $0.size.width))
                } action: { foldedText = $0 }
                .background(alignment: .top) {
                    // Only a text short enough that it may fit is laid out
                    // whole and invisible, to measure against. Until the
                    // width is known, any text up to the shown limit may fit;
                    // waiting for the width would cost the row another pass.
                    if !isExpanded, !(foldedText?.isTooLong ?? Self.cannotFit(displayText, width: .greatestFiniteMagnitude)) {
                        transcript(Text(displayText))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .hidden()
                            .onGeometryChange(for: CGFloat.self, of: \.size.height) { fullHeight = $0 }
                            .accessibilityHidden(true)
                    }
                }
            if isExpanded || foldedText.map({ $0.isTooLong || fullHeight > $0.height + 1 }) == true {
                Button { isExpanded.toggle() } label: {
                    Label(isExpanded ? "Show less" : "Show full text", systemImage: isExpanded ? "chevron.up" : "chevron.down")
                        .labelStyle(InlineLinkLabelStyle())
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(ThemePalette.quietLink(colorScheme))
                }
                .buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder
    private var chips: some View {
        let facts = facts
        if facts.filterChip != nil || facts.warningChip != nil || facts.shortSkippedChip != nil {
            HStack(spacing: 6) {
                if let chip = facts.filterChip {
                    WFChip(title: chip, systemImage: facts.filterSymbol)
                        .help(facts.filterReasonHelp)
                        .accessibilityLabel("Filter: \(chip)")
                }
                if let chip = facts.shortSkippedChip {
                    WFChip(title: chip, systemImage: "hare")
                        .help(facts.cleanupBadgeHelp)
                        .accessibilityHint(facts.cleanupBadgeHelp)
                }
                if let warning = facts.warningChip {
                    WFChip(title: warning, systemImage: "exclamationmark.triangle", tone: .warning)
                        .help(facts.cleanupBadgeHelp)
                        .accessibilityHint(facts.cleanupBadgeHelp)
                }
            }
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: Self.iconSpacing) {
            AppIconView(bundleID: recording.targetBundleID, fallbackSymbol: Self.fallbackSymbol(for: recording),
                        size: Self.iconSize)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 6) {
                content
                chips
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 4) {
                time
                // The row keeps the buttons' height either way, so pointing
                // at it never moves its words.
                if showsButtons {
                    // The glyphs sit in 22-point plates; pulling them out lines
                    // the last glyph up with the time above it.
                    rowActions.padding(.trailing, -5)
                } else {
                    Color.clear.frame(width: 1, height: 22).accessibilityHidden(true)
                }
            }
        }
        .padding(.horizontal, Self.horizontalPadding)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: WFRadius.panel, style: .continuous)
                .fill(rowFill)
                .padding(.horizontal, WFSpace.sm)
                .padding(.vertical, 2)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { isHovered = $0 }
        .contextMenu { actionMenuItems }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityAction(named: "Show details", onSelect)
        .accessibilityActions {
            ForEach(HistoryRowAction.allCases.filter { actions.isEnabled($0) }, id: \.self) { action in
                Button(actions.title(action)) { perform(action) }
            }
        }
    }

    private var rowFill: Color {
        if isSelected { return ThemePalette.rowSelection(colorScheme) }
        return isHovered ? ThemePalette.panelSurface(colorScheme) : .clear
    }
}

extension ThemePalette {
    /// Behind the selected History row and sidebar item: a neutral wash of
    /// the ink, so the selection reads in both appearances without a hue.
    static func rowSelection(_ scheme: ColorScheme) -> Color {
        ink(scheme).opacity(scheme == .dark ? 0.14 : 0.08)
    }
}
