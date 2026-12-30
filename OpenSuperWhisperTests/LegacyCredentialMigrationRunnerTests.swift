import Security
import XCTest
@testable import OpenSuperWhisper

/// The launch migration against real Keychain items, on a GitHub Actions
/// runner only: it writes WorkFlow's own items, so on someone's Mac it would
/// replace their keys. Keychain prompts are off for the whole test, so a read
/// that would ask fails instead of waiting: on GitHub's runner macOS answers
/// errSecAuthFailed.
/// WorkFlow's items live in the file-based login keychain, whose prompt switch
/// and access lists exist only in the deprecated SecKeychain API.
final class LegacyCredentialMigrationRunnerTests: XCTestCase {
    private let bedrockAccount = "AWS_BEARER_TOKEN_BEDROCK"
    private let cleanupAccount = CleanupCredentialAccount.openAICompatible.rawValue
    private let current = AppIdentity.bundleIdentifier
    private let legacy = "com.picturesuo.GlowScribe"

    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else {
            throw XCTSkip("Runs only on a GitHub Actions runner: it changes WorkFlow's own Keychain items")
        }
        XCTAssertEqual(SecKeychainSetUserInteractionAllowed(false), errSecSuccess)
        removeItems()
    }

    override func tearDownWithError() throws {
        guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else { return }
        removeItems()
        XCTAssertEqual(SecKeychainSetUserInteractionAllowed(true), errSecSuccess)
    }

    /// The bug this guards: every launch read the Bedrock key, so macOS asked
    /// each newly installed build, which the key's access list did not name
    /// yet, for the keychain password. The stand-in items trust no app, as a
    /// saved key trusts no build it has not seen.
    func testLaunchReadsNoKeyThatAsksWhenNoLegacyItemExists() throws {
        try addItem(service: "\(current).bedrock", account: bedrockAccount, trustingNoApp: true)
        try addItem(service: "\(current).cleanup", account: cleanupAccount, trustingNoApp: true)
        XCTAssertThrowsError(try BedrockCredentialStore.loadAPIKey(), "The stand-in must ask before its secret is read") { error in
            guard case .keychain(let status) = error as? BedrockCredentialStoreError else {
                return XCTFail("Unexpected error \(error)")
            }
            XCTAssertEqual(status, errSecAuthFailed)
        }

        XCTAssertNoThrow(try LegacyCredentialMigration.run())
    }

    func testLaunchMovesLegacyKeysToWorkFlow() throws {
        try addItem(service: "\(legacy).bedrock", account: bedrockAccount, value: "made-up-bedrock")
        try addItem(service: "\(legacy).cleanup", account: cleanupAccount, value: "made-up-cleanup")
        XCTAssertTrue(LegacyCredentialMigration.itemExists(service: "\(legacy).bedrock", account: bedrockAccount))
        XCTAssertTrue(LegacyCredentialMigration.itemExists(service: "\(legacy).cleanup", account: cleanupAccount))

        try LegacyCredentialMigration.run()

        XCTAssertFalse(LegacyCredentialMigration.itemExists(service: "\(legacy).bedrock", account: bedrockAccount))
        XCTAssertFalse(LegacyCredentialMigration.itemExists(service: "\(legacy).cleanup", account: cleanupAccount))
        XCTAssertEqual(try BedrockCredentialStore.loadAPIKey(), "made-up-bedrock")
        XCTAssertEqual(try CleanupCredentialStore.loadAPIKey()?.value, "made-up-cleanup")
    }

    private func addItem(service: String, account: String, value: String = "made-up", trustingNoApp: Bool = false) throws {
        var item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(value.utf8)
        ]
        if trustingNoApp {
            var access: SecAccess?
            XCTAssertEqual(SecAccessCreate("WorkFlow test item" as CFString, [] as CFArray, &access), errSecSuccess)
            item[kSecAttrAccess as String] = try XCTUnwrap(access)
        }
        XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
    }

    private func removeItems() {
        for service in [current, legacy] {
            for (suffix, account) in [("bedrock", bedrockAccount), ("cleanup", cleanupAccount)] {
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: "\(service).\(suffix)",
                    kSecAttrAccount as String: account
                ]
                SecItemDelete(query as CFDictionary)
            }
        }
    }
}
