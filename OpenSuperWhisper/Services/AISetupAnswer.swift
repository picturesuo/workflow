import Foundation

/// Reads the answer a person pastes from their AI. It is untrusted text:
/// nothing in it does anything until the person presses Keep on a change
/// that passed every check.
enum AISetupAnswer {
    static let maximumChanges = 8
    static let maximumRules = 20
    static let ruleLength = 8...200
    /// A rule may not repeat this many words in a row from a dictation.
    static let copiedWords = 8
    static let maximumLength = 100_000

    enum Problem: LocalizedError, Equatable {
        case empty, prompt, noBlock, severalBlocks, unreadable, tooLong, noChanges

        var errorDescription: String? {
            switch self {
            case .empty: "The clipboard has no text. Copy your AI’s answer, then press Paste answer."
            case .prompt: "That has the prompt in it. Copy only your AI’s last answer, then press Paste answer."
            case .noBlock: "No changes found. Copy your AI’s whole answer, with the block that starts with ```workflow."
            case .severalBlocks: "That has more than one block of changes. Copy only your AI’s last answer."
            case .unreadable: "The block of changes can’t be read. Ask your AI to send it again as one ```workflow block."
            case .tooLong: "That is too long to be an answer. Copy only your AI’s last answer."
            case .noChanges: "Your AI proposed no changes."
            }
        }
    }

    struct Parsed {
        /// What the AI wrote above the block.
        let note: String
        /// At most `maximumChanges`, as written.
        let changes: [Any]
        /// How many more there were.
        let unread: Int
    }

    static func parse(_ pasted: String?) throws -> Parsed {
        let text = (pasted ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Problem.empty }
        guard text.utf8.count <= maximumLength else { throw Problem.tooLong }
        guard !text.contains(AISetupPrompt.opening) else { throw Problem.prompt }
        let (block, note) = try block(in: text)
        guard let object = try? JSONSerialization.jsonObject(with: Data(block.utf8)) as? [String: Any],
              let changes = object["changes"] as? [Any] else { throw Problem.unreadable }
        guard !changes.isEmpty else { throw Problem.noChanges }
        return Parsed(
            note: shown(note, limit: 400), changes: Array(changes.prefix(maximumChanges)), unread: max(0, changes.count - maximumChanges)
        )
    }

    /// The one ```workflow block, or the bare object a chat's own button for
    /// copying a code block gives.
    private static func block(in text: String) throws -> (block: String, note: String) {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let starts = lines.indices.filter { lines[$0] == "```workflow" }
        guard starts.count <= 1 else { throw Problem.severalBlocks }
        guard let start = starts.first else {
            guard text.first == "{", text.last == "}" else { throw Problem.noBlock }
            return (text, "")
        }
        guard let end = lines[(start + 1)...].firstIndex(of: "```") else { throw Problem.unreadable }
        return (lines[(start + 1)..<end].joined(separator: "\n"), lines[..<start].joined(separator: " "))
    }

    /// Untrusted words as they may be shown: one line, nothing invisible, cut.
    static func shown(_ text: String, limit: Int = 80) -> String {
        let visible = String(String.UnicodeScalarView(text.unicodeScalars.map { isHidden($0) ? " " : $0 }))
        let line = visible.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > limit ? line.prefix(limit - 1) + "…" : line
    }

    /// A scalar that would make the kept text differ from the text shown.
    static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        // Joins emoji.
        case .format: scalar != "\u{200D}"
        default: false
        }
    }
}

/// One change from an answer that passed every check, with exactly what Keep
/// will save.
struct AISetupProposal: Equatable {
    enum Edit: Equatable {
        case rules(of: LearningTarget, before: [String], after: [String])
        case add(CustomCleanupFilter)
        case remove(CustomCleanupFilter)
    }

    let edit: Edit
    var notes: [String] = []

    /// The rules a row shows as before and after: only what comes or goes
    /// when that is the whole change, else both lists whole, such as for a
    /// new order.
    static func shownRules(before: [String], after: [String]) -> (before: [String], after: [String]) {
        let gone = before.filter { !after.contains($0) }, new = after.filter { !before.contains($0) }
        if after == before + new { return ([], new) }
        if new.isEmpty, !gone.isEmpty, after == before.filter({ !gone.contains($0) }) { return (gone, []) }
        return (before, after)
    }
}

/// What a change does, in the words its row shows.
enum AISetupKind: String {
    case addRule = "add_rule"
    case removeRule = "remove_rule"
    case newFilter = "new_filter"
    case changeFilter = "change_filter"
    case removeFilter = "remove_filter"

    var title: String {
        switch self {
        case .addRule: "Add rule"
        case .removeRule: "Remove rule"
        case .newFilter: "New filter"
        case .changeFilter: "Change filter"
        case .removeFilter: "Remove filter"
        }
    }
}

struct AISetupRefusal: Error, Equatable {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

/// Checks each change of an answer against the filters as they are now, so
/// it runs when the answer is pasted and again at Keep.
struct AISetupChecker {
    let defaults: UserDefaults
    let unticked: Set<String>
    let shownIDs: Set<String>
    /// Every changed dictation read, also the ones the AI did not get.
    let changed: [ChangedDictation]
    let findApp: (String) -> UseInApp?

    static func kind(of change: Any) -> AISetupKind? {
        ((change as? [String: Any])?["do"] as? String).flatMap { AISetupKind(rawValue: $0) }
    }

    /// The filter a change names, for its row.
    static func filterName(of change: Any) -> String {
        let fields = change as? [String: Any]
        let name = (fields?[kind(of: change) == .newFilter ? "name" : "filter"] ?? fields?["do"]) as? String ?? ""
        let shown = AISetupAnswer.shown(name)
        return shown.isEmpty ? "No name" : shown
    }

    func check(_ change: Any) -> Result<AISetupProposal, AISetupRefusal> {
        do {
            guard let fields = change as? [String: Any], let kind = Self.kind(of: change) else {
                throw AISetupRefusal("WorkFlow knows only five kinds of change, and this is not one.")
            }
            return .success(try proposal(kind, fields))
        } catch let refusal as AISetupRefusal {
            return .failure(refusal)
        } catch {
            return .failure(AISetupRefusal(error.localizedDescription))
        }
    }

    private func proposal(_ kind: AISetupKind, _ fields: [String: Any]) throws -> AISetupProposal {
        switch kind {
        case .addRule:
            let target = try listing(fields).learningTarget
            let rules = FilterRules.rules(for: target, in: defaults)
            let rule = try text("rule", fields)
            guard rule.rangeOfCharacter(from: .newlines) == nil, AISetupAnswer.ruleLength.contains(rule.count) else {
                throw AISetupRefusal("A rule is one line of \(AISetupAnswer.ruleLength.lowerBound) to \(AISetupAnswer.ruleLength.upperBound) characters.")
            }
            try checkWords(rule)
            try checkShown(fields["seen_in"])
            guard !FilterRules.contains(rule, in: rules) else { throw AISetupRefusal("This filter already has that rule.") }
            guard rules.count < AISetupAnswer.maximumRules else {
                throw AISetupRefusal("This filter already has \(rules.count) rules; \(AISetupAnswer.maximumRules) is the most.")
            }
            return try rulesEdit(target, before: rules, after: rules + [rule])
        case .removeRule:
            let target = try listing(fields).learningTarget
            let rules = FilterRules.rules(for: target, in: defaults)
            let rule = try text("rule", fields)
            guard let index = rules.firstIndex(of: rule) else { throw AISetupRefusal("This filter has no such rule.") }
            var after = rules
            after.remove(at: index)
            guard !after.isEmpty || target.filterID == nil else {
                throw AISetupRefusal("That is this filter’s only rule. A saved filter needs at least one.")
            }
            return try rulesEdit(target, before: rules, after: after)
        case .newFilter:
            let name = try text("name", fields)
            guard name.rangeOfCharacter(from: .newlines) == nil else { throw AISetupRefusal("A name is one line.") }
            try checkWords(name)
            guard let base = (fields["base"] as? String).flatMap({ CleanupMode(rawValue: $0) }) else {
                throw AISetupRefusal("It names no base style WorkFlow has.")
            }
            let rules = try instructions(fields, replacing: [])
            let (useIn, notes) = try useIn(fields["use_in"])
            let filter = CustomCleanupFilter(
                name: name, baseMode: base, instructions: rules.joined(separator: "\n"), useIn: useIn
            )
            let valid = try CustomCleanupFilterStore.validate(filter, existing: CustomCleanupFilterStore.load(from: defaults))
            return AISetupProposal(edit: .add(valid), notes: notes)
        case .changeFilter:
            let target = try saved(fields, "changed").learningTarget
            let before = FilterRules.rules(for: target, in: defaults)
            return try rulesEdit(target, before: before, after: try instructions(fields, replacing: before))
        case .removeFilter:
            let listing = try saved(fields, "removed")
            guard let filter = CustomCleanupFilterStore.load(from: defaults).first(where: { listing.selection == .custom($0.id) }) else {
                throw AISetupRefusal("No filter has that name.")
            }
            return AISetupProposal(edit: .remove(filter))
        }
    }

    private func rulesEdit(_ target: LearningTarget, before: [String], after: [String]) throws -> AISetupProposal {
        guard before != after else { throw AISetupRefusal("This filter already reads like that.") }
        guard after.joined(separator: "\n").count <= FilterRules.maximumLength else {
            throw CustomCleanupFilterValidationError.instructionsTooLong
        }
        return AISetupProposal(edit: .rules(of: target, before: before, after: after))
    }

    /// The filter the change names, unless there is none or it was unticked.
    private func listing(_ fields: [String: Any]) throws -> FilterListing {
        let name = (fields["filter"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let listing = FilterListing.all(CustomCleanupFilterStore.load(from: defaults))
            .first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw AISetupRefusal("No filter has that name.")
        }
        guard !unticked.contains(listing.id) else { throw AISetupRefusal("You unticked this filter, so your AI can’t change it.") }
        return listing
    }

    private func saved(_ fields: [String: Any], _ done: String) throws -> FilterListing {
        let listing = try listing(fields)
        guard case .custom = listing.selection else { throw AISetupRefusal("Built-in filters can’t be \(done).") }
        return listing
    }

    /// A required text, trimmed, that reads exactly as it will be saved.
    private func text(_ key: String, _ fields: [String: Any]) throws -> String {
        guard let text = (fields[key] as? String)?.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            throw AISetupRefusal("It has no \(key).")
        }
        guard !text.unicodeScalars.contains(where: { $0 != "\n" && AISetupAnswer.isHidden($0) }) else {
            throw AISetupRefusal("It has hidden characters.")
        }
        // Cleanup puts rules between these marks.
        guard !text.contains("<<<"), !text.contains(">>>") else { throw AISetupRefusal("It has <<< or >>> in it.") }
        return text
    }

    /// A filter's whole rules list within Draft's limit, or within the length
    /// and count it already had.
    private func instructions(_ fields: [String: Any], replacing before: [String]) throws -> [String] {
        let rules = FilterRules.lines(try text("instructions", fields))
        let longest = max(FilterAssistantPrompt.draftLength, before.joined(separator: "\n").count)
        guard rules.joined(separator: "\n").count <= longest else {
            throw AISetupRefusal("Its rules are longer than \(longest.formatted()) characters.")
        }
        let most = max(AISetupAnswer.maximumRules, before.count)
        guard rules.count <= most else { throw AISetupRefusal("It has more than \(most) rules.") }
        try checkWords(rules.joined(separator: " "))
        return rules
    }

    private func checkShown(_ seenIn: Any?) throws {
        guard let seenIn else { return }
        guard let ids = seenIn as? [String] else { throw AISetupRefusal("Its list of dictations can’t be read.") }
        let unknown = ids.filter { !shownIDs.contains($0) }
        guard unknown.isEmpty else {
            throw AISetupRefusal("It points to dictations your AI was not shown: \(AISetupAnswer.shown(unknown.joined(separator: ", "))).")
        }
    }

    private func checkWords(_ text: String) throws {
        let runs = Self.runs(of: text)
        guard !runs.isEmpty else { return }
        for dictation in changed {
            for source in [dictation.heard, dictation.written, dictation.kept] where !runs.isDisjoint(with: Self.runs(of: source)) {
                throw AISetupRefusal("It copies \(AISetupAnswer.copiedWords) words in a row from one of your dictations.")
            }
        }
    }

    private static func runs(of text: String) -> Set<[String]> {
        let words = FilterTriggers.words(text), length = AISetupAnswer.copiedWords
        guard words.count >= length else { return [] }
        return Set((0...(words.count - length)).map { Array(words[$0..<($0 + length)]) })
    }

    /// "Slack", or "Google Chrome: Gmail" for words a tab's title has. What
    /// fits no app on this Mac is left off, and a note says so.
    private func useIn(_ value: Any?) throws -> ([FilterUseRule], [String]) {
        guard let value else { return ([], []) }
        guard let places = value as? [String] else { throw AISetupRefusal("Its list of apps can’t be read.") }
        var rules: [FilterUseRule] = [], notes: [String] = []
        // Each name is looked up among the apps on this Mac, so a long list would hold WorkFlow up.
        if places.count > FilterUseIn.maximumRules {
            notes.append("A filter takes \(FilterUseIn.maximumRules) places, so the rest were left off.")
        }
        for place in places.prefix(FilterUseIn.maximumRules) {
            let parts = place.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard let app = findApp(parts[0]) else {
                notes.append("\(AISetupAnswer.shown(parts[0])) is not an app on this Mac, so it was left off.")
                continue
            }
            let words = parts.count > 1 ? parts[1] : ""
            guard parts.count == 1 || (!FilterTriggers.key(words).isEmpty && words.count <= FilterUseIn.maximumTitleWordsLength
                && !words.unicodeScalars.contains(where: AISetupAnswer.isHidden)) else {
                notes.append("\(AISetupAnswer.shown(place)) has no usable tab title words, so it was left off.")
                continue
            }
            rules.append(FilterUseRule(bundleID: app.bundleID, appName: app.name, titleWords: words))
        }
        return (FilterUseIn.sanitized(rules), notes)
    }
}
