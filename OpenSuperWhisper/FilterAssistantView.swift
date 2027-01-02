import SwiftUI

/// A proposed filter, to edit before it is saved: icon,
/// name, base, digits, instructions and Auto words.
struct FilterProposalEditor: View {
    @ObservedObject var session: FilterAssistantSession

    var body: some View {
        let binding = Binding<FilterAssistantProposal>(
            get: { session.proposal ?? FilterAssistantProposal(name: "", baseMode: .everyday, instructions: "") },
            set: { session.proposal = $0 }
        )
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Proposed filter")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("Edit anything before saving")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            HStack(spacing: 8) {
                FilterIconMenu(
                    symbol: session.symbol ?? FilterSymbol.symbol(for: binding.wrappedValue.baseMode),
                    onPick: session.pickSymbol
                )
                TextField("Filter name", text: binding.name)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Proposed filter name")
            }
            BaseModePicker(mode: binding.baseMode)
            Toggle("Write quantities as digits", isOn: binding.writesDigits)
                .toggleStyle(.checkbox)
                .help(CustomCleanupFilter.writesDigitsHelp)
            BoundedTextEditor(
                text: binding.instructions,
                placeholder: "Style instructions",
                height: 96,
                accessibilityLabel: "Proposed filter instructions"
            )
            FilterTriggerField(phrases: binding.triggers, accessibilityLabel: "Proposed trigger phrases")
            HStack {
                Spacer()
                CharacterCounter(value: binding.wrappedValue.instructions, limit: CustomCleanupFilterStore.maximumInstructionLength)
                    .font(.caption)
            }
        }
        .disabled(session.isGenerating)
    }
}

/// Which built-in filter a draft builds on, under its label where the two
/// don't fit side by side.
struct BaseModePicker: View {
    @Binding var mode: CleanupMode

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { content }
            VStack(alignment: .leading, spacing: 4) { content }
        }
    }

    @ViewBuilder private var content: some View {
        Text("Based on")
            .accessibilityHidden(true)
        Picker("Based on", selection: $mode) {
            ForEach(CleanupMode.allCases) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }
}

/// A text editor with a placeholder and a fixed height.
struct BoundedTextEditor: View {
    @Binding var text: String
    let placeholder: String
    let height: CGFloat
    let accessibilityLabel: String

    var body: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $text)
                .font(.callout)
                .frame(height: height)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(Color(.textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                .accessibilityLabel(accessibilityLabel)
            if text.isEmpty {
                Text(placeholder)
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// "120/500", amber past the limit.
struct CharacterCounter: View {
    let value: String
    let limit: Int
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let count = value.trimmingCharacters(in: .whitespacesAndNewlines).count
        Text("\(count)/\(limit)")
            .monospacedDigit()
            .foregroundColor(count > limit ? ThemePalette.caution(colorScheme) : .secondary)
    }
}
