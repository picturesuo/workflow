import Foundation

/// Token counts and estimated cost of every reply a provider sends, added up
/// as they arrive. History can't hold them: a reply stays billed when WorkFlow
/// refuses it, and when its row is regenerated, deleted or never saved. Only
/// counts are stored, never what was sent or written back.
enum ProviderUsageStore {
    /// What the requests were for, by the preference that keeps their months.
    enum Use: String, CaseIterable {
        case drafting = "filterAssistantUsageData"
        case cleanup = "cleanupUsageData"
    }

    struct MonthUsage: Codable, Equatable {
        var requests = 0
        var inputTokens = 0
        var outputTokens = 0
        var estimatedCostUSD = 0.0
        var unpricedRequests = 0

        mutating func add(_ providerID: CleanupProviderID, modelID: String, inputTokens: Int?, outputTokens: Int?) {
            requests += 1
            self.inputTokens += max(0, inputTokens ?? 0)
            self.outputTokens += max(0, outputTokens ?? 0)
            switch providerID {
            case .ollama:
                break
            case .bedrock:
                if let estimate = BedrockPricing.estimateUSD(modelID: modelID, inputTokens: inputTokens, outputTokens: outputTokens) {
                    estimatedCostUSD += estimate
                } else {
                    unpricedRequests += 1
                }
            case .openAICompatible, .azureOpenAI, .openAI, .anthropic, .claudePlan:
                unpricedRequests += 1
            case .chatGPTPlan:
                // Paid from the plan's allowance; there is no price to add.
                break
            }
        }
    }

    /// When cleanup replies began to be counted here. The tokens of earlier
    /// dictations are only in History.
    static let cleanupStartKey = "cleanupUsageStart"
    private static let retainedMonths = 13
    /// Replies arrive side by side: a long dictation has several parts out at once.
    private static let lock = NSLock()

    static func record(
        _ use: Use,
        providerID: CleanupProviderID,
        modelID: String,
        inputTokens: Int?,
        outputTokens: Int?,
        at date: Date = Date(),
        in defaults: UserDefaults = .standard
    ) {
        lock.withLock {
            var months = load(use, from: defaults)
            months[monthKey(for: date), default: MonthUsage()]
                .add(providerID, modelID: modelID, inputTokens: inputTokens, outputTokens: outputTokens)
            let kept = months.keys.sorted().suffix(retainedMonths)
            months = months.filter { kept.contains($0.key) }
            defaults.set(try? JSONEncoder().encode(months), forKey: use.rawValue)
        }
    }

    static func usage(_ use: Use, since startDate: Date, in defaults: UserDefaults = .standard) -> MonthUsage {
        let startKey = monthKey(for: startDate)
        return load(use, from: defaults)
            .filter { $0.key >= startKey }
            .values
            .reduce(into: MonthUsage()) { total, month in
                total.requests += month.requests
                total.inputTokens += month.inputTokens
                total.outputTokens += month.outputTokens
                total.estimatedCostUSD += month.estimatedCostUSD
                total.unpricedRequests += month.unpricedRequests
            }
    }

    private static func load(_ use: Use, from defaults: UserDefaults) -> [String: MonthUsage] {
        guard let data = defaults.data(forKey: use.rawValue),
              let months = try? JSONDecoder().decode([String: MonthUsage].self, from: data) else { return [:] }
        return months
    }

    private static func monthKey(for date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
    }
}

extension BedrockBudgetStatus {
    /// This month's Bedrock spend, or nil when the stop is off or the model has
    /// no checked price.
    static func current(defaults: UserDefaults = .standard) async -> BedrockBudgetStatus? {
        let prefs = AppPreferences.shared
        guard prefs.bedrockMonthlyBudgetEnabled,
              BedrockPricing.supports(modelID: prefs.bedrockModelID) else { return nil }
        let spent = await RecordingStore.shared.usageThisMonth(defaults: defaults).estimatedCostUSD
        return BedrockBudgetStatus(spentUSD: spent, limitUSD: prefs.bedrockMonthlyBudgetUSD)
    }

    static func currentMonthStart(now: Date = Date()) -> Date {
        let parts = Calendar.current.dateComponents([.year, .month], from: now)
        return Calendar.current.date(from: parts) ?? now
    }
}
