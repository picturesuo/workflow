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
    @Environment(\.colorScheme) private var colorScheme
    @State private var vocabulary = VocabularyStore.load()
    @State private var newHeard = ""
    @State private var newWritten = ""
    @ObservedObject private var boosting = VocabularyBoosting.shared
    @State private var looksUpNames = AppPreferences.shared.nameLookupEnabled
    @State private var hasLookupKey = true
    /// A word's row is as tall as its fields, which differs between versions of
    /// macOS. From 0, the first layout would fit and build far more rows.
    @State private var fieldHeight: CGFloat = 24
    /// Whether a Claude key is saved. The Keychain can wait on macOS, so it
    /// is asked off the main thread.
    var findLookupKey: @Sendable () -> Bool = { NameLookup.savedKey() != nil }

    static let intro = "Names and terms WorkFlow gets wrong. Fixed on this Mac, and AI cleanup is asked to prefer your 50 newest spellings."

    var body: some View {
        WritingPage(intro: Self.intro) {
            SetAsideCopyLine(entries: "words", listKeys: [VocabularyStore.dataKey])
            vocabularyCard
            PersonalizationBackupCard {
                vocabulary = VocabularyStore.load()
            }
        }
        // Tab goes on to rows out of view, but AppKit does not scroll to them, so
        // it would run out of built ones. This shows the rows on either side
        // before the move, because presses can wait in line on a busy Mac. 40
        // points is a little more than a row, and U+0019 is what Shift-Tab types.
        .onKeyPress(keys: [.tab, KeyEquivalent("\u{19}")]) { press in
            guard let window = NSApp.currentEvent?.window, let control = window.firstResponder as? NSView, let list = control.enclosingScrollView, let page = list.documentView else { return .ignored }
            page.scrollToVisible(control.convert(control.bounds, to: page).insetBy(dx: 0, dy: -40))
            window.layoutIfNeeded()
            // Not the page: SwiftUI puts its buttons' stops beside it.
            list.contentView.linkKeyViews()
            // Text being edited gets the key itself and then follows the links.
            // SwiftUI's buttons do not: from there Tab could leave the list.
            if control is NSText { return .ignored }
            if press.key == .tab { window.selectKeyView(following: control) } else { window.selectKeyView(preceding: control) }
            return .handled
        }
        .onChange(of: vocabulary) { _, value in VocabularyStore.save(value) }
        // Learn and name lookups add words while this page may be open.
        .onReceive(NotificationCenter.default.publisher(for: .vocabularyDidChange)) { _ in
            vocabulary = VocabularyStore.load()
        }
    }

    private var isFull: Bool { vocabulary.count >= VocabularyStore.maximumEntries }

    /// The one row that adds a word: heard as, optional, and write as.
    private var addRow: some View {
        HStack(spacing: WFSpace.sm) {
            TextField("Heard as, e.g. work flow", text: $newHeard)
                .textFieldStyle(.roundedBorder)
                .onSubmit(add)
                .accessibilityLabel("Heard as, for a new word")
            Image(systemName: "arrow.right")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 14)
                .accessibilityHidden(true)
            TextField("Write as, e.g. WorkFlow", text: $newWritten)
                .textFieldStyle(.roundedBorder)
                .onSubmit(add)
                .accessibilityLabel("Write as, for a new word")
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { fieldHeight = $0 }
            Button("Add", action: add)
                .disabled(Self.adding(heard: newHeard, written: newWritten, to: vocabulary) == nil)
                .accessibilityLabel("Add the word")
        }
    }

    private func add() {
        guard let updated = Self.adding(heard: newHeard, written: newWritten, to: vocabulary) else { return }
        vocabulary = updated
        newHeard = ""
        newWritten = ""
    }

    /// The list with the typed word added last, where the newest go; nil
    /// when nothing is written as, or the list is full.
    static func adding(heard: String, written: String, to vocabulary: [VocabularyEntry]) -> [VocabularyEntry]? {
        let spoken = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        let replacement = written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !replacement.isEmpty, vocabulary.count < VocabularyStore.maximumEntries else { return nil }
        return vocabulary + [VocabularyEntry(spoken: spoken, replacement: replacement)]
    }

    private var vocabularyCard: some View {
        PageCard(title: "Words") {
            addRow
            if isFull {
                Text("You have \(VocabularyStore.maximumEntries) words, the most WorkFlow keeps. Delete one to add another.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ForEach(Array($vocabulary.enumerated()).reversed(), id: \.element.id) { index, $entry in
                let name = Self.accessibilityName(index: index, entry: entry)
                HStack(spacing: WFSpace.sm) {
                    Toggle("", isOn: $entry.isEnabled)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .labelsHidden()
                        .frame(width: 32)
                        .accessibilityLabel("Use \(name)")
                    TextField("Heard as", text: $entry.spoken)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Heard as, \(name)")
                    Image(systemName: "arrow.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                        .accessibilityHidden(true)
                    TextField("Write as", text: $entry.replacement)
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
                    .help("Delete this word")
                    .accessibilityLabel("Delete \(name)")
                }
                .modifier(BuiltNearView(height: fieldHeight))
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
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .accessibilityLabel("Help Parakeet hear vocabulary words")
            .accessibilityHint(Self.boostingDetail(boosting.state, isEnabled: boosting.isEnabled))

            Divider()
            Toggle(isOn: $looksUpNames) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Look up new names")
                    Text(Self.lookupDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let notice = Self.lookupNotice(isEnabled: looksUpNames, hasKey: hasLookupKey, log: NameLookupLog()) {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(ThemePalette.caution(colorScheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .accessibilityLabel("Look up new names")
            .accessibilityHint(
                [Self.lookupDetail, Self.lookupNotice(isEnabled: looksUpNames, hasKey: hasLookupKey, log: NameLookupLog())]
                    .compactMap { $0 }.joined(separator: " ")
            )
            .onChange(of: looksUpNames) { _, isOn in AppPreferences.shared.nameLookupEnabled = isOn }
            .task(id: looksUpNames) {
                guard looksUpNames else { return }
                let findLookupKey = findLookupKey
                hasLookupKey = await Task.detached { findLookupKey() }.value
            }
        }
    }

    static let lookupDetail = "After a paste, a name WorkFlow doesn’t know goes to Claude with its sentence for a web search. The spelling it finds is fixed in History and added here. About $0.01 a name, at most \(NameLookup.monthlyLimit) a month."

    /// Why lookups are not running while the switch is on.
    static func lookupNotice(isEnabled: Bool, hasKey: Bool, log: NameLookupLog) -> String? {
        guard isEnabled else { return nil }
        if !hasKey { return "Needs a Claude key. In Settings → AI, pick Claude plan credits, save the key, then pick your own provider again." }
        if log.isLimitReached(NameLookup.monthlyLimit) { return "This month’s \(NameLookup.monthlyLimit) lookups are used." }
        return log.problem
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

/// Builds a word's controls once its row is close to the visible part of the
/// page, because all 500 at once freeze the app for seconds. Not a LazyVStack:
/// once an accessibility client has read the page, that ends about 20 words
/// early for VoiceOver.
private struct BuiltNearView: ViewModifier {
    let height: CGFloat
    @State private var isBuilt = false

    func body(content: Content) -> some View {
        // An overlay, or each new row would make the card align all of them again.
        Color.clear
            .frame(height: height)
            .overlay { if isBuilt { content } }
            .onGeometryChange(for: Bool.self) { row in
                // About six rows ahead, for VoiceOver to have a next one.
                row.bounds(of: .scrollView)?.insetBy(dx: 0, dy: -200).intersects(CGRect(origin: .zero, size: row.size)) ?? false
            } action: { if $0 { isBuilt = true } }
    }
}

private extension NSView {
    var keyViews: [NSView] {
        subviews.flatMap { $0.canBecomeKeyView ? [$0] : $0.keyViews }
    }

    /// Makes Tab stop at everything in here that can take the focus, row by
    /// row. That is the text fields, and with macOS's Keyboard navigation on
    /// also the switches and buttons. The order AppKit works out for the main
    /// window leaves some of them out.
    func linkKeyViews() {
        // Now, or AppKit would do it at the key press and undo the links.
        window?.recalculateKeyViewLoop()
        let stops = keyViews.map { (view: $0, place: $0.convert($0.bounds, to: self)) }.sorted { one, other in
            // A row's controls differ in height but share their middle.
            let down = one.place.midY - other.place.midY
            return abs(down) < 8 ? one.place.minX < other.place.minX : down < 0
        }
        for (stop, next) in zip(stops, stops.dropFirst()) { stop.view.nextKeyView = next.view }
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
