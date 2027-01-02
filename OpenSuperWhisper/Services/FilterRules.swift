import Foundation

/// Each filter's one rules list: plain text, one rule a line. A saved filter
/// keeps it as its own `instructions`; a built-in filter's is kept here.
/// Suggestions wait beside it for Keep or Skip and never reach cleanup.
enum FilterRules {
    /// Named for the rules typed on a filter's page, which were kept here first.
    static let builtInKey = "filterTypedRulesData"
    static let suggestedKey = "filterSuggestedRulesData"
    static let maximumLength = CustomCleanupFilterStore.maximumInstructionLength

    /// What turns on digits written on this Mac when a built-in filter's list
    /// holds it, as the person's own edits once taught it.
    static let digitsRule = "Write numerical quantities as digits without changing any value."

    static func lines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func contains(_ rule: String, in rules: [String]) -> Bool {
        rules.contains { $0.caseInsensitiveCompare(rule) == .orderedSame }
    }

    // MARK: The list

    static func rules(for target: LearningTarget, in defaults: UserDefaults = .standard) -> [String] {
        guard let id = target.filterID else { return load(builtInKey, from: defaults)[target.storageKey] ?? [] }
        return CustomCleanupFilterStore.load(from: defaults).first { $0.id == id }.map { lines($0.instructions) } ?? []
    }

    /// Saves the whole list as written, or throws and saves nothing.
    static func save(_ text: String, for target: LearningTarget, in defaults: UserDefaults = .standard) throws {
        let rules = lines(text)
        let text = rules.joined(separator: "\n")
        guard text.count <= maximumLength else { throw CustomCleanupFilterValidationError.instructionsTooLong }
        if let id = target.filterID {
            guard var filter = CustomCleanupFilterStore.load(from: defaults).first(where: { $0.id == id }) else { return }
            filter.instructions = text
            try CustomCleanupFilterStore.upsert(filter, in: defaults)
        } else {
            update(builtInKey, in: defaults) { $0[target.storageKey] = rules }
        }
    }

    // MARK: Suggestions

    static func suggestions(for target: LearningTarget, in defaults: UserDefaults = .standard) -> [String] {
        load(suggestedKey, from: defaults)[target.storageKey] ?? []
    }

    /// Adds what the filter's list and its waiting suggestions lack; returns
    /// how many were new.
    @discardableResult
    static func suggest(_ rules: [String], for target: LearningTarget, in defaults: UserDefaults = .standard) -> Int {
        let list = self.rules(for: target, in: defaults)
        var added = 0
        update(suggestedKey, in: defaults) { all in
            for rule in rules where !contains(rule, in: list + (all[target.storageKey] ?? [])) {
                all[target.storageKey, default: []].append(rule)
                added += 1
            }
        }
        return added
    }

    static func keep(_ rule: String, for target: LearningTarget, in defaults: UserDefaults = .standard) throws {
        let list = rules(for: target, in: defaults)
        if !contains(rule, in: list) {
            try save((list + [rule]).joined(separator: "\n"), for: target, in: defaults)
        }
        skip(rule, for: target, in: defaults)
    }

    static func skip(_ rule: String, for target: LearningTarget, in defaults: UserDefaults = .standard) {
        update(suggestedKey, in: defaults) { $0[target.storageKey]?.removeAll { $0 == rule } }
    }

    /// A deleted saved filter takes its suggestions with it.
    static func remove(filter id: UUID, in defaults: UserDefaults = .standard) {
        for key in [suggestedKey, builtInKey] {
            update(key, in: defaults) { $0[LearningTarget.storageKey(filter: id)] = nil }
        }
    }

    // MARK: Storage

    private static func load(_ key: String, from defaults: UserDefaults) -> [String: [String]] {
        let saved = SavedList.read([String: ReadableEntries<String>].self, from: defaults.data(forKey: key))
        return (saved.list ?? [:]).mapValues(\.values).filter { !$0.value.isEmpty }
    }

    private static func update(_ key: String, in defaults: UserDefaults, _ change: (inout [String: [String]]) -> Void) {
        let before = load(key, from: defaults)
        var values = before
        change(&values)
        values = values.filter { !$0.value.isEmpty }
        guard values != before else { return }
        SavedList.save(values, over: [String: ReadableEntries<String>].self, current: before, forKey: key, in: defaults)
    }
}

// MARK: - Rules kept apart by earlier versions

extension FilterRules {
    /// A finished file as earlier versions kept it: the rules it suggested,
    /// each kept or still waiting.
    private struct TrainedFile: Decodable {
        struct Rule: Decodable {
            let text: String
            let status: String
        }

        let targetKey: String
        let rules: [Rule]
    }

    static let trainedFilesKey = "filterTrainingFilesData"
    static let learnedKey = "learnedPreferencesData"
    private static let learningKey = "correctionLearningEnabled"

    /// Left behind by what this replaces; none of it holds a rule.
    private static let unusedKeys = [
        learningKey, "learnedPreferencesReviewedEdits", "finishedFolderBookmark", "finishedFolderLearnAutomatically",
        "finishedFolderSuggestAutoWords", "finishedFolderStamps", "finishedFolderUnmatchedStamps",
        "finishedFolderMatchedDictations", "finishedFolderDismissedAutoWords",
    ]

    /// Lists this version could not wholly read are set aside under these.
    static let listKeys = [learnedKey, trainedFilesKey, builtInKey, suggestedKey]

    /// Moves every rule earlier versions kept apart into its filter's list:
    /// typed rules, rules kept from finished files and learned preferences.
    /// One that was not applying, such as a suggestion still waiting or a
    /// preference switched off, waits for Keep or Skip instead. The old data
    /// goes only once the list is saved, so a second run finds nothing and a
    /// rule deleted since stays deleted.
    static func adoptOlderRules(in defaults: UserDefaults = .standard) {
        let wasOn = defaults.object(forKey: learningKey) as? Bool ?? true
        let learned = SavedList.read(ReadableEntries<LearnedPreference>.self, from: defaults.data(forKey: learnedKey))
        let files = SavedList.read(ReadableEntries<TrainedFile>.self, from: defaults.data(forKey: trainedFilesKey))

        var kept: [String: [String]] = [:]
        var waiting: [String: [String]] = [:]
        var digitFilters = Set<UUID>()
        for preference in learned.list?.values ?? [] where preference.isWellFormed {
            let key = preference.target.storageKey
            if wasOn, preference.isEnabled, preference.isApplicable {
                kept[key, default: []].append(preference.instruction)
                if preference.kind == .digits, let id = preference.filterID { digitFilters.insert(id) }
            } else {
                waiting[key, default: []].append(preference.instruction)
            }
        }
        for file in files.list?.values ?? [] {
            for rule in file.rules {
                let text = lines(rule.text).joined(separator: " ")
                guard !text.isEmpty else { continue }
                if wasOn, rule.status == "approved" {
                    kept[file.targetKey, default: []].append(text)
                } else {
                    waiting[file.targetKey, default: []].append(text)
                }
            }
        }
        update(builtInKey, in: defaults) { lists in
            for (key, rules) in kept {
                let isBuiltIn = CleanupMode(rawValue: key) != nil
                for rule in rules where !contains(rule, in: lists[key] ?? []) {
                    let list = (lists[key] ?? []) + [rule]
                    if isBuiltIn, list.joined(separator: "\n").count > maximumLength {
                        waiting[key, default: []].append(rule)
                    } else {
                        lists[key] = list
                    }
                }
            }
        }

        // A saved filter's rules join the ones it was saved with.
        var lists = load(builtInKey, from: defaults)
        var filters = CustomCleanupFilterStore.load(from: defaults)
        let before = filters
        for index in filters.indices {
            let id = filters[index].id, key = LearningTarget.storageKey(filter: id)
            if digitFilters.contains(id) { filters[index].writesDigits = true }
            for rule in lists.removeValue(forKey: key) ?? []
            where !contains(rule, in: lines(filters[index].instructions)) {
                let text = filters[index].instructions + "\n" + rule
                if text.count <= maximumLength {
                    filters[index].instructions = text
                } else {
                    waiting[key, default: []].append(rule)
                }
            }
        }
        if filters != before { CustomCleanupFilterStore.save(filters, to: defaults) }
        for (key, rules) in waiting {
            let list = lists[key]
                ?? filters.first { LearningTarget.storageKey(filter: $0.id) == key }.map { lines($0.instructions) } ?? []
            update(suggestedKey, in: defaults) { all in
                for rule in rules where !contains(rule, in: list + (all[key] ?? [])) { all[key, default: []].append(rule) }
            }
        }
        update(builtInKey, in: defaults) { $0 = lists }

        if !learned.isWhole { SavedList.setAside(learnedKey, in: defaults) }
        if !files.isWhole { SavedList.setAside(trainedFilesKey, in: defaults) }
        for key in [learnedKey, trainedFilesKey] + unusedKeys { defaults.removeObject(forKey: key) }
    }
}
