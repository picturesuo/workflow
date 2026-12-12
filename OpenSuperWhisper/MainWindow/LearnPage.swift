import SwiftUI
import UniformTypeIdentifiers

/// Learn: one place to drop or paste writing you finished, pick the filter
/// it teaches, and press Learn. The rules it suggests come back here for
/// Keep or Skip; watching a folder sits folded below.
struct LearnPage: View {
    @ObservedObject var finishedFolder: FinishedFolderSession
    @ObservedObject var training: FilterTrainingSession
    var onOpen: (MainWindowPage) -> Void = { _ in }
    var defaults: UserDefaults = .standard

    @AppStorage private var learningEnabled: Bool
    @State private var pasted = ""
    @State private var file: DroppedWriting?
    @State private var readingName: String?
    @State private var readError: String?
    @State private var isDropTargeted = false
    /// The name the writing handed to Learn is kept under, until it is.
    @State private var learningName: String?
    @State private var teaches: CleanupFilterSelection
    @State private var showsFolder: Bool
    @Environment(\.colorScheme) private var colorScheme

    static let intro = "Give WorkFlow writing you finished. It suggests rules; you keep the ones you like."

    @MainActor
    init(
        finishedFolder: FinishedFolderSession,
        training: FilterTrainingSession,
        teaches: CleanupFilterSelection? = nil,
        pasted: String = "",
        file: DroppedWriting? = nil,
        onOpen: @escaping (MainWindowPage) -> Void = { _ in },
        defaults: UserDefaults = .standard
    ) {
        self.finishedFolder = finishedFolder
        self.training = training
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

    private var canLearn: Bool {
        learningEnabled && !training.isBusy && training.ask == nil && readingName == nil
            && (file != nil || !pastedText.isEmpty)
    }

    var body: some View {
        WritingPage(intro: "") {
            HStack(alignment: .firstTextBaseline, spacing: WFSpace.sm) {
                Text(Self.intro)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Toggle("Learning", isOn: $learningEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .fixedSize()
                    .help("Off stops learning and stops using what was learned; nothing is deleted")
                    .accessibilityLabel("Learn from finished writing")
            }
            dropCard
                .onChange(of: training.revision) { _, _ in clearIfLearned() }
            suggestionsCard
            DisclosureGroup(isExpanded: $showsFolder) {
                FinishedFolderCard(session: finishedFolder)
                    .padding(16)
                    .settingsSurface()
                    .padding(.top, 8)
            } label: {
                Text(finishedFolder.badgeCount > 0
                    ? "Watch a folder instead · \(FinishedFolderCard.waitingDescription(finishedFolder.badgeCount))"
                    : "Watch a folder instead")
                    .font(.callout)
            }
        }
    }

    // MARK: Drop, pick and Learn

    private var dropCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !learningEnabled {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Learning is off, so nothing is learned or used.")
                        .font(.callout)
                        .foregroundStyle(ThemePalette.caution(colorScheme))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Turn On") { learningEnabled = true }
                        .controlSize(.small)
                }
            }
            if let readingName {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Reading \(readingName)…")
                        .font(.callout)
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
                    .font(.caption)
                    .foregroundStyle(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Text("Teach")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Picker("Filter to teach", selection: $teaches) {
                    ForEach(listings) { listing in
                        Text(listing.name).tag(listing.selection)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .disabled(training.isBusy)
                Spacer(minLength: 4)
                Button("Learn", action: learn)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canLearn)
                    .keyboardShortcut(.return, modifiers: .command)
                    .accessibilityLabel("Learn from this writing for \(listing.name)")
            }
            if let ask = training.ask {
                askPanel(ask)
            }
            if let activity = training.activity {
                activityRow(activity)
            }
            ForEach(Array((training.notices[target.key] ?? []).enumerated()), id: \.offset) { _, notice in
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            privacyRow
        }
        .padding(16)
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

    /// Paste here, or drop a file on it; Choose file… sits below.
    private var pasteArea: some View {
        VStack(alignment: .leading, spacing: 6) {
            DocumentDropEditor(
                label: "Finished writing",
                text: $pasted,
                isEditable: learningEnabled && !training.isBusy,
                isDropTargeted: $isDropTargeted,
                onFileDrop: { urls in if let url = urls.first { read(url) } }
            )
            .frame(minHeight: 110, maxHeight: 220)
            .padding(6)
            .overlay(alignment: .topLeading) {
                if pasted.isEmpty {
                    Text("Drop a file or paste text")
                        .font(.body)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 10)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay(dropOutline)
            HStack(spacing: 4) {
                Text("PDF, Word, RTF, text or Markdown ·")
                    .foregroundStyle(.secondary)
                Button("Choose file…", action: chooseFile)
                    .buttonStyle(.link)
                    .disabled(!learningEnabled || training.isBusy)
                    .accessibilityLabel("Choose a file of finished writing")
            }
            .font(.caption)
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
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("· \(Self.wordCount(file.text))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            Spacer(minLength: 4)
            Button("Remove") { self.file = nil }
                .buttonStyle(.link)
                .disabled(training.isBusy)
                .accessibilityLabel("Remove \(file.name)")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(dropOutline)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            guard learningEnabled, !training.isBusy, let provider = providers.first else { return false }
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
        FilePicker.chooseDocument { url in
            guard let url else { return }
            read(url)
        }
    }

    /// Reads the file on this Mac off the main thread, so the page keeps
    /// answering; a long file is cut to what Learn uses, never refused.
    private func read(_ url: URL) {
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
        learningName = work.name
        training.importWork([work], into: target)
    }

    /// Clears the box once its writing is kept, so a Cancel or a failure
    /// leaves it there to try again.
    private func clearIfLearned() {
        guard let name = learningName, training.files(for: target).contains(where: { $0.name == name }) else { return }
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

    private func askPanel(_ ask: FilterTrainingSession.Ask) -> some View {
        let provider = ask.destination.summary
        return VStack(alignment: .leading, spacing: 8) {
            Text("Send this writing to \(provider)?")
                .font(.callout.weight(.semibold))
            Text("To suggest rules for \(ask.target.name), WorkFlow sends its first \((FilterTrainingPrompt.partLength * FilterTrainingPrompt.maximumParts).formatted()) characters to \(provider). WorkFlow remembers a yes for this provider.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            WrappingRow(spacing: 6) {
                Button("Send and suggest rules") { training.answer(.send) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .accessibilityLabel("Send this writing to \(provider) and suggest rules")
                Button("Only match my dictations") { training.answer(.matchOnly) }
                    .controlSize(.small)
                    .accessibilityLabel("Only match my dictations, sending no text of this writing")
                Button("Cancel") { training.answer(.cancel) }
                    .controlSize(.small)
                    .accessibilityLabel("Don’t learn from this writing")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ThemePalette.chipFill(colorScheme), in: RoundedRectangle(cornerRadius: WFRadius.panel, style: .continuous))
    }

    private func activityRow(_ activity: FilterTrainingSession.Activity) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("\(activity.step) · \(activity.targetName)")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button("Cancel") { training.cancel() }
                .controlSize(.small)
                .accessibilityLabel("Stop learning for \(activity.targetName)")
        }
        .accessibilityElement(children: .contain)
    }

    private var privacyRow: some View {
        let destination = training.destination
        let remembered = !destination.isOnThisMac && training.sendsWithoutAsking(to: destination)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            PrivacyLineText(text: FilterPrivacyLine.learn(destination))
                .frame(maxWidth: .infinity, alignment: .leading)
            if remembered {
                Button("Ask Before Sending") { training.askBeforeSending() }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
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
                Button("Open \(listing.name)") { onOpen(.filter(listing.selection)) }
                    .buttonStyle(.link)
                    .font(.callout)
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
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Keep") { training.approve(rule, in: target) }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .accessibilityLabel("Keep rule: \(rule.text)")
            Button("Skip") { training.removeRule(rule) }
                .controlSize(.small)
                .accessibilityLabel("Skip rule: \(rule.text)")
        }
    }
}
