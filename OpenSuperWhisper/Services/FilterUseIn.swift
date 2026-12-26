import Foundation

/// Where one dictation is going: the app in front as recording began and,
/// when a Use in rule needs it, the title of that app's focused window.
/// It lives only in memory for that dictation. History keeps the Use in rule
/// that matched, never the title, and nothing here is sent anywhere.
struct DictationContext: Equatable, Sendable {
    var bundleID: String?
    var appName: String?
    var windowTitle: String?
}

/// One place a saved filter is used under Auto: an app, and optionally words
/// its focused window title must contain, such as Google Chrome with “HW”
/// for homework written in Google Docs.
struct FilterUseRule: Codable, Hashable, Sendable, Identifiable {
    var bundleID: String
    var appName: String
    /// Empty means any window of the app.
    var titleWords: String = ""

    /// Two rules with the same app and the same words are the same rule.
    var id: String { bundleID.lowercased() + "\n" + FilterTriggers.key(titleWords) }

    var hasTitleWords: Bool { !FilterTriggers.key(titleWords).isEmpty }

    /// The app must match; title words must appear as whole words, in order,
    /// so “HW” matches “Bio HW 4 - Google Docs” but not “Schwartz lab notes”.
    func matches(_ context: DictationContext) -> Bool {
        guard let bundleID = context.bundleID,
              bundleID.caseInsensitiveCompare(self.bundleID) == .orderedSame else { return false }
        let wanted = FilterTriggers.words(titleWords)
        guard !wanted.isEmpty else { return true }
        let title = FilterTriggers.words(context.windowTitle ?? "")
        guard wanted.count <= title.count else { return false }
        return (0...(title.count - wanted.count)).contains { Array(title[$0..<($0 + wanted.count)]) == wanted }
    }

    /// A rule as its filter's page and History show it.
    var summary: String {
        hasTitleWords ? "\(appName), window title has “\(FilterTriggers.display(titleWords))”" : "\(appName), any window"
    }
}

enum FilterUseIn {
    static let maximumRules = 8
    static let maximumTitleWordsLength = 40
    static let maximumBundleIDLength = 255
    static let maximumAppNameLength = 200

    /// Keeps rules with an app, trims their words, and drops repeats.
    static func sanitized(_ rules: [FilterUseRule]) -> [FilterUseRule] {
        var seen = Set<String>()
        var result: [FilterUseRule] = []
        for var rule in rules {
            rule.bundleID = String(rule.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maximumBundleIDLength))
            rule.appName = String(rule.appName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maximumAppNameLength))
            rule.titleWords = String(FilterTriggers.display(rule.titleWords).prefix(maximumTitleWordsLength))
            if rule.appName.isEmpty { rule.appName = rule.bundleID }
            guard !rule.bundleID.isEmpty, seen.insert(rule.id).inserted else { continue }
            result.append(rule)
            if result.count == maximumRules { break }
        }
        return result
    }

    /// The one filter whose Use in rule fits where the dictation is going.
    /// A rule with title words is more specific than an app-only rule and
    /// beats it; two different filters equally specific is a tie, and a tie
    /// picks nothing, so Auto goes on to its next checks.
    static func match(
        among filters: [CustomCleanupFilter],
        context: DictationContext?
    ) -> (filter: CustomCleanupFilter, rule: FilterUseRule)? {
        guard let context, context.bundleID != nil else { return nil }
        var best: [(filter: CustomCleanupFilter, rule: FilterUseRule)] = []
        var bestSpecificity = -1
        for filter in filters {
            let matching = filter.useIn.filter { $0.matches(context) }
            guard let rule = matching.first(where: \.hasTitleWords) ?? matching.first else { continue }
            let specificity = rule.hasTitleWords ? 1 : 0
            if specificity > bestSpecificity {
                best = [(filter, rule)]
                bestSpecificity = specificity
            } else if specificity == bestSpecificity {
                best.append((filter, rule))
            }
        }
        return best.count == 1 ? best[0] : nil
    }
}
