import Foundation

/// Try a sentence on Auto's page: the filter Auto would pick for these words
/// with the filters and settings saved right now. Like a dictation, the
/// words first go through the Vocabulary rewrite, then the same selector on
/// a capture built the same way. It only reads preferences, so nothing is
/// saved, History is untouched, and nothing leaves this Mac.
struct AutoTrial {
    /// Auto's checks, in the order the selector makes them.
    enum Check: Int {
        case handPick = 1
        case math
        case autoWords
        case whenUnsure
    }

    /// What Auto picks for the words, even while Auto is off.
    let choice: FilterChoice
    /// Off means every dictation uses `handPicked`, whatever `choice` says.
    let isAutoOn: Bool
    let handPicked: CleanupFilterSnapshot
    /// Math and everyday cue scores, when Recognize math and science is in
    /// play; nil when it is off or its filter was deleted.
    let score: SubjectSignals.Score?
    let requiredMargin: Int?

    /// The check that decided: the first one that picked a filter.
    var decidingCheck: Check {
        guard isAutoOn else { return .handPick }
        return Self.check(for: choice.reason)
    }

    /// The check that gives a reason; a hand pick is the first.
    static func check(for reason: FilterChoiceReason) -> Check {
        switch reason {
        case .manual: .handPick
        case .subject: .math
        case .triggers: .autoWords
        case .fallback: .whenUnsure
        }
    }

    /// Nil for blank text: Auto has no words to read.
    static func run(
        _ typed: String,
        in defaults: UserDefaults = .standard,
        vocabulary: [VocabularyEntry] = VocabularyStore.load()
    ) -> AutoTrial? {
        guard !typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let text = VocabularyRewriter.apply(typed, entries: vocabulary)
        let config = FilterAutoSettings.config(in: defaults)
        let score = config.subject.map { $0.signals.score(text) }
        return AutoTrial(
            choice: FilterAutoSelector.resolve(config, text: text),
            isAutoOn: FilterAutoSettings.isEnabled(in: defaults),
            handPicked: CustomCleanupFilterStore.currentSnapshot(in: defaults),
            score: score,
            requiredMargin: config.subject?.margin
        )
    }
}
