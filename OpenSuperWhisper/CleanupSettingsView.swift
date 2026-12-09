import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Cleanup

/// How AI cleanup writes: the master switch, the four built-in modes, and
/// saved custom filters. Where it runs and what it costs live in AI.
struct CleanupSettingsView: View {
    @ObservedObject var viewModel: SettingsViewModel
    let onShowProvider: () -> Void

    private var writingFilter = WritingFilterPreferences()

    init(viewModel: SettingsViewModel, onShowProvider: @escaping () -> Void = {}) {
        self.viewModel = viewModel
        self.onShowProvider = onShowProvider
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsPaneHeader(
                title: "Cleanup",
                subtitle: "AI cleanup turns what you said into text that reads the way you want."
            )
            cleanupSwitch
            modes
            AutoFilterSettingsGroup(writingFilter: writingFilter)
            VStack(alignment: .leading, spacing: 7) {
                CustomCleanupFiltersCard(writingFilter: writingFilter)
                    .padding(16)
                    .settingsSurface()
                Text("Audio never leaves this Mac; only text goes to your provider. If cleanup fails, runs out of time, or would change your meaning, WorkFlow keeps your original transcript.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, WFSpace.md)
            }
        }
    }

    private var destination: CleanupProviderDestination {
        CleanupProviderFactory.selectedDestination()
    }

    private var hasKeyForSelectedProvider: Bool {
        viewModel.hasStoredKey(for: destination.providerID)
            || (destination.providerID == .openAICompatible && destination.isOnThisMac)
    }

    private var cleanupSwitch: some View {
        SettingsGroup {
            SettingsRow(
                title: "AI cleanup",
                detail: viewModel.bedrockCleanupEnabled
                    ? "Runs on \(AISettingsView.summary(of: destination))."
                    : "Off: dictations are pasted as recognized, with your vocabulary applied. Modes and filters need cleanup on."
            ) {
                Toggle("AI cleanup", isOn: $viewModel.bedrockCleanupEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .accessibilityLabel("AI cleanup")
                    .accessibilityHint("Rewrites new dictations in the selected dictation mode")
            }
            SettingsDivider()
            if viewModel.bedrockCleanupEnabled, !hasKeyForSelectedProvider {
                SettingsNotice(
                    title: destination.providerID == .chatGPTPlan
                        ? "Sign in to use your ChatGPT plan"
                        : "Add your \(destination.providerID.displayName) key",
                    detail: "Until then, dictations keep their original transcript."
                ) {
                    SettingsLinkButton(title: "AI", action: onShowProvider)
                }
            } else if viewModel.bedrockCleanupEnabled, viewModel.bedrockLastErrorMessage != nil {
                SettingsNotice(
                    title: "The last cleanup request didn’t finish",
                    detail: "That dictation kept its original transcript."
                ) {
                    SettingsLinkButton(title: "Check connection", action: onShowProvider)
                }
            } else {
                HStack {
                    Text("Connection and estimated cost")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    SettingsLinkButton(title: "AI ›", action: onShowProvider)
                        .accessibilityLabel("Open AI settings")
                }
                .settingsRowPadding()
            }
        }
    }

    private var modes: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Dictation mode")
                .font(WFType.sectionLabel)
                .foregroundStyle(.secondary)
                .padding(.leading, WFSpace.md)
                .accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
                ForEach(CleanupMode.allCases) { mode in
                    WritingModeCard(
                        mode: mode,
                        isSelected: !writingFilter.isAuto && writingFilter.selection == .builtIn(mode)
                    ) {
                        writingFilter.selectionBinding.wrappedValue = .builtIn(mode)
                    }
                }
            }
            Text("Each example shows the style a mode aims for. Your choice applies to new dictations and is also in the main window and menu bar.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, WFSpace.md)
        }
    }
}

/// Auto: off by default. On, a dictation that clearly sounds like math or
/// science uses the math filter first; otherwise a saved filter is used when
/// two of its phrases come up, else the fallback. It never guesses and makes no request
/// of its own.
struct AutoFilterSettingsGroup: View {
    let writingFilter: WritingFilterPreferences

    var body: some View {
        SettingsGroup(
            title: "Automatic choice",
            footer: "Picking a mode or filter by hand turns Auto off. Auto reads only the transcribed words, on this Mac, before cleanup: it makes no extra request and never looks at your screen. With Recognize math and science on and its filter available, a dictation that clearly sounds like math uses that filter; otherwise filter phrases decide, and one phrase, a tie between filters, or none uses the “When unsure” filter."
        ) {
            SettingsToggleRow(
                title: "Choose a filter automatically",
                detail: writingFilter.isAuto
                    ? "Dictation mode shows Auto. \(candidateSummary)"
                    : "Off: every dictation uses the mode or filter you pick.",
                isOn: writingFilter.autoBinding,
                accessibilityHint: "Lets a saved filter's phrases pick it for a dictation"
            )
            SettingsDivider()
            SettingsRow(
                title: "When unsure, use"
            ) {
                Picker("Filter when Auto is unsure", selection: writingFilter.autoFallbackBinding) {
                    FilterSelectionOptions(filters: writingFilter.filters)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .disabled(!writingFilter.isAuto)
            }
            SettingsDivider()
            RecognizeMathSettingsRows(writingFilter: writingFilter)
        }
    }

    private var candidateSummary: String {
        switch writingFilter.autoCandidateCount {
        case 0 where writingFilter.isRecognizingMath && !writingFilter.isMathFilterMissing: "Math and science use \(writingFilter.mathFilterName). Add two or more phrases to a filter below so Auto can pick it too."
        case 0: "Add two or more phrases to a filter below so Auto can pick it."
        case 1: "1 filter has enough phrases to be picked."
        case let count: "\(count) filters have enough phrases to be picked."
        }
    }
}

/// Recognize math and science: how sure Auto must be, which filter it
/// switches to, whether every quantity becomes digits, and the person's own
/// subject and everyday words.
struct RecognizeMathSettingsRows: View {
    let writingFilter: WritingFilterPreferences
    @State private var subjectWords = FilterAutoSettings.joinedList(FilterAutoSettings.subjectWords())
    @State private var everydayWords = FilterAutoSettings.joinedList(FilterAutoSettings.everydayWords())

    var body: some View {
        SettingsToggleRow(
            title: "Recognize math and science",
            detail: "Dictations that clearly sound like math or science homework use the filter below. A hand-picked filter still wins.",
            isOn: writingFilter.recognizesMathBinding,
            accessibilityHint: "Lets equations, formulas and science words pick the math filter under Auto"
        )
        .disabled(!writingFilter.isAuto)
        Group {
            SettingsDivider()
            SettingsRow(title: "How sure before switching", detail: "Careful switches less; Eager catches more word problems.") {
                Picker("How sure before switching", selection: writingFilter.sensitivityBinding) {
                    ForEach(SubjectSignals.Sensitivity.allCases) { sensitivity in
                        Text(sensitivity.displayName).tag(sensitivity)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            SettingsDivider()
            SettingsRow(title: "When it sounds like math, use") {
                Picker("Filter when a dictation sounds like math", selection: writingFilter.mathFilterBinding) {
                    if writingFilter.isMathFilterMissing {
                        Text("Deleted filter: pick another").tag(writingFilter.mathFilter)
                    }
                    Text("\(CustomCleanupFilterStore.mathStarter.name) (starter)").tag(MathFilterChoice.starter)
                    MathFilterSelectionOptions(
                        filters: writingFilter.filters.filter { $0.id != CustomCleanupFilterStore.mathStarter.id }
                    )
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }
            SettingsDivider()
            SettingsToggleRow(
                title: "Write every quantity as digits in math",
                detail: "3x and x − 2, not three x. Homework on its own keeps zero to nine as words.",
                isOn: writingFilter.mathDigitsBinding
            )
            SettingsDivider()
            wordList(
                title: "More subject words",
                detail: "Comma-separated; added to the built-in list.",
                text: $subjectWords,
                save: FilterAutoSettings.setSubjectWords
            )
            SettingsDivider()
            wordList(
                title: "Words that mean everyday",
                detail: "They push a dictation away from the math filter.",
                text: $everydayWords,
                save: FilterAutoSettings.setEverydayWords
            )
        }
        .disabled(!writingFilter.isRecognizingMath)
    }

    private func wordList(
        title: String,
        detail: String,
        text: Binding<String>,
        save: @escaping ([String], UserDefaults) -> Void
    ) -> some View {
        SettingsRow(title: title, detail: detail) {
            TextField(title, text: text)
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .frame(width: 220)
                .onChange(of: text.wrappedValue) { _, value in
                    save(FilterAutoSettings.parseList(value), .standard)
                }
                .accessibilityLabel(title)
        }
    }
}

/// The math filter's other options: every built-in mode and saved filter,
/// tagged for the math filter picker.
struct MathFilterSelectionOptions: View {
    let filters: [CustomCleanupFilter]

    var body: some View {
        Section("Built-in") {
            ForEach(CleanupMode.allCases) { mode in
                Text(mode.displayName).tag(MathFilterChoice.filter(.builtIn(mode)))
            }
        }
        if !filters.isEmpty {
            Section("Custom filters") {
                ForEach(filters.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) { filter in
                    Text(filter.name).tag(MathFilterChoice.filter(.custom(filter.id)))
                }
            }
        }
    }
}

/// Every built-in mode and saved filter as picker options, saved filters
/// grouped by base mode once the collection is large.
struct FilterSelectionOptions: View {
    let filters: [CustomCleanupFilter]

    var body: some View {
        Section("Built-in") {
            ForEach(CleanupMode.allCases) { mode in
                Text(mode.displayName).tag(CleanupFilterSelection.builtIn(mode))
            }
        }
        if FilterCollection.isLarge(filters) {
            ForEach(FilterCollection.grouped(filters), id: \.mode) { group in
                Section("Based on \(group.mode.displayName)") {
                    ForEach(group.filters) { filter in
                        Text(filter.name).tag(CleanupFilterSelection.custom(filter.id))
                    }
                }
            }
        } else if !filters.isEmpty {
            Section("Custom filters") {
                ForEach(filters) { filter in
                    Text(filter.name).tag(CleanupFilterSelection.custom(filter.id))
                }
            }
        }
    }
}

/// A built-in mode as a selectable card with a short spoken → written example.
struct WritingModeCard: View {
    let mode: CleanupMode
    let isSelected: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(mode.displayName)
                        .font(.system(size: 14, weight: .semibold))
                    Spacer(minLength: 4)
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 14))
                        .foregroundStyle(isSelected ? ThemePalette.ink(colorScheme) : Color.secondary.opacity(0.45))
                }
                Text(mode.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                VStack(alignment: .leading, spacing: 4) {
                    Text("“\(mode.example.spoken)”")
                        .foregroundStyle(.secondary)
                    Text(mode.example.written)
                        .foregroundStyle(.primary)
                }
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ThemePalette.panelSurface(colorScheme), in: RoundedRectangle(cornerRadius: WFRadius.panel, style: .continuous))
            }
            .padding(WFSpace.md)
            .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
            .background(ThemePalette.cardBackground(colorScheme), in: RoundedRectangle(cornerRadius: WFRadius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: WFRadius.card, style: .continuous)
                    .strokeBorder(isSelected ? ThemePalette.ink(colorScheme) : ThemePalette.cardBorder(colorScheme), lineWidth: isSelected ? 1.5 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: WFRadius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(mode.displayName) dictation mode")
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .accessibilityHint(mode.description)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

extension CleanupMode {
    /// One line for a mode card; `description` stays the full help text.
    var summary: String {
        switch self {
        case .homework: "Complete explanations that keep every idea, with quantities as digits."
        case .technical: "Compact, unambiguous instructions for computers and coding agents."
        case .everyday: "A light pass that keeps your natural voice and level of detail."
        case .writing: "Your own voice for essays and posts; only stutters and filler go."
        }
    }

    /// Illustrates the style the mode's instructions ask for. It is not
    /// output from any provider.
    var example: (spoken: String, written: String) {
        switch self {
        case .homework: ("the price went up ten percent in twenty twenty six", "The price went up 10% in 2026.")
        case .technical: ("okay so can you, um, make the search faster and also add tests", "Make the search faster and add tests.")
        case .everyday: ("um so I think we should, we should meet on Friday", "I think we should meet on Friday.")
        case .writing: ("I went running in the, in the spring and I noticed, um, the mornings were cooler", "I went running in the spring and I noticed the mornings were cooler.")
        }
    }
}

// MARK: - Personalize

/// Teach WorkFlow your style: learning from finished writing, personal
/// vocabulary, rules for particular apps, and a backup of both.
struct PersonalizationSettingsView: View {
    private struct RunningApp: Identifiable, Hashable {
        let bundleID: String
        let name: String
        var id: String { bundleID }
    }

    private struct Archive: Codable {
        let formatVersion: Int
        let vocabulary: [VocabularyEntry]
        let appRules: [TargetAppRule]
    }

    let learningSession: CorrectionLearningSession?
    /// Nil uses the one session that watches the folder while WorkFlow runs.
    let finishedFolder: FinishedFolderSession?

    @State private var vocabulary = VocabularyStore.load()
    @ObservedObject private var boosting = VocabularyBoosting.shared
    @State private var rules = TargetAppRuleStore.load()
    @State private var runningApps: [RunningApp] = []
    @State private var selectedBundleID = ""
    @State private var archiveStatus = ""

    init(learningSession: CorrectionLearningSession? = nil, finishedFolder: FinishedFolderSession? = nil) {
        self.learningSession = learningSession
        self.finishedFolder = finishedFolder
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsPaneHeader(
                title: "Personalize",
                subtitle: "Teach WorkFlow how you write and the words you use."
            )
            FinishedFolderCard(session: finishedFolder ?? .shared)
                .padding(16)
                .settingsSurface()
            CorrectionLearningCard(session: learningSession)
                .padding(16)
                .settingsSurface()
            vocabularyGroup
            appRulesGroup
            backupGroup
        }
        .onAppear { refreshRunningApps() }
        .onChange(of: vocabulary) { _, value in VocabularyStore.save(value) }
        // Learning adds a word change only when the person chooses it.
        .onReceive(NotificationCenter.default.publisher(for: .vocabularyDidChange)) { _ in
            vocabulary = VocabularyStore.load()
        }
        .onChange(of: rules) { _, value in TargetAppRuleStore.save(value) }
    }

    private var vocabularyGroup: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Personal vocabulary")
                        .font(.headline)
                    Text("Fix names, products, and terms the recognizer gets wrong. Whole phrases are replaced on this Mac, and AI cleanup is asked to prefer your 50 newest spellings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Text("\(vocabulary.count) of \(VocabularyStore.maximumEntries)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
                Button {
                    vocabulary.append(VocabularyEntry(spoken: "", replacement: ""))
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .disabled(vocabulary.count >= VocabularyStore.maximumEntries)
                .accessibilityLabel("Add a vocabulary replacement")
            }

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
        .padding(16)
        .settingsSurface()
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

    private var appRulesGroup: some View {
        SettingsGroup(
            title: "Per-app rules",
            footer: "A rule applies to the app that was in front when recording began."
        ) {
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
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(rule.appName)
                            .font(.system(size: 13, weight: .semibold))
                        Text(rule.bundleID)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button(role: .destructive) {
                            rules.removeAll { $0.id == rule.id }
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Delete this rule")
                        .accessibilityLabel("Delete the rule for \(rule.appName)")
                    }
                    HStack {
                        Picker("Cleanup", selection: $rule.cleanupBehavior) {
                            ForEach(TargetCleanupBehavior.allCases) { Text($0.displayName).tag($0) }
                        }
                        .fixedSize()
                        Picker("Paste", selection: $rule.pasteBehavior) {
                            ForEach(TargetPasteBehavior.allCases) { Text($0.displayName).tag($0) }
                        }
                        .fixedSize()
                    }
                    TextField("Optional style, e.g. concise Slack message", text: $rule.cleanupInstruction)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Cleanup style for \(rule.appName)")
                }
                .settingsRowPadding()
            }
        }
    }

    private var backupGroup: some View {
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

    private func exportArchive() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "WorkFlow-personalization.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let archive = Archive(formatVersion: 1, vocabulary: vocabulary, appRules: rules)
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
            vocabulary = Array(archive.vocabulary.prefix(VocabularyStore.maximumEntries))
            rules = TargetAppRuleStore.sanitized(archive.appRules)
            archiveStatus = "Imported."
        } catch {
            archiveStatus = "Import failed: \(error.localizedDescription)"
        }
    }
}
