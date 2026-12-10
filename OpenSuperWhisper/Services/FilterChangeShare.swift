import Foundation

/// How much a filter changes what it hears: of the words in its newest
/// dictations, the share that differ between Heard (the recognizer's words)
/// and Written (what WorkFlow saved). Words are compared without case or
/// punctuation, so a comma or a capital letter is not a change.
struct FilterChangeShare: Equatable {
    /// Only this many of the newest dictations count.
    static let window = 20
    /// Fewer dictations than this give no share.
    static let minimumDictations = 5

    struct Sample: Equatable, Sendable {
        let heard: String
        let written: String
    }

    /// Dictations counted, at most `window`.
    let dictations: Int
    /// Words that were changed, added or removed.
    let changedWords: Int
    /// The longer side's word count, summed over the dictations.
    let words: Int

    /// Nil until `minimumDictations` dictations are counted.
    var share: Double? {
        guard dictations >= Self.minimumDictations, words > 0 else { return nil }
        return Double(changedWords) / Double(words)
    }

    /// The share as a whole percentage, such as "23%", or nil.
    var percentText: String? {
        share.map { "\(Int(($0 * 100).rounded()))%" }
    }

    static let empty = FilterChangeShare(dictations: 0, changedWords: 0, words: 0)

    init(dictations: Int, changedWords: Int, words: Int) {
        self.dictations = dictations
        self.changedWords = changedWords
        self.words = words
    }

    /// Counts the first `window` samples, newest first as History gives them.
    init(samples: [Sample]) {
        var changed = 0
        var words = 0
        let counted = samples.prefix(Self.window)
        for sample in counted {
            let difference = Self.difference(heard: sample.heard, written: sample.written)
            changed += difference.changed
            words += difference.words
        }
        self.init(dictations: counted.count, changedWords: changed, words: words)
    }

    /// For one dictation: the longer side's word count, and how many of
    /// those words are not in the longest run the two sides share in order.
    static func difference(heard: String, written: String) -> (changed: Int, words: Int) {
        let left = CorrectionText.words(heard)
        let right = CorrectionText.words(written)
        let words = max(left.count, right.count)
        return (words - commonSubsequenceLength(left, right), words)
    }

    /// Longest common subsequence length, in two rows so a long dictation
    /// needs memory for its words only.
    private static func commonSubsequenceLength(_ left: [String], _ right: [String]) -> Int {
        guard !left.isEmpty, !right.isEmpty else { return 0 }
        var previous = [Int](repeating: 0, count: right.count + 1)
        var current = previous
        for word in left {
            for (index, other) in right.enumerated() {
                current[index + 1] = word == other ? previous[index] + 1 : max(previous[index + 1], current[index])
            }
            swap(&previous, &current)
        }
        return previous[right.count]
    }
}

extension TranscriptCleanupOutcome.Source {
    /// A provider rewrote the text. Fallbacks, a reached cost stop and
    /// cleanup switched off leave what was heard, so they show nothing
    /// about the filter.
    var rewroteText: Bool {
        switch self {
        case .bedrock, .ollama, .openAICompatible, .azureOpenAI, .openAI, .anthropic, .chatGPTPlan, .claudePlan: true
        case .rawFallback, .budgetLimited, .disabled: false
        }
    }
}
