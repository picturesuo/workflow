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
    /// How the provider's cleanup ended; nil when cleanup was off or the
    /// cost stop was reached.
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
    static let shared = TranscriptCleanupPipeline(connectionWarmer: CleanupConnectionWarmer.warmIfSelected)
    static let safeFailureMessage = "Cleanup failed; local text was used."
    static let partialFailureMessage = "Cleanup failed for part of a dictation; local text was used for that part."

    private let isEnabled: () -> Bool
    private let providerResolver: () throws -> any TranscriptCleanupProviding
    private let vocabularyProvider: () -> [VocabularyEntry]
    private let appRuleProvider: (String?) -> TargetAppRule?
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
    /// Opens the provider's connection ahead of a request. Only the shared
    /// pipeline reaches the network; others do nothing.
    private let connectionWarmer: (CleanupProviderID) -> Void
    private let partCharacterLimit: Int
    /// The provider the latest cleanup reached with a key and budget, so a
    /// warm-up never needs the Keychain; nil until one did, or after a
    /// cleanup found no key or a spent budget.
    private let readyProvider = NSLock()
    private var readyProviderID: CleanupProviderID?

    init(
        isEnabled: @escaping () -> Bool = { AppPreferences.shared.bedrockCleanupEnabled },
        providerResolver: @escaping () throws -> any TranscriptCleanupProviding = {
            try CleanupProviderFactory.makeSelected()
        },
        vocabularyProvider: @escaping () -> [VocabularyEntry] = { VocabularyStore.load() },
        appRuleProvider: @escaping (String?) -> TargetAppRule? = { TargetAppRuleStore.rule(for: $0) },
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
        connectionWarmer: @escaping (CleanupProviderID) -> Void = { _ in },
        partCharacterLimit: Int = TranscriptChunker.defaultCharacterLimit
    ) {
        self.isEnabled = isEnabled
        self.providerResolver = providerResolver
        self.vocabularyProvider = vocabularyProvider
        self.appRuleProvider = appRuleProvider
        self.bedrockBudgetProvider = bedrockBudgetProvider
        self.filterProvider = filterProvider
        self.trainedRulesProvider = trainedRulesProvider
        self.typedRulesProvider = typedRulesProvider
        self.autoConfigProvider = autoConfigProvider
        self.languageProvider = languageProvider
        self.failureRecorder = failureRecorder
        self.connectionWarmer = connectionWarmer
        self.partCharacterLimit = partCharacterLimit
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

    /// Whether `finalize` would clean up a dictation for this app.
    func cleanupRequested(targetBundleID: String?) -> Bool {
        TargetAppRuleStore.cleanupEnabled(rule: appRuleProvider(targetBundleID), globalDefault: isEnabled())
    }

    /// Called as a dictation starts: when it would be cleaned up for this
    /// app by a provider the latest cleanup found ready, opens that
    /// provider's connection while the person speaks.
    func warmConnectionIfRequested(targetBundleID: String?) {
        guard cleanupRequested(targetBundleID: targetBundleID),
              let providerID = readyProvider.withLock({ readyProviderID }) else { return }
        Task.detached(priority: .utility) { [bedrockBudgetProvider, connectionWarmer] in
            if providerID == .bedrock, let budget = await bedrockBudgetProvider(), budget.isExhausted { return }
            connectionWarmer(providerID)
        }
    }

    private func setReadyProvider(_ providerID: CleanupProviderID?) {
        readyProvider.withLock { readyProviderID = providerID }
    }

    func finalize(
        _ rawTranscript: String,
        targetBundleID: String? = nil,
        cleanupOverride: Bool? = nil,
        filterOverride: CleanupFilterSnapshot? = nil,
        filterPlan: CleanupFilterPlan? = nil
    ) async -> TranscriptCleanupOutcome {
        let vocabulary = vocabularyProvider()
        let localTranscript = VocabularyRewriter.apply(rawTranscript, entries: vocabulary)
        let rawTokenEstimate = LocalTokenEstimator.estimate(rawTranscript)
        // A filter given by the caller wins. Auto reads these words on this
        // Mac; a Use in rule was already settled into a fixed plan by the caller.
        let plan = filterOverride.map(CleanupFilterPlan.manual) ?? filterPlan ?? selectedPlan()
        let choice = plan.resolve(text: localTranscript)
        let filter = choice.filter
        let appRule = appRuleProvider(targetBundleID)
        let cleanupEnabled: Bool
        if let cleanupOverride {
            cleanupEnabled = cleanupOverride
        } else {
            cleanupEnabled = TargetAppRuleStore.cleanupEnabled(
                rule: appRule,
                globalDefault: isEnabled()
            )
        }

        guard cleanupEnabled else {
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

        var inputTokens = 0
        var outputTokens = 0
        var hasInputTokens = false
        var hasOutputTokens = false
        var modelID: String?

        do {
            setReadyProvider(nil)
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
            setReadyProvider(provider.providerID)
            let systemPrompt = CleanupPromptBuilder.systemPrompt(
                filter: filter,
                instruction: appRule?.cleanupInstruction,
                vocabulary: VocabularyTerms.preferred(vocabulary),
                trained: trainedRulesProvider(filter),
                typed: typedRulesProvider(filter)
            )
            let chunks = TranscriptChunker.chunks(localTranscript, characterLimit: partCharacterLimit)
            let parts = await Self.clean(chunks, with: provider, systemPrompt: systemPrompt, filter: filter)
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
            // Only finding the provider throws here: nothing was sent.
            print(Self.safeFailureMessage)
            recordFailure(Self.safeFailureMessage)
            let chunkCount = TranscriptChunker.chunks(localTranscript, characterLimit: partCharacterLimit).count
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

    /// The most parts on their way at once. Together they hold at most 4,800
    /// characters, so a provider that takes one request at a time, such as
    /// Ollama, still has a whole dictation's timeout for no more text than that.
    private static let partsAtOnce = 8

    /// How one part ended. All nil for a part that was never sent.
    private struct Part: Sendable {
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
                    // One log for each part: a part whose request was already
                    // retried gets no other try, whatever the others spent.
                    let log = CleanupRetry.Log()
                    var part = Part()
                    do {
                        part.result = try await CleanupRetry.$log.withValue(log) {
                            try await CleanupRetry.clean(
                                chunks[index].text,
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
                    return (index, part)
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

    /// Homework, and a saved filter that asks for it, writes quantities as
    /// digits, which models do not reliably do, so that is finished here. The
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
