import SwiftUI
import UniformTypeIdentifiers

struct LearnPage: View {
    @ObservedObject var finishedFolder: FinishedFolderSession
    @ObservedObject var training: FilterTrainingSession
    @ObservedObject var learnedFixes: LearnedFixes
    var onOpen: (MainWindowPage) -> Void = { _ in }
    var defaults: UserDefaults = .standard
    var chooseDocument: (@escaping (URL?) -> Void) -> Void = FilePicker.chooseDocument

    @AppStorage private var learningEnabled: Bool
    @AppStorage private var learnsFromKeptText: Bool
    @State private var pasted = ""
    @State private var file: DroppedWriting?
    @State private var readingName: String?
    @State private var readError: String?
    @State private var isDropTargeted = false
    @State private var result: String?
    @State private var learningName: String?
    @State private var staleDestination = false
    @State private var teaches: CleanupFilterSelection
    @State private var showsFolder: Bool
    @Environment(\.colorScheme) private var colorScheme

    @MainActor
    init(
        finishedFolder: FinishedFolderSession,
        training: FilterTrainingSession,
        teaches: CleanupFilterSelection? = nil,
        pasted: String = "",
        file: DroppedWriting? = nil,
        onOpen: @escaping (MainWindowPage) -> Void = { _ in },
        defaults: UserDefaults = .standard,
        learnedFixes: LearnedFixes? = nil
    ) {
        self.finishedFolder = finishedFolder
        self.training = training
        self.learnedFixes = learnedFixes ?? .shared
        _learnsFromKeptText = AppStorage(wrappedValue: false, AppPreferences.keepsRetypedTextKey, store: defaults)
        self.onOpen = onOpen
        self.defaults = defaults
        _learningEnabled = AppStorage(wrappedValue: true, LearnedPreferenceStore.enabledKey, store: defaults)
        _teaches = State(initialValue: teaches ?? CustomCleanupFilterStore.currentSelection(in: defaults))
        _pasted = State(initialValue: pasted)
        _file = State(initialValue: file)
        // Files waiting in the watched folder open the folded part, so they are seen.
        _showsFolder = State(initialValue: finishedFolder.badgeCount > 0)
    }

    private var filters: [CustomCleanupFilter] { CustomCleanupFilterStore.load(from: defaults) }

    private var listings: [FilterListing] { FilterListing.all(filters) }

    /// The picked filter, or Everyday when a picked saved filter was deleted.
    private var listing: FilterListing {
        listings.first { $0.selection == teaches } ?? FilterListing(mode: .everyday)
    }

    private var target: FilterTrainingTarget {
        let listing = listing
        let written: String? = if case .custom(let id) = listing.selection {
            filters.first { $0.id == id }?.instructions
        } else {
            nil
        }
        return FilterTrainingTarget(learning: listing.learningTarget, name: listing.name, written: written)
    }

    private var pastedText: String { pasted.trimmingCharacters(in: .whitespacesAndNewlines) }

    // The consent question describes a snapshot. Keep its input and target
    // fixed until the person answers, including for files dropped on a row.
    private var canEdit: Bool {
        learningEnabled && !training.isBusy && training.ask == nil && readingName == nil
    }

    var body: some View {
        WritingPage(intro: "") {
            LearnedFixesCard(fixes: learnedFixes, isOn: learnsFromKeptText, openSettings: { onOpen(.settings) })
            HStack {
                Text("Finished writing")
                    .font(WFType.title)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Toggle("Learning", isOn: $learningEnabled)
                    .toggleStyle(.switch)
                    .fixedSize()
                    .help("Off stops learning and stops using the rules and preferences learned; Auto still uses what it learned, listed on each filter's page; nothing is deleted")
                    .accessibilityLabel("Learn from finished writing")
            }
            dropCard
                .onChange(of: training.ask == nil) { _, ended in
                    if ended { staleDestination = false }
                }
                .onChange(of: training.revision) { _, _ in clearIfLearned() }
                .onChange(of: teaches) { _, _ in result = nil }
                .onChange(of: pasted) { _, text in
                    if !text.isEmpty { result = nil }
                    readError = nil
                }
            suggestionsCard
            DisclosureGroup(isExpanded: $showsFolder) {
                FinishedFolderCard(session: finishedFolder)
                    .padding(14)
                    .settingsSurface()
                    .padding(.top, 8)
            } label: {
                HStack {
                    Text("Watched folder").font(.title3.weight(.medium))
                    if finishedFolder.badgeCount > 0 {
                        CountBadge(count: finishedFolder.badgeCount)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Watched folder")
                .accessibilityValue(FinishedFolderCard.waitingDescription(finishedFolder.badgeCount))
            }
            .onChange(of: finishedFolder.badgeCount) { previous, count in
                if previous == 0 && count > 0 { showsFolder = true }
            }
        }
    }

    private var dropCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !learningEnabled {
                Text("Learning is off. Saved rules and preferences stay here but aren’t used.")
                    .foregroundStyle(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let ask = training.ask, learningName == nil {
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
            } else if let file {
                fileRow(file)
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
                        .disabled(!canEdit || (file == nil && pastedText.isEmpty))
                        .keyboardShortcut(.return, modifiers: .command)
                        .accessibilityLabel("Suggest rules for \(listing.name)")
                }
                .controlSize(.large)
                privacyRow
                if let result {
                    Text(result).foregroundStyle(.secondary)
                }
            }
            ForEach(Array((training.notices[target.key] ?? []).enumerated()), id: \.offset) { _, notice in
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
                onFileDrop: { urls in if let url = urls.first { read(url) } }
            )
            .frame(minHeight: 110, maxHeight: 220)
            .padding(6)
            .overlay(alignment: .topLeading) {
                if pasted.isEmpty {
                    Text("Paste text or drop a file")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 10)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay(dropOutline)
            Button("Choose file…", action: chooseFile)
                .buttonStyle(.link)
                .font(.title3)
                .disabled(!canEdit)
                .help("PDF, Word, RTF, OpenDocument, Markdown or plain text")
                .accessibilityLabel("Choose a file of finished writing")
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
                Text("· \(Self.wordCount(file.text))")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            Spacer(minLength: 4)
            Button("Remove") { self.file = nil }
                .buttonStyle(.link)
                .disabled(training.isBusy || training.ask != nil)
                .accessibilityLabel("Remove \(file.name)")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(dropOutline)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            guard canEdit, let provider = providers.first else { return false }
            Task { if let url = await provider.loadedURL() { read(url) } }
            return true
        }
    }

    /// "2,410 words"
    static func wordCount(_ text: String) -> String {
        let count = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
        return count == 1 ? "1 word" : "\(count.formatted()) words"
    }

    private func chooseFile() {
        chooseDocument { url in
            guard let url else { return }
            read(url)
        }
    }

    /// Reads the file on this Mac off the main thread, so the page keeps
    /// answering; a long file is cut to what Learn uses, never refused.
    private func read(_ url: URL) {
        guard canEdit else { return }
        result = nil
        readingName = url.lastPathComponent
        readError = nil
        Task {
            let result = await Self.read(url)
            readingName = nil
            switch result {
            case .example(let writing):
                file = writing
            case .failure(let message):
                readError = message
            }
        }
    }

    @MainActor
    static func read(_ url: URL) async -> ExampleRead {
        let limit = CorrectionAligner.maximumDocumentLength
        let result = await Task.detached(priority: .userInitiated) {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            return Result { try DocumentTextExtractor.leadingText(from: url, characters: limit) }
        }.value
        switch result {
        case .success(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return .failure("\(url.lastPathComponent) has no text to learn from.") }
            return .example(DroppedWriting(name: url.lastPathComponent, text: trimmed))
        case .failure(let error):
            if case .noText(let name) = error as? DocumentTextExtractor.ExtractionError {
                return .failure("\(name) has no text to learn from. Paste text or choose another file.")
            }
            return .failure((error as? LocalizedError)?.errorDescription ?? "That file could not be read.")
        }
    }

    private func learn() {
        let work: FinishedWork
        if let file {
            work = FinishedWork(name: file.name, content: .text(file.text))
        } else {
            let name = Self.pastedName(at: Date(), taken: Set(training.files(for: target).map(\.name)))
            work = FinishedWork(name: name, content: .text(pastedText))
        }
        result = nil
        readError = nil
        learningName = LearnedPreference.sourceFileName(work.name)
        training.importWork([work], into: target)
    }

    /// Clears the box once its writing is kept, so a Cancel or a failure
    /// leaves it there to try again.
    private func clearIfLearned() {
        guard let name = learningName, let learned = training.files(for: target).first(where: { $0.name == name }) else { return }
        if learned.partsSent == 0 {
            let count = learned.matchedDictations
            result = count == 0 ? "No matching dictations." : "Matched \(count) \(count == 1 ? "dictation" : "dictations")."
        } else if learned.proposedRules.isEmpty {
            result = "No new rules suggested."
        }
        learningName = nil
        file = nil
        pasted = ""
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

    private func answer(_ choice: FilterTrainingSession.Answer, for ask: FilterTrainingSession.Ask) {
        guard training.ask == ask, training.isLearningEnabled else { return }
        // Settings can change behind this question without invalidating the view.
        guard training.destination == ask.destination else {
            staleDestination = true
            return
        }
        training.answer(choice)
    }

    private func askPanel(_ ask: FilterTrainingSession.Ask) -> some View {
        let provider = ask.destination.summary
        let limit = (FilterTrainingPrompt.partLength * FilterTrainingPrompt.maximumParts).formatted()
        let scope = ask.destination.server == nil ? "provider" : "server"
        let changed = staleDestination || training.destination != ask.destination
        return VStack(alignment: .leading, spacing: 10) {
            Text("Send to \(provider) for \(ask.target.name)?")
                .font(.title3.weight(.semibold))
            if changed {
                Text("The provider or model changed. Cancel and try again.")
                    .foregroundStyle(ThemePalette.caution(colorScheme))
            } else {
                Text("Both options send matched edits with nearby words. **Send** also includes current rules and up to the first \(limit) characters per document.")
                Text("WorkFlow remembers **Send** for this \(scope).")
            }
            WrappingRow(spacing: 8) {
                Button("Send") { answer(.send, for: ask) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!learningEnabled || changed)
                    .accessibilityLabel("Send this writing to \(provider) and suggest rules")
                Button("Match only") { answer(.matchOnly, for: ask) }
                    .disabled(!learningEnabled || changed)
                    .accessibilityHint("Send only matched edits with nearby words to \(provider)")
                Button("Cancel") {
                    learningName = nil
                    training.answer(.cancel)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func activityRow(_ activity: FilterTrainingSession.Activity) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("\(activity.step) · \(activity.targetName)")
                .font(.body)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button("Cancel") {
                learningName = nil
                training.cancel()
            }
            .accessibilityLabel("Stop learning for \(activity.targetName)")
        }
        .accessibilityElement(children: .contain)
    }

    private var privacyRow: some View {
        let destination = training.destination
        let remembered = !destination.isOnThisMac && training.sendsWithoutAsking(to: destination)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(FilterPrivacyLine.learn(destination))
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

    /// The picked filter's suggestions, newest writing first, for Keep or
    /// Skip. A kept rule moves to the filter's Rules.
    @ViewBuilder
    private var suggestionsCard: some View {
        let files = training.files(for: target).filter { !$0.proposedRules.isEmpty }
        if !files.isEmpty {
            PageCard(title: "Suggested for \(listing.name)") {
                Button("Open filter") { onOpen(.filter(listing.selection)) }
                    .buttonStyle(.link)
                    .font(.body)
                    .accessibilityLabel("Open \(listing.name)’s page to see its rules")
            } content: {
                ForEach(files) { file in
                    ForEach(file.proposedRules) { rule in
                        suggestionRow(rule)
                    }
                }
            }
        }
    }

    private func suggestionRow(_ rule: TrainedRule) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(rule.text)
                .font(.title3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Keep") {
                training.approve(rule, in: target)
                result = training.notices[target.key] == nil ? "Kept for \(listing.name)." : nil
            }
            .buttonStyle(.borderedProminent)
            .accessibilityLabel("Keep rule: \(rule.text)")
            Button("Skip") {
                training.removeRule(rule)
                result = "Suggestion skipped."
            }
            .accessibilityLabel("Skip rule: \(rule.text)")
        }
    }
}
