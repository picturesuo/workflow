import Foundation

/// What a person who had app rules is told once, after the update that
/// removed them. Saved until they have read it.
struct RemovedAppRules: Codable, Equatable {
    struct Style: Codable, Equatable {
        let app: String
        let text: String
    }

    /// Apps whose rule turned AI cleanup off.
    let keptFromCleanup: [String]
    let styles: [Style]
    /// Apps where the next dictation pastes, or skips AI cleanup, because
    /// the rule that said otherwise is gone.
    let ended: [String]

    static let key = "removedAppRules"
    private static let rulesKey = "targetAppRulesData"

    static func pending(in defaults: UserDefaults = .standard) -> RemovedAppRules? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(RemovedAppRules.self, from: $0) }
    }

    /// Turns the saved rules into the notice and deletes them. If a rule kept
    /// an app out of AI cleanup, AI cleanup goes off, so no app's words are
    /// sent that were not sent before. The rules go last: a launch cut short
    /// before that starts over, and once they are gone, turning cleanup back
    /// on lasts.
    static func migrate(in defaults: UserDefaults) {
        guard let data = defaults.data(forKey: rulesKey) else { return }
        let rules = SavedList.read(ReadableEntries<SavedRule>.self, from: data).list?.values ?? []
        let keptFromCleanup = rules.filter { $0.cleanupBehavior == "disabled" }.map(\.name)
        if !keptFromCleanup.isEmpty { defaults.set(false, forKey: "bedrockCleanupEnabled") }
        let cleanupIsOff = defaults.object(forKey: "bedrockCleanupEnabled") as? Bool == false
        let removed = RemovedAppRules(
            keptFromCleanup: keptFromCleanup,
            styles: rules.compactMap { rule in
                let text = (rule.cleanupInstruction ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : Style(app: rule.name, text: text)
            },
            ended: rules.filter {
                ["copyOnly", "never"].contains($0.pasteBehavior) || ($0.cleanupBehavior == "enabled" && cleanupIsOff)
            }.map(\.name)
        )
        if !(removed.keptFromCleanup + removed.ended).isEmpty || !removed.styles.isEmpty {
            defaults.set(try? JSONEncoder().encode(removed), forKey: key)
        }
        defaults.removeObject(forKey: rulesKey)
    }

    private struct SavedRule: Decodable {
        let bundleID: String
        let appName: String?
        let cleanupBehavior: String?
        let pasteBehavior: String?
        let cleanupInstruction: String?

        var name: String { appName.flatMap { $0.isEmpty ? nil : $0 } ?? bundleID }
    }
}
