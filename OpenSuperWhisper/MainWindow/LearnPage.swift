import SwiftUI
import UniformTypeIdentifiers

struct LearnPage: View {
    @ObservedObject var training: FilterTrainingSession
    @ObservedObject var learnedFixes: LearnedFixes
    var onOpen: (MainWindowPage) -> Void = { _ in }
    var defaults: UserDefaults = .standard
    var chooseDocuments: (@escaping ([URL]) -> Void) -> Void = FilePicker.chooseDocuments

    /// Opens the sheet where the person's own AI proposes filters and rules.
    var makeAISetup: (UserDefaults) -> AISetupSession = { AISetupSession(defaults: $0) }

    @AppStorage private var learnsFromKeptText: Bool
    @State private var showsAISetup = false
    @State private var pasted = ""
    @State private var files: [DroppedWriting] = []
    @State private var readingName: String?
    @State private var readError: String?
    @State private var isDropTargeted = false
    @State private var result: String?
    /// The box holds what the session is asking about or learning from.
    @State private var isLearning = false
    /// Whether any document of this run suggested something new.
    @State private var foundRules = false
    @State private var teaches: CleanupFilterSelection
    @Environment(\.colorScheme) private var colorScheme

    @MainActor
    init(
        training: FilterTrainingSession,
        teaches: CleanupFilterSelection? = nil,
        pasted: String = "",
        files: [DroppedWriting] = [],
        onOpen: @escaping (MainWindowPage) -> Void = { _ in },
        defaults: UserDefaults = .standard,
        learnedFixes: LearnedFixes? = nil
    ) {
        self.training = training
        self.learnedFixes = learnedFixes ?? .shared
        _learnsFromKeptText = AppStorage(wrappedValue: false, AppPreferences.keepsRetypedTextKey, store: defaults)
        self.onOpen = onOpen
        self.defaults = defaults
        _teaches = State(initialValue: teaches ?? CustomCleanupFilterStore.currentSelection(in: defaults))
        _pasted = State(initialValue: pasted)
        _files = State(initialValue: files)
    }

    private var filters: [CustomCleanupFilter] { CustomCleanupFilterStore.load(from: defaults) }

    private var listings: [FilterListing] { FilterListing.all(filters) }

    /// The picked filter, or Everyday when a picked saved filter was deleted.
    private var listing: FilterListing {
        listings.first { $0.selection == teaches } ?? FilterListing(mode: .everyday)
    }

    private var target: LearningTarget { listing.learningTarget }

    private var pastedText: String { pasted.trimmingCharacters(in: .whitespacesAndNewlines) }

    // The consent question describes a snapshot. Keep its input and target
    // fixed until the person answers, including for files dropped on a row.
    private var canEdit: Bool {
        !training.isBusy && training.ask == nil && readingName == nil
    }

    var body: some View {
        WritingPage(intro: "") {
            aiSetupCard
            LearnedFixesCard(fixes: learnedFixes, isOn: learnsFromKeptText, openSettings: { onOpen(.settings) })
            Text("Finished writing")
                .font(WFType.title)
                .accessibilityAddTraits(.isHeader)
            dropCard
                .onChange(of: training.taught) { _, taught in clear(taught) }
                .onChange(of: training.isBusy || training.ask != nil) { _, goesOn in
                    if goesOn { foundRules = false } else { isLearning = false }
                }
                .onChange(of: teaches) { _, _ in result = nil }
                .onChange(of: pasted) { _, text in
                    if !text.isEmpty { result = nil }
                    readError = nil
                }
            suggestionsCard
        }
    }

    private var aiSetupCard: some View {
        PageCard(title: "Use your own AI") {
            HStack(alignment: .firstTextBaseline, spacing: WFSpace.md) {
                Text("ChatGPT, Claude or any other AI can suggest filters and rules from what you changed.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Set up with your AI") { showsAISetup = true }
                    .fixedSize()
            }
        }
        .sheet(isPresented: $showsAISetup) {
            AISetupSheet(session: makeAISetup(defaults))
        }
    }

    private var dropCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let ask = training.ask, !isLearning {
                // The shared session can be waiting for a previous page’s files.
                ForEach(Array(ask.works.enumerated()), id: \.offset) { _, work in
                    Text(work.name).font(.body.weight(.medium))
                }
            } else if let readingName {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Reading \(readingName)…")
                        .font(.body)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, minHeight: 110, alignment: .center)
                .overlay(dropOutline)
                .accessibilityElement(children: .combine)
            } else if !files.isEmpty {
                ForEach(files, id: \.name, content: fileRow)
            } else {
                pasteArea
            }
            if let readError {
                Text(readError)
                    .font(.body)
                    .foregroundStyle(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let ask = training.ask {
                askPanel(ask)
            } else if let activity = training.activity {
                activityRow(activity)
            } else {
                HStack(spacing: 8) {
                    Text("For").foregroundStyle(.secondary).accessibilityHidden(true)
                    Picker("Filter to teach", selection: $teaches) {
                        ForEach(listings) { listing in
                            Text(listing.name).tag(listing.selection)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .help(listing.name)
                    Spacer(minLength: 4)
                    Button("Suggest rules", action: learn)
                        .buttonStyle(.borderedProminent)
                        .fixedSize()
                        .disabled(!canEdit || (files.isEmpty && pastedText.isEmpty))
                        .keyboardShortcut(.return, modifiers: .command)
                        .accessibilityLabel("Suggest rules for \(listing.name)")
                }
                .controlSize(.large)
                privacyRow
                if let result {
                    Text(result).foregroundStyle(.secondary)
                }
            }
            ForEach(Array((training.notices[target.storageKey] ?? []).enumerated()), id: \.offset) { _, notice in
                Text(notice)
                    .font(.body)
                    .foregroundStyle(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsSurface()
    }

    private var dropOutline: some View {
        RoundedRectangle(cornerRadius: WFRadius.panel, style: .continuous)
            .strokeBorder(
                Color.secondary.opacity(isDropTargeted ? 0.7 : 0.35),
                style: StrokeStyle(lineWidth: isDropTargeted ? 2 : 1, dash: [5, 3])
            )
    }

    private var pasteArea: some View {
        VStack(alignment: .leading, spacing: 6) {
            DocumentDropEditor(
                label: "Finished writing",
                text: $pasted,
                isEditable: canEdit,
                isDropTargeted: $isDropTargeted,
                onFileDrop: read
            )
            .frame(minHeight: 110, maxHeight: 220)
            .padding(6)
            .overlay(alignment: .topLeading) {
                if pasted.isEmpty {
                    Text("Paste text or drop files")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 10)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay(dropOutline)
            HStack {
                Button("Choose files…", action: chooseFiles)
                    .buttonStyle(.link)
                    .font(.title3)
                    .disabled(!canEdit)
                    .help("PDF, Word, RTF, OpenDocument, Markdown or plain text")
                    .accessibilityLabel("Choose files of finished writing")
                if Self.isCut(pastedText) {
                    Spacer(minLength: 4)
                    Text("Uses the \(Self.cutNote)")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func fileRow(_ file: DroppedWriting) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.text")
                .font(.system(size: 13, weight: FilterSymbol.weight))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            HStack(spacing: 4) {
                Text(file.name)
                    .font(.title3.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("· \(Self.isCut(file.text) ? Self.cutNote : Self.wordCount(file.text))")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            Spacer(minLength: 4)
            Button("Remove") { files.removeAll { $0.name == file.name } }
                .buttonStyle(.link)
                .disabled(training.isBusy || training.ask != nil)
                .accessibilityLabel("Remove \(file.name)")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(dropOutline)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            guard canEdit, !providers.isEmpty else { return false }
            Task {
                var urls: [URL] = []
                for provider in providers {
                    if let url = await provider.loadedURL() { urls.append(url) }
                }
                read(urls)
            }
            return true
        }
    }

    /// Whether only the start of this writing is taught from.
    private static func isCut(_ text: String) -> Bool {
        !text.dropFirst(FilterTrainingPrompt.maximumCharacters).isEmpty
    }

    private static let cutNote = "first \(FilterTrainingPrompt.maximumCharacters.formatted()) characters"

    /// "2,410 words"
    static func wordCount(_ text: String) -> String {
        let count = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
        return count == 1 ? "1 word" : "\(count.formatted()) words"
    }

    private func chooseFiles() {
        chooseDocuments { read($0) }
    }

    /// Reads the files on this Mac off the main thread, so the page keeps
    /// answering.
    private func read(_ urls: [URL]) {
        guard canEdit, !urls.isEmpty else { return }
        result = nil
        readError = nil
        Task {
            var problems: [String] = []
            for url in urls {
                readingName = url.lastPathComponent
                switch await Self.read(url) {
                case .example(let writing):
                    files.removeAll { $0.name == writing.name }
                    files.append(writing)
                case .failure(let message):
                    problems.append(message)
                }
            }
            readingName = nil
            readError = problems.isEmpty ? nil : problems.joined(separator: " ")
        }
    }

    @MainActor
    static func read(_ url: URL) async -> ExampleRead {
        switch await FilterTrainingSession.read(url) {
        case .success(let text):
            return .example(DroppedWriting(name: url.lastPathComponent, text: text))
        case .failure(let error):
            if case .noText(let name) = error as? DocumentTextExtractor.ExtractionError {
                return .failure("\(name) has no text to learn from. Paste text or choose another file.")
            }
            return .failure((error as? LocalizedError)?.errorDescription ?? "That file could not be read.")
        }
    }

    private func learn() {
        var works = files.map { FinishedWork(name: $0.name, content: .text($0.text)) }
        if works.isEmpty {
            let taken = AutoLearnedStore.shared.sources(for: target.autoLabel).compactMap(\.name)
            works = [FinishedWork(name: Self.pastedName(at: Date(), taken: Set(taken)), content: .text(pastedText))]
        }
        result = nil
        readError = nil
        isLearning = true
        training.teach(target, from: works)
    }

    /// Says when nothing new came back, and clears writing of this page once
    /// it was learned from, so a Cancel or a failure leaves it there to try again.
    private func clear(_ taught: FilterTrainingSession.Taught?) {
        guard let taught else { return }
        foundRules = foundRules || taught.suggestions > 0
        result = foundRules ? nil : "No new rules suggested for \(taught.target.displayName)."
        guard isLearning else { return }
        if files.isEmpty { pasted = "" } else { files.removeAll { $0.name == taught.workName } }
    }

    /// The name pasted text is listed under: its time, numbered when the
    /// filter already has a paste from that minute.
    static func pastedName(at date: Date, taken: Set<String>) -> String {
        let base = "Pasted text, " + date.formatted(date: .abbreviated, time: .shortened)
        guard taken.contains(base) else { return base }
        var number = 2
        while taken.contains("\(base) (\(number))") { number += 1 }
        return "\(base) (\(number))"
    }

    // MARK: Asking, progress and what leaves the Mac

    private func askPanel(_ ask: FilterTrainingSession.Ask) -> some View {
        let provider = ask.destination.summary
        let scope = ask.destination.server == nil ? "provider" : "server"
        return VStack(alignment: .leading, spacing: 10) {
            Text("Send to \(provider) for \(ask.target.displayName)?")
                .font(.title3.weight(.semibold))
            Text("It gets this filter’s rules and up to the first \(FilterTrainingPrompt.maximumCharacters.formatted()) characters of each document. WorkFlow remembers **Send** for this \(scope).")
            WrappingRow(spacing: 8) {
                Button("Send") { training.answer(.send) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel("Send this writing to \(provider) and suggest rules")
                Button("Cancel") { training.answer(.cancel) }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func activityRow(_ activity: FilterTrainingSession.Activity) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("\(activity.step) · \(activity.target.displayName)")
                .font(.body)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button("Cancel") { training.cancel() }
            .accessibilityLabel("Stop learning for \(activity.target.displayName)")
        }
        .accessibilityElement(children: .contain)
    }

    private var privacyRow: some View {
        let destination = training.destination
        let remembered = !destination.isOnThisMac && training.sendsWithoutAsking(to: destination)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(FilterPrivacyLine.teach(destination, sendsWithoutAsking: remembered))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if remembered {
                Button("Ask Before Sending") { training.askBeforeSending() }
                    .buttonStyle(.borderless)
                    .tint(ThemePalette.actionTint)
                    .fixedSize()
                    .help("Ask again before finished writing goes to \(destination.summary)")
                    .accessibilityLabel("Ask before sending finished writing to \(destination.summary)")
            }
        }
    }

    // MARK: Suggested rules

    /// The picked filter's suggestions, for Keep or Skip. A kept rule moves
    /// to the filter's list.
    @ViewBuilder
    private var suggestionsCard: some View {
        let rules = FilterRules.suggestions(for: target, in: defaults)
        if !rules.isEmpty {
            PageCard(title: "Suggested for \(listing.name)") {
                Button("Open filter") { onOpen(.filter(listing.selection)) }
                    .buttonStyle(.link)
                    .font(.body)
                    .accessibilityLabel("Open \(listing.name)’s page to see its rules")
            } content: {
                ForEach(rules, id: \.self, content: suggestionRow)
            }
        }
    }

    private func suggestionRow(_ rule: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(rule)
                .font(.title3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Keep") {
                training.objectWillChange.send()
                do {
                    try FilterRules.keep(rule, for: target, in: defaults)
                    readError = nil
                    result = "Kept for \(listing.name)."
                    NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
                } catch {
                    readError = error.localizedDescription
                }
            }
            .buttonStyle(.borderedProminent)
            .accessibilityLabel("Keep rule: \(rule)")
            Button("Skip") {
                training.objectWillChange.send()
                FilterRules.skip(rule, for: target, in: defaults)
                result = "Suggestion skipped."
            }
            .accessibilityLabel("Skip rule: \(rule)")
        }
    }
}
