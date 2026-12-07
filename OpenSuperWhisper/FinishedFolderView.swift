import SwiftUI
import UniformTypeIdentifiers

/// Personalize's Finished folder: choose one folder, see which new or changed
/// files matched your dictations, learn from all of them with one click, and
/// approve suggested Auto words.
struct FinishedFolderCard: View {
    @ObservedObject var session: FinishedFolderSession
    @AppStorage private var learnsAutomatically: Bool
    @AppStorage private var suggestsAutoWords: Bool
    @State private var isChoosingFolder = false
    @Environment(\.colorScheme) private var colorScheme

    static let whenFileAppearsTitle = "When a finished file appears"
    static let askOption = "Show a badge, learn when I click Learn"
    static let automaticOption = "Learn on its own"

    /// "2 finished files to learn from", or empty for none. Kept out of the
    /// views' expressions, where the nested conditionals were too slow for
    /// the compiler to type-check on CI.
    nonisolated static func waitingDescription(_ count: Int) -> String {
        guard count > 0 else { return "" }
        let files = count == 1 ? "file" : "files"
        return "\(count) finished \(files) to learn from"
    }

    init(session: FinishedFolderSession) {
        self.session = session
        _learnsAutomatically = AppStorage(wrappedValue: false, FinishedFolderSettings.learnAutomaticallyKey, store: session.defaults)
        _suggestsAutoWords = AppStorage(wrappedValue: true, FinishedFolderSettings.suggestAutoWordsKey, store: session.defaults)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Finished folder")
                    .font(.headline)
                Text("Save finished work into one folder. WorkFlow checks new or changed files there against your whole History on this Mac, and never stores them.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            folderRow

            if let problem = session.folderProblem {
                Text(problem)
                    .font(.caption)
                    .foregroundColor(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Text(Self.whenFileAppearsTitle)
                        .font(.callout)
                        .accessibilityHidden(true)
                    Picker(Self.whenFileAppearsTitle, selection: $learnsAutomatically) {
                        Text(Self.askOption).tag(false)
                        Text(Self.automaticOption).tag(true)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    Spacer(minLength: 0)
                }
                Text(learningDisclosure)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 2) {
                Toggle("Suggest Auto words from finished work", isOn: $suggestsAutoWords)
                    .toggleStyle(.checkbox)
                Text("Shown for approval; never added on their own.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.leading, 20)
            }

            if session.folderURL != nil {
                Divider()
                pendingList
                actions
                outcome
            }

            if suggestsAutoWords, !session.suggestions.isEmpty {
                Divider()
                suggestionList
            }
        }
        .fileImporter(isPresented: $isChoosingFolder, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            session.choose(url)
            if access { url.stopAccessingSecurityScopedResource() }
        }
        .onChange(of: suggestsAutoWords) { _, _ in session.refreshSuggestions() }
        .onChange(of: learnsAutomatically) { _, _ in session.refresh() }
    }

    private var learningDisclosure: String {
        let destination = session.destination.isOnThisMac
            ? "\(session.destination.summary), on this Mac"
            : session.destination.summary
        return "Checking sends nothing. Learning sends only the short edits it matches, with a few words around each, to \(destination)."
    }

    private var folderRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(session.folderURL.map { Self.displayPath($0) } ?? "No folder chosen")
                .font(.callout)
                .foregroundColor(session.folderURL == nil ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(session.folderURL?.path ?? "")
            Spacer(minLength: 8)
            Button(session.folderURL == nil ? "Choose…" : "Change…") { isChoosingFolder = true }
                .disabled(session.isLearning)
            if session.folderURL != nil {
                Button("Stop Watching") { session.forgetFolder() }
                    .disabled(session.isLearning)
                    .help("Forget this folder. Nothing in it is changed.")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Finished folder")
    }

    /// The folder with the home folder shortened to ~.
    static func displayPath(_ url: URL) -> String {
        let path = url.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    @ViewBuilder
    private var pendingList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Waiting to learn")
                    .font(.subheadline.weight(.medium))
                if session.badgeCount > 0 {
                    CountBadge(count: session.badgeCount)
                        .accessibilityLabel("\(session.badgeCount) \(session.badgeCount == 1 ? "file matches" : "files match") your dictations")
                }
                if session.isChecking {
                    ProgressView().controlSize(.small)
                    Text("Checking History…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
            if session.pending.isEmpty, !session.isChecking {
                Text("No new or changed files.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            ForEach(session.pending) { file in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: file.hasMatches ? "doc.text.fill" : "doc.text")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(file.file.relativePath)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(Self.status(file))
                            .font(.caption2)
                            .foregroundColor(Self.isProblem(file) ? ThemePalette.caution(colorScheme) : .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button {
                        session.skip(file)
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.borderless)
                    .disabled(session.isLearning)
                    .help("Skip this file until it changes")
                    .accessibilityLabel("Skip \(file.file.name)")
                }
            }
            if session.isOverFileLimit {
                Text("Only the \(FinishedFolderScanner.maximumFiles) most recently changed files are checked.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
    }

    static func status(_ file: FinishedFolderSession.PendingFile) -> String {
        let changed = file.file.modified.formatted(.relative(presentation: .named))
        switch file.state {
        case .reading:
            return "Changed \(changed) · checking"
        case .noMatch:
            return "Changed \(changed) · no dictation in History matched"
        case .unreadable(let message):
            return "Changed \(changed) · \(message)"
        case .matched(let result):
            var parts = ["Changed \(changed)"]
            if result.dictations > 0 {
                parts.append("\(result.dictations) \(result.dictations == 1 ? "dictation" : "dictations"), \(result.edits) \(result.edits == 1 ? "edit" : "edits")")
            }
            if result.supersededDictations > 0 {
                let total = result.dictations + result.supersededDictations
                parts.append(total == 1
                    ? "a newer file teaches its dictation"
                    : "a newer file teaches \(result.supersededDictations) of its \(total) dictations")
            }
            return parts.joined(separator: " · ")
        }
    }

    private static func isProblem(_ file: FinishedFolderSession.PendingFile) -> Bool {
        if case .unreadable = file.state { return true }
        return false
    }

    private var actions: some View {
        HStack(spacing: 10) {
            if session.isLearning {
                ProgressView().controlSize(.small)
                Text(session.progress ?? "Learning…")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Button("Cancel") { session.cancel() }
            } else {
                Button(session.badgeCount > 1 ? "Learn from \(session.badgeCount) Files" : "Learn") { session.learn() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!session.canLearn)
            }
            Spacer()
        }
    }

    @ViewBuilder
    private var outcome: some View {
        if let error = session.errorMessage {
            Text(error)
                .font(.caption)
                .foregroundColor(ThemePalette.caution(colorScheme))
                .fixedSize(horizontal: false, vertical: true)
        } else if let summary = session.summary {
            Text(summary)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !session.learningEnabled {
            Text("Learning is off, so the folder is not checked.")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private var suggestionList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Suggested Auto words")
                .font(.subheadline.weight(.medium))
            Text("Words your finished work uses far more with one filter than anywhere else in History. Added words help Auto pick that filter.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(session.suggestions) { suggestion in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(suggestion.word)
                        .font(.callout.weight(.medium))
                    Text(Self.evidence(suggestion))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Add") { session.add(suggestion) }
                        .controlSize(.small)
                        .accessibilityLabel("Add \(suggestion.word) to \(suggestion.filterName)")
                    Button("Dismiss") { session.dismiss(suggestion) }
                        .controlSize(.small)
                        .accessibilityLabel("Don’t suggest \(suggestion.word) again")
                }
            }
            if let notice = session.suggestionNotice {
                Text(notice)
                    .font(.caption)
                    .foregroundColor(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    static func evidence(_ suggestion: AutoWordSuggestion) -> String {
        let elsewhere = suggestion.elsewhereShare < 0.01 && suggestion.elsewhereShare > 0
            ? "under 1%"
            : "\(Int((suggestion.elsewhereShare * 100).rounded()))%"
        return "for \(suggestion.filterName) · in \(suggestion.inFilter) of \(suggestion.filterDictations) matched dictations, \(elsewhere) of the rest"
    }
}

/// A small count of finished files waiting to learn. It uses the brand ink,
/// not the recording color, since nothing is wrong or live.
struct CountBadge: View {
    let count: Int
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(.system(size: 10, weight: .semibold).monospacedDigit())
            .foregroundStyle(ThemePalette.onInk(colorScheme))
            .padding(.horizontal, 5)
            .frame(minWidth: 16, minHeight: 16)
            .background(Capsule().fill(ThemePalette.ink(colorScheme)))
    }
}
