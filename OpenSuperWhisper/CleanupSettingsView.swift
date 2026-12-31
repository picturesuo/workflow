import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Auto

/// Auto's switch, the filter picked by hand for the next dictation, and the
/// filter Auto uses when it is unsure.
struct AutoFilterSettingsGroup: View {
    let writingFilter: WritingFilterPreferences

    var body: some View {
        SettingsGroup {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Choose automatically")
                        .font(.title3.weight(.semibold))
                    Text("Picks a filter for each dictation from your rules and what it learned.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityHidden(true)
                Spacer(minLength: 8)
                Toggle("Choose a filter automatically", isOn: writingFilter.autoBinding)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .accessibilityLabel("Choose a filter automatically")
                    .accessibilityHint("A filter picked by hand is used for one dictation, then Auto chooses again")
            }
            .settingsRowPadding()
            if let pick = writingFilter.nextPick {
                SettingsDivider()
                HStack {
                    Text("Next dictation: \(writingFilter.name(of: pick)), then Auto again.")
                        .font(.title3)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Cancel") { writingFilter.cancelNextPick() }
                        .accessibilityLabel("Cancel the filter picked for the next dictation")
                }
                .settingsRowPadding()
            }
            SettingsDivider()
            HStack {
                Text("When unsure")
                    .font(.title3)
                    .accessibilityHidden(true)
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
