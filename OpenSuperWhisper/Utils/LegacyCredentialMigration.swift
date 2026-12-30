import Foundation
import Security

/// Moves provider keys saved under WorkFlow's earlier identities, at every
/// launch. It reads a key's secret only when a legacy item exists: macOS ties
/// keychain access for a build signed without a Team ID to that exact build,
/// so reading the secret from a new build raises a password prompt. Asking
/// whether an item exists reads only its attributes, which raises none.
enum LegacyCredentialMigration {
    static func run() throws {
        var failure: Error?
        if BedrockCredentialStore.hasLegacyAPIKey() {
            do { _ = try BedrockCredentialStore.loadAPIKey() } catch { failure = error }
        }
        if CleanupCredentialStore.hasLegacyAPIKey() {
            do { _ = try CleanupCredentialStore.loadAPIKey() } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    /// Never returns the secret, so the item's access list is not consulted.
    /// An error, such as a locked keychain, reads as absent: the migration
    /// tries again at the next launch.
    static func itemExists(service: String, account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }
}
