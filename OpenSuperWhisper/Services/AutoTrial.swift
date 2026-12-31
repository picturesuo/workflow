import Foundation

/// Try a sentence on the Filters page: the filter Auto would pick for these
/// words, dictated into an app and window title the person names, with the
/// filters and what Auto learned right now. Like a dictation, the words
/// first go through the Vocabulary rewrite, then the same selector on a
/// capture built the same way. It only reads, so nothing is saved, History
/// is untouched, and nothing leaves this Mac.
struct AutoTrial {
    /// Auto's checks, in the order the selector makes them.
    enum Check: Int {
        case handPick = 1
        case useIn
        case autoWords
        case learner
        case whenUnsure
    }

    /// What Auto picks for the words, even while Auto is off.
    let choice: FilterChoice
    /// Off means every dictation uses `handPicked`, whatever `choice` says.
    let isAutoOn: Bool
    let handPicked: CleanupFilterSnapshot
    /// The learner's best filter and how sure it is, even when not sure
    /// enough to switch; nil when it knows no filter.
    let guess: (name: String, guess: AutoGuess)?

    /// The check that decided: the first one that picked a filter.
    var decidingCheck: Check {
        guard isAutoOn else { return .handPick }
        return Self.check(for: choice.reason)
    }

    /// The check that gives a reason; a hand pick is the first.
    static func check(for reason: FilterChoiceReason) -> Check {
        switch reason {
        case .manual: .handPick
        case .useIn: .useIn
        case .triggers: .autoWords
        case .learned, .subject: .learner
        case .fallback: .whenUnsure
        }
    }

    /// Nil for blank text with no app: Auto has nothing to read.
    static func run(
        _ typed: String,
        context: DictationContext? = nil,
        in defaults: UserDefaults = .standard,
        vocabulary: [VocabularyEntry] = VocabularyStore.load(),
        learner: AutoLearner = AutoLearnedStore.shared.learner()
    ) -> AutoTrial? {
        guard !typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || context?.bundleID != nil else { return nil }
        let text = VocabularyRewriter.apply(typed, entries: vocabulary)
        let config = FilterAutoSettings.config(in: defaults)
        let guess = FilterAutoSelector.learnerGuess(config, text: text, context: AutoContext(context), learner: learner)
        return AutoTrial(
            choice: FilterAutoSelector.resolve(config, text: text, context: context, learner: learner),
            isAutoOn: FilterAutoSettings.isEnabled(in: defaults),
            handPicked: CustomCleanupFilterStore.currentSnapshot(in: defaults),
            guess: guess.map { ($0.filter.name, $0.guess) }
        )
    }
}
