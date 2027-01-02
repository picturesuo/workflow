import Combine
import SwiftUI

/// Which text the inspector shows.
enum InspectorTab: String, CaseIterable, Identifiable {
    case written
    case heard

    var id: String { rawValue }

    var title: String {
        switch self {
        case .written: "Written"
        case .heard: "Heard"
        }
    }
}

/// The selected dictation in full: what was written and what was heard,
/// with the words cleanup changed marked, everything History knows about
/// it, and every action it offers.
struct HistoryInspector: View {
    let recording: Recording?
    var scope = HistoryScope.all
    /// The dictation's kept evidence; nil for legacy History and while it loads.
    let source: DictationSource?
    /// True once the evidence for `recording` has been read.
    let sourceLoaded: Bool
    /// The written words cleanup changed against `source`'s heard text,
    /// worked out once when the evidence loads: the table behind them is
    /// too large to rebuild on every render.
    var changes: [Range<String.Index>] = []
    let isPlaying: Bool
    let regenerationFilters: [CustomCleanupFilter]
    let actions: HistoryItemActions
    @Binding var tab: InspectorTab
    private let typingWPM = SpeakingEfficiency.defaultTypingWPM
    @Environment(\.colorScheme) private var colorScheme

    static let labelWidth: CGFloat = 78
    static let noHeardText = "No heard text was kept for this dictation. Only dictations made since WorkFlow began keeping evidence have it."

    var body: some View {
        Group {
            if let recording {
                ScrollView {
                    content(recording)
                        .padding(WFSpace.lg)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                VStack(spacing: WFSpace.sm) {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 22, weight: FilterSymbol.weight))
                        .foregroundStyle(.tertiary)
                    Text(scope == .meetings ? "Select a meeting to see what was said."
                         : "Select a dictation to see what was heard and how it was written.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(WFSpace.xl)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemePalette.contentBackground(colorScheme))
    }

    // MARK: Content

    private func content(_ recording: Recording) -> some View {
        let facts = DictationFacts(recording: recording, hasAudio: actions.hasAudio, typingWPM: typingWPM, savedFilters: regenerationFilters)
        let rowActions = HistoryRowActions(recording: recording, hasAudio: actions.hasAudio, isPlaying: isPlaying)
        return VStack(alignment: .leading, spacing: 14) {
            header(recording)
            if recording.mode == .dictation, recording.status == .completed {
                Picker("Text", selection: $tab) {
                    ForEach(InspectorTab.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Text shown")
            }
            text(recording)
            WFHairline()
            factsGrid(recording, facts: facts)
            actionButtons(recording, rowActions: rowActions)
        }
    }

    /// A meeting's title, an imported file's name, or the app a dictation went to.
    static func title(for recording: Recording) -> String {
        if recording.mode == .meeting { return recording.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Meeting" }
        return recording.sourceFileName ?? AppIdentityLookup.name(for: recording.targetBundleID) ?? AppIdentity.productName
    }

    private func header(_ recording: Recording) -> some View {
        HStack(spacing: 10) {
            AppIconView(bundleID: recording.targetBundleID, fallbackSymbol: HistoryRow.fallbackSymbol(for: recording), size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(Self.title(for: recording))
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(WFDateFormat.dayLabel(recording.timestamp)) \(recording.timestamp.formatted(date: .omitted, time: .shortened)) · \(TextUtil.formatDuration(recording.duration))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Text

    private var heardText: String? {
        guard let heard = source?.recognizerText, !heard.isEmpty else { return nil }
        return heard
    }

    @ViewBuilder
    private func text(_ recording: Recording) -> some View {
        let written = HistoryRow.displayText(for: recording)
        if recording.status == .failed {
            Label(HistoryRow.failureDetail(recording.transcription), systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(ThemePalette.signalText(colorScheme))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        } else if recording.status != .completed {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(recording.status == .pending ? "In queue…" : "Transcribing… \(Int(recording.progress * 100))%")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        } else if tab == .heard && recording.mode == .dictation {
            if let heardText {
                transcript(Text(heardText))
            } else {
                Text(sourceLoaded ? Self.noHeardText : " ")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else if written.isEmpty {
            Text("No speech detected")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else if heardText != nil, recording.mode == .dictation {
            let marked = CleanupChangeMarks.attributed(written: written, changes: changes, mark: ThemePalette.changeMark(colorScheme))
            VStack(alignment: .leading, spacing: 6) {
                transcript(Text(marked))
                if marked.runs.contains(where: { $0.backgroundColor != nil }) {
                    Text(Self.legend(mark: ThemePalette.changeMark(colorScheme)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } else {
            transcript(Text(written))
        }
    }

    /// Text views can only be joined without view modifiers, so the
    /// legend's marked word carries its fill as an attribute.
    static func legend(mark: Color) -> AttributedString {
        var marked = AttributedString("Marked")
        marked.backgroundColor = mark
        return marked + AttributedString(" words are what cleanup changed.")
    }

    private func transcript(_ text: Text) -> some View {
        text
            .font(WFType.transcript)
            .lineSpacing(3)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Facts

    @ViewBuilder
    private func factsGrid(_ recording: Recording, facts: DictationFacts) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: WFSpace.md, verticalSpacing: 9) {
            if recording.mode == .dictation {
                if recording.cleanupMode != nil || recording.cleanupFilterName != nil {
                    fact("Filter", help: facts.filterReasonHelp) {
                        VStack(alignment: .leading, spacing: 1) {
                            Label(facts.filterName, systemImage: facts.filterSymbol)
                                .labelStyle(InspectorLabelStyle())
                            Text(facts.filterReason)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if recording.captureOrigin != .imported {
                    fact("App") { appValue(recording) }
                }
            }
            if let cleanup = facts.cleanupBadgeLabel {
                fact("Cleanup", help: facts.cleanupBadgeHelp) {
                    Text(cleanup)
                        .foregroundStyle(facts.warningChip == nil ? Color.primary : ThemePalette.caution(colorScheme))
                }
            }
            if recording.mode == .dictation {
                fact("Rules") { rulesValue(recording) }
            }
            if let saved = facts.speakingBadgeLabel {
                fact("Time saved", help: facts.speakingBadgeHelp) { Text(saved).monospacedDigit() }
            }
            fact("Audio") { audioValue(recording) }
        }
        .font(.callout)
    }

    private func fact<Value: View>(_ label: String, help: String? = nil, @ViewBuilder value: () -> Value) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: Self.labelWidth, alignment: .leading)
                .gridColumnAlignment(.leading)
            value()
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(help ?? "")
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func appValue(_ recording: Recording) -> some View {
        let delivery = DictationFacts.deliveryLabel(source?.disposition)
        VStack(alignment: .leading, spacing: 1) {
            if let name = AppIdentityLookup.name(for: recording.targetBundleID) {
                HStack(spacing: 5) {
                    AppIconView(bundleID: recording.targetBundleID, size: 15)
                    Text(name)
                }
            } else if recording.targetBundleID != nil {
                Text("An app that is no longer installed")
            } else {
                Text("Not recorded")
            }
            if let delivery {
                Text(delivery).foregroundStyle(.secondary)
            }
        }
    }

    /// The rules of the filter that last wrote this text. Nil when
    /// History never kept it: a row without evidence, or one given another
    /// filter before the row kept this itself.
    static func rules(for recording: Recording, source: DictationSource?) -> [String]? {
        // Cleanup wrote nothing, though the row and its evidence may name a filter.
        if recording.filterWroteNothing { return [] }
        // Earlier versions kept a saved filter's own rules beside what it
        // had learned; this one records them together.
        let own = FilterRules.lines(recording.cleanupFilterInstructions ?? "")
        guard let recorded = recordedRules(for: recording, source: source) else { return own.isEmpty ? nil : own }
        return own + recorded.filter { !FilterRules.contains($0, in: own) }
    }

    private static func recordedRules(for recording: Recording, source: DictationSource?) -> [String]? {
        if let rules = recording.cleanupLearned { return rules }
        guard let source else { return nil }
        guard let mode = recording.cleanupMode else { return [] }
        guard source.selectedMode == mode, source.filterName == recording.cleanupFilterName else { return nil }
        return source.learnedPreferences.filter(\.isEnabled).map(\.instruction)
    }

    @ViewBuilder
    private func rulesValue(_ recording: Recording) -> some View {
        if let rules = Self.rules(for: recording, source: source) {
            if rules.isEmpty {
                Text("None").foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(rules.prefix(3), id: \.self) { Text($0) }
                    if rules.count > 3 {
                        Text("and \(rules.count - 3) more").foregroundStyle(.secondary)
                    }
                }
            }
        } else {
            Text(sourceLoaded ? "Not recorded" : " ").foregroundStyle(.secondary)
        }
    }

    private func audioValue(_ recording: Recording) -> some View {
        HStack(spacing: 6) {
            if actions.hasAudio {
                Button(action: actions.play) {
                    ToolbarGlyph(systemImage: isPlaying ? "stop.fill" : "play.fill",
                                 tint: isPlaying ? ThemePalette.signal(colorScheme) : .primary,
                                 size: 22, symbolSize: 10)
                }
                .buttonStyle(.borderless)
                .disabled(!HistoryRowActions(recording: recording, hasAudio: actions.hasAudio, isPlaying: isPlaying).isEnabled(.play))
                .help(isPlaying ? "Stop Playback" : "Play Recording")
                .accessibilityLabel(isPlaying ? "Stop Playback" : "Play Recording")
            }
            Text(actions.hasAudio ? TextUtil.formatDuration(recording.duration) : "No audio kept")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    // MARK: Actions

    private func actionButtons(_ recording: Recording, rowActions: HistoryRowActions) -> some View {
        let canCopyHeard = heardText != nil
        return VStack(alignment: .leading, spacing: WFSpace.sm) {
            HStack(spacing: WFSpace.sm) {
                Button { actions.copy() } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!rowActions.isEnabled(.copy))
                .help("Copy the written text")
                .accessibilityIdentifier("inspector.copy")

                if recording.mode == .dictation {
                    Button("Copy Heard") {
                        if let heardText { actions.copyText(heardText) }
                    }
                    .disabled(!canCopyHeard)
                    .help(canCopyHeard ? "Copy what the recognizer heard, before cleanup" : Self.noHeardText)
                    .accessibilityIdentifier("inspector.copyHeard")
                }
            }
            HStack(spacing: WFSpace.sm) {
                Menu {
                    RegenerateMenuItems(recording: recording, filters: regenerationFilters, actions: actions)
                } label: {
                    Text("Regenerate With")
                }
                .menuStyle(.button)
                .fixedSize()
                .disabled(!rowActions.isEnabled(.regenerate))
                .help("Transcribe and clean up this recording again")

                Button(role: .destructive) { actions.delete() } label: {
                    Image(systemName: "trash")
                }
                .help("Delete Recording")
                .accessibilityLabel("Delete Recording")
            }
        }
        .controlSize(.regular)
    }
}

/// An icon tucked against its words, at the inspector's text size.
private struct InspectorLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 11, weight: FilterSymbol.weight))
            configuration.title
        }
    }
}

/// What can be done with one History item, wired to the window's services.
struct HistoryItemActions {
    var hasAudio = true
    var play: () -> Void = {}
    /// Copies the written text.
    var copy: () -> Void = {}
    var copyText: (String) -> Void = { _ in }
    var regenerate: () -> Void = {}
    /// Regenerates with a filter picked by hand; no "Regenerate With"
    /// choices without it.
    var regenerateWith: ((CleanupFilterSelection) -> Void)?
    var delete: () -> Void = {}
}

/// The saved settings the Regenerate menus show. SwiftUI keeps a menu it has
/// built until something the menu observes changes, so without this one opened
/// before would still name the earlier provider, model or switch.
@MainActor
final class RegenerateMenuSettings: ObservableObject {
    struct State: Equatable {
        let destination: CleanupProviderDestination
        let isCleanupOn: Bool

        static var saved: State {
            State(destination: CleanupProviderFactory.selectedDestination(),
                  isCleanupOn: AppPreferences.shared.bedrockCleanupEnabled)
        }
    }

    static let shared = RegenerateMenuSettings()

    @Published private(set) var state = State.saved
    private var observer: AnyCancellable?

    private init() {
        observer = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                let saved = State.saved
                guard let self, self.state != saved else { return }
                self.state = saved
            }
    }
}

/// Regenerate as the row is, or with a built-in or saved filter. A picked
/// filter sends the text even while AI cleanup is off, so the menu names
/// where it goes.
struct RegenerateMenuItems: View {
    let recording: Recording
    let filters: [CustomCleanupFilter]
    let actions: HistoryItemActions
    @ObservedObject private var settings = RegenerateMenuSettings.shared

    var body: some View {
        Button(TranscriptionQueue.regenerateUsesCleanup(recording) ? "Same Filter" : "Without AI Cleanup", action: actions.regenerate)
        if let regenerateWith = actions.regenerateWith, recording.mode == .dictation {
            Text(FilterPrivacyLine.filters(settings.state.destination))
            Section("Built-in") {
                ForEach(FilterSymbol.sidebarModes) { mode in
                    Button { regenerateWith(.builtIn(mode)) } label: {
                        Label(mode.displayName, systemImage: FilterSymbol.symbol(for: mode))
                    }
                }
            }
            if FilterCollection.isLarge(filters) {
                ForEach(FilterCollection.grouped(filters), id: \.mode) { group in
                    Menu("Based on \(group.mode.displayName)") {
                        ForEach(group.filters) { filter in
                            Button(filter.name) { regenerateWith(.custom(filter.id)) }
                        }
                    }
                }
            } else if !filters.isEmpty {
                Section("Custom filters") {
                    ForEach(filters) { filter in
                        Button { regenerateWith(.custom(filter.id)) } label: {
                            Label(filter.name, systemImage: FilterSymbol.symbol(for: filter))
                        }
                    }
                }
            }
        }
    }
}
