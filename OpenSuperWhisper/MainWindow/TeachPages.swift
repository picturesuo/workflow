import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Page layout

/// A writing page in the main window: one line on what it is for, then its
/// cards, scrolled in a column that stays readable in a wide window.
struct WritingPage<Content: View>: View {
    let intro: String
    @ViewBuilder var content: Content
    @Environment(\.colorScheme) private var colorScheme

    static var maximumWidth: CGFloat { 880 }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: WFSpace.lg) {
                if !intro.isEmpty {
                    Text(intro)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                content
            }
            .frame(maxWidth: Self.maximumWidth, alignment: .leading)
            .padding(.horizontal, WFSpace.xl)
            .padding(.vertical, WFSpace.lg + 2)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(ThemePalette.contentBackground(colorScheme))
    }
}

/// A card on a writing page: a title, an optional note, and its contents.
struct PageCard<Content: View, Accessory: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: WFSpace.sm) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    if let detail, !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: WFSpace.sm)
                accessory
            }
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsSurface()
    }
}

extension PageCard where Accessory == EmptyView {
    init(title: String, detail: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(title: title, detail: detail, accessory: { EmptyView() }, content: content)
    }
}

// MARK: - Words

/// Words: names and terms the recognizer gets wrong, fixed on this Mac
/// before cleanup, and the backup that carries them with the app rules.
struct WordsPage: View {
    @State private var vocabulary = VocabularyStore.load()
    @ObservedObject private var boosting = VocabularyBoosting.shared

    var body: some View {
        WritingPage(intro: "Fix names, products, and terms the recognizer gets wrong. Whole phrases are replaced on this Mac, and AI cleanup is asked to prefer your 50 newest spellings.") {
            vocabularyCard
            PersonalizationBackupCard {
                vocabulary = VocabularyStore.load()
            }
        }
        .onChange(of: vocabulary) { _, value in VocabularyStore.save(value) }
        // Learning adds a word change only when the person chooses it.
        .onReceive(NotificationCenter.default.publisher(for: .vocabularyDidChange)) { _ in
            vocabulary = VocabularyStore.load()
        }
    }

    private var vocabularyCard: some View {
        PageCard(title: "Personal vocabulary") {
            HStack(spacing: WFSpace.sm) {
                Text("\(vocabulary.count) of \(VocabularyStore.maximumEntries)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button {
                    vocabulary.append(VocabularyEntry(spoken: "", replacement: ""))
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .disabled(vocabulary.count >= VocabularyStore.maximumEntries)
                .accessibilityLabel("Add a vocabulary replacement")
            }
        } content: {
            if vocabulary.isEmpty {
                Text("For example, heard as “fable orchestrator” → write as “Fable Orchestrator”.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: WFSpace.sm) {
                    Color.clear.frame(width: 32, height: 1)
                    Text("Heard as").frame(maxWidth: .infinity, alignment: .leading)
                    Color.clear.frame(width: 14, height: 1)
                    Text("Write as").frame(maxWidth: .infinity, alignment: .leading)
                    Color.clear.frame(width: 18, height: 1)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            }

            ForEach(Array($vocabulary.enumerated()), id: \.element.id) { index, $entry in
                let name = Self.accessibilityName(index: index, entry: entry)
                HStack(spacing: WFSpace.sm) {
                    Toggle("", isOn: $entry.isEnabled)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .labelsHidden()
                        .frame(width: 32)
                        .accessibilityLabel("Use \(name)")
                    TextField("What speech recognition writes", text: $entry.spoken)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Heard as, \(name)")
                    Image(systemName: "arrow.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                        .accessibilityHidden(true)
                    TextField("Preferred spelling", text: $entry.replacement)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Write as, \(name)")
                    Button(role: .destructive) {
                        vocabulary.removeAll { $0.id == entry.id }
                    } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .frame(width: 18)
                    .help("Delete this replacement")
                    .accessibilityLabel("Delete \(name)")
                }
            }

            Divider()
            Toggle(isOn: Binding(get: { boosting.isEnabled }, set: { boosting.isEnabled = $0 })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Help Parakeet hear these words")
                    Text(Self.boostingDetail(boosting.state, isEnabled: boosting.isEnabled))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .accessibilityLabel("Help Parakeet hear vocabulary words")
            .accessibilityHint(Self.boostingDetail(boosting.state, isEnabled: boosting.isEnabled))
        }
    }

    /// The line under the boosting switch: what it does, and its model's state while on.
    static func boostingDetail(_ state: VocabularyBoostingState, isEnabled: Bool) -> String {
        let what = "Checks your 50 newest spellings against the audio with a second, 98 MB model. Off by default, because it can add a moment before the text appears."
        guard isEnabled else { return what }
        switch state {
        case .idle: return what
        case .loading: return "Getting the 98 MB model ready. Dictations are recognized as before until it is."
        case .ready: return "On. " + what
        case .failed: return "The model could not be downloaded. Turn this off and on to try again."
        }
    }

    /// What VoiceOver calls a vocabulary row, even before its fields are filled.
    static func accessibilityName(index: Int, entry: VocabularyEntry) -> String {
        entry.spoken.isEmpty && entry.replacement.isEmpty
            ? "replacement \(index + 1)"
            : "replacement from \(entry.spoken) to \(entry.replacement)"
    }
}

/// Vocabulary and per-app rules as one JSON file. API keys are never in it.
struct PersonalizationBackupCard: View {
    struct Archive: Codable {
        let formatVersion: Int
        let vocabulary: [VocabularyEntry]
        let appRules: [TargetAppRule]
    }

    /// Called after an import replaced the saved words and rules.
    var onImport: () -> Void = {}
    @State private var archiveStatus = ""

    var body: some View {
        SettingsGroup(
            title: "Backup",
            footer: "Vocabulary and per-app rules as JSON. API keys are never included."
        ) {
            SettingsRow(title: "Personalization file", detail: archiveStatus.isEmpty ? nil : archiveStatus) {
                HStack(spacing: WFSpace.sm) {
                    Button("Export…") { exportArchive() }
                    Button("Import…") { importArchive() }
                }
                .controlSize(.small)
            }
        }
    }

    private func exportArchive() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "WorkFlow-personalization.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let archive = Archive(formatVersion: 1, vocabulary: VocabularyStore.load(), appRules: TargetAppRuleStore.load())
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(archive).write(to: url, options: .atomic)
            archiveStatus = "Exported."
        } catch {
            archiveStatus = "Export failed: \(error.localizedDescription)"
        }
    }

    private func importArchive() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let archive = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: url))
            guard archive.formatVersion == 1 else {
                archiveStatus = "Unsupported file version."
                return
            }
            VocabularyStore.save(Array(archive.vocabulary.prefix(VocabularyStore.maximumEntries)))
            TargetAppRuleStore.save(TargetAppRuleStore.sanitized(archive.appRules))
            onImport()
            archiveStatus = "Imported."
        } catch {
            archiveStatus = "Import failed: \(error.localizedDescription)"
        }
    }
}

// MARK: - Apps

/// Apps: how cleanup and paste behave in a particular app.
struct AppsPage: View {
    private struct RunningApp: Identifiable, Hashable {
        let bundleID: String
        let name: String
        var id: String { bundleID }
    }

    @State private var rules = TargetAppRuleStore.load()
    @State private var runningApps: [RunningApp] = []
    @State private var selectedBundleID = ""

    var body: some View {
        WritingPage(intro: "How cleanup and paste behave in a particular app. A rule applies to the app that was in front when recording began.") {
            SettingsGroup(title: "Rules") {
                SettingsRow(title: "Add an app", detail: "Change cleanup, pasting, or style for one app.") {
                    HStack(spacing: WFSpace.sm) {
                        Picker("Running app", selection: $selectedBundleID) {
                            Text("Choose a running app").tag("")
                            ForEach(runningApps) { app in
                                Text(app.name).tag(app.bundleID)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(maxWidth: 200)
                        Button("Add") { addSelectedApp() }
                            .disabled(selectedBundleID.isEmpty || rules.contains { $0.bundleID == selectedBundleID })
                            .accessibilityLabel("Add a rule for the chosen app")
                        Button {
                            refreshRunningApps()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .help("Refresh running apps")
                        .accessibilityLabel("Refresh running apps")
                    }
                }
                ForEach($rules) { $rule in
                    SettingsDivider()
                    ruleRow($rule)
                }
            }
        }
        .onAppear { refreshRunningApps() }
        .onChange(of: rules) { _, value in TargetAppRuleStore.save(value) }
    }

    private func ruleRow(_ rule: Binding<TargetAppRule>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: WFSpace.sm) {
                AppIconView(bundleID: rule.wrappedValue.bundleID, fallbackSymbol: "app", size: 18)
                Text(rule.wrappedValue.appName)
                    .font(.system(size: 13, weight: .semibold))
                Text(rule.wrappedValue.bundleID)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button(role: .destructive) {
                    rules.removeAll { $0.id == rule.wrappedValue.id }
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Delete this rule")
                .accessibilityLabel("Delete the rule for \(rule.wrappedValue.appName)")
            }
            HStack {
                Picker("Cleanup", selection: rule.cleanupBehavior) {
                    ForEach(TargetCleanupBehavior.allCases) { Text($0.displayName).tag($0) }
                }
                .fixedSize()
                Picker("Paste", selection: rule.pasteBehavior) {
                    ForEach(TargetPasteBehavior.allCases) { Text($0.displayName).tag($0) }
                }
                .fixedSize()
            }
            TextField("Optional style, e.g. concise Slack message", text: rule.cleanupInstruction)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Cleanup style for \(rule.wrappedValue.appName)")
        }
        .settingsRowPadding()
    }

    private func refreshRunningApps() {
        var seen = Set<String>()
        runningApps = NSWorkspace.shared.runningApplications.compactMap { app in
            guard let bundleID = app.bundleIdentifier,
                  let name = app.localizedName,
                  bundleID != Bundle.main.bundleIdentifier,
                  seen.insert(bundleID).inserted else { return nil }
            return RunningApp(bundleID: bundleID, name: name)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func addSelectedApp() {
        guard let app = runningApps.first(where: { $0.bundleID == selectedBundleID }) else { return }
        rules.append(TargetAppRule(bundleID: app.bundleID, appName: app.name))
        selectedBundleID = ""
    }
}

// MARK: - Learn

/// Learn: teach filters from writing you finished, dropped here or saved
/// into a watched folder. What each filter learned is on its own page.
struct LearnPage: View {
    @ObservedObject var learningSession: CorrectionLearningSession
    @ObservedObject var finishedFolder: FinishedFolderSession
    var defaults: UserDefaults = .standard

    var body: some View {
        WritingPage(intro: "Teach your filters from writing you finished. This is preference learning, not model training; each filter’s page lists what it learned.") {
            CorrectionLearningCard(session: learningSession, defaults: defaults)
                .padding(16)
                .settingsSurface()
            FinishedFolderCard(session: finishedFolder)
                .padding(16)
                .settingsSurface()
        }
    }
}
