import Foundation

enum AppIdentity {
    static let productName = "WorkFlow"
    static let bundleIdentifier = "com.picturesuo.WorkFlow"
    static let legacyBundleIdentifiers = [
        "com.picturesuo.Chat",
        "com.picturesuo.GlowScribe"
    ]
}

enum RenamedAppMigration {
    private static let preferencesMigrationKey = "didMigratePreferencesToWorkFlow"
    static let didMigrateFromChatKey = "didMigrateFromChatIdentity"

    static func migratePreferences(
        target: UserDefaults = .standard,
        legacyDomains: [(identifier: String, values: [String: Any])]? = nil
    ) {
        guard !target.bool(forKey: preferencesMigrationKey) else { return }

        let domains = legacyDomains ?? AppIdentity.legacyBundleIdentifiers.compactMap { identifier in
            UserDefaults.standard.persistentDomain(forName: identifier).map {
                (identifier: identifier, values: $0)
            }
        }

        for domain in domains {
            for (key, value) in domain.values where target.object(forKey: key) == nil {
                target.set(value, forKey: key)
            }
        }

        if domains.contains(where: { $0.identifier == "com.picturesuo.Chat" }) {
            target.set(true, forKey: didMigrateFromChatKey)
        }
        target.set(true, forKey: preferencesMigrationKey)
    }
}
