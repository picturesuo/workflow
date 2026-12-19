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
    /// "Builds on Homework" for a saved filter; empty for a built-in.
    let base: String
    /// What it does, in one line.
    let tagline: String
    let autoWords: [String]
    let learningTarget: LearningTarget
    let use: RecordingStore.FilterUse

    var id: String { selection.tag }

    var isCustom: Bool {
        if case .custom = selection { return true }
        return false
    }

    init(mode: CleanupMode) {
        selection = .builtIn(mode)
        name = mode.displayName
        symbol = FilterSymbol.symbol(for: mode)
        base = ""
        tagline = Self.tagline(for: mode)
        autoWords = []
        learningTarget = .mode(mode)
        use = .builtIn(mode)
    }

    init(filter: CustomCleanupFilter) {
        selection = .custom(filter.id)
        name = filter.name
        symbol = FilterSymbol.symbol(for: filter)
        base = filter.writesDigits
            ? "Builds on \(filter.baseMode.displayName) · digits"
            : "Builds on \(filter.baseMode.displayName)"
        tagline = Self.firstLine(of: filter.instructions)
        autoWords = filter.triggers
        learningTarget = .filter(filter)
        use = .custom(id: filter.id, name: filter.name)
    }

    /// The built-ins in the sidebar's order, then the saved filters.
    static func all(_ filters: [CustomCleanupFilter]) -> [FilterListing] {
        FilterSymbol.sidebarModes.map(FilterListing.init(mode:)) + filters.map(FilterListing.init(filter:))
    }

    static func tagline(for mode: CleanupMode) -> String {
        switch mode {
        case .everyday: "Light cleanup in your own voice."
        case .technical: "Exact wording for code and agents."
        case .homework: "Full explanations, numbers as digits."
        case .writing: "Essays and posts; only stutters go."
        }
    }

    /// A saved filter's first instruction line, which the card shows alone.
    static func firstLine(of instructions: String) -> String {
        instructions
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
    }
}

// MARK: - What leaves the Mac

/// The one line each filter screen gives on what leaves this Mac, naming
/// the selected provider and model.
enum FilterPrivacyLine {
    static func filters(_ destination: CleanupProviderDestination) -> String {
        destination.isOnThisMac
            ? "Audio and text stay on this Mac; \(destination.summary) runs here."
            : "Audio stays on this Mac. Only text goes to \(destination.summary)."
    }

    static func teach(_ destination: CleanupProviderDestination) -> String {
        destination.isOnThisMac
            ? "Read on this Mac, and \(destination.summary) suggests rules here; you approve each one."
            : "Read on this Mac. Rules are suggested by \(destination.summary); you approve each one."
    }

    static func create(_ destination: CleanupProviderDestination) -> String {
        destination.isOnThisMac
            ? "Create runs on this Mac with \(destination.summary). Nothing is saved until you press Save."
            : "Create sends your description and sample to \(destination.summary). Nothing is saved until you press Save."
    }

    static func learn(_ destination: CleanupProviderDestination) -> String {
        destination.isOnThisMac
            ? "Read on this Mac, and \(destination.summary) suggests rules here when you press Learn."
            : "Read on this Mac. When you press Learn, parts of it go to \(destination.summary) to suggest rules."
    }

    static func auto(_ destination: CleanupProviderDestination) -> String {
        destination.isOnThisMac
            ? "Auto picks on this Mac and asks no AI; cleanup runs here with \(destination.summary)."
            : "Auto picks on this Mac and asks no AI. Cleanup sends only text to \(destination.summary)."
    }
}

/// A privacy line in the screens' caption style.
struct PrivacyLineText: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption)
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
/// drop writing in that style, then Create.
struct FilterComposer: View {
    let placeholder: String
    @Binding var text: String
    @Binding var example: DroppedWriting?
    let actionTitle: String
    var isEnabled = true
    /// Another way to start, shown beside Add a sample file.
    var extra: AnyView?
    let onCreate: () -> Void

    @State private var isTargeted = false
    @State private var readingName: String?
    @State private var readError: String?
    @Environment(\.colorScheme) private var colorScheme

    /// Create stays pressable with nothing to send, and says what it needs:
    /// a greyed-out Create read as a button that did nothing.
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
                    .font(.caption)
                    .foregroundStyle(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var box: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topLeading) {
                TextEditor(text: $text)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 64, maxHeight: 120)
                    .scrollIndicators(.never)
                    .accessibilityLabel("Describe the filter")
                    .onChange(of: text) { _, _ in
                        if readError == Self.emptyRequestMessage { readError = nil }
                    }
                if text.isEmpty {
                    Text(placeholder)
                        .font(.body)
                        .foregroundStyle(.tertiary)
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
                if let extra { extra }
                Spacer(minLength: 4)
                Button(actionTitle, action: create)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canCreate)
                    .keyboardShortcut(.return, modifiers: .command)
            }
            .font(.callout)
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

    /// The sample's name with Remove, the file being read, or Add a sample file.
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
            Button("Add a sample file…", action: chooseFile)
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

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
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
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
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

// MARK: - Overview

/// Every filter as a card: an icon, a name and one line.
struct FiltersOverviewPage: View {
    let writingFilter: WritingFilterPreferences
    let onOpen: (MainWindowPage) -> Void

    @State private var query = ""
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        WritingPage(intro: "") {
            HStack(alignment: .center, spacing: WFSpace.sm) {
                Text("A filter decides how your words are written.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: WFSpace.sm)
                Button("New filter") { onOpen(.newFilter) }
                    .buttonStyle(.borderedProminent)
            }
            autoRow
            if FilterCollection.isLarge(writingFilter.filters) {
                TextField("Search \(writingFilter.filters.count) filters by name, phrase, or rule", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search custom filters")
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 12, alignment: .top)], alignment: .leading, spacing: 12) {
                ForEach(listings) { listing in
                    FilterCard(
                        symbol: listing.symbol,
                        name: listing.name,
                        line: listing.tagline,
                        isInUse: !writingFilter.isAuto && writingFilter.selection == listing.selection
                    ) { onOpen(.filter(listing.selection)) }
                }
                if query.isEmpty {
                    NewFilterCard { onOpen(.newFilter) }
                }
            }
            if !query.isEmpty, listings.isEmpty {
                Text("No filter matches “\(query)”.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            PrivacyLineText(text: FilterPrivacyLine.filters(CleanupProviderFactory.selectedDestination()))
        }
    }

    private var listings: [FilterListing] {
        guard !query.isEmpty else { return FilterListing.all(writingFilter.filters) }
        return FilterCollection.search(writingFilter.filters, query: query).map(FilterListing.init(filter:))
    }

    /// Auto on one row: what it does, how it picks, and its switch.
    private var autoRow: some View {
        HStack(spacing: 10) {
            FilterIconTile(symbol: FilterSymbol.auto, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(WritingFilterPicker.autoTitle)
                    .font(.system(size: 13, weight: .semibold))
                Text("Picks a filter from what you say and where")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button("How it picks") { onOpen(.auto) }
                .buttonStyle(.link)
                .font(.callout)
            Toggle("Auto", isOn: writingFilter.autoBinding)
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
                .accessibilityLabel("Use Auto")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(ThemePalette.cardBackground(colorScheme), in: RoundedRectangle(cornerRadius: WFRadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WFRadius.card, style: .continuous)
                .strokeBorder(ThemePalette.cardBorder(colorScheme), lineWidth: 1)
        )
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
                    FilterIconTile(symbol: symbol, size: 26)
                    Text(name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if isInUse {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(ThemePalette.ink(colorScheme))
                            .help("In use for new dictations")
                    }
                }
                Text(line)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.tail)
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
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name) filter")
        .accessibilityValue(isInUse ? "in use" : "")
        .accessibilityHint(line)
        .accessibilityAddTraits(.isButton)
    }
}

/// The overview's last card, which opens New filter.
struct NewFilterCard: View {
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            Text("+ New filter")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 56)
                .background(
                    isHovered ? ThemePalette.panelSurface(colorScheme) : Color.clear,
                    in: RoundedRectangle(cornerRadius: WFRadius.card, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: WFRadius.card, style: .continuous)
                        .strokeBorder(ThemePalette.cardBorder(colorScheme), style: StrokeStyle(lineWidth: 1, dash: [5, 3]))
                )
                .contentShape(RoundedRectangle(cornerRadius: WFRadius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel("New filter")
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
    /// Opens New filter building on this filter's base.
    var onMakeFilter: (CleanupMode) -> Void = { _ in }
    var defaults: UserDefaults = .standard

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

    private var isInUse: Bool { !writingFilter.isAuto && writingFilter.selection == selection }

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
        .task(id: TaskKey(selection: selection, name: listing?.name)) { await loadLatest() }
        .onAppear {
            loadInstructions()
            useInApps = UseInApp.running()
        }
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
            if let filter, isEditing {
                PageCard(title: "Edit \(filter.name)", detail: "Meaning, names, values, paths and identifiers always stay intact.") {
                    FilterEditor(draft: filter, defaults: defaults) { _ in isEditing = false }
                }
            }
            exampleCard(listing)
            rulesCard(listing)
                .disabled(isEditing)
            FilterTrainingCard(target: trainingTarget(listing), session: training)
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
                    .font(WFType.title)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Text(listing.isCustom ? listing.base : listing.tagline)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: WFSpace.sm)
            if isInUse {
                Label("In use", systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Color.primary)
                    .help("New dictations use \(listing.name)")
            } else {
                Button { writingFilter.selectionBinding.wrappedValue = selection } label: {
                    // A narrow window keeps the name whole and shortens the button.
                    ViewThatFits(in: .horizontal) {
                        Text("Use for new dictations")
                        Text("Use")
                    }
                }
                .buttonStyle(.borderedProminent)
                .help(writingFilter.isAuto ? "Picking a filter by hand turns Auto off" : "New dictations use \(listing.name)")
                .accessibilityLabel("Use \(listing.name)")
            }
            moreMenu(listing)
        }
    }

    private func moreMenu(_ listing: FilterListing) -> some View {
        Menu {
            if filter != nil {
                Button("Edit…") { isEditing = true }
            }
            Button("Make a New Filter from It") { onMakeFilter(baseMode) }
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
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(isEditing)
        .help("More for \(listing.name)")
        .accessibilityLabel("More for \(listing.name)")
    }

    // MARK: Example

    private func exampleCard(_ listing: FilterListing) -> some View {
        let shown: (heard: String, written: String) = latest ?? (baseMode.example.spoken, baseMode.example.written)
        return PageCard(title: "Example") {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 6) {
                GridRow {
                    Text("You said").font(.caption).foregroundStyle(.secondary)
                    Text(shown.heard).font(.callout).foregroundStyle(.secondary)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                GridRow {
                    Text("Written").font(.caption).foregroundStyle(.secondary)
                    Text(shown.written).font(.callout)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .accessibilityElement(children: .combine)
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
            case .builtIn:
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
            // The header's "· digits" already names the digits setting, and
            // typed rules have their own You added list.
            case .digitsSetting, .learned, .safety, .vocabulary, .typed:
                continue
            }
        }
        return lines.enumerated().map { RuleLine(id: $0.offset, text: $0.element.0, remove: $0.element.1) }
    }

    private func rulesCard(_ listing: FilterListing) -> some View {
        let safety = instructions.filter { $0.source == .safety }
        let vocabulary = instructions.filter { $0.source == .vocabulary }
        let typed = instructions.filter { $0.source == .typed }.map(\.text)
        return PageCard(title: "Rules") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(ruleLines) { rule in
                    ruleRow(rule.text, remove: rule.remove)
                }
            }
            if !typed.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("You added")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(typed, id: \.self) { rule in
                        ruleRow(rule, remove: { removeTypedRule(rule) })
                    }
                }
                .padding(.top, 2)
            }
            HStack(spacing: 6) {
                TextField("Add a rule, e.g. Never use em dashes", text: $newRule)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addRule)
                    .accessibilityLabel("Add a rule to \(listing.name)")
                Button("Add", action: addRule)
                    .disabled(newRule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("Add the rule")
            }
            if let ruleError {
                Text(ruleError)
                    .font(.caption)
                    .foregroundStyle(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if learnedCount > 0 {
                DisclosureGroup("Learned from your writing (\(learnedCount))") {
                    LearnedPreferencesList(target: learningTarget, session: learningSession, defaults: defaults)
                        .padding(.top, 4)
                }
                .font(.caption)
            }
            if !safety.isEmpty {
                DisclosureGroup("Safety rules WorkFlow always adds (\(safety.count))") {
                    foldedRules(safety)
                }
                .font(.caption)
            }
            if !vocabulary.isEmpty {
                DisclosureGroup("Spellings from Words (\(vocabulary.count))") {
                    foldedRules(vocabulary)
                }
                .font(.caption)
            }
        }
    }

    private func ruleRow(_ text: String, remove: (() -> Void)?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("•").foregroundStyle(.secondary).accessibilityHidden(true)
            Text(text)
                .font(.callout)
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
                    .font(.caption)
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

    // MARK: Auto picks it when

    private func autoPicksCard(_ filter: CustomCleanupFilter) -> some View {
        let suggestions = finishedFolder.suggestions.filter { $0.filterID == filter.id }
        return PageCard(title: "Auto picks it when") {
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
                    .font(.callout)
                    .accessibilityLabel(isAddingCondition ? "Done adding" : "Add when Auto picks \(filter.name)")
            }
            if filter.triggers.count == 1 {
                Text("Auto needs two of these words in one dictation.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if isAddingCondition {
                addConditionRows(filter)
            }
            if let wordError {
                Text(wordError)
                    .font(.caption)
                    .foregroundStyle(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(suggestions) { suggestion in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("Suggested: you say “\(suggestion.word)”")
                        .font(.callout)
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
                    .font(.caption)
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
                TextField("A word you say, e.g. titration", text: $newWord)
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
                .fixedSize()
                .accessibilityLabel("App where \(filter.name) is used")
                TextField("Window title has (optional)", text: $useInTitleWords)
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

/// A condition on "Auto picks it when", with a button that removes it.
struct ConditionChip: View {
    let text: String
    let removeLabel: String
    let onRemove: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 4) {
            Text(text)
                .font(.caption)
                .lineLimit(1)
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
            }
            .buttonStyle(.plain)
            .help("Remove")
            .accessibilityLabel(removeLabel)
        }
        .foregroundStyle(ThemePalette.chipText(colorScheme))
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .frame(height: 22)
        .background(ThemePalette.chipFill(colorScheme), in: Capsule(style: .continuous))
        .overlay(Capsule(style: .continuous).strokeBorder(ThemePalette.panelBorder(colorScheme), lineWidth: 1))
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

/// Auto: whether WorkFlow picks a filter, how it recognizes math, and the
/// words each filter is listening for.
struct AutoFilterPage: View {
    let writingFilter: WritingFilterPreferences
    let onOpen: (MainWindowPage) -> Void
    /// Where Try a sentence reads the filters and Auto's settings; the same
    /// store the page's preferences read.
    let defaults: UserDefaults

    @State private var sentence: String
    /// Try's app, by bundle ID; empty for none.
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
        onOpen: @escaping (MainWindowPage) -> Void
    ) {
        self.writingFilter = writingFilter
        self.defaults = defaults
        self.onOpen = onOpen
        _sentence = State(initialValue: sentence)
        _trialApp = State(initialValue: app)
        _trialTitle = State(initialValue: windowTitle)
        _trial = State(initialValue: AutoTrial.run(
            sentence, context: Self.context(app: app, title: windowTitle, filters: CustomCleanupFilterStore.load(from: defaults)), in: defaults
        ))
    }

    /// Run on every keystroke and every preference change: the word lists
    /// and Vocabulary it reads are keys the page's own preferences do not
    /// observe. The checks are a few regular expressions over one sentence.
    private func retry() {
        trial = AutoTrial.run(sentence, context: Self.context(app: trialApp, title: trialTitle, filters: writingFilter.filters), in: defaults)
    }

    /// The apps Try offers: every app a Use in rule names, once.
    static func trialApps(_ filters: [CustomCleanupFilter]) -> [FilterUseRule] {
        var seen = Set<String>()
        return filters.flatMap(\.useIn).filter { seen.insert($0.bundleID.lowercased()).inserted }
    }

    static func context(app: String, title: String, filters: [CustomCleanupFilter]) -> DictationContext? {
        guard !app.isEmpty else { return nil }
        let name = trialApps(filters).first { $0.bundleID == app }?.appName ?? app
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return DictationContext(bundleID: app, appName: name, windowTitle: title.isEmpty ? nil : title)
    }

    /// One column at every width: the settings rows need about 460 points
    /// each to keep their labels on one line, and the page is at most
    /// WritingPage.maximumWidth wide, so two columns would squeeze them.
    var body: some View {
        WritingPage(intro: "Auto picks a filter for each dictation from where you dictate and the words you say.") {
            checksCard(lit: trial?.decidingCheck)
            tryCard(trial)
            AutoFilterSettingsGroup(writingFilter: writingFilter)
            PrivacyLineText(text: FilterPrivacyLine.auto(CleanupProviderFactory.selectedDestination()))
        }
        .onChange(of: sentence) { _, _ in retry() }
        .onChange(of: trialApp) { _, _ in retry() }
        .onChange(of: trialTitle) { _, _ in retry() }
        // Preferences change on whichever thread writes them, such as the
        // cleanup pipeline after a dictation; the page's state changes on main.
        .onReceive(
            NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
                .receive(on: DispatchQueue.main)
        ) { _ in retry() }
    }

    // MARK: Auto's checks

    private func checksCard(lit: AutoTrial.Check?) -> some View {
        PageCard(title: "How Auto picks a filter", detail: "The first check that picks a filter decides.") {
            VStack(alignment: .leading, spacing: WFSpace.md) {
                checkRow(.handPick, lit: lit, title: "A filter you pick by hand wins", detail: handPickDetail)
                checkRow(.useIn, lit: lit, title: "A saved filter is used where you dictate",
                         detail: "Its Use in rule names the app in front as you start, and words its window title may need. A rule with title words beats an app-only rule; two filters equally fitting go on to the next check. The title is read on this Mac and never saved.") {
                    useInFilters
                }
                checkRow(.math, lit: lit, title: mathTitle, detail: mathDetail)
                checkRow(.autoWords, lit: lit, title: "One saved filter hears two of its Auto words",
                         detail: "Two different Auto words of the same filter must come up, and no other filter may also reach two.") {
                    autoWordFilters
                }
                checkRow(.whenUnsure, lit: lit, title: "Otherwise, \(fallbackName)",
                         detail: "One Auto word, a tie between filters, or none uses the When unsure filter. Auto never guesses.")
            }
        }
    }

    private var handPickDetail: String {
        writingFilter.isAuto
            ? "Auto is on. Picking a filter in the Filter menu turns Auto off."
            : "Auto is off, so every dictation uses \(writingFilter.name(of: writingFilter.selection)). Turn on Choose a filter automatically below to use the next checks."
    }

    private var sensitivity: SubjectSignals.Sensitivity { writingFilter.sensitivityBinding.wrappedValue }

    private var mathTitle: String {
        "Math cues beat everyday cues by \(sensitivity.rawValue)"
    }

    private var mathDetail: String {
        guard writingFilter.recognizesMathBinding.wrappedValue else {
            return "Skipped: Recognize math and science is off."
        }
        guard !writingFilter.isMathFilterMissing else {
            return "Skipped until you pick another math filter below."
        }
        return "Math and science cues, such as equals, squared or subject words, must outscore everyday cues such as money, clock times, dates and errands by \(sensitivity.rawValue) or more (\(sensitivity.displayName)) to use \(writingFilter.mathFilterName)."
    }

    private var fallbackName: String {
        writingFilter.name(of: writingFilter.autoFallback)
    }

    @ViewBuilder
    private var useInFilters: some View {
        let used = writingFilter.filters.filter { !$0.useIn.isEmpty }
        if used.isEmpty {
            Text("No filter has Use in rules yet. Add them on a filter’s page.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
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
        if listening.isEmpty {
            Text("No filter has Auto words yet. Add them on a filter’s page.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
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
                .font(.callout.weight(.semibold).monospacedDigit())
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
                    Text(title).font(.callout.weight(.medium))
                    Text(detail)
                        .font(.caption)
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

    // MARK: Try a sentence

    private func tryCard(_ trial: AutoTrial?) -> some View {
        PageCard(title: "Try a sentence", detail: "See which filter Auto picks and why. Nothing is saved.") {
            TextField("For example: the derivative of x squared equals 2x", text: $sentence, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...4)
                .accessibilityLabel("Sentence to try")
            let apps = Self.trialApps(writingFilter.filters)
            if !apps.isEmpty {
                HStack(spacing: 6) {
                    Picker("Dictated into", selection: $trialApp) {
                        Text("No Use in app").tag("")
                        ForEach(apps) { rule in
                            Text(rule.appName).tag(rule.bundleID)
                        }
                    }
                    .pickerStyle(.menu)
                    .fixedSize()
                    TextField("Window title, e.g. Bio HW 4 - Google Docs", text: $trialTitle)
                        .textFieldStyle(.roundedBorder)
                        .disabled(trialApp.isEmpty)
                        .accessibilityLabel("Window title to try")
                }
            }
            if let trial {
                trialResult(trial)
            }
        }
    }

    private func trialResult(_ trial: AutoTrial) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !trial.isAutoOn {
                Text("Auto is off, so this would use \(trial.handPicked.displayName). Turned on, Auto would pick:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .top, spacing: 10) {
                FilterIconTile(symbol: symbol(for: trial.choice.filter), size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(trial.choice.filter.displayName).font(.body.weight(.semibold))
                    Text("Check \(AutoTrial.check(for: trial.choice.reason).rawValue) · \(trial.choice.reason.explanation)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let score = trial.score, let margin = trial.requiredMargin, AutoTrial.check(for: trial.choice.reason) != .useIn {
                        Text("Math cues \(Self.points(score.math)), everyday cues \(Self.points(score.everyday)): a lead of \(Self.points(score.margin)), and math needs \(margin).")
                            .font(.caption.monospacedDigit())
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

    private func symbol(for filter: CleanupFilterSnapshot) -> String {
        if let id = filter.customID, let saved = writingFilter.filters.first(where: { $0.id == id }) {
            return FilterSymbol.symbol(for: saved)
        }
        return FilterSymbol.symbol(for: filter.mode)
    }

    /// Cue weights come in halves.
    static func points(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...1)))
    }

    // MARK: Rows

    /// A filter Auto listens for; it opens the filter's page.
    private func listenRow(symbol: String, name: String, detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                FilterIconTile(symbol: symbol, size: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.callout.weight(.medium))
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name): \(detail)")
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
    private let defaults: UserDefaults

    init(
        defaults: UserDefaults = .standard,
        clean: @escaping (String, CleanupFilterSnapshot) async -> TranscriptCleanupOutcome = { text, filter in
            // A failed try is said here, never recorded as the last cleanup
            // failure. AI cleanup switched off in Settings keeps it from sending.
            await TranscriptCleanupPipeline(failureRecorder: { _ in })
                .finalize(text, filterOverride: filter)
        }
    ) {
        self.defaults = defaults
        self.clean = clean
    }

    func run(_ filter: CleanupFilterSnapshot) {
        let text = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isRunning else { return }
        isRunning = true
        note = nil
        Task {
            let outcome = await clean(text, filter)
            // A try is billed like any request outside dictation, so the
            // monthly cost stop and usage count it; History never sees it.
            if let provider = CleanupProviderID(rawValue: outcome.source.rawValue) {
                FilterAssistantUsageStore.record(
                    providerID: provider,
                    modelID: outcome.modelID ?? "",
                    inputTokens: outcome.inputTokens,
                    outputTokens: outcome.outputTokens,
                    in: defaults
                )
            }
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
/// Create, then try the draft and save it.
struct NewFilterPage: View {
    let writingFilter: WritingFilterPreferences
    let onOpen: (MainWindowPage) -> Void
    var defaults: UserDefaults = .standard

    @State private var request: String
    @State private var example: DroppedWriting?
    /// The built-in a filter page's Make a New Filter from It builds on;
    /// nil lets Create choose.
    private let basedOn: CleanupMode?
    @StateObject private var watched = WatchedAssistantSession()
    @State private var manualDraft: CustomCleanupFilter?
    @State private var isEditingDraft = false
    @StateObject private var tryOut: FilterTryOut
    private let chatResolver: () throws -> any CleanupChatCompleting

    init(
        writingFilter: WritingFilterPreferences,
        request: String = "",
        example: DroppedWriting? = nil,
        basedOn: CleanupMode? = nil,
        tryOut: FilterTryOut? = nil,
        defaults: UserDefaults = .standard,
        chatResolver: @escaping () throws -> any CleanupChatCompleting = { try CleanupProviderFactory.makeSelectedChat() },
        onOpen: @escaping (MainWindowPage) -> Void
    ) {
        self.writingFilter = writingFilter
        self.chatResolver = chatResolver
        self.onOpen = onOpen
        self.defaults = defaults
        self.basedOn = basedOn
        _request = State(initialValue: request)
        _example = State(initialValue: example)
        _tryOut = StateObject(wrappedValue: tryOut ?? FilterTryOut(defaults: defaults))
    }

    private var session: FilterAssistantSession? { watched.session }

    private var isFull: Bool { writingFilter.filters.count >= CustomCleanupFilterStore.maximumFilters }

    var body: some View {
        WritingPage(intro: "") {
            Text(basedOn.map { "Describe how it should differ from \($0.displayName), or add a sample of writing in that style." }
                 ?? "Describe how it should write, or add a sample of writing in that style.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                FilterComposer(
                    placeholder: session?.proposal == nil
                        ? "e.g. Lab notebook entries: past tense, SI units, one line per step."
                        : "What should change in the draft?",
                    text: $request,
                    example: $example,
                    actionTitle: session?.proposal == nil ? "Create" : "Revise",
                    isEnabled: !isFull && session?.isGenerating != true,
                    extra: AnyView(
                        Button("Write it yourself") {
                            startManual(CustomCleanupFilter(name: "", baseMode: basedOn ?? .everyday, instructions: request))
                        }
                        .buttonStyle(.link)
                        .disabled(isFull || manualDraft != nil)
                        .accessibilityLabel("Start a blank filter")
                    ),
                    onCreate: draft
                )
                PrivacyLineText(text: FilterPrivacyLine.create(session?.destination ?? CleanupProviderFactory.selectedDestination()))
            }
            if isFull {
                Text("You’ve saved \(CustomCleanupFilterStore.maximumFilters) filters, the most WorkFlow keeps. Delete one to add another.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let session {
                DraftCard(session: session, tryOut: tryOut, isEditing: $isEditingDraft) { saved in
                    onOpen(.filter(.custom(saved.id)))
                } onStartOver: {
                    watched.session = nil
                    isEditingDraft = false
                    tryOut.clear()
                }
            } else if let manualDraft {
                PageCard(title: "Write it yourself", detail: "Name it, say how it should write, then save.") {
                    FilterEditor(draft: manualDraft, defaults: defaults) { saved in
                        self.manualDraft = nil
                        if let saved { onOpen(.filter(.custom(saved.id))) }
                    }
                }
            }
        }
    }

    private func draft() {
        guard !isFull else { return }
        let current = session ?? FilterAssistantSession(target: .new, basedOn: basedOn, chatResolver: chatResolver, defaults: defaults)
        current.request = request.trimmingCharacters(in: .whitespacesAndNewlines)
        current.example = example?.text ?? ""
        watched.session = current
        manualDraft = nil
        request = ""
        current.send()
    }

    private func startManual(_ filter: CustomCleanupFilter) {
        watched.session = nil
        tryOut.clear()
        manualDraft = filter
    }
}

/// Holds New filter's draft session and passes on its changes, so the
/// page follows the draft as it arrives. @State alone would keep the
/// session without observing it.
@MainActor
final class WatchedAssistantSession: ObservableObject {
    @Published var session: FilterAssistantSession? {
        didSet { changes = session?.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() } }
    }
    private var changes: AnyCancellable?
}

/// The draft on New filter: progress while it is written, then its icon,
/// name, base and rules, a sentence to try, and Save.
private struct DraftCard: View {
    @ObservedObject var session: FilterAssistantSession
    @ObservedObject var tryOut: FilterTryOut
    @Binding var isEditing: Bool
    let onSaved: (CustomCleanupFilter) -> Void
    let onStartOver: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if session.isGenerating {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(session.proposal == nil ? "Writing the draft…" : "Revising the draft…")
                        .font(.callout)
                    Spacer(minLength: 4)
                    Button("Stop") { session.cancelGeneration() }
                        .controlSize(.small)
                }
            }
            if let message = session.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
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
                    Button(session.saveTitle) {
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
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsSurface()
    }

    private func summary(_ proposal: FilterAssistantProposal) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                FilterIconTile(symbol: session.symbol ?? FilterSymbol.symbol(for: proposal.baseMode), size: 28)
                Text(proposal.name)
                    .font(.system(size: 14, weight: .semibold))
                Text(proposal.writesDigits
                     ? "builds on \(proposal.baseMode.displayName) · digits"
                     : "builds on \(proposal.baseMode.displayName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                let rules = FilterPage.rules(in: proposal.instructions)
                ForEach(Array(rules.enumerated()), id: \.offset) { _, rule in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•").foregroundStyle(.secondary).accessibilityHidden(true)
                        Text(rule)
                            .font(.callout)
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
            customWritesDigits: proposal.writesDigits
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
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = tryOut.note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func runTry() {
        guard let trySnapshot else { return }
        tryOut.run(trySnapshot)
    }
}
