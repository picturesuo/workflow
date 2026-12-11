import SwiftUI

// MARK: - What it asks for

extension CleanupInstruction.Source {
    /// The tag a filter's page shows beside the instruction.
    var tag: String {
        switch self {
        case .safety: "Safety rule"
        case .builtIn(let mode): "Built in: \(mode.displayName)"
        case .written: "You wrote it"
        case .digitsSetting: "Filter setting: digits"
        case .learned(let files) where files.isEmpty: "Learned from your edits"
        case .learned(let files): "Learned from " + files.joined(separator: ", ")
        case .fromFile(let file): "From " + file
        case .vocabulary: "Vocabulary"
        }
    }

    /// The person's own rules come first on the card; WorkFlow's safety
    /// rules and Vocabulary fold away below them.
    var isFolded: Bool {
        switch self {
        case .safety, .vocabulary: true
        default: false
        }
    }
}

extension FilterPage {
    /// Every instruction cleanup sends for this filter now, from the same
    /// builder the cleanup request uses. Nil for a deleted filter.
    static func requestInstructions(for selection: CleanupFilterSelection, in defaults: UserDefaults) -> [CleanupInstruction]? {
        guard let snapshot = CustomCleanupFilterStore.snapshot(for: selection, in: defaults) else { return nil }
        return CleanupPromptBuilder.instructions(
            filter: snapshot,
            vocabulary: VocabularyTerms.preferred(VocabularyStore.load()),
            trained: FilterTrainingStore.activeRules(for: snapshot, in: defaults)
        )
    }
}

/// A filter's rules as cleanup sends them, each tagged with where it came
/// from: the person's own and learned rules open, safety and Vocabulary
/// folded.
struct FilterRequestCard: View {
    let instructions: [CleanupInstruction]
    /// Apps rules with their own cleanup style, which add a line for their app.
    var appStyleRules = 0

    private var shown: [CleanupInstruction] { instructions.filter { !$0.source.isFolded } }
    private var safety: [CleanupInstruction] { instructions.filter { $0.source == .safety } }
    private var vocabulary: [CleanupInstruction] { instructions.filter { $0.source == .vocabulary } }

    var body: some View {
        PageCard(title: "What it asks for", detail: "Every rule cleanup sends with this filter: \(Self.summary(instructions)).") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(shown.enumerated()), id: \.offset) { _, instruction in
                    FilterInstructionRow(instruction: instruction)
                }
            }
            if !safety.isEmpty {
                DisclosureGroup("Safety rules and framing (\(safety.count))") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(safety.enumerated()), id: \.offset) { _, instruction in
                            FilterInstructionRow(instruction: instruction, showsTag: false)
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.caption)
            }
            if !vocabulary.isEmpty {
                DisclosureGroup("Vocabulary spellings (\(vocabulary.count))") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(vocabulary.enumerated()), id: \.offset) { _, instruction in
                            FilterInstructionRow(instruction: instruction, showsTag: false)
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.caption)
            }
            if appStyleRules > 0 {
                Text(appStyleRules == 1
                     ? "One Apps rule adds its own style when you dictate into its app."
                     : "\(appStyleRules) Apps rules add their own style when you dictate into their apps.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// "3 yours · 4 built in · 9 safety": how many rules come from where.
    static func summary(_ instructions: [CleanupInstruction]) -> String {
        var yours = 0, fromFiles = 0, learned = 0, builtIn = 0, safety = 0
        for instruction in instructions {
            switch instruction.source {
            case .written, .digitsSetting: yours += 1
            case .fromFile: fromFiles += 1
            case .learned: learned += 1
            case .builtIn: builtIn += 1
            case .safety: safety += 1
            case .vocabulary: break
            }
        }
        return [
            yours > 0 ? "\(yours) yours" : nil,
            fromFiles > 0 ? "\(fromFiles) from your files" : nil,
            learned > 0 ? "\(learned) learned" : nil,
            "\(builtIn) built in",
            "\(safety) safety",
        ].compactMap { $0 }.joined(separator: " · ")
    }
}

/// One instruction and the tag naming where it came from.
struct FilterInstructionRow: View {
    let instruction: CleanupInstruction
    var showsTag = true
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if showsTag {
                Text(instruction.source.tag)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(ThemePalette.chipText(colorScheme))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 6)
                    .frame(height: 18)
                    .background(ThemePalette.chipFill(colorScheme), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            Text(instruction.text)
                .font(showsTag ? .callout : .caption)
                .foregroundStyle(showsTag ? Color.primary : Color.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - How much it changes

/// The share of words a filter changes, over its newest dictations.
struct FilterChangeCard: View {
    let name: String
    let change: FilterChangeShare
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        PageCard(title: "How much it changes", detail: Self.detail(name: name, change: change)) {
            if let share = change.share, let percent = change.percentText {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(percent)
                        .font(.system(size: 28, weight: .semibold).monospacedDigit())
                    Text("of words differ between Heard and Written")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(ThemePalette.chipFill(colorScheme))
                        Capsule().fill(ThemePalette.ink(colorScheme))
                            .frame(width: max(4, proxy.size.width * min(1, share)))
                    }
                }
                .frame(height: 6)
                .accessibilityHidden(true)
            } else {
                Text(Self.notEnough)
                    .font(.callout.weight(.medium))
                Text("\(change.dictations) of \(FilterChangeShare.minimumDictations) so far. It counts dictations cleanup rewrote that kept what was heard.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    static let notEnough = "Not enough dictations yet"

    static func detail(name: String, change: FilterChangeShare) -> String? {
        guard change.share != nil else { return nil }
        return "Across your last \(change.dictations) dictations with \(name). Punctuation and capital letters don’t count."
    }

    /// The overview card's chip: "Changes 23%", or that it needs more.
    static func chip(_ change: FilterChangeShare) -> String {
        change.percentText.map { "Changes \($0)" } ?? "Changes: not enough yet"
    }
}
