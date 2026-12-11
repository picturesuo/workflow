import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Facts

/// What the filter cards and pages count: preferences each filter learned
/// and how many dictations it wrote this week.
struct FilterFacts: Equatable {
    var learned: [LearningTarget: Int] = [:]
    var usesThisWeek = RecordingStore.FilterUseCounts()
    /// How much each filter changes what it hears, over its newest dictations.
    var changes: [RecordingStore.FilterUse: FilterChangeShare] = [:]

    func change(_ use: RecordingStore.FilterUse) -> FilterChangeShare { changes[use] ?? .empty }

    /// Every count the overview shows, read from History and preferences.
    static func load(
        store: RecordingStore,
        filters: [CustomCleanupFilter],
        now: Date = Date(),
        defaults: UserDefaults = .standard
    ) async -> FilterFacts {
        let uses = (try? await store.filterUseCounts(since: weekStart(now: now))) ?? RecordingStore.FilterUseCounts()
        var changes: [RecordingStore.FilterUse: FilterChangeShare] = [:]
        for listing in FilterListing.all(filters) {
            changes[listing.use] = (try? await store.changeShare(by: listing.use)) ?? .empty
        }
        return FilterFacts(learned: learnedCounts(in: defaults), usesThisWeek: uses, changes: changes)
    }

    static func learnedCounts(in defaults: UserDefaults = .standard) -> [LearningTarget: Int] {
        LearnedPreferenceStore.load(from: defaults)
            .reduce(into: [:]) { counts, preference in counts[preference.target, default: 0] += 1 }
    }

    func learnedCount(_ target: LearningTarget) -> Int { learned[target] ?? 0 }

    func uses(_ use: RecordingStore.FilterUse) -> Int { usesThisWeek.count(use) }

    /// The start of the seven days "this week" counts.
    static func weekStart(now: Date = Date()) -> Date {
        now.addingTimeInterval(-7 * 24 * 60 * 60)
    }
}

/// One built-in or saved filter, with what every place that lists filters
/// needs to say about it.
struct FilterListing: Identifiable, Equatable {
    let selection: CleanupFilterSelection
    let name: String
    let symbol: String
    /// "Built-in", or "Based on Homework".
    let base: String
    let summary: String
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
        base = "Built-in"
        summary = mode.summary
        autoWords = []
        learningTarget = .mode(mode)
        use = .builtIn(mode)
    }

    init(filter: CustomCleanupFilter) {
        selection = .custom(filter.id)
        name = filter.name
        symbol = FilterSymbol.symbol(for: filter)
        base = filter.writesDigits
            ? "Based on \(filter.baseMode.displayName) · digits"
            : "Based on \(filter.baseMode.displayName)"
        summary = filter.instructions
        autoWords = filter.triggers
        learningTarget = .filter(filter)
        use = .custom(id: filter.id, name: filter.name)
    }

    /// The built-ins in the sidebar's order, then the saved filters.
    static func all(_ filters: [CustomCleanupFilter]) -> [FilterListing] {
        FilterSymbol.sidebarModes.map(FilterListing.init(mode:)) + filters.map(FilterListing.init(filter:))
    }
}

// MARK: - Type or drop

/// Writing dropped onto a box, read on this Mac. Only its text is kept, and
/// only until it is sent or removed.
struct DroppedWriting: Equatable {
    let name: String
    let text: String
}

/// The box at the top of a filter page: type what to change, or drop
/// writing that shows the style, then Create with AI drafts it for review.
/// A filter's own page takes finished work in its Train card instead, so
/// its box takes only typing.
struct FilterComposer: View {
    let placeholder: String
    var dropNote = ""
    @Binding var text: String
    @Binding var example: DroppedWriting?
    var isLarge = false
    var acceptsExample = true
    var actionTitle = "Create with AI"
    var actionAccessibilityLabel: String?
    let onCreate: () -> Void

    @State private var isTargeted = false
    @State private var isChoosingFile = false
    @State private var readError: String?
    @Environment(\.colorScheme) private var colorScheme

    private var canCreate: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || example != nil
    }

    var body: some View {
        let box = VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 14, weight: FilterSymbol.weight))
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                TextField(placeholder, text: $text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .lineLimit(isLarge ? 3...6 : 1...4)
                    .onSubmit { if canCreate { onCreate() } }
                    .accessibilityLabel(placeholder)
                Button(action: onCreate) {
                    Label(actionTitle, systemImage: "sparkles")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!canCreate)
                .accessibilityLabel(actionAccessibilityLabel ?? actionTitle)
            }
            .padding(12)

            if acceptsExample {
                exampleStrip
            }
        }
        .background(ThemePalette.cardBackground(colorScheme), in: RoundedRectangle(cornerRadius: WFRadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WFRadius.card, style: .continuous)
                .strokeBorder(
                    isTargeted ? ThemePalette.ink(colorScheme).opacity(0.55) : ThemePalette.cardBorder(colorScheme),
                    style: StrokeStyle(lineWidth: isTargeted ? 2 : 1, dash: isTargeted ? [6, 4] : [])
                )
        )
        if acceptsExample {
            box
                .onDrop(of: [.fileURL, .plainText], isTargeted: $isTargeted, perform: receive)
                .fileImporter(isPresented: $isChoosingFile, allowedContentTypes: DocumentTextExtractor.supportedTypes) { result in
                    if case .success(let url) = result { Task { show(await Self.read(url)) } }
                }
        } else {
            box
        }
    }

    /// The hairline and the strip under the box naming the dropped writing.
    @ViewBuilder
    private var exampleStrip: some View {
        Rectangle()
            .fill(ThemePalette.hairline(colorScheme))
            .frame(height: 1)

        HStack(spacing: 6) {
            Image(systemName: example == nil ? "arrow.down.doc" : "doc.text")
                .font(.system(size: 12, weight: FilterSymbol.weight))
                .accessibilityHidden(true)
            if let example {
                Text("\(example.name) · \(example.text.count.formatted()) characters, used as a style example")
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Button("Remove") { self.example = nil }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove the dropped writing")
            } else {
                Text(readError ?? dropNote)
                    .foregroundStyle(readError == nil ? Color.secondary : ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("Choose File…") { isChoosingFile = true }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Choose a file of finished writing")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func receive(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty else { return false }
        Task { if let read = await Self.read(providers) { show(read) } }
        return true
    }

    private func show(_ read: ExampleRead) {
        switch read {
        case .example(let dropped):
            example = dropped
            readError = nil
        case .failure(let message):
            readError = message
        }
    }

    enum ExampleRead: Equatable {
        case example(DroppedWriting)
        case failure(String)
    }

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
    /// not refused: the read bound is the Learn page's, far above it.
    @MainActor
    static func read(_ url: URL) async -> ExampleRead {
        let limit = FilterAssistantPrompt.maximumExampleLength
        let bound = CorrectionLearningSession.maximumLoadedCharacters
        let result = await Task.detached(priority: .userInitiated) {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            return Result { try DocumentTextExtractor.text(from: url, maximumCharacters: bound) }
        }.value
        switch result {
        case .success(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return .failure("\(url.lastPathComponent) has no text to read.") }
            return .example(DroppedWriting(name: url.lastPathComponent, text: String(trimmed.prefix(limit))))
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

/// Where Create with AI sends what was typed and dropped, said beside it.
/// A filter's own page passes `takesDrops: false`: its box takes typing only.
struct CreateWithAIDisclosure: View {
    var takesDrops = true

    var body: some View {
        let destination = CleanupProviderFactory.selectedDestination()
        let sent = takesDrops ? "what you type and drop" : "what you type"
        Text(destination.isOnThisMac
             ? "Create with AI runs on this Mac with \(destination.summary). You review every draft before it is saved."
             : "Create with AI sends \(sent) to \(destination.summary) when you press it. You review every draft before it is saved.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Short changes a person often asks for, added to the box with one click.
enum FilterChangeSuggestions {
    static func suggestions(for mode: CleanupMode) -> [String] {
        switch mode {
        case .everyday: ["Keep my filler words out", "Never use em dashes", "British spelling"]
        case .technical: ["Keep code in backticks", "Use imperative sentences", "Shorter sentences"]
        case .homework: ["Use ∫ and d/dx", "Number each step", "Shorter sentences"]
        case .writing: ["Use the Oxford comma", "Never use em dashes", "Number each step"]
        }
    }
}

/// A small rounded button that adds a suggested change or word.
struct SuggestionChip: View {
    let title: String
    var systemImage = "plus"
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 9.5, weight: .semibold))
                    .accessibilityHidden(true)
                Text(title)
                    .font(.caption)
                    .lineLimit(1)
            }
            .foregroundStyle(ThemePalette.chipText(colorScheme))
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(ThemePalette.chipFill(colorScheme), in: Capsule(style: .continuous))
            .overlay(Capsule(style: .continuous).strokeBorder(ThemePalette.panelBorder(colorScheme), lineWidth: 1))
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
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

/// Two columns side by side when the page is wide enough, else stacked.
struct PageColumns<Leading: View, Trailing: View>: View {
    let isWide: Bool
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    /// Below this content width the columns stack.
    static var minimumWidth: CGFloat { 600 }

    var body: some View {
        if isWide {
            HStack(alignment: .top, spacing: WFSpace.lg) {
                VStack(alignment: .leading, spacing: WFSpace.lg) { leading }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                VStack(alignment: .leading, spacing: WFSpace.lg) { trailing }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        } else {
            VStack(alignment: .leading, spacing: WFSpace.lg) {
                leading
                trailing
            }
        }
    }
}

/// Reads the width a page lays out at, so its columns can decide.
private struct WidthReader: ViewModifier {
    @Binding var width: CGFloat

    func body(content: Content) -> some View {
        content.background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear { width = proxy.size.width }
                    .onChange(of: proxy.size.width) { _, value in width = value }
            }
        )
    }
}

extension View {
    func readingWidth(_ width: Binding<CGFloat>) -> some View {
        modifier(WidthReader(width: width))
    }
}

// MARK: - Overview

/// Every filter as a card, under the box that starts a new one.
struct FiltersOverviewPage: View {
    let writingFilter: WritingFilterPreferences
    let facts: FilterFacts
    let onOpen: (MainWindowPage) -> Void
    /// Starts a new filter from what was typed or dropped here.
    let onCreate: (String, DroppedWriting?) -> Void

    @State private var request = ""
    @State private var example: DroppedWriting?
    @State private var query = ""

    var body: some View {
        WritingPage(intro: "") {
            VStack(alignment: .leading, spacing: 6) {
                FilterComposer(
                    placeholder: "Describe a new filter, or drop writing that shows the style…",
                    dropNote: "Drop a document, an email or notes here. You review the draft before it is saved.",
                    text: $request,
                    example: $example,
                    actionAccessibilityLabel: "Start a new filter with AI"
                ) {
                    onCreate(request, example)
                }
                CreateWithAIDisclosure()
                    .padding(.horizontal, WFSpace.sm)
            }
            if FilterCollection.isLarge(writingFilter.filters) {
                TextField("Search \(writingFilter.filters.count) filters by name, phrase, or rule", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search custom filters")
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 12, alignment: .top)], alignment: .leading, spacing: 12) {
                if query.isEmpty {
                    autoCard
                }
                ForEach(listings) { listing in
                    card(listing)
                }
            }
            if !query.isEmpty, listings.isEmpty {
                Text("No filter matches “\(query)”.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("Audio never leaves this Mac; only text goes to your provider. If cleanup fails, runs out of time, or would change your meaning, WorkFlow keeps your original transcript.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var listings: [FilterListing] {
        guard !query.isEmpty else { return FilterListing.all(writingFilter.filters) }
        return FilterCollection.search(writingFilter.filters, query: query).map(FilterListing.init(filter:))
    }

    private var autoCard: some View {
        FilterCard(
            symbol: FilterSymbol.auto,
            name: WritingFilterPicker.autoTitle,
            base: writingFilter.isAuto ? "On · picks a filter from what you say" : "Off",
            summary: "Listens for each filter’s words, on this Mac. A filter you pick by hand always wins.",
            chips: [],
            isInUse: writingFilter.isAuto
        ) { onOpen(.auto) }
    }

    private func card(_ listing: FilterListing) -> some View {
        var chips: [String] = []
        if listing.isCustom {
            chips.append(listing.autoWords.count == 1 ? "1 Auto word" : "\(listing.autoWords.count) Auto words")
        }
        chips.append(FilterChangeCard.chip(facts.change(listing.use)))
        chips.append("\(facts.learnedCount(listing.learningTarget)) learned")
        chips.append("\(facts.uses(listing.use)) this week")
        return FilterCard(
            symbol: listing.symbol,
            name: listing.name,
            base: listing.base,
            summary: listing.summary,
            chips: chips,
            isInUse: !writingFilter.isAuto && writingFilter.selection == listing.selection
        ) { onOpen(.filter(listing.selection)) }
    }
}

/// One filter on the overview: its icon, name, base, what it does, and its
/// counts. Pressing it opens the filter's page.
struct FilterCard: View {
    let symbol: String
    let name: String
    let base: String
    let summary: String
    let chips: [String]
    var isInUse = false
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    FilterIconTile(symbol: symbol, size: 30)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(name)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                        Text(base)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    if isInUse {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(ThemePalette.ink(colorScheme))
                            .help("In use for new dictations")
                    }
                }
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !chips.isEmpty {
                    WrappingRow(spacing: 4) {
                        ForEach(chips, id: \.self) { chip in
                            Text(chip)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(ThemePalette.chipText(colorScheme))
                                .padding(.horizontal, 6)
                                .frame(height: 18)
                                .background(ThemePalette.chipFill(colorScheme), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 118, alignment: .topLeading)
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
        .accessibilityValue(([base] + chips + (isInUse ? ["in use"] : [])).joined(separator: ", "))
        .accessibilityHint(summary)
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - A filter's page

/// One filter's home: the box to change it, how it writes, an example,
/// the finished work it trains from, the words that make Auto pick it,
/// what it learned, and its dictations.
struct FilterPage: View {
    let selection: CleanupFilterSelection
    let writingFilter: WritingFilterPreferences
    let store: RecordingStore
    @ObservedObject var learningSession: CorrectionLearningSession
    @ObservedObject var finishedFolder: FinishedFolderSession
    @ObservedObject var training: FilterTrainingSession
    let onOpen: (MainWindowPage) -> Void
    let onOpenDictation: (UUID) -> Void
    var defaults: UserDefaults = .standard
    var chatResolver: () throws -> any CleanupChatCompleting = { try CleanupProviderFactory.makeSelectedChat() }

    @State private var request = ""
    @State private var assistant: FilterAssistantPresentation?
    @State private var isEditing = false
    @State private var pendingDeletion = false
    @State private var newWord = ""
    @State private var wordError: String?
    @State private var recent: [Recording] = []
    @State private var latestHeard: (id: UUID, heard: String)?
    @State private var change = FilterChangeShare.empty
    @State private var instructions: [CleanupInstruction] = []
    @State private var appStyleRules = 0
    @State private var width: CGFloat = 800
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
        .sheet(item: $assistant) { presentation in
            FilterAssistantSheet(session: presentation.session, voice: presentation.voice) {
                assistant = nil
            }
        }
        .task(id: TaskKey(selection: selection, name: listing?.name)) { await loadRecent() }
        .onReceive(NotificationCenter.default.publisher(for: RecordingStore.recordingsDidUpdateNotification)) { _ in
            Task { await loadRecent() }
        }
        .onAppear {
            loadInstructions()
            useInApps = UseInApp.running()
        }
        // Saved filters, learned preferences, Vocabulary and Apps rules all
        // live in preferences; any change there may change the request.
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
            VStack(alignment: .leading, spacing: 8) {
                FilterComposer(
                    placeholder: listing.isCustom
                        ? "Tell \(listing.name) what to change…"
                        : "Make a filter from \(listing.name): say what to change…",
                    text: $request,
                    example: .constant(nil),
                    acceptsExample: false,
                    actionAccessibilityLabel: listing.isCustom ? "Improve \(listing.name) with AI" : "Make a new filter from \(listing.name) with AI",
                    onCreate: openAssistant
                )
                // Create with AI saves into the filter too.
                .disabled(isEditing)
                WrappingRow {
                    ForEach(FilterChangeSuggestions.suggestions(for: baseMode), id: \.self) { suggestion in
                        SuggestionChip(title: suggestion) { append(suggestion) }
                            .accessibilityLabel("Add the change: \(suggestion)")
                    }
                }
                CreateWithAIDisclosure(takesDrops: false)
                    .padding(.horizontal, WFSpace.sm)
            }
            PageColumns(isWide: width >= PageColumns<EmptyView, EmptyView>.minimumWidth) {
                howItWrites(listing)
                FilterRequestCard(instructions: instructions, appStyleRules: appStyleRules)
                exampleCard(listing)
            } trailing: {
                FilterChangeCard(name: listing.name, change: change)
                FilterTrainingCard(target: trainingTarget(listing), session: training)
                if let filter {
                    useInCard(filter)
                        .disabled(isEditing)
                    autoWordsCard(filter)
                        .disabled(isEditing)
                }
                learnedCard
                recentCard(listing)
            }
        }
        .readingWidth($width)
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
                Text(listing.base)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: WFSpace.sm)
            if isInUse {
                Label("In use", systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Color.primary)
                    .help("New dictations use \(listing.name)")
            } else {
                Button("Use for New Dictations") { writingFilter.selectionBinding.wrappedValue = selection }
                    .help(writingFilter.isAuto ? "Picking a filter by hand turns Auto off" : "New dictations use \(listing.name)")
                    .accessibilityLabel("Use \(listing.name)")
            }
            if let filter {
                Menu {
                    Button("Edit…") { isEditing = true }
                    Divider()
                    Button("Delete Filter…", role: .destructive) { pendingDeletion = true }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More for \(filter.name)")
                .accessibilityLabel("More for \(filter.name)")
            }
        }
    }

    // MARK: Columns

    @ViewBuilder
    private func howItWrites(_ listing: FilterListing) -> some View {
        if let filter, isEditing {
            PageCard(title: "How it writes", detail: "Edit, then save. Meaning, names, values, paths and identifiers always stay intact.") {
                FilterEditor(draft: filter, defaults: defaults) { _ in isEditing = false }
            }
        } else if let filter {
            PageCard(title: "How it writes") {
                Button("Edit") { isEditing = true }
                    .controlSize(.small)
                    .accessibilityLabel("Edit \(filter.name)")
            } content: {
                Text(filter.instructions)
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if filter.writesDigits {
                    Label("Writes quantities as digits, on this Mac", systemImage: "number")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } else {
            PageCard(title: "How it writes", detail: "Built-in; it stays as it is. Type above to make a new filter based on it.") {
                Text(baseMode.description)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func exampleCard(_ listing: FilterListing) -> some View {
        let shown: (heard: String, written: String, source: String) = {
            if let latest = latestHeard, let row = recent.first(where: { $0.id == latest.id }) {
                return (latest.heard, row.transcription, "From your latest \(listing.name) dictation")
            }
            let example = baseMode.example
            return (example.spoken, example.written, listing.isCustom ? "How \(baseMode.displayName), its base, writes" : "")
        }()
        return PageCard(title: "Example", detail: shown.source.isEmpty ? nil : shown.source) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 6) {
                GridRow {
                    Text("Heard").font(.caption).foregroundStyle(.secondary)
                    Text(shown.heard).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                GridRow {
                    Text("Written").font(.caption).foregroundStyle(.secondary)
                    Text(shown.written).font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func autoWordsCard(_ filter: CustomCleanupFilter) -> some View {
        let suggestions = finishedFolder.suggestions.filter { $0.filterID == filter.id }
        return PageCard(
            title: "Auto picks it when you say",
            detail: filter.triggers.count >= FilterTriggers.minimumDistinctHits
                ? "Two of these in one dictation, with no other filter also at two."
                : "Add \(FilterTriggers.minimumDistinctHits - filter.triggers.count) more: Auto needs two of them in one dictation."
        ) {
            if isEditing {
                Text("Save or cancel the edit to change these.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            WrappingRow(spacing: 6) {
                ForEach(filter.triggers, id: \.self) { word in
                    AutoWordChip(word: word) { removeWord(word, from: filter) }
                }
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("Add", text: $newWord)
                        .textFieldStyle(.plain)
                        .font(.caption)
                        .frame(width: 110)
                        .onSubmit { addWord(to: filter) }
                        .accessibilityLabel("Add an Auto word to \(filter.name)")
                }
                .padding(.horizontal, 8)
                .frame(height: 22)
                .overlay(Capsule(style: .continuous).strokeBorder(Color.secondary.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
            }
            if let wordError {
                Text(wordError)
                    .font(.caption)
                    .foregroundStyle(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(suggestions) { suggestion in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Suggested: \(suggestion.word)")
                            .font(.callout.weight(.medium))
                        Text(FinishedFolderCard.evidence(suggestion))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    Button("Add") { finishedFolder.add(suggestion) }
                        .controlSize(.small)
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

    private func useInCard(_ filter: CustomCleanupFilter) -> some View {
        let isFull = filter.useIn.count >= FilterUseIn.maximumRules
        return PageCard(
            title: "Auto picks it in",
            detail: "Dictating into one of these uses this filter before Auto checks math or Auto words. The window title is read as you start and kept in memory; History shows only the rule."
        ) {
            if isEditing {
                Text("Save or cancel the edit to change these.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if filter.useIn.isEmpty {
                Text("No apps yet. For example, Google Chrome with HW picks it in a Google Docs window titled “Bio HW 4”.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(filter.useIn) { rule in
                UseInRuleRow(rule: rule) { removeUseIn(rule, from: filter) }
            }
            VStack(alignment: .leading, spacing: 6) {
                Picker("App", selection: $useInBundleID) {
                    Text("Choose an app").tag("")
                    ForEach(useInApps) { app in
                        Text(app.name).tag(app.bundleID)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .accessibilityLabel("App where \(filter.name) is used")
                HStack(spacing: 6) {
                    TextField("Window title has (optional)", text: $useInTitleWords)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { addUseIn(to: filter) }
                        .accessibilityLabel("Words the window title must have, optional")
                    Button("Add") { addUseIn(to: filter) }
                        .disabled(useInBundleID.isEmpty || isFull)
                        .accessibilityLabel("Add where \(filter.name) is used")
                }
            }
            .disabled(isFull)
            if isFull {
                Text("Up to \(FilterUseIn.maximumRules) places per filter.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var learnedCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            LearnedPreferencesList(target: learningTarget, session: learningSession, defaults: defaults)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsSurface()
    }

    private func recentCard(_ listing: FilterListing) -> some View {
        PageCard(title: "Recent dictations") {
            if recent.isEmpty {
                Text("None yet. Dictations \(listing.name) writes appear here.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(recent) { recording in
                Button { onOpenDictation(recording.id) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(HistoryRow.displayText(for: recording))
                            .font(.callout)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(recording.timestamp.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Shows it in History")
            }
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

    private func append(_ suggestion: String) {
        let current = request.trimmingCharacters(in: .whitespacesAndNewlines)
        request = current.isEmpty ? suggestion + "." : current + (current.hasSuffix(".") ? " " : ". ") + suggestion + "."
    }

    private func openAssistant() {
        let session: FilterAssistantSession
        if let filter {
            session = FilterAssistantSession(target: .existing(filter), chatResolver: chatResolver, defaults: defaults)
        } else {
            session = FilterAssistantSession(target: .new, basedOn: baseMode, chatResolver: chatResolver, defaults: defaults)
        }
        session.request = request.trimmingCharacters(in: .whitespacesAndNewlines)
        assistant = FilterAssistantPresentation(session: session, voice: FilterAssistantVoiceInput())
        request = ""
        session.send()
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
        let rules = TargetAppRuleStore.load().filter { !$0.cleanupInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
        if rules != appStyleRules { appStyleRules = rules }
    }

    private func loadRecent() async {
        guard let listing else { return }
        change = (try? await store.changeShare(by: listing.use)) ?? .empty
        let rows = (try? await store.recentDictations(by: listing.use, limit: 5)) ?? []
        recent = rows
        latestHeard = nil
        for row in rows {
            if let heard = try? await store.dictationSource(for: row.id)?.recognizerText, !heard.isEmpty {
                latestHeard = (row.id, heard)
                break
            }
        }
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

/// A Use in rule: its app and the title words it needs, with a remove button.
struct UseInRuleRow: View {
    let rule: FilterUseRule
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            AppIconView(bundleID: rule.bundleID, fallbackSymbol: "app", size: 18)
            VStack(alignment: .leading, spacing: 0) {
                Text(rule.appName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Text(rule.hasTitleWords ? "Window title has “\(FilterTriggers.display(rule.titleWords))”" : "Any window")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Remove")
            .accessibilityLabel("Remove \(rule.summary)")
        }
        .accessibilityElement(children: .contain)
    }
}

/// An Auto word with a button that removes it.
struct AutoWordChip: View {
    let word: String
    let onRemove: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 4) {
            Text(word)
                .font(.caption)
                .lineLimit(1)
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
            }
            .buttonStyle(.plain)
            .help("Remove “\(word)”")
            .accessibilityLabel("Remove Auto word \(word)")
        }
        .foregroundStyle(ThemePalette.chipText(colorScheme))
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .frame(height: 22)
        .background(ThemePalette.chipFill(colorScheme), in: Capsule(style: .continuous))
        .overlay(Capsule(style: .continuous).strokeBorder(ThemePalette.panelBorder(colorScheme), lineWidth: 1))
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
        PageCard(
            title: "How Auto picks a filter",
            detail: "Auto reads the words of the dictation and, for Use in rules, the app you dictate into and its window title, on this Mac. The title stays in memory; History shows only the rule that matched. Auto asks no AI. The first check that picks a filter decides."
        ) {
            VStack(alignment: .leading, spacing: WFSpace.md) {
                checkRow(.handPick, lit: lit, title: "A filter you pick by hand wins", detail: handPickDetail)
                checkRow(.useIn, lit: lit, title: "A saved filter is used where you dictate",
                         detail: "Its Use in rule names the app in front as you start, and words its window title may need. A rule with title words beats an app-only rule; two filters equally fitting go on to the next check.") {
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
        PageCard(
            title: "Try a sentence",
            detail: "Type what you might say, and where, to see which filter Auto picks and why. It runs here on this Mac; nothing is saved or sent."
        ) {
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

/// New filter: describe it or drop writing in its style, pick an icon and
/// what it builds on, let Create with AI draft it, try it, then save.
struct NewFilterPage: View {
    let writingFilter: WritingFilterPreferences
    let onOpen: (MainWindowPage) -> Void
    var defaults: UserDefaults = .standard

    @State private var request: String
    @State private var example: DroppedWriting?
    /// Nil until the person picks one: Create with AI then chooses the base.
    @State private var basedOn: CleanupMode?
    @State private var pickedSymbol: String?
    @StateObject private var watched = WatchedAssistantSession()
    @State private var manualDraft: CustomCleanupFilter?
    @StateObject private var tryOut: FilterTryOut
    @State private var width: CGFloat = 800
    private let startsDrafting: Bool
    private let chatResolver: () throws -> any CleanupChatCompleting

    init(
        writingFilter: WritingFilterPreferences,
        request: String = "",
        example: DroppedWriting? = nil,
        startsDrafting: Bool = false,
        tryOut: FilterTryOut? = nil,
        defaults: UserDefaults = .standard,
        chatResolver: @escaping () throws -> any CleanupChatCompleting = { try CleanupProviderFactory.makeSelectedChat() },
        onOpen: @escaping (MainWindowPage) -> Void
    ) {
        self.writingFilter = writingFilter
        self.chatResolver = chatResolver
        self.onOpen = onOpen
        self.defaults = defaults
        self.startsDrafting = startsDrafting
        _request = State(initialValue: request)
        _example = State(initialValue: example)
        _tryOut = StateObject(wrappedValue: tryOut ?? FilterTryOut(defaults: defaults))
    }

    private var session: FilterAssistantSession? { watched.session }

    /// The base shown: the draft's once there is one, else the person's pick.
    private var shownBase: CleanupMode? { session?.proposal?.baseMode ?? basedOn }

    private var isFull: Bool { writingFilter.filters.count >= CustomCleanupFilterStore.maximumFilters }

    /// The icon shown: the one picked, the draft's, or one the words suggest.
    private var shownSymbol: String {
        if let pickedSymbol { return pickedSymbol }
        if let symbol = session?.symbol { return symbol }
        return FilterSymbol.suggested(name: "", instructions: request, baseMode: basedOn ?? .everyday)
    }

    var body: some View {
        WritingPage(intro: "") {
            VStack(alignment: .leading, spacing: 6) {
                FilterComposer(
                    placeholder: session?.proposal == nil
                        ? "Describe how it should write. For example: “Lab notebook entries in past tense, SI units, one line per step.”"
                        : "What should change in the draft?",
                    dropNote: "Or drop writing that shows the style: a document, an email, your notes.",
                    text: $request,
                    example: $example,
                    isLarge: true,
                    actionTitle: session?.proposal == nil ? "Create with AI" : "Revise with AI",
                    actionAccessibilityLabel: session?.proposal == nil ? "Create a filter with AI" : "Revise the draft with AI",
                    onCreate: draft
                )
                CreateWithAIDisclosure()
                    .padding(.horizontal, WFSpace.sm)
            }
            if isFull {
                Text("You’ve saved \(CustomCleanupFilterStore.maximumFilters) filters, the most WorkFlow keeps. Delete one to add another.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let session {
                draftReview(session)
            } else if let manualDraft {
                PageCard(title: manualDraft.name.isEmpty ? "Blank filter" : manualDraft.name, detail: "Name it, say what to change, then save.") {
                    FilterEditor(draft: manualDraft, defaults: defaults) { saved in
                        self.manualDraft = nil
                        if let saved { onOpen(.filter(.custom(saved.id))) }
                    }
                }
            }
            // An open editor has its own icon menu and Based on picker; the
            // page's would show a pick the editor never saves.
            if manualDraft == nil {
                PageColumns(isWide: width >= PageColumns<EmptyView, EmptyView>.minimumWidth) {
                    PageCard(title: "Icon", detail: "Create with AI suggests one; pick any.") {
                        FilterIconGrid(selection: shownSymbol) { symbol in
                            pickedSymbol = symbol
                            session?.pickSymbol(symbol)
                        }
                    }
                } trailing: {
                    PageCard(title: "Builds on", detail: "Its length and safety rules still apply. Create with AI picks one unless you do.") {
                        Picker("Builds on", selection: Binding(get: { shownBase }, set: { basedOn = $0 })) {
                            ForEach(CleanupMode.allCases) { mode in
                                Text(mode.displayName).tag(Optional(mode))
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .disabled(session != nil)
                    }
                }
            }
            tryItCard
            HStack(spacing: WFSpace.sm) {
                Button("Start Blank") { startManual(CustomCleanupFilter(name: "", baseMode: basedOn ?? .everyday, instructions: "")) }
                    .disabled(isFull || manualDraft != nil)
                    .accessibilityLabel("Start a blank filter")
                Spacer(minLength: WFSpace.sm)
                Text("Start from:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(CustomCleanupFilterStore.examples, id: \.name) { example in
                    SuggestionChip(title: example.name, systemImage: FilterSymbol.symbol(for: example.baseMode)) {
                        startManual(CustomCleanupFilter(
                            name: example.name, baseMode: example.baseMode,
                            instructions: example.instructions, writesDigits: example.writesDigits
                        ))
                    }
                    .disabled(isFull || manualDraft != nil)
                    .accessibilityLabel("Start from \(example.name)")
                }
            }
        }
        .readingWidth($width)
        .onAppear { if startsDrafting { draft() } }
    }

    private func draftReview(_ session: FilterAssistantSession) -> some View {
        DraftReviewCard(session: session) { saved in
            onOpen(.filter(.custom(saved.id)))
        } onStartOver: {
            watched.session = nil
            tryOut.clear()
        }
    }

    private var tryItCard: some View {
        PageCard(title: "Try it before saving", detail: "Runs one sentence through the draft. Only that sentence goes to your provider; nothing is saved or added to History.") {
            HStack(spacing: WFSpace.sm) {
                TextField("Type a sentence the way you’d say it…", text: $tryOut.sentence)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(runTry)
                    // Try runs only the AI's draft, never the open editor's.
                    .disabled(manualDraft != nil)
                    .accessibilityLabel("Sentence to try")
                if tryOut.isRunning {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Try", action: runTry)
                        .disabled(trySnapshot == nil || tryOut.sentence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityLabel("Try the draft")
                }
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
                GridRow {
                    Text("Written").font(.caption).foregroundStyle(.secondary)
                    Text(tryOut.result ?? (trySnapshot == nil
                         ? "Appears here once Create with AI drafts the filter."
                         : "Appears here after Try."))
                        .font(.callout)
                        .foregroundStyle(tryOut.result == nil ? Color.secondary : Color.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let note = tryOut.note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The filter a try runs: the AI's draft as edited, while one is open.
    private var trySnapshot: CleanupFilterSnapshot? {
        guard let proposal = session?.proposal,
              !proposal.name.trimmingCharacters(in: .whitespaces).isEmpty,
              !proposal.instructions.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return CleanupFilterSnapshot(
            mode: proposal.baseMode,
            customName: proposal.name,
            customInstructions: proposal.instructions,
            customWritesDigits: proposal.writesDigits
        )
    }

    private func runTry() {
        guard let trySnapshot else { return }
        tryOut.run(trySnapshot)
    }

    private func draft() {
        guard !isFull else { return }
        let current = session ?? FilterAssistantSession(target: .new, basedOn: basedOn, chatResolver: chatResolver, defaults: defaults)
        if let pickedSymbol { current.pickSymbol(pickedSymbol) }
        current.request = request.trimmingCharacters(in: .whitespacesAndNewlines)
        current.example = example?.text ?? ""
        watched.session = current
        manualDraft = nil
        request = ""
        current.send()
    }

    private func startManual(_ filter: CustomCleanupFilter) {
        var filter = filter
        filter.symbol = pickedSymbol
        watched.session = nil
        tryOut.clear()
        manualDraft = filter
    }
}

/// Holds New filter's draft session and passes on its changes, so the
/// page's icon, Try and title follow the draft as it arrives. @State alone
/// would keep the session without observing it.
@MainActor
final class WatchedAssistantSession: ObservableObject {
    @Published var session: FilterAssistantSession? {
        didSet { changes = session?.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() } }
    }
    private var changes: AnyCancellable?
}

/// The AI's draft on the New filter page: what it said, the draft to edit,
/// and Save.
private struct DraftReviewCard: View {
    @ObservedObject var session: FilterAssistantSession
    let onSaved: (CustomCleanupFilter) -> Void
    let onStartOver: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        PageCard(title: "Review the draft") {
            if session.isGenerating {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Drafting…").font(.caption).foregroundStyle(.secondary)
                    Button("Stop") { session.cancelGeneration() }
                        .controlSize(.small)
                }
            }
        } content: {
            if let reply = session.entries.last(where: { $0.role == .assistant }) {
                Label(reply.text, systemImage: "sparkles")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let message = session.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if session.proposal != nil {
                FilterProposalEditor(session: session)
            }
            HStack {
                Button("Start Over", action: onStartOver)
                    .disabled(session.isGenerating)
                Spacer()
                Button(session.saveTitle) {
                    if let saved = session.save() { onSaved(saved) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(session.proposal == nil || session.isGenerating)
            }
        }
    }
}
