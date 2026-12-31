import SwiftUI

/// What History says about one recording, in words: the filter that wrote
/// it and why, how cleanup ran, and the time it saved. The row's chips and
/// the inspector's facts both read from here.
struct DictationFacts {
    let recording: Recording
    var hasAudio = true
    var typingWPM = SpeakingEfficiency.defaultTypingWPM
    /// The saved filters, so a saved filter's row shows the icon it picked.
    var savedFilters: [CustomCleanupFilter] = []

    // MARK: Filter

    /// The filter's name as captured with the recording.
    var filterName: String {
        recording.cleanupFilterName ?? recording.cleanupMode?.displayName ?? CleanupMode.everyday.displayName
    }

    /// A saved filter shows its icon, found by the name History kept: the
    /// recording holds no filter id. A filter since renamed or deleted, or
    /// one saved without an icon, shows its base filter's symbol.
    var filterSymbol: String {
        if let name = recording.cleanupFilterName,
           let filter = savedFilters.first(where: { $0.name == name }) {
            return FilterSymbol.symbol(for: filter)
        }
        return FilterSymbol.symbol(for: recording.cleanupMode ?? .everyday)
    }

    private var pickedByHand: Bool {
        switch recording.cleanupFilterReason {
        case nil, .manual?: true
        default: false
        }
    }

    /// Which filter Auto chose and why. Filters picked by hand show nothing
    /// new, so this reads only for Auto's picks.
    var filterChoiceLabel: String? {
        guard recording.status == .completed,
              !recording.filterWroteNothing,
              let reason = recording.cleanupFilterReason,
              let label = reason.label else { return nil }
        // A learned pick's label already starts with the filter's name.
        if case .learned = reason { return label }
        return "\(filterName) · \(label)"
    }

    /// The row's filter chip: every finished dictation's filter, except
    /// Everyday picked by hand, which is how most dictations are written.
    var filterChip: String? {
        guard recording.mode == .dictation,
              recording.status == .completed,
              !recording.filterWroteNothing,
              recording.cleanupMode != nil || recording.cleanupFilterName != nil else { return nil }
        let isPlainEveryday = recording.cleanupFilterName == nil && (recording.cleanupMode ?? .everyday) == .everyday
        if pickedByHand { return isPlainEveryday ? nil : filterName }
        return "\(filterName) · \(WritingFilterPreferences.autoTitle)"
    }

    /// Why the filter was used, for the inspector.
    var filterReason: String {
        recording.cleanupFilterReason?.label ?? "Picked by hand"
    }

    var filterReasonHelp: String {
        recording.cleanupFilterReason?.explanation ?? "You chose this filter before dictating."
    }

    // MARK: Cleanup

    static let shortSkippedLabel = "Short · AI skipped"

    /// The row's chip for a dictation short enough to paste without AI
    /// cleanup. It is no warning: nothing failed.
    var shortSkippedChip: String? {
        recording.status == .completed && recording.cleanupSource == .shortSkipped ? Self.shortSkippedLabel : nil
    }

    /// The row's warning chip: cleanup kept the original words for all or
    /// part of the dictation, or this month's cost stop paused it.
    var warningChip: String? {
        guard recording.status == .completed else { return nil }
        switch recording.cleanupSource {
        case .rawFallback: return "Original kept"
        case .budgetLimited: return "Cost stop"
        default: return recording.cleanupDisposition?.result == .partlyCleaned ? "Partly cleaned" : nil
        }
    }

    /// What happened to cleanup when not every part came back, for the
    /// cleanup badge's help; empty for older rows and full cleanups.
    private var dispositionNote: String {
        guard let disposition = recording.cleanupDisposition else { return "" }
        let reason = disposition.reason.map { " because \($0.label)" } ?? ""
        switch disposition.result {
        case .cleaned:
            return disposition.retries > 0 ? " It came back on a second try." : ""
        case .partlyCleaned:
            let kept = disposition.failedChunks == 1 ? "1 part" : "\(disposition.failedChunks) parts"
            return " \(kept) of \(disposition.chunks) kept the words as spoken\(reason)."
        case .rawFallback:
            return reason.isEmpty ? "" : " Cleanup failed\(reason)."
        }
    }

    var cleanupBadgeLabel: String? {
        guard recording.status == .completed else { return nil }
        guard let source = recording.cleanupSource else { return nil }
        switch source {
        case .bedrock:
            if let modelID = recording.cleanupModelID,
               let estimate = BedrockPricing.estimateUSD(
                   modelID: modelID,
                   inputTokens: recording.cleanupInputTokens,
                   outputTokens: recording.cleanupOutputTokens
               ) {
                return "Bedrock · \(BedrockPricing.formatUSD(estimate))"
            }
            let tokenCount = (recording.cleanupInputTokens ?? 0) + (recording.cleanupOutputTokens ?? 0)
            return tokenCount > 0 ? "Bedrock · \(tokenCount) tokens" : "Bedrock"
        case .ollama:
            return "Ollama · free"
        case .openAICompatible:
            let tokenCount = (recording.cleanupInputTokens ?? 0) + (recording.cleanupOutputTokens ?? 0)
            return tokenCount > 0 ? "Custom API · \(tokenCount) tokens" : "Custom API"
        case .azureOpenAI, .openAI, .anthropic, .chatGPTPlan, .claudePlan:
            let name = switch source {
            case .azureOpenAI: "Azure OpenAI"
            case .openAI: "OpenAI"
            case .chatGPTPlan: "ChatGPT plan"
            case .claudePlan: "Claude plan credits"
            default: "Anthropic"
            }
            let tokenCount = (recording.cleanupInputTokens ?? 0) + (recording.cleanupOutputTokens ?? 0)
            return tokenCount > 0 ? "\(name) · \(tokenCount) tokens" : name
        case .rawFallback:
            return "Original transcript"
        case .budgetLimited:
            return "Cost stop reached"
        case .shortSkipped:
            return Self.shortSkippedLabel
        case .disabled:
            return recording.cleanupRequested ? "Not cleaned up" : "Cleanup off"
        }
    }

    var cleanupBadgeHelp: String {
        baseCleanupHelp + dispositionNote
    }

    private var baseCleanupHelp: String {
        switch recording.cleanupSource {
        case .bedrock:
            let input = recording.cleanupInputTokens.map(String.init) ?? "unknown"
            let output = recording.cleanupOutputTokens.map(String.init) ?? "unknown"
            return "Transcript cleaned by Bedrock (\(input) input / \(output) output tokens). Audio stayed on this Mac."
        case .ollama:
            return "Transcript cleaned by Ollama. Audio stayed on this Mac."
        case .openAICompatible:
            return "Transcript cleaned by the configured OpenAI-compatible API. Audio stayed on this Mac."
        case .azureOpenAI:
            return "Transcript cleaned by your Azure OpenAI deployment. Audio stayed on this Mac."
        case .openAI:
            return "Transcript cleaned by OpenAI with your API key. Audio stayed on this Mac."
        case .anthropic:
            return "Transcript cleaned by Anthropic with your API key. Audio stayed on this Mac."
        case .chatGPTPlan:
            return "Transcript cleaned by OpenAI through your ChatGPT plan. Audio stayed on this Mac."
        case .claudePlan:
            return "Transcript cleaned by Anthropic with your Claude plan’s API credits. Audio stayed on this Mac."
        case .rawFallback:
            return "AI cleanup didn’t finish, so \(AppIdentity.productName) kept the original transcript.\(hasAudio && recording.mode == .dictation ? " Regenerate tries again while AI cleanup is on." : "")"
        case .budgetLimited:
            return "This month’s estimated-cost stop was reached, so cleanup paused and \(AppIdentity.productName) kept the original transcript."
        case .shortSkipped:
            return "This dictation was \(TranscriptCleanupPipeline.shortDictationWordLimit) words or fewer, so \(AppIdentity.productName) skipped AI cleanup: only the steps on your Mac ran, such as your vocabulary and digits.\(hasAudio ? " Regenerate cleans it up while AI cleanup is on." : "")"
        case .disabled where recording.mode == .meeting:
            return "This is the recognized text with your vocabulary applied. Meetings aren’t sent for AI cleanup."
        case .disabled where recording.cleanupRequested:
            return "AI cleanup didn’t run, so this is the recognized text with your vocabulary applied.\(hasAudio ? " Regenerate cleans it up while AI cleanup is on." : "")"
        case .disabled:
            return "AI cleanup was off, so this is the recognized text with your vocabulary applied."
        case nil:
            return "Cleanup source was not recorded for this older transcription."
        }
    }

    // MARK: Time saved

    /// Minutes saved and how many times faster than the assumed typing
    /// speed, by active speech; nothing for rows not compared.
    var speakingBadgeLabel: String? {
        // A row being regenerated shows its progress, not stale figures.
        guard recording.status == .completed, let sample = recording.speaking?.sample else { return nil }
        return SpeakingFormat.headline(SpeakingTotals(sample), typingWPM: typingWPM)
    }

    var speakingBadgeHelp: String {
        guard let sample = recording.speaking?.sample else { return "" }
        return SpeakingFormat.explanation(sample, typingWPM: typingWPM)
    }

    // MARK: Destination

    /// Where the text went, in a few words, from the evidence kept with it.
    static func deliveryLabel(_ disposition: DictationDisposition?) -> String? {
        switch disposition {
        case .pasteSent?: "Pasted"
        case .pasteFailed?: "Paste failed; copied"
        case .copiedOnly?: "Copied"
        case .savedOnly?: "Saved to History only"
        case .staleSkipped?: "Saved; a newer dictation pasted"
        case .cancelled?: "Saved without pasting"
        case .notInserted?: "Recorded in \(AppIdentity.productName)"
        case .pending?, nil: nil
        }
    }
}

// MARK: - Change marks

/// The words cleanup changed: tokens of the written text that the heard
/// text does not have in the same order, matched with case kept, so a
/// capitalized word reads as a change too.
enum CleanupChangeMarks {
    /// Longer texts are shown without marks; the table below grows with
    /// the product of both lengths.
    static let tokenLimit = 1_500

    static func changedRanges(written: String, heard: String) -> [Range<String.Index>] {
        let writtenTokens = CorrectionText.tokens(written)
        let heardTokens = CorrectionText.tokens(heard)
        guard !writtenTokens.isEmpty,
              writtenTokens.count <= tokenLimit, heardTokens.count <= tokenLimit else { return [] }
        let left = writtenTokens.map(\.exactKey)
        let right = heardTokens.map(\.exactKey)
        let n = left.count, m = right.count
        var table = Array(repeating: Array(repeating: Int32(0), count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                table[i][j] = left[i] == right[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var changed: [Range<String.Index>] = []
        var i = 0, j = 0
        while i < n {
            if j < m, left[i] == right[j] {
                i += 1; j += 1
            } else if j < m, table[i][j + 1] >= table[i + 1][j] {
                j += 1
            } else {
                // Only words are marked: a mark on a lone added period reads as noise.
                if writtenTokens[i].isWord { changed.append(writtenTokens[i].range) }
                i += 1
            }
        }
        return changed
    }

    /// The written text with every changed token marked.
    static func attributed(written: String, heard: String, mark: Color) -> AttributedString {
        attributed(written: written, changes: changedRanges(written: written, heard: heard), mark: mark)
    }

    /// The written text with ranges from `changedRanges` for that same text marked.
    static func attributed(written: String, changes: [Range<String.Index>], mark: Color) -> AttributedString {
        var result = AttributedString(written)
        for range in changes {
            if let attributed = Range(range, in: result) {
                result[attributed].backgroundColor = mark
            }
        }
        return result
    }
}
