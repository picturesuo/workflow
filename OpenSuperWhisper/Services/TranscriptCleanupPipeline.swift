import Foundation

struct TranscriptCleanupOutcome: Equatable {
    enum Source: String, Codable, Equatable, CaseIterable {
        case bedrock
        case ollama
        case openAICompatible = "openai_compatible"
        case azureOpenAI = "azure_openai"
        case openAI = "openai"
        case anthropic
        case chatGPTPlan = "chatgpt_plan"
        case claudePlan = "claude_plan"
        case rawFallback
        case budgetLimited = "budget_limited"
        /// A dictation short enough to skip AI cleanup.
        case shortSkipped = "short_skipped"
        case disabled
    }

    let text: String
    let source: Source
    let inputTokens: Int?
    let outputTokens: Int?
    let modelID: String?
    let cleanupMode: CleanupMode?
    /// Set only when a saved custom filter shaped this cleanup.
    let customFilterName: String?
    let customFilterInstructions: String?
    let rawTokenEstimate: Int?
    let finalTokenEstimate: Int?
    let tokenEstimatorID: String?
    /// The text cleanup received: the recognizer's words after vocabulary.
    let cleanupInput: String?
    /// The mode and filter selected for this dictation, kept even when
    /// cleanup was off and so shaped nothing.
    let selectedFilter: CleanupFilterSnapshot?
    /// Why this dictation used its filter: picked by hand, or what Auto saw.
    let filterReason: FilterChoiceReason?
    /// How the provider's cleanup ended; nil when cleanup was off, the cost
    /// stop was reached or a short dictation skipped it.
    let disposition: CleanupDisposition?

    /// Whether the saved filter that shaped this cleanup writes quantities as digits.
    var customFilterWritesDigits: Bool {
        customFilterName != nil && selectedFilter?.customWritesDigits == true
    }

    /// Whether Auto's math digits choice shaped this cleanup.
    var everyQuantityAsDigits: Bool {
        selectedFilter?.everyQuantityAsDigits == true
    }

    /// What the selected filter had learned, as worded in its request.
    var learnedInstructions: [String]? {
        selectedFilter?.learned.map(\.instruction)
    }

    init(
        text: String,
        source: Source,
        inputTokens: Int?,
        outputTokens: Int?,
        modelID: String?,
        cleanupMode: CleanupMode? = nil,
        customFilterName: String? = nil,
        customFilterInstructions: String? = nil,
        rawTokenEstimate: Int? = nil,
        finalTokenEstimate: Int? = nil,
        tokenEstimatorID: String? = nil,
        cleanupInput: String? = nil,
        selectedFilter: CleanupFilterSnapshot? = nil,
        filterReason: FilterChoiceReason? = nil,
        disposition: CleanupDisposition? = nil
    ) {
        self.text = text
        self.source = source
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.modelID = modelID
        self.cleanupMode = cleanupMode
        self.customFilterName = customFilterName
        self.customFilterInstructions = customFilterInstructions
        self.rawTokenEstimate = rawTokenEstimate
        self.finalTokenEstimate = finalTokenEstimate
        self.tokenEstimatorID = tokenEstimatorID
        self.cleanupInput = cleanupInput
        self.selectedFilter = selectedFilter
        self.filterReason = filterReason
        self.disposition = disposition
    }

    init(
        text: String,
        source: Source,
        inputTokens: Int?,
        outputTokens: Int?,
        modelID: String?,
        filter: CleanupFilterSnapshot,
        rawTokenEstimate: Int?,
        finalTokenEstimate: Int?,
        tokenEstimatorID: String?,
        cleanupInput: String? = nil,
        filterReason: FilterChoiceReason? = nil,
        disposition: CleanupDisposition? = nil
    ) {
        self.init(
            text: text,
            source: source,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            modelID: modelID,
            cleanupMode: filter.mode,
            customFilterName: filter.customName,
            customFilterInstructions: filter.customInstructions,
            rawTokenEstimate: rawTokenEstimate,
            finalTokenEstimate: finalTokenEstimate,
            tokenEstimatorID: tokenEstimatorID,
            cleanupInput: cleanupInput,
            selectedFilter: filter,
            filterReason: filterReason,
            disposition: disposition
        )
    }
}

final class TranscriptCleanupPipeline {
    static let shared = TranscriptCleanupPipeline(
        workingKeyProvider: savedWorkingKey,
        recordWorkingKey: saveWorkingKey,
        connectionWarmer: CleanupConnectionWarmer.warmIfSelected,
        shortWordLimit: shortDictationWordLimit
    )
    static let savedWorkingKey: () -> CleanupProviderID? = {
        AppPreferences.shared.cleanupProviderWithWorkingKey.flatMap(CleanupProviderID.init(rawValue:))
    }
    static let saveWorkingKey: (CleanupProviderID?) -> Void = {
        AppPreferences.shared.cleanupProviderWithWorkingKey = $0?.rawValue
    }
    static let safeFailureMessage = "Cleanup failed."
    static let partialFailureMessage = "Cleanup failed for part of a dictation."
    /// A dictation of this many recognized words or fewer skips AI cleanup:
    /// the cloud round trip, about 0.8 s, was most of its wait, and so few
    /// words have little for the AI to fix.
    static let shortDictationWordLimit = 8

    private let isEnabled: () -> Bool
    private let providerResolver: () throws -> any TranscriptCleanupProviding
    private let vocabularyProvider: () -> [VocabularyEntry]
    private let bedrockBudgetProvider: () async -> BedrockBudgetStatus?
    private let filterProvider: () -> CleanupFilterSnapshot
    /// Rules approved from finished files for the filter a dictation uses,
    /// read when it is cleaned up, as Vocabulary is.
    private let trainedRulesProvider: (CleanupFilterSnapshot) -> [CleanupTrainedRule]
    /// Rules typed on the page of the filter a dictation uses, read when it
    /// is cleaned up.
    private let typedRulesProvider: (CleanupFilterSnapshot) -> [String]
    /// Auto's choices, or nil when a filter was picked by hand.
    private let autoConfigProvider: () -> FilterAutoConfig?
    /// The dictation language's code, or "auto".
    private let languageProvider: () -> String
    /// Records the last cleanup failure, or clears it with nil.
    private let failureRecorder: (String?) -> Void
    /// The selected provider, read from settings without loading a key.
    private let selectedProviderID: () -> CleanupProviderID
    /// The provider whose key last brought back a cleaned part, or nil, and
    /// how a cleanup records it. Only the shared pipeline keeps it across
    /// launches; others remember nothing, so they warm nothing.
    private let workingKeyProvider: () -> CleanupProviderID?
    private let recordWorkingKey: (CleanupProviderID?) -> Void
    /// Opens the provider's connection ahead of a request. Only the shared
    /// pipeline reaches the network; others do nothing.
    private let connectionWarmer: (CleanupProviderID) -> Void
    /// Whether the selected provider runs on this Mac, read from settings.
    private let isOnThisMac: () -> Bool
    /// The most recognized words a dictation asking to skip short ones can
    /// have and still skip cleanup. Only the shared pipeline skips any, so a
    /// test's short phrase still reaches its provider.
    let shortWordLimit: Int

    init(
        isEnabled: @escaping () -> Bool = { AppPreferences.shared.bedrockCleanupEnabled },
        providerResolver: @escaping () throws -> any TranscriptCleanupProviding = {
            try CleanupProviderFactory.makeSelected()
        },
        vocabularyProvider: @escaping () -> [VocabularyEntry] = { VocabularyStore.load() },
        bedrockBudgetProvider: @escaping () async -> BedrockBudgetStatus? = {
            await BedrockBudgetStatus.current()
        },
        filterProvider: @escaping () -> CleanupFilterSnapshot = {
            CustomCleanupFilterStore.currentSnapshot()
        },
        trainedRulesProvider: @escaping (CleanupFilterSnapshot) -> [CleanupTrainedRule] = {
            FilterTrainingStore.activeRules(for: $0)
        },
        typedRulesProvider: @escaping (CleanupFilterSnapshot) -> [String] = {
            TypedRuleStore.rules(for: $0)
        },
        autoConfigProvider: @escaping () -> FilterAutoConfig? = {
            FilterAutoSettings.currentConfig()
        },
        languageProvider: @escaping () -> String = { AppPreferences.shared.whisperLanguage },
        failureRecorder: @escaping (String?) -> Void = { message in
            AppPreferences.shared.bedrockLastErrorMessage = message
            AppPreferences.shared.bedrockLastErrorDate = message == nil ? nil : Date()
        },
        selectedProviderID: @escaping () -> CleanupProviderID = { CleanupProviderFactory.selectedProviderID() },
        workingKeyProvider: @escaping () -> CleanupProviderID? = { nil },
        recordWorkingKey: @escaping (CleanupProviderID?) -> Void = { _ in },
        connectionWarmer: @escaping (CleanupProviderID) -> Void = { _ in },
        isOnThisMac: @escaping () -> Bool = { CleanupProviderFactory.selectedDestination().isOnThisMac },
        shortWordLimit: Int = 0
    ) {
        self.isEnabled = isEnabled
        self.providerResolver = providerResolver
        self.vocabularyProvider = vocabularyProvider
        self.bedrockBudgetProvider = bedrockBudgetProvider
        self.filterProvider = filterProvider
        self.trainedRulesProvider = trainedRulesProvider
        self.typedRulesProvider = typedRulesProvider
        self.autoConfigProvider = autoConfigProvider
        self.languageProvider = languageProvider
        self.failureRecorder = failureRecorder
        self.selectedProviderID = selectedProviderID
        self.workingKeyProvider = workingKeyProvider
        self.recordWorkingKey = recordWorkingKey
        self.connectionWarmer = connectionWarmer
        self.isOnThisMac = isOnThisMac
        self.shortWordLimit = shortWordLimit
    }

    /// The filter a dictation stopped now would use, captured once per
    /// dictation. Under Auto it is the fallback until the words are known.
    func selectedFilter() -> CleanupFilterSnapshot {
        selectedPlan().provisionalFilter
    }

    /// How a dictation stopped now chooses its filter, captured once per
    /// dictation so later edits cannot change it.
    func selectedPlan() -> CleanupFilterPlan {
        if let config = autoConfigProvider() { return .auto(config) }
        return .manual(filterProvider())
    }

    /// Whether `finalize` would clean up a dictation, unless it is a short
    /// one asking to skip cleanup.
    func cleanupRequested() -> Bool { isEnabled() }

    /// Called as every dictation starts, the first after launch included:
    /// when it would be cleaned up by the selected provider and that
    /// provider's key has worked before, opens its connection while the
    /// person speaks. It reads only settings, never the Keychain, so a Mac
    /// where no key has worked sends nothing. Its length is not known yet,
    /// so a dictation that turns out short opens it too.
    func warmConnectionIfRequested() {
        let providerID = selectedProviderID()
        guard cleanupRequested(), workingKeyProvider() == providerID else { return }
        Task.detached(priority: .utility) { [bedrockBudgetProvider, connectionWarmer] in
            if providerID == .bedrock, let budget = await bedrockBudgetProvider(), budget.isExhausted { return }
            connectionWarmer(providerID)
        }
    }

    /// Called as a dictation recognized while it is recorded starts, so its
    /// finished sentences can be cleaned up while the person still speaks.
    /// Nil when cleanup is off or the selected provider runs on this Mac,
    /// where requests would wait for one another and for the recognizer.
    /// `context` is read at the first piece recognized.
    func beginEarlyCleanup(context: @escaping @MainActor () -> DictationContext?) -> EarlyCleanup? {
        guard cleanupRequested(), !isOnThisMac() else { return nil }
        return EarlyCleanup(pipeline: self, context: context)
    }

    /// What an early part is sent with, or nil when none may be sent: cleanup
    /// was turned off, the provider runs on this Mac, it has no usable key,
    /// or Bedrock's monthly stop is reached.
    func earlyConnection(context: DictationContext?) async -> EarlyCleanup.Connection? {
        guard cleanupRequested(), !isOnThisMac(), let provider = try? providerResolver() else { return nil }
        if provider.providerID == .bedrock, let budget = await bedrockBudgetProvider(), budget.isExhausted { return nil }
        return EarlyCleanup.Connection(
            provider: provider,
            vocabulary: vocabularyProvider(),
            plan: selectedPlan().applying(context)
        )
    }

    /// Whether a dictation's next early part may still go to `providerID`:
    /// cleanup is on and that provider, not one on this Mac, is selected.
    func sendsEarly(with providerID: CleanupProviderID) -> Bool {
        cleanupRequested() && !isOnThisMac() && selectedProviderID() == providerID
    }

    /// The instructions every part of a dictation cleaned with `filter` carries.
    func systemPrompt(filter: CleanupFilterSnapshot, vocabulary: [VocabularyEntry]) -> String {
        CleanupPromptBuilder.systemPrompt(
            filter: filter,
            vocabulary: VocabularyTerms.preferred(vocabulary),
            trained: trainedRulesProvider(filter),
            typed: typedRulesProvider(filter)
        )
    }

    /// `early` holds the parts sent while the dictation was recorded. Their
    /// replies are used only when they are what this call would have sent;
    /// otherwise they are cancelled and the whole text is cleaned up here.
    func finalize(
        _ rawTranscript: String,
        cleanupOverride: Bool? = nil,
        filterOverride: CleanupFilterSnapshot? = nil,
        filterPlan: CleanupFilterPlan? = nil,
        skipsShortDictation: Bool = false,
        early: EarlyCleanup? = nil
    ) async -> TranscriptCleanupOutcome {
        defer { early?.cancel() }
        let vocabulary = vocabularyProvider()
        let localTranscript = VocabularyRewriter.apply(rawTranscript, entries: vocabulary)
        let rawTokenEstimate = LocalTokenEstimator.estimate(rawTranscript)
        // A filter given by the caller wins. Auto reads these words on this
        // Mac; a Use in rule was already settled into a fixed plan by the caller.
        let plan = filterOverride.map(CleanupFilterPlan.manual) ?? filterPlan ?? selectedPlan()
        let choice = plan.resolve(text: localTranscript)
        let filter = choice.filter

        guard cleanupOverride ?? cleanupRequested() else {
            return TranscriptCleanupOutcome(
                text: localTranscript,
                source: .disabled,
                inputTokens: nil,
                outputTokens: nil,
                modelID: nil,
                rawTokenEstimate: rawTokenEstimate,
                finalTokenEstimate: LocalTokenEstimator.estimate(localTranscript),
                tokenEstimatorID: LocalTokenEstimator.identifier,
                cleanupInput: localTranscript,
                selectedFilter: filter,
                filterReason: choice.reason
            )
        }

        // Whatever ends a requested cleanup, its text holds no "um".
        let removesHesitation = HesitationFilter.applies(toLanguage: languageProvider(), text: localTranscript)
        func withoutHesitation(_ text: String) -> String {
            removesHesitation ? HesitationFilter.apply(text, spoken: localTranscript) : text
        }
        let fallbackText = withoutHesitation(localTranscript)

        // Counted as recognized, before Words or the um removal change them.
        // Only the steps on this Mac run, the filter's digits among them.
        // Digits come after the um removal, so "one hundred um twenty"
        // reads as 120, not 100 and 20; the number check reads the same text.
        if skipsShortDictation,
           rawTranscript.split(whereSeparator: \.isWhitespace).count <= shortWordLimit {
            let shortText = Self.digits(fallbackText, source: fallbackText, filter: filter)
            return TranscriptCleanupOutcome(
                text: shortText,
                source: .shortSkipped,
                inputTokens: nil,
                outputTokens: nil,
                modelID: nil,
                filter: filter,
                rawTokenEstimate: rawTokenEstimate,
                finalTokenEstimate: LocalTokenEstimator.estimate(shortText),
                tokenEstimatorID: LocalTokenEstimator.identifier,
                cleanupInput: localTranscript,
                filterReason: choice.reason
            )
        }

        var inputTokens = 0
        var outputTokens = 0
        var hasInputTokens = false
        var hasOutputTokens = false
        var modelID: String?

        do {
            let provider = try providerResolver()
            if provider.providerID == .bedrock,
               let budget = await bedrockBudgetProvider(),
               budget.isExhausted {
                clearFailure()
                print("Monthly Bedrock limit reached; using local text until next month.")
                return TranscriptCleanupOutcome(
                    text: fallbackText,
                    source: .budgetLimited,
                    inputTokens: nil,
                    outputTokens: nil,
                    modelID: AppPreferences.shared.bedrockModelID,
                    filter: filter,
                    rawTokenEstimate: rawTokenEstimate,
                    finalTokenEstimate: LocalTokenEstimator.estimate(fallbackText),
                    tokenEstimatorID: LocalTokenEstimator.identifier,
                    cleanupInput: localTranscript,
                    filterReason: choice.reason
                )
            }
            let systemPrompt = systemPrompt(filter: filter, vocabulary: vocabulary)
            let chunks: [TranscriptChunk]
            let parts: [Part]
            if let taken = await early?.take(
                localTranscript, provider: provider, filter: filter, systemPrompt: systemPrompt
            ) {
                let restChunks = TranscriptChunker.chunks(taken.rest, characterLimit: provider.earlyPartCharacterLimit)
                let restParts = await Self.clean(restChunks, with: provider, systemPrompt: systemPrompt, filter: filter)
                var earlyParts: [Part] = []
                for task in taken.parts { earlyParts.append(await task.value) }
                chunks = taken.chunks + restChunks
                parts = earlyParts + restParts
            } else {
                chunks = TranscriptChunker.chunks(localTranscript, characterLimit: provider.partCharacterLimit)
                parts = await Self.clean(chunks, with: provider, systemPrompt: systemPrompt, filter: filter)
            }
            if parts.contains(where: { $0.result != nil }) { recordWorkingKey(provider.providerID) }
            var cleanedTranscript = ""
            for (chunk, part) in zip(chunks, parts) {
                if let result = part.result {
                    cleanedTranscript += Self.digits(result.text, source: chunk.text, filter: filter)
                    if let value = result.inputTokens {
                        inputTokens += value
                        hasInputTokens = true
                    }
                    if let value = result.outputTokens {
                        outputTokens += value
                        hasOutputTokens = true
                    }
                    modelID = result.modelID
                } else {
                    cleanedTranscript += chunk.text
                }
                cleanedTranscript += chunk.separatorAfter
            }
            let disposition = CleanupDisposition(
                chunks: chunks.count,
                failedChunks: parts.filter { $0.result == nil }.count,
                retries: parts.map(\.retries).reduce(0, +),
                reason: parts.lazy.compactMap(\.failure).first
            )
            let finalText = disposition.result == .rawFallback
                ? fallbackText
                : withoutHesitation(cleanedTranscript.trimmingCharacters(in: .whitespacesAndNewlines))
            switch disposition.result {
            case .cleaned:
                clearFailure()
            case .partlyCleaned:
                print(Self.partialFailureMessage)
                recordFailure(Self.partialFailureMessage)
            case .rawFallback:
                print(Self.safeFailureMessage)
                recordFailure(Self.safeFailureMessage)
            }
            return TranscriptCleanupOutcome(
                text: finalText,
                source: disposition.result == .rawFallback ? .rawFallback : provider.providerID.outcomeSource,
                inputTokens: hasInputTokens ? inputTokens : nil,
                outputTokens: hasOutputTokens ? outputTokens : nil,
                modelID: modelID,
                filter: filter,
                rawTokenEstimate: rawTokenEstimate,
                finalTokenEstimate: LocalTokenEstimator.estimate(finalText),
                tokenEstimatorID: LocalTokenEstimator.identifier,
                cleanupInput: localTranscript,
                filterReason: choice.reason,
                disposition: disposition
            )
        } catch {
            // Only finding the provider throws here: nothing was sent. With
            // no usable key, the next dictation start opens no connection.
            recordWorkingKey(nil)
            print(Self.safeFailureMessage)
            recordFailure(Self.safeFailureMessage)
            let chunkCount = TranscriptChunker.chunks(localTranscript).count
            return TranscriptCleanupOutcome(
                text: fallbackText,
                source: .rawFallback,
                inputTokens: nil,
                outputTokens: nil,
                modelID: nil,
                filter: filter,
                rawTokenEstimate: rawTokenEstimate,
                finalTokenEstimate: LocalTokenEstimator.estimate(fallbackText),
                tokenEstimatorID: LocalTokenEstimator.identifier,
                cleanupInput: localTranscript,
                filterReason: choice.reason,
                disposition: CleanupDisposition(
                    chunks: max(1, chunkCount),
                    failedChunks: max(1, chunkCount),
                    retries: 0,
                    reason: CleanupFailureReason(error)
                )
            )
        }
    }

    /// The most parts on their way at once. In parts of 600 they hold at most
    /// 4,800 characters, so a provider that takes one request at a time, such
    /// as Ollama, still has one timeout for no more text than that.
    private static let partsAtOnce = 8

    /// How one part ended. All nil for a part that was never sent.
    struct Part: Sendable {
        var result: CleanupProviderResult?
        var failure: CleanupFailureReason?
        var retries = 0
    }

    /// Cleans the parts side by side, so a long dictation waits for its
    /// slowest part and not for all of them in turn. After a failure that
    /// would fail every part, and after a cancel, no other part is sent.
    private static func clean(
        _ chunks: [TranscriptChunk],
        with provider: any TranscriptCleanupProviding,
        systemPrompt: String,
        filter: CleanupFilterSnapshot
    ) async -> [Part] {
        let correctedPrompt = CleanupPromptBuilder.correctedPrompt(systemPrompt)
        var parts = [Part](repeating: Part(), count: chunks.count)
        await withTaskGroup(of: (Int, Part).self) { group in
            var unsent = chunks.indices
            func sendNext() {
                guard !Task.isCancelled, let index = unsent.popFirst() else { return }
                group.addTask {
                    (index, await cleanPart(
                        chunks[index].text, with: provider, systemPrompt: systemPrompt,
                        correctedPrompt: correctedPrompt, filter: filter
                    ))
                }
            }
            for _ in 0..<partsAtOnce { sendNext() }
            for await (index, part) in group {
                parts[index] = part
                if part.failure?.triesNextChunk == false { unsent = 0..<0 }
                sendNext()
            }
        }
        return parts
    }

    /// Sends one part, and once more if its reply could not be used.
    static func cleanPart(
        _ text: String,
        with provider: any TranscriptCleanupProviding,
        systemPrompt: String,
        correctedPrompt: String,
        filter: CleanupFilterSnapshot
    ) async -> Part {
        // One log for each part: a part whose request was already
        // retried gets no other try, whatever the others spent.
        let log = CleanupRetry.Log()
        var part = Part()
        do {
            part.result = try await CleanupRetry.$log.withValue(log) {
                try await CleanupRetry.clean(
                    text,
                    with: provider,
                    systemPrompt: systemPrompt,
                    correctedPrompt: correctedPrompt,
                    filter: filter
                )
            }
        } catch {
            part.failure = Task.isCancelled ? .other : CleanupFailureReason(error)
        }
        part.retries = log.retries
        return part
    }

    /// Homework, and a saved filter that asks for it, writes quantities as
    /// digits, which models do not reliably do, so that is finished here,
    /// for a short dictation that skipped the model too. The
    /// guard checks the result again, and a rewrite it refuses keeps the
    /// model's own text. The math digits choice permits number formatting
    /// for this local, exact conversion even under Everyday or Technical,
    /// whose guard otherwise refuses any digit for a spoken number; the
    /// provider's reply was already checked under the filter's own rules.
    private static func digits(_ text: String, source: String, filter: CleanupFilterSnapshot) -> String {
        guard filter.writesDigits else { return text }
        let formatted = HomeworkNumberFormatter.format(text, everyQuantity: filter.everyQuantityAsDigits)
        guard formatted != text,
              let checked = try? CleanupGuard.postprocess(
                  formatted, source: source, mode: filter.mode,
                  allowsNumberFormatting: filter.allowsNumberFormatting || filter.everyQuantityAsDigits
              ) else { return text }
        return checked
    }

    private func recordFailure(_ message: String) {
        failureRecorder(message)
    }

    private func clearFailure() {
        failureRecorder(nil)
    }
}

struct BedrockBudgetStatus: Equatable {
    let spentUSD: Double
    let limitUSD: Double

    var isExhausted: Bool {
        limitUSD > 0 && spentUSD >= limitUSD
    }
}
