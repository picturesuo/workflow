import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Auto

struct AutoFilterSettingsGroup: View {
    let writingFilter: WritingFilterPreferences

    var body: some View {
        SettingsGroup {
            HStack {
                Text("Choose automatically")
                    .font(.title3.weight(.semibold))
                    .accessibilityHidden(true)
                Spacer(minLength: 8)
                Toggle("Choose a filter automatically", isOn: writingFilter.autoBinding)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .accessibilityLabel("Choose a filter automatically")
                    .accessibilityHint("Picking a filter by hand turns Auto off")
            }
            .settingsRowPadding()
            SettingsDivider()
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("When unsure")
                        .font(.title3)
                        .accessibilityHidden(true)
                    if writingFilter.isAuto, !writingFilter.autoUsesHomework {
                        Text("Auto doesn’t pick Homework. Choose it yourself.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                Picker("Filter when Auto is unsure", selection: writingFilter.autoFallbackBinding) {
                    FilterSelectionOptions(filters: writingFilter.filters)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(maxWidth: 220, alignment: .trailing)
                .disabled(!writingFilter.isAuto)
            }
            .settingsRowPadding()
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
            SettingsRow(title: "Math filter") {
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
                .frame(maxWidth: 210, alignment: .trailing)
            }
            SettingsDivider()
            SettingsToggleRow(
                title: "Write every quantity as digits in math",
                detail: "3x instead of three x.",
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
                .frame(maxWidth: 200)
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
