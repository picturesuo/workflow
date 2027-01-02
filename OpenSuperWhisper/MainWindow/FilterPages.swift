import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Listing

/// One built-in or saved filter, with what every place that lists filters
/// needs to say about it.
struct FilterListing: Identifiable, Equatable {
    let selection: CleanupFilterSelection
    let name: String
    let symbol: String
    /// What it does, in one line.
    let tagline: String
    let learningTarget: LearningTarget
    let use: RecordingStore.FilterUse

    var id: String { selection.tag }

    init(mode: CleanupMode) {
        selection = .builtIn(mode)
        name = mode.displayName
        symbol = FilterSymbol.symbol(for: mode)
        tagline = Self.tagline(for: mode)
        learningTarget = .mode(mode)
        use = .builtIn(mode)
    }

    init(filter: CustomCleanupFilter) {
        selection = .custom(filter.id)
        name = filter.name
        symbol = FilterSymbol.symbol(for: filter)
        tagline = filter.writesDigits
            ? "\(filter.baseMode.displayName) · digits"
            : filter.baseMode.displayName
        learningTarget = .filter(filter)
        use = .custom(id: filter.id, name: filter.name)
    }

    /// The built-ins in the sidebar's order, then the saved filters.
    static func all(_ filters: [CustomCleanupFilter]) -> [FilterListing] {
        FilterSymbol.sidebarModes.map(FilterListing.init(mode:)) + filters.map(FilterListing.init(filter:))
    }

    static func tagline(for mode: CleanupMode) -> String {
        switch mode {
        case .everyday: "Light cleanup"
        case .technical: "Code and commands"
        case .homework: "Full explanations"
        case .writing: "Essays and posts"
        }
    }
}

// MARK: - What leaves the Mac

/// The one line each filter screen gives on what leaves this Mac, naming
/// the selected provider and model.
enum FilterPrivacyLine {
    static func filters(_ destination: CleanupProviderDestination) -> String {
        destination.isOnThisMac
            ? "Local cleanup: \(destination.summary)"
            : "Cleanup sends text to \(destination.summary)"
    }

    static func teach(_ destination: CleanupProviderDestination) -> String {
        destination.isOnThisMac
            ? "Local suggestions: \(destination.summary)"
            : "Asks before sending excerpts to \(destination.summary)."
    }

    /// Teach from file's line once the person may have said yes to this provider.
    static func training(_ destination: CleanupProviderDestination, sendsWithoutAsking: Bool) -> String {
        !destination.isOnThisMac && sendsWithoutAsking
            ? "Sends excerpts to \(destination.summary) without asking."
            : teach(destination)
    }

    static func create(_ destination: CleanupProviderDestination) -> String {
        destination.isOnThisMac
            ? "Drafts locally with \(destination.summary)"
            : "Sends description and sample to \(destination.summary)"
    }

    static func learn(_ destination: CleanupProviderDestination) -> String {
        destination.isOnThisMac
            ? "On this Mac: \(destination.summary)"
            : "Sends excerpts, rules and matched edits to \(destination.summary)"
    }

    static func auto(_ destination: CleanupProviderDestination) -> String {
        "Trial stays on this Mac. " + filters(destination)
    }
}

/// Keep the destination readable even when a model name wraps.
struct PrivacyLineText: View {
    let text: String
    var font: Font = .caption

    var body: some View {
        Text(text)
            .font(font)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Describe or add a sample

/// Writing added as a style sample, read on this Mac. Only its text is
/// kept, and only until it is sent or removed.
struct DroppedWriting: Equatable {
    let name: String
    let text: String
}

/// New filter's box: describe how it should write, add a sample file or
/// drop writing in that style, then request a draft.
struct FilterComposer: View {
    let placeholder: String
    @Binding var text: String
    @Binding var example: DroppedWriting?
    let actionTitle: String
    var isEnabled = true
    let onCreate: () -> Void

    @State private var isTargeted = false
    @State private var readingName: String?
    @State private var readError: String?
    @Environment(\.colorScheme) private var colorScheme

    /// An empty request needs feedback, not a button that appears broken.
    private var canCreate: Bool { isEnabled && readingName == nil }

    private var hasRequest: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || example != nil
    }

    private func create() {
        guard hasRequest else {
            readError = Self.emptyRequestMessage
            return
        }
        readError = nil
        onCreate()
    }

    static let emptyRequestMessage = "Describe the filter or add a sample file first."

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            box
            if let readError {
                Text(readError)
                    .font(.body)
                    .foregroundStyle(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var box: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topLeading) {
                TextEditor(text: $text)
                    .font(.title3)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 64, maxHeight: 120)
                    .scrollIndicators(.never)
                    .accessibilityLabel("Describe the filter")
                    .onChange(of: text) { _, _ in
                        if readError == Self.emptyRequestMessage { readError = nil }
                    }
                if text.isEmpty {
                    Text(placeholder)
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 6)

            Rectangle()
                .fill(ThemePalette.hairline(colorScheme))
                .frame(height: 1)

            HStack(spacing: 10) {
                sampleControl
                Spacer(minLength: 4)
                Button(actionTitle, action: create)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canCreate)
                    .keyboardShortcut(.return, modifiers: .command)
            }
            .font(.body)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(ThemePalette.cardBackground(colorScheme), in: RoundedRectangle(cornerRadius: WFRadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WFRadius.card, style: .continuous)
                .strokeBorder(
                    isTargeted ? ThemePalette.ink(colorScheme).opacity(0.55) : ThemePalette.cardBorder(colorScheme),
                    style: StrokeStyle(lineWidth: isTargeted ? 2 : 1, dash: isTargeted ? [6, 4] : [])
                )
        )
        .onDrop(of: [.fileURL, .plainText], isTargeted: $isTargeted, perform: receive)
    }

    @ViewBuilder
    private var sampleControl: some View {
        if let readingName {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Reading \(readingName)…")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        } else if let example {
            HStack(spacing: 6) {
                Image(systemName: "doc.text")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(example.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button("Remove") { self.example = nil }
                    .buttonStyle(.link)
                    .accessibilityLabel("Remove the sample \(example.name)")
            }
        } else {
            Button("Add sample…", action: chooseFile)
                .buttonStyle(.link)
                .accessibilityLabel("Add a sample file of writing in this style")
        }
    }

    private func chooseFile() {
        FilePicker.chooseDocument { url in
            guard let url else { return }
            readingName = url.lastPathComponent
            readError = nil
            Task { show(await Self.read(url)) }
        }
    }

    private func receive(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty, readingName == nil else { return false }
        readingName = "the dropped writing"
        readError = nil
        Task {
            if let read = await Self.read(providers) {
                show(read)
            } else {
                readingName = nil
            }
        }
        return true
    }

    private func show(_ read: ExampleRead) {
        readingName = nil
        switch read {
        case .example(let dropped):
            example = dropped
            readError = nil
        case .failure(let message):
            readError = message
        }
    }
}

/// What reading a dropped or chosen sample gave.
enum ExampleRead: Equatable {
    case example(DroppedWriting)
    case failure(String)
}

extension FilterComposer {
    /// The first dropped item: a file is read, plain text is used directly;
    /// either is cut to the example limit.
    @MainActor
    static func read(_ providers: [NSItemProvider]) async -> ExampleRead? {
        guard let provider = providers.first else { return nil }
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            guard let url = await provider.loadedURL() else { return nil }
            return await read(url)
        }
        let string: String? = await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: String.self) { string, _ in continuation.resume(returning: string) }
        }
        guard let string, !string.isEmpty else { return nil }
        return .example(DroppedWriting(name: "Dropped text", text: String(string.prefix(FilterAssistantPrompt.maximumExampleLength))))
    }

    /// Reads off the main thread. A long file is cut to the example limit,
    /// never refused for its length.
    @MainActor
    static func read(_ url: URL) async -> ExampleRead {
        let limit = FilterAssistantPrompt.maximumExampleLength
        let result = await Task.detached(priority: .userInitiated) {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            return Result { try DocumentTextExtractor.leadingText(from: url, characters: limit) }
        }.value
        switch result {
        case .success(let text):
            return .example(DroppedWriting(name: url.lastPathComponent, text: text))
        case .failure(let error):
            return .failure((error as? LocalizedError)?.errorDescription ?? "That file could not be read.")
        }
    }
}

extension NSItemProvider {
    /// The file a drag carries, or nil when it carries none.
    func loadedURL() async -> URL? {
        await withCheckedContinuation { continuation in
            _ = loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
        }
    }
}

/// Lays out chips in rows that wrap at the available width.
struct WrappingRow: Layout {
    var spacing: CGFloat = 6

    private func size(of subview: LayoutSubview, within width: CGFloat) -> CGSize {
        let ideal = subview.sizeThatFits(.unspecified)
        guard ideal.width > width else { return ideal }
        return subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = size(of: subview, within: width)
            if x > 0, x + size.width > width {
                y += rowHeight + spacing
                x = 0
                rowHeight = 0
            }
            x += size.width + spacing
            widest = max(widest, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: proposal.width ?? widest, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let width = bounds.width
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for subview in subviews {
            let size = size(of: subview, within: width)
            if x > bounds.minX, x + size.width > bounds.maxX {
                y += rowHeight + spacing
                x = bounds.minX
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Filter page layout

struct FilterPanel<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .settingsSurface()
    }
}

struct FilterPanelTitle: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title).font(.title3.weight(.semibold))
    }
}

// MARK: - Overview

/// Every filter as a card: an icon, a name and one line.
struct FiltersOverviewPage: View {
    let writingFilter: WritingFilterPreferences
    let onOpen: (MainWindowPage) -> Void
    let defaults: UserDefaults
    private let sentence: String
    private let app: String
    private let windowTitle: String
    private let showsOrder: Bool

    @State private var query = ""
    /// The check that decided the sentence tried, drawn lit in the order.
    @State private var lit: AutoTrial.Check?

    /// `showsOrder` opens How Auto chooses, as its link elsewhere does.
    init(
        writingFilter: WritingFilterPreferences,
        defaults: UserDefaults = .standard,
        sentence: String = "",
        app: String = "",
        windowTitle: String = "",
        showsOrder: Bool = false,
        onOpen: @escaping (MainWindowPage) -> Void
    ) {
        self.writingFilter = writingFilter
        self.defaults = defaults
        self.sentence = sentence
        self.app = app
        self.windowTitle = windowTitle
        self.showsOrder = showsOrder
        self.onOpen = onOpen
    }

    var body: some View {
        WritingPage(intro: "") {
            SetAsideCopyLine(entries: "filters", listKeys: [CustomCleanupFilterStore.dataKey])
            AutoFilterSettingsGroup(writingFilter: writingFilter)
            AutoTryCard(
                writingFilter: writingFilter, defaults: defaults,
                sentence: sentence, app: app, windowTitle: windowTitle
            ) { lit = $0?.decidingCheck }
            AutoOrderPanel(writingFilter: writingFilter, lit: lit, isExpanded: showsOrder, onOpen: onOpen)
            HStack {
                Spacer(minLength: 0)
                Button("New filter") { onOpen(.newFilter) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
            if FilterCollection.isLarge(writingFilter.filters) {
                TextField("Search \(writingFilter.filters.count) filters", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search custom filters")
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 12, alignment: .top)], alignment: .leading, spacing: 12) {
                ForEach(listings) { listing in
                    FilterCard(
                        symbol: listing.symbol,
                        name: listing.name,
                        line: listing.tagline,
                        isInUse: writingFilter.selection == listing.selection
                            && (!writingFilter.isAuto || writingFilter.nextPick == listing.selection)
                    ) { onOpen(.filter(listing.selection)) }
                }
            }
            if !query.isEmpty, listings.isEmpty {
                Text("No filter matches “\(query)”.")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            PrivacyLineText(text: FilterPrivacyLine.auto(CleanupProviderFactory.selectedDestination()), font: .body)
        }
    }

    private var listings: [FilterListing] {
        guard !query.isEmpty else { return FilterListing.all(writingFilter.filters) }
        return FilterCollection.search(writingFilter.filters, query: query).map(FilterListing.init(filter:))
    }
}

/// One filter on the overview: its icon, its name and one line. Pressing
/// it opens the filter's page.
struct FilterCard: View {
    let symbol: String
    let name: String
    let line: String
    var isInUse = false
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    FilterIconTile(symbol: symbol, size: 32)
                    Text(name)
                        .font(.title3.weight(.semibold))
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    if isInUse {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(ThemePalette.ink(colorScheme))
                            .help("In use for new dictations")
                    }
                }
                Text(line)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(
                isHovered ? ThemePalette.panelSurface(colorScheme) : ThemePalette.cardBackground(colorScheme),
                in: RoundedRectangle(cornerRadius: WFRadius.card, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: WFRadius.card, style: .continuous)
                    .strokeBorder(isInUse ? ThemePalette.ink(colorScheme).opacity(0.6) : ThemePalette.cardBorder(colorScheme), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: WFRadius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel("\(name) filter")
        .accessibilityValue(isInUse ? "in use" : "")
        .accessibilityHint(line)
    }
}

// MARK: - A filter's page

/// One filter's page: an example, its rules with a box to add one, and
/// one place to teach it from finished writing. A saved filter adds when
/// Auto picks it.
struct FilterPage: View {
    let selection: CleanupFilterSelection
    let writingFilter: WritingFilterPreferences
    let store: RecordingStore
    @ObservedObject var learningSession: CorrectionLearningSession
    @ObservedObject var finishedFolder: FinishedFolderSession
    @ObservedObject var training: FilterTrainingSession
    let onOpen: (MainWindowPage) -> Void
    /// Opens New filter with a copy of this filter, or building on it when
    /// it is built in.
    var onMakeFilter: (NewFilterSeed) -> Void = { _ in }
    var onLearn: (() -> Void)?
    var defaults: UserDefaults = .standard

    @State private var showsOriginal = false
    @State private var showsRules = false
    @State private var isEditing = false
    @State private var pendingDeletion = false
    @State private var pendingReset = false
    @State private var newRule = ""
    @State private var ruleError: String?
    @State private var newWord = ""
    @State private var wordError: String?
    @State private var isAddingCondition = false
    @State private var latest: (heard: String, written: String)?
    @State private var instructions: [CleanupInstruction] = []
    @State private var useInApps: [UseInApp] = []
    @State private var useInBundleID = ""
    @State private var useInTitleWords = ""
    @Environment(\.colorScheme) private var colorScheme

    private var filter: CustomCleanupFilter? {
        if case .custom(let id) = selection { return writingFilter.filters.first { $0.id == id } }
        return nil
    }

    private var listing: FilterListing? {
        switch selection {
        case .builtIn(let mode): FilterListing(mode: mode)
        case .custom: filter.map(FilterListing.init(filter:))
        }
    }

    private var baseMode: CleanupMode {
        switch selection {
        case .builtIn(let mode): mode
        case .custom: filter?.baseMode ?? .everyday
        }
    }

    /// Under Auto, a filter is in use only when picked for the next dictation.
    private var isInUse: Bool {
        writingFilter.isAuto ? writingFilter.nextPick == selection : writingFilter.selection == selection
    }

    var body: some View {
        Group {
            if let listing {
                page(listing)
            } else {
                WritingPage(intro: "This filter was deleted. History keeps the dictations it wrote.") {
                    Button("Show every filter") { onOpen(.filters) }
                }
            }
        }
        .unsavedFilterWork([newRule, newWord, useInTitleWords].contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        .task(id: TaskKey(selection: selection, name: listing?.name)) { await loadLatest() }
        .onChange(of: showsRules) { _, _ in loadInstructions() }
        // Saved filters, learned preferences, trained rules and Words all
        // live in preferences; any change there may change the rules.
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: RunLoop.main)) { _ in
            loadInstructions()
        }
        .onReceive(NotificationCenter.default.publisher(for: .cleanupModeChanged)) { _ in loadInstructions() }
    }

    private struct TaskKey: Equatable {
        let selection: CleanupFilterSelection
        let name: String?
    }

    private func page(_ listing: FilterListing) -> some View {
        WritingPage(intro: "") {
            header(listing)
            // Every filter's rules and trained files are saved together.
            SetAsideCopyLine(
                entries: "filter rules",
                listKeys: [LearnedPreferenceStore.dataKey, TypedRuleStore.dataKey, FilterTrainingStore.dataKey],
                defaults: defaults
            )
            if let filter, isEditing {
                FilterPanel {
                    FilterPanelTitle("Edit \(filter.name)").accessibilityAddTraits(.isHeader)
                    Text("Meaning, names, values, paths and identifiers always stay intact.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                    FilterEditor(draft: filter, defaults: defaults) { _ in isEditing = false }
                }
            }
            exampleCard
            rulesCard(listing)
                .disabled(isEditing)
            FilterTrainingCard(target: trainingTarget(listing), session: training, onLearn: onLearn)
            AutoLearnedCard(label: selection.tag, hasRules: filter.map { !$0.useIn.isEmpty || !$0.triggers.isEmpty } ?? false)
            if let filter {
                autoPicksCard(filter)
                    .disabled(isEditing)
                // Edit saves the filter as it was when opened.
                PasteStyleCard(filter: filter, defaults: defaults)
                    .disabled(isEditing)
            }
        }
        .confirmationDialog(
            "Delete “\(listing.name)”?",
            isPresented: $pendingDeletion,
            titleVisibility: .visible
        ) {
            Button("Delete Filter", role: .destructive) { delete() }
            Button("Cancel", role: .cancel) {}
        } message: {
            if isInUse {
                Text("New dictations switch to \(baseMode.displayName). History keeps the dictations this filter already cleaned up.")
            } else {
                Text("History keeps the dictations this filter already cleaned up.")
            }
        }
        .confirmationDialog(
            "Reset what WorkFlow learned for \(listing.name)?",
            isPresented: $pendingReset,
            titleVisibility: .visible
        ) {
            Button("Reset \(listing.name)", role: .destructive) { LearnedPreferenceStore.reset(learningTarget, in: defaults) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Other filters keep what they learned, and the rules you wrote stay.")
        }
    }

    // MARK: Header

    private func header(_ listing: FilterListing) -> some View {
        HStack(alignment: .center, spacing: 12) {
            if let filter {
                // Edit saves the whole filter as it was when opened, so
                // changes made here meanwhile would be undone by its Save.
                FilterIconMenu(symbol: listing.symbol, onPick: { setSymbol($0, of: filter) }, size: 40)
                    .disabled(isEditing)
            } else {
                FilterIconTile(symbol: listing.symbol, size: 40)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(listing.name)
                    .font(.title.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text(listing.tagline)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: WFSpace.sm)
            if isInUse {
                Label(writingFilter.isAuto ? "Next dictation" : "In use", systemImage: "checkmark.circle.fill")
                    .font(.body.weight(.medium))
                    .foregroundStyle(Color.primary)
                    .help(writingFilter.isAuto
                          ? "The next dictation uses \(listing.name), then Auto chooses again"
                          : "New dictations use \(listing.name)")
            } else {
                Button(writingFilter.isAuto ? "Use for next dictation" : "Use") {
                    writingFilter.selectionBinding.wrappedValue = selection
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .help(writingFilter.isAuto
                      ? "The next dictation uses \(listing.name), then Auto chooses again"
                      : "New dictations use \(listing.name)")
                .accessibilityLabel("Use \(listing.name)")
                .accessibilityHint(writingFilter.isAuto ? "For the next dictation, then Auto chooses again" : "For new dictations")
            }
            moreMenu(listing)
        }
    }

    private func moreMenu(_ listing: FilterListing) -> some View {
        Menu {
            if filter != nil {
                Button("Edit…") { isEditing = true }
            }
            Button("Make a New Filter from It") { onMakeFilter(NewFilterSeed(basedOn: baseMode, copying: filter)) }
            Button("Reset What It Learned…") { pendingReset = true }
                .disabled(learnedCount == 0 || learningSession.isBusy)
            if filter != nil {
                Divider()
                Button("Delete Filter…", role: .destructive) { pendingDeletion = true }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.button)
        .tint(ThemePalette.actionTint)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(isEditing)
        .help("More for \(listing.name)")
        .accessibilityLabel("More for \(listing.name)")
    }

    // MARK: Example

    private var exampleCard: some View {
        let shown: (heard: String, written: String) = latest ?? (baseMode.example.spoken, baseMode.example.written)
        return FilterPanel {
            DisclosureGroup(isExpanded: $showsOriginal) {
                Text("You said: \(shown.heard)")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                FilterPanelTitle("Example")
                    .accessibilityHint("Shows the spoken original")
            }
            Text(shown.written)
                .font(.title3)
                .lineLimit(showsOriginal ? nil : 4)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Written: \(shown.written)")
        }
    }

    // MARK: Rules

    /// One rule the filter sends; the person's own can be removed here.
    private struct RuleLine: Identifiable {
        let id: Int
        let text: String
        let remove: (() -> Void)?
    }

    private var ruleLines: [RuleLine] {
        var lines: [(String, (() -> Void)?)] = []
        for instruction in instructions {
            switch instruction.source {
            case .builtIn, .digitsSetting:
                lines.append((instruction.text, nil))
            case .written:
                guard let filter else { continue }
                let written = Self.rules(in: filter.instructions)
                for line in written {
                    lines.append((line, written.count > 1 ? { removeRule(line, from: filter) } : nil))
                }
            case .fromFile:
                let text = instruction.text
                lines.append((text, { removeTrainedRule(text) }))
            case .learned, .safety, .vocabulary, .typed:
                continue
            }
        }
        return lines.enumerated().map { RuleLine(id: $0.offset, text: $0.element.0, remove: $0.element.1) }
    }

    private func rulesCard(_ listing: FilterListing) -> some View {
        FilterPanel {
            DisclosureGroup(isExpanded: $showsRules) {
                ruleDetails
                    .padding(.top, 8)
            } label: {
                FilterPanelTitle("Rules")
            }
            HStack(spacing: 6) {
                TextField("Add a rule", text: $newRule)
                    .textFieldStyle(.roundedBorder)
                    .font(.title3)
                    .onSubmit(addRule)
                    .accessibilityLabel("Add a rule to \(listing.name)")
                Button("Add", action: addRule)
                    .disabled(newRule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("Add the rule")
            }
            if let ruleError {
                Text(ruleError)
                    .font(.body)
                    .foregroundStyle(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var ruleDetails: some View {
        let safety = instructions.filter { $0.source == .safety }
        let vocabulary = instructions.filter { $0.source == .vocabulary }
        let typed = instructions.filter { $0.source == .typed }.map(\.text)
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(ruleLines) { rule in
                    ruleRow(rule.text, remove: rule.remove)
                }
            }
            if !typed.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("You added")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(typed, id: \.self) { rule in
                        ruleRow(rule, remove: { removeTypedRule(rule) })
                    }
                }
                .padding(.top, 2)
            }
            if learnedCount > 0 {
                DisclosureGroup("Learned from your writing (\(learnedCount))") {
                    LearnedPreferencesList(target: learningTarget, session: learningSession, defaults: defaults)
                        .padding(.top, 4)
                }
                .font(.body)
            }
            if !safety.isEmpty {
                DisclosureGroup("Safety rules WorkFlow always adds (\(safety.count))") {
                    foldedRules(safety)
                }
                .font(.body)
            }
            if !vocabulary.isEmpty {
                DisclosureGroup("Spellings from Words (\(vocabulary.count))") {
                    foldedRules(vocabulary)
                }
                .font(.body)
            }
        }
    }

    private func ruleRow(_ text: String, remove: (() -> Void)?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("•").foregroundStyle(.secondary).accessibilityHidden(true)
            Text(text)
                .font(.body)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let remove {
                Button(action: remove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Remove this rule")
                .accessibilityLabel("Remove rule: \(text)")
            }
        }
    }

    private func foldedRules(_ rules: [CleanupInstruction]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(rules.enumerated()), id: \.offset) { _, instruction in
                Text(instruction.text)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.top, 4)
    }

    private var learnedCount: Int {
        LearnedPreferenceStore.load(from: defaults).filter { $0.target == learningTarget }.count
    }

    // MARK: Auto conditions

    private func autoPicksCard(_ filter: CustomCleanupFilter) -> some View {
        let suggestions = finishedFolder.suggestions.filter { $0.filterID == filter.id }
        return FilterPanel {
            DisclosureGroup {
                conditionList(filter)
                    .padding(.top, 8)
            } label: {
                FilterPanelTitle("Auto conditions")
            }
            ForEach(suggestions) { suggestion in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("Suggested: you say “\(suggestion.word)”")
                        .font(.body)
                    Spacer(minLength: 4)
                    Button("Add") { finishedFolder.add(suggestion) }
                        .controlSize(.small)
                        .help(FinishedFolderCard.evidence(suggestion))
                        .accessibilityLabel("Add \(suggestion.word) to \(suggestion.filterName)")
                    Button("Dismiss") { finishedFolder.dismiss(suggestion) }
                        .controlSize(.small)
                        .accessibilityLabel("Don’t suggest \(suggestion.word) again")
                }
            }
            if !suggestions.isEmpty, let notice = finishedFolder.suggestionNotice {
                Text(notice)
                    .font(.body)
                    .foregroundStyle(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func conditionList(_ filter: CustomCleanupFilter) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            WrappingRow(spacing: 6) {
                ForEach(filter.triggers, id: \.self) { word in
                    ConditionChip(text: "you say “\(word)”", removeLabel: "Remove Auto word \(word)") {
                        removeWord(word, from: filter)
                    }
                }
                ForEach(filter.useIn) { rule in
                    ConditionChip(text: Self.condition(rule), removeLabel: "Remove \(rule.summary)") {
                        removeUseIn(rule, from: filter)
                    }
                }
                Button(isAddingCondition ? "Done" : "Add") { isAddingCondition.toggle() }
                    .buttonStyle(.link)
                    .font(.body)
                    .frame(minHeight: 28)
                    .accessibilityLabel(isAddingCondition ? "Done adding" : "Add when Auto picks \(filter.name)")
            }
            if filter.triggers.count < FilterTriggers.minimumDistinctHits {
                Text("Use an app or two different words in one dictation.")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            if isAddingCondition {
                addConditionRows(filter)
                    .onAppear { useInApps = UseInApp.running() }
            }
            if let wordError {
                Text(wordError)
                    .font(.body)
                    .foregroundStyle(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// "you’re in Google Chrome" or "you’re in Google Chrome, title has “HW”".
    static func condition(_ rule: FilterUseRule) -> String {
        rule.hasTitleWords
            ? "you’re in \(rule.appName), title has “\(FilterTriggers.display(rule.titleWords))”"
            : "you’re in \(rule.appName)"
    }

    private func addConditionRows(_ filter: CustomCleanupFilter) -> some View {
        let isFull = filter.useIn.count >= FilterUseIn.maximumRules
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("A word you say", text: $newWord)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { addWord(to: filter) }
                    .accessibilityLabel("Add an Auto word to \(filter.name)")
                Button("Add Word") { addWord(to: filter) }
                    .disabled(newWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            HStack(spacing: 6) {
                Picker("App", selection: $useInBundleID) {
                    Text("An app you’re in").tag("")
                    ForEach(useInApps) { app in
                        Text(app.name).tag(app.bundleID)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(maxWidth: 150, alignment: .leading)
                .accessibilityLabel("App where \(filter.name) is used")
                TextField("Title contains", text: $useInTitleWords)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { addUseIn(to: filter) }
                    .accessibilityLabel("Words the window title must have, optional")
                Button("Add App") { addUseIn(to: filter) }
                    .disabled(useInBundleID.isEmpty || isFull)
                    .accessibilityLabel("Add where \(filter.name) is used")
            }
            .disabled(isFull)
        }
    }

    // MARK: Actions

    private var learningTarget: LearningTarget {
        if let filter { return .filter(filter) }
        return .mode(baseMode)
    }

    private func trainingTarget(_ listing: FilterListing) -> FilterTrainingTarget {
        FilterTrainingTarget(learning: learningTarget, name: listing.name, written: filter?.instructions)
    }

    /// Saves the typed rule for this filter alone, built-in or saved; a
    /// rule it already has is not added twice.
    private func addRule() {
        let typed = newRule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return }
        do {
            try TypedRuleStore.add(typed, to: learningTarget, in: defaults)
            newRule = ""
            showsRules = true
            ruleError = nil
            NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
        } catch {
            ruleError = error.localizedDescription
        }
    }

    private func removeTypedRule(_ shown: String) {
        guard let rule = TypedRuleStore.rules(for: learningTarget, in: defaults)
            .first(where: { CleanupPromptBuilder.typedLine($0) == shown }) else { return }
        TypedRuleStore.remove(rule, from: learningTarget, in: defaults)
        NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
    }

    /// The rules a saved filter's instructions hold, one per line.
    static func rules(in instructions: String) -> [String] {
        instructions
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Removes one line of a saved filter's instructions. The page offers no
    /// remove on the last line, since a saved filter needs instructions.
    @MainActor
    static func removeRule(_ rule: String, from filter: CustomCleanupFilter, in defaults: UserDefaults) throws {
        var lines = rules(in: filter.instructions)
        guard let index = lines.firstIndex(of: rule) else { return }
        lines.remove(at: index)
        var updated = filter
        updated.instructions = lines.joined(separator: "\n")
        try CustomCleanupFilterStore.upsert(updated, in: defaults)
        NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
    }

    private func removeRule(_ rule: String, from filter: CustomCleanupFilter) {
        do {
            try Self.removeRule(rule, from: filter, in: defaults)
            ruleError = nil
        } catch {
            ruleError = error.localizedDescription
        }
    }

    private func removeTrainedRule(_ text: String) {
        let target = FilterTrainingTarget(learning: learningTarget, name: listing?.name ?? "", written: filter?.instructions)
        guard let rule = training.files(for: target).flatMap(\.approvedRules).first(where: { $0.text == text }) else { return }
        training.removeRule(rule)
    }

    private func setSymbol(_ symbol: String, of filter: CustomCleanupFilter) {
        var updated = filter
        updated.symbol = symbol
        try? CustomCleanupFilterStore.upsert(updated, in: defaults)
        NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
    }

    private func addWord(to filter: CustomCleanupFilter) {
        do {
            guard try Self.addWords(newWord, to: filter, in: defaults) else { return }
            newWord = ""
            wordError = nil
        } catch {
            wordError = error.localizedDescription
        }
    }

    /// Saves the typed Auto words onto the filter; false when none was typed.
    @MainActor
    static func addWords(_ typed: String, to filter: CustomCleanupFilter, in defaults: UserDefaults) throws -> Bool {
        let words = FilterTriggers.parse(typed)
        guard !words.isEmpty else { return false }
        var updated = filter
        updated.triggers = filter.triggers + words.filter { !filter.triggers.contains($0) }
        try CustomCleanupFilterStore.upsert(updated, in: defaults)
        NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
        return true
    }

    private func addUseIn(to filter: CustomCleanupFilter) {
        guard let app = useInApps.first(where: { $0.bundleID == useInBundleID }) else { return }
        let rule = FilterUseRule(bundleID: app.bundleID, appName: app.name, titleWords: useInTitleWords)
        guard (try? Self.addUseIn(rule, to: filter, in: defaults)) == true else { return }
        useInBundleID = ""
        useInTitleWords = ""
    }

    /// Saves a Use in rule onto the filter; false when it already has it.
    @MainActor
    static func addUseIn(_ rule: FilterUseRule, to filter: CustomCleanupFilter, in defaults: UserDefaults) throws -> Bool {
        let updated = FilterUseIn.sanitized(filter.useIn + [rule])
        guard updated != filter.useIn else { return false }
        var saved = filter
        saved.useIn = updated
        try CustomCleanupFilterStore.upsert(saved, in: defaults)
        NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
        return true
    }

    private func removeUseIn(_ rule: FilterUseRule, from filter: CustomCleanupFilter) {
        var updated = filter
        updated.useIn.removeAll { $0.id == rule.id }
        try? CustomCleanupFilterStore.upsert(updated, in: defaults)
        NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
    }

    private func removeWord(_ word: String, from filter: CustomCleanupFilter) {
        var updated = filter
        updated.triggers.removeAll { $0 == word }
        try? CustomCleanupFilterStore.upsert(updated, in: defaults)
        NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
    }

    private func delete() {
        guard let filter else { return }
        CustomCleanupFilterStore.delete(id: filter.id, in: defaults)
        NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
        onOpen(.filters)
    }

    private func loadInstructions() {
        guard showsRules else { return }
        let loaded = Self.requestInstructions(for: selection, in: defaults) ?? []
        if loaded != instructions { instructions = loaded }
    }

    /// The newest dictation this filter wrote that kept what was heard,
    /// shown as its example; the built-in example until there is one.
    private func loadLatest() async {
        guard let listing else { return }
        let rows = (try? await store.recentDictations(by: listing.use, limit: 5)) ?? []
        latest = nil
        for row in rows {
            if let heard = try? await store.dictationSource(for: row.id)?.recognizerText, !heard.isEmpty {
                latest = (heard, row.transcription)
                break
            }
        }
    }
}

/// A saved condition can be removed without opening the filter editor.
struct ConditionChip: View {
    let text: String
    let removeLabel: String
    let onRemove: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 4) {
            Text(text)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 18, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Remove")
            .accessibilityLabel(removeLabel)
        }
        .foregroundStyle(ThemePalette.chipText(colorScheme))
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .frame(minHeight: 28)
        .background(ThemePalette.chipFill(colorScheme), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }
}

/// An app a Use in rule can name.
struct UseInApp: Identifiable, Hashable {
    let bundleID: String
    let name: String
    var id: String { bundleID }

    /// Apps with windows that are running now, by name, without WorkFlow.
    static func running() -> [UseInApp] {
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular,
                  let bundleID = app.bundleIdentifier, let name = app.localizedName,
                  bundleID != Bundle.main.bundleIdentifier,
                  seen.insert(bundleID.lowercased()).inserted else { return nil }
            return UseInApp(bundleID: bundleID, name: name)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

// MARK: - Auto

/// How Auto chooses: its checks in the selector's order, the one that
/// decided the sentence tried drawn lit.
struct AutoOrderPanel: View {
    let writingFilter: WritingFilterPreferences
    let lit: AutoTrial.Check?
    @State var isExpanded: Bool
    let onOpen: (MainWindowPage) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        FilterPanel {
            DisclosureGroup(isExpanded: $isExpanded) {
                checks(lit: lit)
                    .padding(.top, 12)
            } label: {
                FilterPanelTitle("How Auto chooses")
            }
        }
    }

    // MARK: Auto's checks

    private func checks(lit: AutoTrial.Check?) -> some View {
        VStack(alignment: .leading, spacing: WFSpace.md) {
            checkRow(.handPick, lit: lit, title: "Picked by hand",
                     detail: writingFilter.isAuto
                        ? "A filter you pick is used for the next dictation, then Auto chooses again."
                        : "Auto is off. Using \(writingFilter.name(of: writingFilter.selection)).")
            checkRow(.useIn, lit: lit, title: "App and window title",
                     detail: "Title words beat an app alone. Ties go to the next check. Title words are saved only when you switch or pick a filter.") {
                useInFilters
            }
            checkRow(.autoWords, lit: lit, title: "Auto words",
                     detail: "Exactly one filter must match at least two distinct words or phrases.") {
                autoWordFilters
            }
            checkRow(.learner, lit: lit, title: "What Auto learned",
                     detail: "Its guess from each filter's examples, files and your switches, when at least \(AutoLearner.thresholdPercent)% sure. Math & science only when the words don’t read as everyday.")
            checkRow(.whenUnsure, lit: lit, title: "Otherwise, \(fallbackName)",
                     detail: "Used when no rule fits and Auto is less sure.")
        }
    }

    private var fallbackName: String {
        writingFilter.name(of: writingFilter.autoFallback)
    }

    @ViewBuilder
    private var useInFilters: some View {
        let used = writingFilter.filters.filter { !$0.useIn.isEmpty }
        ForEach(used) { filter in
            listenRow(
                symbol: FilterSymbol.symbol(for: filter),
                name: filter.name,
                detail: filter.useIn.map(\.summary).joined(separator: " · ")
            ) { onOpen(.filter(.custom(filter.id))) }
        }
    }

    @ViewBuilder
    private var autoWordFilters: some View {
        let listening = writingFilter.filters.filter { !$0.triggers.isEmpty }
        ForEach(listening) { filter in
            listenRow(
                symbol: FilterSymbol.symbol(for: filter),
                name: filter.name,
                detail: filter.triggers.joined(separator: " · ")
                    + (filter.triggers.count < FilterTriggers.minimumDistinctHits ? " · needs one more" : "")
            ) { onOpen(.filter(.custom(filter.id))) }
        }
    }

    private func checkRow(
        _ check: AutoTrial.Check,
        lit: AutoTrial.Check?,
        title: String,
        detail: String
    ) -> some View {
        checkRow(check, lit: lit, title: title, detail: detail) { EmptyView() }
    }

    /// One of Auto's checks, numbered in the selector's order. The check
    /// that decided the tried sentence is drawn in the window's ink.
    private func checkRow<Extra: View>(
        _ check: AutoTrial.Check,
        lit: AutoTrial.Check?,
        title: String,
        detail: String,
        @ViewBuilder extra: () -> Extra
    ) -> some View {
        let isLit = check == lit
        return HStack(alignment: .top, spacing: 10) {
            Text("\(check.rawValue)")
                .font(.title3.weight(.semibold).monospacedDigit())
                .foregroundStyle(isLit ? ThemePalette.onInk(colorScheme) : Color.primary)
                .frame(width: 24, height: 24)
                .background(
                    isLit ? ThemePalette.ink(colorScheme) : ThemePalette.panelSurface(colorScheme),
                    in: Circle()
                )
                .overlay(Circle().strokeBorder(isLit ? Color.clear : ThemePalette.panelBorder(colorScheme), lineWidth: 1))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.title3.weight(.medium))
                    Text(detail)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Check \(check.rawValue): \(title). \(detail)\(isLit ? " This check decided the sentence you tried." : "")")
                extra()
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: Rows

    /// A filter Auto listens for; it opens the filter's page.
    private func listenRow(symbol: String, name: String, detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                FilterIconTile(symbol: symbol, size: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.title3.weight(.medium))
                    Text(detail)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.body)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name): \(detail)")
    }
}


/// Try a sentence: the filter Auto would pick for typed words dictated
/// into an app and window title, how sure it is and what counted most.
struct AutoTryCard: View {
    let writingFilter: WritingFilterPreferences
    let defaults: UserDefaults
    /// Told the newest result, so a page can light the check that decided.
    var onResult: (AutoTrial?) -> Void = { _ in }

    @State private var sentence: String
    /// The app, by bundle ID; empty for none.
    @State private var trialApp: String
    @State private var trialTitle: String
    @State private var trial: AutoTrial?
    @Environment(\.colorScheme) private var colorScheme

    init(
        writingFilter: WritingFilterPreferences,
        defaults: UserDefaults = .standard,
        sentence: String = "",
        app: String = "",
        windowTitle: String = "",
        onResult: @escaping (AutoTrial?) -> Void = { _ in }
    ) {
        self.writingFilter = writingFilter
        self.defaults = defaults
        self.onResult = onResult
        _sentence = State(initialValue: sentence)
        _trialApp = State(initialValue: app)
        _trialTitle = State(initialValue: windowTitle)
        _trial = State(initialValue: AutoTrial.run(
            sentence,
            context: Self.context(app: app, title: windowTitle, filters: CustomCleanupFilterStore.load(from: defaults)),
            in: defaults
        ))
    }

    /// Run on every keystroke and every change to the filters or what Auto
    /// learned; scoring one sentence takes well under a millisecond.
    private func retry() {
        trial = AutoTrial.run(
            sentence, context: Self.context(app: trialApp, title: trialTitle, filters: writingFilter.filters), in: defaults
        )
        onResult(trial)
    }

    struct TrialApp: Identifiable, Equatable {
        let bundleID: String
        let name: String
        var id: String { bundleID.lowercased() }
    }

    /// Every app a Use in rule names, then every app the starter examples
    /// were written in, once each.
    static func trialApps(_ filters: [CustomCleanupFilter]) -> [TrialApp] {
        let useIn = filters.flatMap(\.useIn).map { TrialApp(bundleID: $0.bundleID, name: $0.appName) }
        let starter = starterApps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        var seen = Set<String>()
        return (useIn + starter).filter { seen.insert($0.id).inserted }
    }

    private static let starterApps: [TrialApp] = AutoStarterExamples.examples().compactMap { example in
        guard let app = example.context.app, let name = example.context.appName else { return nil }
        return TrialApp(bundleID: app, name: name)
    }

    static func context(app: String, title: String, filters: [CustomCleanupFilter]) -> DictationContext? {
        guard !app.isEmpty else { return nil }
        let name = trialApps(filters).first { $0.id == app.lowercased() }?.name ?? app
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return DictationContext(bundleID: app, appName: name, windowTitle: title.isEmpty ? nil : title)
    }

    var body: some View {
        FilterPanel {
            TextField("Try a sentence", text: $sentence, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .font(.title3)
                .lineLimit(1...4)
                .accessibilityLabel("Sentence to try")
            HStack(spacing: WFSpace.md) {
                Picker("Dictated into", selection: $trialApp) {
                    Text("No app").tag("")
                    ForEach(Self.trialApps(writingFilter.filters)) { app in
                        Text(app.name).tag(app.bundleID)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 260, alignment: .leading)
                TextField("Window title", text: $trialTitle)
                    .textFieldStyle(.roundedBorder)
                    .disabled(trialApp.isEmpty)
                    .accessibilityLabel("Window title to try")
            }
            if let trial {
                result(trial)
            }
        }
        .onAppear { onResult(trial) }
        .onChange(of: sentence) { _, _ in retry() }
        .onChange(of: trialApp) { _, _ in retry() }
        .onChange(of: trialTitle) { _, _ in retry() }
        // Preferences change on whichever thread writes them; the card's
        // state changes on main.
        .onReceive(
            NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
                .receive(on: DispatchQueue.main)
        ) { _ in retry() }
        .onReceive(
            NotificationCenter.default.publisher(for: .autoLearnedChanged).receive(on: DispatchQueue.main)
        ) { _ in retry() }
    }

    private func result(_ trial: AutoTrial) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !trial.isAutoOn {
                Text("Auto is off, so \(trial.handPicked.displayName) is used. With Auto on:")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .top, spacing: 10) {
                FilterIconTile(symbol: symbol(for: trial.choice.filter), size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(trial.choice.filter.displayName).font(.body.weight(.semibold))
                    Text(trial.choice.reason.label ?? trial.choice.reason.explanation)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let line = Self.guessLine(trial) {
                        Text(line)
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ThemePalette.panelSurface(colorScheme), in: RoundedRectangle(cornerRadius: WFRadius.panel, style: .continuous))
    }

    /// The learner's best guess when something else decided, so an unsure
    /// pick still shows how close it came.
    static func guessLine(_ trial: AutoTrial) -> String? {
        guard trial.decidingCheck != .learner, let (name, guess) = trial.guess else { return nil }
        let cues = guess.cues.isEmpty ? "" : ": " + guess.cues.joined(separator: ", ")
        return "Best guess: \(name), \(guess.percent)% sure\(cues)"
    }

    private func symbol(for filter: CleanupFilterSnapshot) -> String {
        if let id = filter.customID, let saved = writingFilter.filters.first(where: { $0.id == id }) {
            return FilterSymbol.symbol(for: saved)
        }
        return FilterSymbol.symbol(for: filter.mode)
    }
}

/// What Auto learned a filter from: its starter examples, finished files
/// and dictations moved to it, each with Remove. Each is kept as word
/// counts only, so removing one takes exactly its counts back out.
struct AutoLearnedCard: View {
    let label: String
    let hasRules: Bool
    let store: AutoLearnedStore
    @State private var isExpanded: Bool
    @State private var sources: [AutoLearnedSource] = []
    @State private var starter = 0

    init(label: String, hasRules: Bool = false, store: AutoLearnedStore = .shared, isExpanded: Bool = false) {
        self.label = label
        self.hasRules = hasRules
        self.store = store
        _isExpanded = State(initialValue: isExpanded)
    }

    var body: some View {
        FilterPanel {
            if starter == 0 && sources.isEmpty {
                summary
            } else {
                DisclosureGroup(isExpanded: $isExpanded) {
                    VStack(alignment: .leading, spacing: 8) {
                        if starter > 0 {
                            Text("\(starter) made-up starter examples that come with WorkFlow")
                                .font(.body)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(sources) { source in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: Self.symbol(source.kind))
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(Self.title(source)).font(.body)
                                    Text(source.date.formatted(date: .abbreviated, time: .omitted))
                                        .font(.body)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Button("Remove") { store.remove(source.id) }
                                    .controlSize(.small)
                                    .accessibilityLabel("Stop Auto learning from \(Self.title(source))")
                            }
                        }
                    }
                    .padding(.top, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    summary
                }
            }
        }
        .onAppear(perform: reload)
        .onChange(of: label) { _, _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: .autoLearnedChanged).receive(on: DispatchQueue.main)) { _ in
            reload()
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 2) {
            FilterPanelTitle("Auto learned from")
            Text(AutoLearnedSummary.line(for: label, hasRules: hasRules, store: store))
                .font(.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func reload() {
        sources = store.sources(for: label).sorted { $0.date > $1.date }
        starter = store.starterExamples(for: label)
    }

    static func symbol(_ kind: AutoLearnedSource.Kind) -> String {
        switch kind {
        case .file: "doc.text"
        case .switched: "arrow.triangle.2.circlepath"
        case .picked: "hand.point.up.left"
        }
    }

    static func title(_ source: AutoLearnedSource) -> String {
        switch source.kind {
        case .file: source.name ?? "A finished file"
        case .switched: source.name.map { "A dictation in \($0) you moved here" } ?? "A dictation you moved here"
        case .picked: source.name.map { "A dictation in \($0) you picked this for" } ?? "A dictation you picked this for"
        }
    }
}

// MARK: - New filter

/// Runs a sentence through a draft filter before it is saved. Nothing is
/// saved and History is untouched; only the sentence goes to the provider.
@MainActor
final class FilterTryOut: ObservableObject {
    @Published var sentence = ""
    @Published private(set) var result: String?
    @Published private(set) var note: String?
    @Published private(set) var isRunning = false
    private let clean: (String, CleanupFilterSnapshot) async -> TranscriptCleanupOutcome

    init(
        clean: @escaping (String, CleanupFilterSnapshot) async -> TranscriptCleanupOutcome = { text, filter in
            // A failed try is said here, never recorded as the last cleanup
            // failure. AI cleanup switched off in Settings keeps it from sending.
            await TranscriptCleanupPipeline(failureRecorder: { _ in })
                .finalize(text, filterOverride: filter)
        }
    ) {
        self.clean = clean
    }

    func run(_ filter: CleanupFilterSnapshot) {
        let text = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isRunning else { return }
        isRunning = true
        note = nil
        Task {
            let outcome = await clean(text, filter)
            isRunning = false
            result = outcome.text
            switch outcome.source {
            case .rawFallback: note = "Cleanup didn’t finish, so this is the sentence as typed."
            case .budgetLimited: note = "This month’s cost stop is reached, so this is the sentence as typed."
            case .disabled: note = "AI cleanup is off in Settings › AI."
            default: note = nil
            }
        }
    }

    func clear() {
        result = nil
        note = nil
    }
}

/// New filter: describe it or add a sample of writing in its style, press
/// Draft, then try the draft and save it. Opened from a saved filter, it
/// starts with a copy of that filter as the draft; opened from a filter
/// file, it shows that file's filter for review instead.
struct NewFilterPage: View {
    let writingFilter: WritingFilterPreferences
    let onOpen: (MainWindowPage) -> Void
    /// Runs after a filter file's filter is saved, with the files to train it from.
    let onSavedAgentFilter: (CustomCleanupFilter, [URL]) -> Void
    var defaults: UserDefaults = .standard
    @State private var agentFile: AgentFilterOpening?
    /// What Save filter sends of a filter file's files, as Teach from file says it.
    private let trainingPrivacyLine: String

    @State private var example: DroppedWriting?
    /// Nil lets the provider choose a base instead of using the source filter’s.
    private let basedOn: CleanupMode?
    @StateObject private var watched: WatchedAssistantSession
    @State private var manualDraft: CustomCleanupFilter?
    @State private var isEditingDraft = false
    @StateObject private var tryOut: FilterTryOut
    private let chatResolver: () throws -> any CleanupChatCompleting

    init(
        writingFilter: WritingFilterPreferences,
        request: String = "",
        example: DroppedWriting? = nil,
        basedOn: CleanupMode? = nil,
        copying source: CustomCleanupFilter? = nil,
        agentFile: AgentFilterOpening? = nil,
        trainingPrivacyLine: String = "",
        tryOut: FilterTryOut? = nil,
        defaults: UserDefaults = .standard,
        chatResolver: @escaping () throws -> any CleanupChatCompleting = { try CleanupProviderFactory.makeSelectedChat() },
        onSavedAgentFilter: @escaping (CustomCleanupFilter, [URL]) -> Void = { _, _ in },
        onOpen: @escaping (MainWindowPage) -> Void
    ) {
        self.writingFilter = writingFilter
        self.chatResolver = chatResolver
        self.onOpen = onOpen
        self.onSavedAgentFilter = onSavedAgentFilter
        _agentFile = State(initialValue: agentFile)
        self.trainingPrivacyLine = trainingPrivacyLine
        self.defaults = defaults
        self.basedOn = basedOn
        _watched = StateObject(wrappedValue: WatchedAssistantSession(request: request, session: source.map {
            FilterAssistantSession(copying: $0, chatResolver: chatResolver, defaults: defaults)
        }))
        _example = State(initialValue: example)
        _tryOut = StateObject(wrappedValue: tryOut ?? FilterTryOut())
    }

    private var session: FilterAssistantSession? { watched.session }

    private var isFull: Bool { writingFilter.filters.count >= CustomCleanupFilterStore.maximumFilters }

    var body: some View {
        if case .review(let file) = agentFile {
            WritingPage(intro: "") {
                AgentFilterReview(file: file, privacyLine: trainingPrivacyLine, defaults: defaults) { saved, files in
                    if let saved {
                        onSavedAgentFilter(saved, files)
                    } else {
                        agentFile = nil
                    }
                }
            }
        } else {
            composerPage
        }
    }

    private var composerPage: some View {
        WritingPage(intro: "") {
            if case .refused(let fileName, let reason) = agentFile {
                AgentFilterRefusal(fileName: fileName, reason: reason)
            }
            VStack(alignment: .leading, spacing: 6) {
                FilterComposer(
                    placeholder: session?.proposal == nil
                        ? (basedOn.map { "How should it differ from \($0.displayName)?" } ?? "How should it write?")
                        : "What should change in the draft?",
                    text: $watched.request,
                    example: $example,
                    actionTitle: session?.proposal == nil ? "Draft" : "Revise",
                    isEnabled: !isFull && session?.isGenerating != true && manualDraft == nil,
                    onCreate: draft
                )
                PrivacyLineText(text: FilterPrivacyLine.create(session?.destination ?? CleanupProviderFactory.selectedDestination()), font: .body)
            }
            Button("Write manually") {
                startManual(CustomCleanupFilter(name: "", baseMode: basedOn ?? .everyday, instructions: watched.request))
            }
            .buttonStyle(.link)
            .font(.title3)
            .disabled(isFull || manualDraft != nil || session?.proposal != nil || session?.isGenerating == true)
            .accessibilityLabel("Start a blank filter")
            if isFull {
                Text("You’ve saved \(CustomCleanupFilterStore.maximumFilters) filters, the most WorkFlow keeps. Delete one to add another.")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            if let session {
                DraftCard(session: session, tryOut: tryOut, isEditing: $isEditingDraft, defaults: defaults) { saved in
                    onOpen(.filter(.custom(saved.id)))
                } onStartOver: {
                    watched.session = nil
                    isEditingDraft = false
                    tryOut.clear()
                }
            } else if let manualDraft {
                FilterPanel {
                    FilterPanelTitle("New filter").accessibilityAddTraits(.isHeader)
                    FilterEditor(draft: manualDraft, defaults: defaults) { saved in
                        self.manualDraft = nil
                        if let saved { onOpen(.filter(.custom(saved.id))) }
                    }
                }
            }
        }
        .unsavedFilterWork(watched.hasUnsavedWork || example != nil)
    }

    private func draft() {
        guard !isFull else { return }
        watched.draft(
            with: session ?? FilterAssistantSession(basedOn: basedOn, chatResolver: chatResolver, defaults: defaults),
            example: example?.text ?? ""
        )
    }

    private func startManual(_ filter: CustomCleanupFilter) {
        watched.session = nil
        tryOut.clear()
        manualDraft = filter
    }
}

/// Holds New filter's box and draft session, and passes on the session's
/// changes, so the page follows the draft as it arrives. @State alone would
/// keep the session without observing it.
@MainActor
final class WatchedAssistantSession: ObservableObject {
    /// The words in the box.
    @Published var request: String
    @Published var session: FilterAssistantSession? {
        didSet { watch() }
    }
    private var changes: AnyCancellable?

    init(request: String = "", session: FilterAssistantSession? = nil) {
        self.request = request
        self.session = session
        watch()
    }

    private func watch() {
        changes = session?.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    var hasUnsavedWork: Bool {
        !request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || session?.hasUnsavedWork == true
    }

    /// Sends the box's words. They leave the box only once a draft made from
    /// them arrives, and stay if they were changed while it was written.
    func draft(with session: FilterAssistantSession, example: String) {
        guard !session.isGenerating else { return }
        let sent = request
        session.request = sent
        session.example = example
        self.session = session
        session.send { [weak self] in
            if self?.request == sent { self?.request = "" }
        }
    }
}

/// The draft on New filter: progress while it is written, then its icon,
/// name, base and rules, a sentence to try, and Save.
private struct DraftCard: View {
    @ObservedObject var session: FilterAssistantSession
    @ObservedObject var tryOut: FilterTryOut
    @Binding var isEditing: Bool
    let defaults: UserDefaults
    let onSaved: (CustomCleanupFilter) -> Void
    let onStartOver: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        FilterPanel {
            if session.isGenerating {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(session.proposal == nil ? "Writing the draft…" : "Revising the draft…")
                        .font(.body)
                    Spacer(minLength: 4)
                    Button("Stop") { session.cancelGeneration() }
                        .controlSize(.small)
                }
            }
            if let message = session.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.body)
                    .foregroundColor(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let proposal = session.proposal {
                if isEditing {
                    FilterProposalEditor(session: session)
                } else {
                    summary(proposal)
                }
                tryRow
                HStack {
                    Button("Start over", action: onStartOver)
                        .buttonStyle(.link)
                        .disabled(session.isGenerating)
                    Button(isEditing ? "Done Editing" : "Edit") { isEditing.toggle() }
                        .buttonStyle(.link)
                        .disabled(session.isGenerating)
                    Spacer()
                    Button("Save filter") {
                        if let saved = session.save() { onSaved(saved) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(session.isGenerating)
                }
            } else if !session.isGenerating, session.errorMessage != nil {
                Button("Start over", action: onStartOver)
                    .buttonStyle(.link)
            }
        }
    }

    private func summary(_ proposal: FilterAssistantProposal) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                FilterIconTile(symbol: session.symbol ?? FilterSymbol.symbol(for: proposal.baseMode), size: 28)
                FilterPanelTitle(proposal.name)
                Text(proposal.writesDigits
                     ? "builds on \(proposal.baseMode.displayName) · digits"
                     : "builds on \(proposal.baseMode.displayName)")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                let rules = FilterPage.rules(in: proposal.instructions)
                ForEach(Array(rules.enumerated()), id: \.offset) { _, rule in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•").foregroundStyle(.secondary).accessibilityHidden(true)
                        Text(rule)
                            .font(.body)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// The filter a try runs: the draft as edited.
    private var trySnapshot: CleanupFilterSnapshot? {
        guard let proposal = session.proposal,
              !proposal.name.trimmingCharacters(in: .whitespaces).isEmpty,
              !proposal.instructions.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return CleanupFilterSnapshot(
            mode: proposal.baseMode,
            customName: proposal.name,
            customInstructions: proposal.instructions,
            // A copy is tried with the rules it will be saved with.
            customID: session.source?.id,
            customWritesDigits: proposal.writesDigits,
            learned: session.source.map { LearnedPreferenceStore.activePreferences(for: .filter($0), in: defaults) } ?? []
        )
    }

    private var tryRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField("Type a sentence the way you’d say it…", text: $tryOut.sentence)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(runTry)
                    .accessibilityLabel("Sentence to try")
                if tryOut.isRunning {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Try", action: runTry)
                        .disabled(trySnapshot == nil || tryOut.sentence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityLabel("Try the draft")
                }
            }
            if let result = tryOut.result {
                Text("Written: \(result)")
                    .font(.body)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = tryOut.note {
                Text(note)
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func runTry() {
        guard let trySnapshot else { return }
        tryOut.run(trySnapshot)
    }
}
