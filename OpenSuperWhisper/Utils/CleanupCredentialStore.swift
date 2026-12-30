import Foundation
import Security

/// Each key-based provider owns a separate Keychain account, so one provider's
/// key is never sent to another provider's endpoint. A provider whose address
/// the person types also keeps the key's server; see `SavedCleanupKey`.
enum CleanupCredentialAccount: String, CaseIterable {
    case openAICompatible = "openai-compatible"
    case azureOpenAI = "azure-openai"
    case openAI = "openai"
    case anthropic
    /// A key from the Console organization linked to a Claude plan, which
    /// draws on the plan's monthly API credits.
    case claudePlan = "claude-plan"

    /// Only the OpenAI-compatible key predates the WorkFlow rename.
    var migratesLegacyIdentities: Bool { self == .openAICompatible }

    /// Whether the person types this provider's address, so its key belongs
    /// to one server. The others have one fixed address in the app.
    var hasTypedServer: Bool { self == .openAICompatible || self == .azureOpenAI }
}

/// A provider's key and the one server it may be sent to.
struct SavedCleanupKey: Equatable {
    /// Recorded when the server of an older version's key cannot be told. It
    /// equals no address, so that key is never sent.
    static let unknownServer = ""

    var value: String
    /// Scheme, host and port, as `CleanupProviderFactory.server(for:)` reads
    /// them. Nil for a provider with a fixed address, and for a key an older
    /// version saved until it is first read.
    var server: String?
}

/// The generic-password calls the store makes with a key, so tests can
/// substitute memory. The real calls are tested only on a GitHub Actions
/// runner, by `CleanupKeychainRunnerTests` and
/// `LegacyCredentialMigrationRunnerTests`. `hasLegacyAPIKey` checks the real
/// keychain directly, since only the launch migration asks it.
struct CleanupKeychain {
    var load: (_ service: String, _ account: String) throws -> SavedCleanupKey?
    var save: (_ key: SavedCleanupKey, _ service: String, _ account: String) throws -> Void
    /// Records the server without rewriting the key.
    var setServer: (_ server: String, _ service: String, _ account: String) throws -> Void
    var delete: (_ service: String, _ account: String) throws -> Void

    static let system = CleanupKeychain(
        load: { service, account in
            var query = identity(service, account)
            query[kSecReturnData as String] = true
            query[kSecReturnAttributes as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess else { throw BedrockCredentialStoreError.keychain(status) }
            guard let found = item as? [String: Any],
                  let data = found[kSecValueData as String] as? Data,
                  let value = String(data: data, encoding: .utf8) else {
                throw BedrockCredentialStoreError.invalidData
            }
            let server = (found[kSecAttrGeneric as String] as? Data).map { String(decoding: $0, as: UTF8.self) }
            return SavedCleanupKey(value: value, server: server)
        },
        save: { key, service, account in
            var attributes: [String: Any] = [
                kSecValueData as String: Data(key.value.utf8),
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
            // In the same update as the key, so neither can be left with the
            // other's older value.
            if let server = key.server { attributes[kSecAttrGeneric as String] = Data(server.utf8) }
            let updateStatus = SecItemUpdate(identity(service, account) as CFDictionary, attributes as CFDictionary)
            if updateStatus == errSecSuccess { return }
            guard updateStatus == errSecItemNotFound else { throw BedrockCredentialStoreError.keychain(updateStatus) }
            let item = identity(service, account).merging(attributes) { $1 }
            let addStatus = SecItemAdd(item as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw BedrockCredentialStoreError.keychain(addStatus) }
        },
        setServer: { server, service, account in
            let attributes = [kSecAttrGeneric as String: Data(server.utf8)]
            let status = SecItemUpdate(identity(service, account) as CFDictionary, attributes as CFDictionary)
            guard status == errSecSuccess else { throw BedrockCredentialStoreError.keychain(status) }
        },
        delete: { service, account in
            let status = SecItemDelete(identity(service, account) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw BedrockCredentialStoreError.keychain(status)
            }
        }
    )

    private static func identity(_ service: String, _ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}

enum CleanupCredentialStore {
    private static let lock = NSRecursiveLock()
    private static let service = "\(AppIdentity.bundleIdentifier).cleanup"
    private static let legacyServices = AppIdentity.legacyBundleIdentifiers.map { "\($0).cleanup" }

    /// The key and its server. A key an older version saved has no server
    /// yet: it gets the address in use now, which is the one it has been sent
    /// to, before it is returned. If that cannot be recorded this throws,
    /// since a later address change could otherwise claim the key.
    static func loadAPIKey(
        for account: CleanupCredentialAccount = .openAICompatible,
        in keychain: CleanupKeychain = .system
    ) throws -> SavedCleanupKey? {
        lock.lock()
        defer { lock.unlock() }

        if var key = try keychain.load(service, account.rawValue) {
            if account.hasTypedServer, key.server == nil {
                let server = currentServer(for: account)
                try keychain.setServer(server, service, account.rawValue)
                key.server = server
            }
            if account.migratesLegacyIdentities { deleteLegacyAPIKeys(account: account, in: keychain) }
            return key
        }

        guard account.migratesLegacyIdentities else { return nil }
        for legacyService in legacyServices {
            guard var key = try keychain.load(legacyService, account.rawValue) else { continue }
            key.server = currentServer(for: account)
            try saveAPIKey(key, for: account, in: keychain)
            try? keychain.delete(legacyService, account.rawValue)
            return key
        }
        return nil
    }

    /// Only the OpenAI-compatible key has legacy items; see `migratesLegacyIdentities`.
    static func hasLegacyAPIKey() -> Bool {
        let account = CleanupCredentialAccount.openAICompatible.rawValue
        return legacyServices.contains { LegacyCredentialMigration.itemExists(service: $0, account: account) }
    }

    private static func currentServer(for account: CleanupCredentialAccount) -> String {
        CleanupProviderFactory.server(for: account) ?? SavedCleanupKey.unknownServer
    }

    static func saveAPIKey(
        _ key: SavedCleanupKey,
        for account: CleanupCredentialAccount = .openAICompatible,
        in keychain: CleanupKeychain = .system
    ) throws {
        lock.lock()
        defer { lock.unlock() }

        var key = key
        key.value = key.value.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.value.isEmpty {
            try deleteAPIKey(for: account, in: keychain)
            return
        }
        try keychain.save(key, service, account.rawValue)
    }

    static func deleteAPIKey(
        for account: CleanupCredentialAccount = .openAICompatible,
        in keychain: CleanupKeychain = .system
    ) throws {
        lock.lock()
        defer { lock.unlock() }

        try keychain.delete(service, account.rawValue)
        guard account.migratesLegacyIdentities else { return }
        for legacyService in legacyServices {
            try keychain.delete(legacyService, account.rawValue)
        }
    }

    private static func deleteLegacyAPIKeys(account: CleanupCredentialAccount, in keychain: CleanupKeychain) {
        for legacyService in legacyServices {
            try? keychain.delete(legacyService, account.rawValue)
        }
    }
}

extension CleanupCredentialStore {
    /// The Keychain account that holds the ChatGPT plan sign-in. It is not a
    /// provider key, so it is not a `CleanupCredentialAccount`, and no
    /// "stored key" check or key field ever reads it.
    static let chatGPTPlanSessionAccount = "chatgpt-plan-session"

    static func loadChatGPTPlanSession() throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return try CleanupKeychain.system.load(service, chatGPTPlanSessionAccount)?.value
    }

    static func saveChatGPTPlanSession(_ value: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try CleanupKeychain.system.save(SavedCleanupKey(value: value), service, chatGPTPlanSessionAccount)
    }

    static func deleteChatGPTPlanSession() throws {
        lock.lock()
        defer { lock.unlock() }
        try CleanupKeychain.system.delete(service, chatGPTPlanSessionAccount)
    }
}

/// Whether each provider has a key stored. Settings asks once when it opens;
/// layout tests pass fixed answers so a render never touches Keychain.
struct StoredCredentialStatus {
    var bedrock: () throws -> Bool
    var cleanup: (CleanupCredentialAccount) -> Bool
    /// The server a stored key belongs to; asked only for a stored key whose
    /// provider's address the person types.
    var cleanupServer: (CleanupCredentialAccount) -> String? = { _ in nil }
    /// Where Save & Test and Remove Key read and write.
    var cleanupKeychain: CleanupKeychain = .system
    /// The ChatGPT plan sign-in Settings shows; renders pass one kept in
    /// memory so opening Settings in a test never reads Keychain.
    var chatGPTPlan: ChatGPTPlanAccount = .shared

    static let keychain = StoredCredentialStatus(
        bedrock: { try BedrockCredentialStore.loadAPIKey() != nil },
        cleanup: { ((try? CleanupCredentialStore.loadAPIKey(for: $0)) ?? nil) != nil },
        cleanupServer: { (try? CleanupCredentialStore.loadAPIKey(for: $0))??.server }
    )
}
