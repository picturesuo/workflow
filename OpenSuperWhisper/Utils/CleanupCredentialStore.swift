import Foundation
import Security

/// Each key-based provider owns a separate Keychain account, so one provider's
/// key is never sent to another provider's endpoint.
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
}

enum CleanupCredentialStore {
    private static let lock = NSRecursiveLock()
    private static let service = "\(AppIdentity.bundleIdentifier).cleanup"
    private static let legacyServices = AppIdentity.legacyBundleIdentifiers.map { "\($0).cleanup" }

    static func loadAPIKey(for account: CleanupCredentialAccount = .openAICompatible) throws -> String? {
        lock.lock()
        defer { lock.unlock() }

        if let currentValue = try loadAPIKey(service: service, account: account) {
            if account.migratesLegacyIdentities { deleteLegacyAPIKeys(account: account) }
            return currentValue
        }

        guard account.migratesLegacyIdentities else { return nil }
        for legacyService in legacyServices {
            guard let legacyValue = try loadAPIKey(service: legacyService, account: account) else { continue }
            try saveAPIKey(legacyValue, for: account)
            try? deleteAPIKey(service: legacyService, account: account)
            return legacyValue
        }
        return nil
    }

    private static func loadAPIKey(service: String, account: CleanupCredentialAccount) throws -> String? {
        try loadSecret(service: service, account: account.rawValue)
    }

    private static func loadSecret(service: String, account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw BedrockCredentialStoreError.keychain(status) }
        guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
            throw BedrockCredentialStoreError.invalidData
        }
        return value
    }

    static func saveAPIKey(_ value: String, for account: CleanupCredentialAccount = .openAICompatible) throws {
        lock.lock()
        defer { lock.unlock() }

        let token = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if token.isEmpty {
            try deleteAPIKey(for: account)
            return
        }
        try saveSecret(token, account: account.rawValue)
    }

    private static func saveSecret(_ token: String, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else { throw BedrockCredentialStoreError.keychain(updateStatus) }
        var item = query
        attributes.forEach { item[$0.key] = $0.value }
        let addStatus = SecItemAdd(item as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw BedrockCredentialStoreError.keychain(addStatus) }
    }

    static func deleteAPIKey(for account: CleanupCredentialAccount = .openAICompatible) throws {
        lock.lock()
        defer { lock.unlock() }

        try deleteAPIKey(service: service, account: account)
        guard account.migratesLegacyIdentities else { return }
        for legacyService in legacyServices {
            try deleteAPIKey(service: legacyService, account: account)
        }
    }

    private static func deleteLegacyAPIKeys(account: CleanupCredentialAccount) {
        for legacyService in legacyServices {
            try? deleteAPIKey(service: legacyService, account: account)
        }
    }

    private static func deleteAPIKey(service: String, account: CleanupCredentialAccount) throws {
        try deleteSecret(service: service, account: account.rawValue)
    }

    private static func deleteSecret(service: String, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw BedrockCredentialStoreError.keychain(status)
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
        return try loadSecret(service: service, account: chatGPTPlanSessionAccount)
    }

    static func saveChatGPTPlanSession(_ value: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try saveSecret(value, account: chatGPTPlanSessionAccount)
    }

    static func deleteChatGPTPlanSession() throws {
        lock.lock()
        defer { lock.unlock() }
        try deleteSecret(service: service, account: chatGPTPlanSessionAccount)
    }
}

/// Whether each provider has a key stored. Settings asks once when it opens;
/// layout tests pass fixed answers so a render never touches Keychain.
struct StoredCredentialStatus {
    var bedrock: () throws -> Bool
    var cleanup: (CleanupCredentialAccount) -> Bool
    /// The ChatGPT plan sign-in Settings shows; renders pass one kept in
    /// memory so opening Settings in a test never reads Keychain.
    var chatGPTPlan: ChatGPTPlanAccount = .shared

    static let keychain = StoredCredentialStatus(
        bedrock: { try BedrockCredentialStore.loadAPIKey() != nil },
        cleanup: { ((try? CleanupCredentialStore.loadAPIKey(for: $0)) ?? nil) != nil }
    )
}
