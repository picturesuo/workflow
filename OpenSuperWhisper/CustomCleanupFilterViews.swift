import SwiftUI

/// Observes the writing-mode preferences so every picker stays in sync with
/// the menu bar and settings, including saved custom filters and Auto.
struct WritingFilterPreferences: DynamicProperty {
    static let autoTitle = "Auto"

    @AppStorage(CustomCleanupFilterStore.modeKey) private var modeRawValue = CleanupMode.everyday.rawValue
    @AppStorage(CustomCleanupFilterStore.selectedIDKey) private var selectedFilterID = ""
    @AppStorage(CustomCleanupFilterStore.dataKey) private var filtersData = Data()
    @AppStorage(FilterAutoSettings.enabledKey) private var autoEnabled = FilterAutoSettings.defaultEnabled
    @AppStorage(FilterAutoSettings.fallbackKey) private var autoFallbackTag = ""
    @AppStorage(FilterAutoSettings.nextPickKey) private var nextPickTag = ""

    var filters: [CustomCleanupFilter] {
        CustomCleanupFilterStore.filters(from: filtersData)
    }

    /// The filter picked by hand. Under Auto it is kept, unused, for when
    /// Auto is turned off.
    var selection: CleanupFilterSelection {
        CustomCleanupFilterStore.selection(
            selectedID: selectedFilterID,
            modeRawValue: modeRawValue,
            filters: filters
        )
    }

    /// Picking a filter by hand: with Auto on, for the next dictation only.
    var selectionBinding: Binding<CleanupFilterSelection> {
        Binding(
            get: { selection },
            set: { value in
                CustomCleanupFilterStore.select(value)
                NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
            }
        )
    }

    var isAuto: Bool { autoEnabled }

    var autoBinding: Binding<Bool> {
        Binding(
            get: { autoEnabled },
            set: { value in
                FilterAutoSettings.setEnabled(value)
                NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
            }
        )
    }

    var autoFallback: CleanupFilterSelection {
        FilterAutoSettings.fallback(tag: autoFallbackTag, filters: filters)
    }

    var autoFallbackBinding: Binding<CleanupFilterSelection> {
        Binding(
            get: { autoFallback },
            set: { value in
                FilterAutoSettings.setFallback(value)
                NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
            }
        )
    }

    /// The filter picked by hand for the next dictation, while Auto is on.
    var nextPick: CleanupFilterSelection? {
        guard autoEnabled, let selection = CleanupFilterSelection(tag: nextPickTag) else { return nil }
        if case .custom(let id) = selection, !filters.contains(where: { $0.id == id }) { return nil }
        return selection
    }

    /// Lets Auto pick the next dictation again.
    func cancelNextPick() {
        FilterAutoSettings.setNextPick(nil)
        NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
    }

    func name(of selection: CleanupFilterSelection) -> String {
        switch selection {
        case .builtIn(let mode): mode.displayName
        case .custom(let id): filters.first { $0.id == id }?.name ?? CleanupMode.everyday.displayName
        }
    }

    var selectionDescription: String {
        if autoEnabled {
            if let nextPick { return "Next dictation: \(name(of: nextPick)), then Auto again." }
            let whenUnsure = name(of: autoFallback)
            return "Auto: your rules first, then what Auto learned; otherwise \(whenUnsure)."
        }
        switch selection {
        case .builtIn(let mode):
            return mode.description
        case .custom(let id):
            guard let filter = filters.first(where: { $0.id == id }) else { return "" }
            return filter.summary
        }
    }
}

/// Phrases that let Auto pick a filter, typed as one comma-separated line.
/// The text is kept as typed, so a trailing comma or space is never eaten.
struct FilterTriggerField: View {
    @Binding var phrases: [String]
    var accessibilityLabel = "Trigger phrases"
    @State private var text: String

    init(phrases: Binding<[String]>, accessibilityLabel: String = "Trigger phrases") {
        _phrases = phrases
        self.accessibilityLabel = accessibilityLabel
        _text = State(initialValue: FilterTriggers.joined(phrases.wrappedValue))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: "wand.and.stars")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Use automatically when I mention… e.g. derivative, integral", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(accessibilityLabel)
            }
            Text("Optional. Under Auto, this filter is used when two of these phrases come up in one dictation and no other filter also has two, before Auto guesses. Separate phrases with commas.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: text) { _, value in
            let parsed = FilterTriggers.parse(value)
            if parsed != phrases { phrases = parsed }
        }
        .onChange(of: phrases) { _, value in
            if FilterTriggers.parse(text) != value { text = FilterTriggers.joined(value) }
        }
    }
}

/// Edits one saved or new filter by hand: icon, name, base, digits,
/// instructions and Auto words. Nothing is saved until Save, which checks
/// the filter against the others first.
struct FilterEditor: View {
    @State private var draft: CustomCleanupFilter
    @State private var errorMessage = ""
    /// The filter as the editor opened.
    @State private var original: CustomCleanupFilter
    let onDone: (CustomCleanupFilter?) -> Void
    private let defaults: UserDefaults
    private let saveTitle: String
    private let savesOnReturn: Bool
    /// Off for a saved filter, whose page has its one rules list.
    private let editsRules: Bool
    /// Shown above Cancel and Save, so it is read before saving.
    private let beforeButtons: AnyView?
    @Environment(\.colorScheme) private var colorScheme

    /// - Parameter onDone: the saved filter, or nil after Cancel.
    init(
        draft: CustomCleanupFilter, saveTitle: String = "Save", savesOnReturn: Bool = true, editsRules: Bool = true,
        beforeButtons: AnyView? = nil,
        defaults: UserDefaults = .standard, onDone: @escaping (CustomCleanupFilter?) -> Void
    ) {
        self.beforeButtons = beforeButtons
        _draft = State(initialValue: draft)
        _original = State(initialValue: draft)
        self.saveTitle = saveTitle
        self.savesOnReturn = savesOnReturn
        self.editsRules = editsRules
        self.defaults = defaults
        self.onDone = onDone
    }

    private var binding: Binding<CustomCleanupFilter> {
        Binding(get: { draft }, set: { draft = $0; errorMessage = "" })
    }

    var body: some View {
        let count = draft.instructions.trimmingCharacters(in: .whitespacesAndNewlines).count
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                FilterIconMenu(symbol: FilterSymbol.symbol(for: draft)) { binding.wrappedValue.symbol = $0 }
                TextField("Filter name, e.g. Everyday with digits", text: binding.name)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Filter name")
            }
            HStack(spacing: 8) {
                Text("Based on")
                    .accessibilityHidden(true)
                Picker("Based on", selection: binding.baseMode) {
                    ForEach(CleanupMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Write quantities as digits", isOn: binding.writesDigits)
                    .toggleStyle(.checkbox)
                Text(CustomCleanupFilter.writesDigitsHelp)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if editsRules {
                BoundedTextEditor(
                    text: binding.instructions,
                    placeholder: "What to change, e.g. “Use more hyphens and capitalize product names.”",
                    height: 64,
                    accessibilityLabel: "What this filter should change"
                )
            }
            FilterTriggerField(phrases: binding.triggers)
            if let beforeButtons { beforeButtons }
            HStack {
                if !errorMessage.isEmpty {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundColor(ThemePalette.caution(colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if editsRules {
                    Text("\(count)/\(CustomCleanupFilterStore.maximumInstructionLength)")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(count > CustomCleanupFilterStore.maximumInstructionLength ? ThemePalette.caution(colorScheme) : .secondary)
                }
                Button("Cancel") { onDone(nil) }
                    .keyboardShortcut(.cancelAction)
                Button(saveTitle) { save() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(savesOnReturn ? .defaultAction : nil)
            }
        }
        .unsavedFilterWork(draft != original)
    }

    private func save() {
        do {
            try CustomCleanupFilterStore.upsert(draft, in: defaults)
            NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
            onDone(CustomCleanupFilterStore.load(from: defaults).first { $0.id == draft.id })
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
