import Foundation

/// Rules the person typed on a filter's page, built-in or saved, kept by
/// `LearningTarget.storageKey`. Cleanup sends a filter's own typed rules
/// with that filter only, whether or not learning is on: they are the
/// person's words, not something learned.
enum TypedRuleStore {
    static let dataKey = "filterTypedRulesData"
    static let maximumRulesPerFilter = 20
    static let maximumRuleLength = 200

    static func load(from defaults: UserDefaults = .standard) -> [String: [String]] {
        let saved = SavedList.read([String: ReadableEntries<String>].self, from: defaults.data(forKey: dataKey))
        return (saved.list ?? [:]).compactMapValues { rules in
            let kept = sanitized(rules.values)
            return kept.isEmpty ? nil : kept
        }
    }

    private static func save(_ values: [String: [String]], to defaults: UserDefaults) {
        SavedList.save(
            values.filter { !$0.value.isEmpty }, over: [String: ReadableEntries<String>].self, current: load(from: defaults),
            forKey: dataKey, in: defaults
        )
    }

    static func rules(forKey key: String, in defaults: UserDefaults = .standard) -> [String] {
        load(from: defaults)[key] ?? []
    }

    static func rules(for target: LearningTarget, in defaults: UserDefaults = .standard) -> [String] {
        rules(forKey: target.storageKey, in: defaults)
    }

    /// What cleanup sends for the filter a dictation uses; none for a saved
    /// filter with no identity.
    static func rules(for filter: CleanupFilterSnapshot, in defaults: UserDefaults = .standard) -> [String] {
        guard let key = FilterTrainingStore.storageKey(for: filter) else { return [] }
        return rules(forKey: key, in: defaults)
    }

    /// Adds a typed rule; false when nothing usable was typed or the filter
    /// already has it.
    @discardableResult
    static func add(_ typed: String, to target: LearningTarget, in defaults: UserDefaults = .standard) throws -> Bool {
        guard let rule = cleanRule(typed) else { return false }
        var values = load(from: defaults)
        var rules = values[target.storageKey] ?? []
        guard !rules.contains(where: { $0.caseInsensitiveCompare(rule) == .orderedSame }) else { return false }
        guard rules.count < maximumRulesPerFilter else { throw TypedRuleError.tooMany }
        rules.append(rule)
        values[target.storageKey] = rules
        save(values, to: defaults)
        return true
    }

    static func remove(_ rule: String, from target: LearningTarget, in defaults: UserDefaults = .standard) {
        var values = load(from: defaults)
        guard var rules = values[target.storageKey], let index = rules.firstIndex(of: rule) else { return }
        rules.remove(at: index)
        values[target.storageKey] = rules
        save(values, to: defaults)
    }

    /// A deleted saved filter takes its typed rules with it.
    static func removeTarget(_ key: String, in defaults: UserDefaults = .standard) {
        var values = load(from: defaults)
        guard values.removeValue(forKey: key) != nil else { return }
        save(values, to: defaults)
    }

    /// A copy of a saved filter starts with the rules typed for it.
    static func copyTarget(_ key: String, to newKey: String, in defaults: UserDefaults = .standard) {
        var values = load(from: defaults)
        guard let rules = values[key] else { return }
        values[newKey] = rules
        save(values, to: defaults)
    }

    /// A rule as kept: one line with its spaces collapsed, free of the
    /// markers that delimit it in the cleanup prompt, cut to the length limit.
    static func cleanRule(_ typed: String) -> String? {
        let line = typed
            .replacingOccurrences(of: "<<<", with: "")
            .replacingOccurrences(of: ">>>", with: "")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let rule = String(line.prefix(maximumRuleLength)).trimmingCharacters(in: .whitespaces)
        return rule.isEmpty ? nil : rule
    }

    private static func sanitized(_ rules: [String]) -> [String] {
        var kept: [String] = []
        for rule in rules {
            guard let clean = cleanRule(rule),
                  !kept.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) else { continue }
            kept.append(clean)
            if kept.count == maximumRulesPerFilter { break }
        }
        return kept
    }
}

enum TypedRuleError: LocalizedError, Equatable {
    case tooMany

    var errorDescription: String? {
        switch self {
        case .tooMany:
            "A filter keeps \(TypedRuleStore.maximumRulesPerFilter) rules you typed. Remove one to add another."
        }
    }
}
