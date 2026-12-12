import SwiftUI

extension FilterPage {
    /// Every instruction cleanup sends for this filter now, from the same
    /// builder the cleanup request uses, so the Rules card lists what is
    /// sent. Nil for a deleted filter.
    static func requestInstructions(for selection: CleanupFilterSelection, in defaults: UserDefaults) -> [CleanupInstruction]? {
        guard let snapshot = CustomCleanupFilterStore.snapshot(for: selection, in: defaults) else { return nil }
        return CleanupPromptBuilder.instructions(
            filter: snapshot,
            vocabulary: VocabularyTerms.preferred(VocabularyStore.load()),
            trained: FilterTrainingStore.activeRules(for: snapshot, in: defaults),
            typed: TypedRuleStore.rules(for: snapshot, in: defaults)
        )
    }
}
