import SwiftUI

/// Observes the writing-mode preferences so every picker stays in sync with
/// the menu bar and settings, including saved custom filters and Auto.
struct WritingFilterPreferences: DynamicProperty {
    static let autoTitle = "Auto"

    @AppStorage(CustomCleanupFilterStore.modeKey) private var modeRawValue = CleanupMode.everyday.rawValue
    @AppStorage(CustomCleanupFilterStore.selectedIDKey) private var selectedFilterID = ""
    @AppStorage(CustomCleanupFilterStore.dataKey) private var filtersData = Data()
    @AppStorage(FilterAutoSettings.enabledKey) private var autoEnabled = false
    @AppStorage(FilterAutoSettings.fallbackKey) private var autoFallbackTag = ""
    @AppStorage(FilterAutoSettings.recognizesMathKey) private var recognizesMath = FilterAutoSettings.defaultRecognizesMath
    @AppStorage(FilterAutoSettings.mathMarginKey) private var mathMargin = FilterAutoSettings.defaultSensitivity.rawValue
    @AppStorage(FilterAutoSettings.mathFilterKey) private var mathFilterTag = MathFilterChoice.starterTag
    @AppStorage(FilterAutoSettings.mathDigitsKey) private var mathDigits = FilterAutoSettings.defaultMathDigits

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

    /// Picking a filter by hand also turns Auto off.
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

    /// Whether a dictation under Auto can reach the built-in Homework filter.
    var autoUsesHomework: Bool {
        autoFallback == .builtIn(.homework) || (recognizesMath && mathFilter == .filter(.builtIn(.homework)))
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

    var recognizesMathBinding: Binding<Bool> {
        Binding(
            get: { recognizesMath },
            set: { value in
                FilterAutoSettings.setRecognizesMath(value)
                NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
            }
        )
    }

    var isRecognizingMath: Bool { autoEnabled && recognizesMath }

    var sensitivityBinding: Binding<SubjectSignals.Sensitivity> {
        Binding(
            get: { SubjectSignals.Sensitivity(margin: mathMargin) },
            set: { FilterAutoSettings.setSensitivity($0) }
        )
    }

    /// The math filter as chosen, even after a chosen saved filter was
    /// deleted: Auto then stops switching for math until another is picked,
    /// so the settings say so instead of showing the starter.
    var mathFilter: MathFilterChoice { MathFilterChoice(tag: mathFilterTag) }

    var isMathFilterMissing: Bool {
        if case .filter(.custom(let id)) = mathFilter { return !filters.contains { $0.id == id } }
        return false
    }

    var mathFilterBinding: Binding<MathFilterChoice> {
        Binding(
            get: { mathFilter },
            set: { value in
                FilterAutoSettings.setMathFilter(value)
                NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
            }
        )
    }

    var mathDigitsBinding: Binding<Bool> {
        Binding(
            get: { mathDigits },
            set: { FilterAutoSettings.setWritesEveryQuantityAsDigits($0) }
        )
    }

    /// The math filter's name; the starter goes by its saved name once saved.
    var mathFilterName: String {
        if isMathFilterMissing { return Self.missingMathFilterName }
        switch mathFilter {
        case .starter:
            return filters.first { $0.id == CustomCleanupFilterStore.mathStarter.id }?.name ?? CustomCleanupFilterStore.mathStarter.name
        case .filter(let selection):
            return name(of: selection)
        }
    }

    static let missingMathFilterName = "a deleted filter"

    func name(of selection: CleanupFilterSelection) -> String {
        switch selection {
        case .builtIn(let mode): mode.displayName
        case .custom(let id): filters.first { $0.id == id }?.name ?? CleanupMode.everyday.displayName
        }
    }

    var selectionDescription: String {
        if autoEnabled {
            let unsure = name(of: autoFallback)
            let math = !recognizesMath ? ""
                : isMathFilterMissing ? "math and science are skipped until you pick another math filter; "
                : "math and science use \(mathFilterName) first; "
            return "Auto: \(math)a saved filter is used when two of its phrases come up in a dictation and no other filter also has two; otherwise \(unsure)."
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
            Text("Optional. With the filter set to Auto, this filter is used when two of these phrases come up in one dictation and no other filter also has two. With Recognize math and science on and its filter available, a dictation that clearly sounds like math goes to that filter instead. Separate phrases with commas.")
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
    @Environment(\.colorScheme) private var colorScheme

    /// - Parameter onDone: the saved filter, or nil after Cancel.
    init(draft: CustomCleanupFilter, defaults: UserDefaults = .standard, onDone: @escaping (CustomCleanupFilter?) -> Void) {
        _draft = State(initialValue: draft)
        _original = State(initialValue: draft)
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
            BoundedTextEditor(
                text: binding.instructions,
                placeholder: "What to change, e.g. “Use more hyphens and capitalize product names.”",
                height: 64,
                accessibilityLabel: "What this filter should change"
            )
            FilterTriggerField(phrases: binding.triggers)
            HStack {
                if !errorMessage.isEmpty {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundColor(ThemePalette.caution(colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Text("\(count)/\(CustomCleanupFilterStore.maximumInstructionLength)")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(count > CustomCleanupFilterStore.maximumInstructionLength ? ThemePalette.caution(colorScheme) : .secondary)
                Button("Cancel") { onDone(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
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
