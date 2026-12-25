import GRDB
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// Ask: the Apps page and its rules are gone. If a saved rule turned cleanup
/// off for an app, the update turns AI cleanup off and says why once, so no
/// text is sent that was not sent before. A saved per-app style is shown once,
/// so its text can be pasted into a filter. History rows from before still open.
@MainActor
final class RemovedAppRulesTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "RemovedAppRulesTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    /// One rule in the shape the versions with app rules saved it.
    private func rule(_ bundleID: String, _ name: String, cleanup: String = "inherit", paste: String = "appDefault",
                      style: String = "") -> [String: Any] {
        ["id": UUID().uuidString, "bundleID": bundleID, "appName": name,
         "cleanupBehavior": cleanup, "pasteBehavior": paste, "cleanupInstruction": style]
    }

    private func save(_ rules: [[String: Any]]) throws {
        defaults.set(try JSONSerialization.data(withJSONObject: rules), forKey: "targetAppRulesData")
    }

    /// AI cleanup as the app reads it: on when it was never set.
    private var cleanupIsOn: Bool { defaults.object(forKey: "bedrockCleanupEnabled") as? Bool ?? true }

    func testARuleThatKeptAnAppOutOfCleanupTurnsCleanupOffOnce() throws {
        try save([rule("com.apple.Notes", "Notes", cleanup: "disabled"), rule("com.apple.mail", "Mail", cleanup: "enabled")])
        AppPreferences.migrateOldPreferences(in: defaults)

        XCTAssertFalse(cleanupIsOn, "Cleanup was on by default, and Notes was kept out of it")
        XCTAssertEqual(RemovedAppRules.pending(in: defaults), RemovedAppRules(keptFromCleanup: ["Notes"], styles: [], ended: ["Mail"]))

        AppPreferences.migrateOldPreferences(in: defaults)
        XCTAssertNotNil(RemovedAppRules.pending(in: defaults), "Quitting before reading it keeps the notice")

        defaults.set(true, forKey: "bedrockCleanupEnabled")
        defaults.removeObject(forKey: RemovedAppRules.key)
        AppPreferences.migrateOldPreferences(in: defaults)
        XCTAssertTrue(cleanupIsOn, "Turned on again by the person, it stays on")
        XCTAssertNil(RemovedAppRules.pending(in: defaults), "and nothing is said again")
    }

    func testRulesWithNothingToSaySayNothing() throws {
        try save([rule("com.apple.Notes", "Notes"), rule("com.apple.mail", "Mail", cleanup: "enabled", style: "  ")])
        AppPreferences.migrateOldPreferences(in: defaults)
        XCTAssertTrue(cleanupIsOn)
        XCTAssertNil(RemovedAppRules.pending(in: defaults))
    }

    /// Review finding: a rule that kept dictations from pasting into an app,
    /// or cleaned them with AI cleanup off, must not end in silence.
    func testRulesWhoseAppsNowActDifferentlyAreNamed() throws {
        try save([rule("com.tinyspeck.slackmacgap", "Slack", paste: "copyOnly"), rule("com.apple.Terminal", "Terminal", paste: "never"),
                  rule("com.apple.mail", "Mail", cleanup: "enabled")])
        AppPreferences.migrateOldPreferences(in: defaults)
        XCTAssertTrue(cleanupIsOn)
        XCTAssertEqual(RemovedAppRules.pending(in: defaults)?.ended, ["Slack", "Terminal"], "Mail is still cleaned up")

        defaults.set(false, forKey: "bedrockCleanupEnabled")
        try save([rule("com.apple.mail", "Mail", cleanup: "enabled")])
        AppPreferences.migrateOldPreferences(in: defaults)
        XCTAssertEqual(RemovedAppRules.pending(in: defaults)?.ended, ["Mail"])
    }

    /// An entry that cannot be read must not hide one that kept an app out of cleanup.
    func testADamagedRuleDoesNotHideTheOthers() throws {
        try save([["appName": "No bundle"], rule("com.apple.Notes", "", cleanup: "disabled")])
        AppPreferences.migrateOldPreferences(in: defaults)
        XCTAssertFalse(cleanupIsOn)
        XCTAssertEqual(RemovedAppRules.pending(in: defaults)?.keptFromCleanup, ["com.apple.Notes"], "An app without a name is named by its identifier")
    }

    /// No app's dictation goes to AI cleanup after the update that did not
    /// before it: every list of up to three rules over two apps, with cleanup
    /// on, off and never set, for both apps and one without a rule.
    func testNoAppIsSentToCleanupThatWasNotBefore() throws {
        let choices = ["com.apple.Notes", "COM.APPLE.NOTES", "com.apple.mail"].flatMap { app in
            ["inherit", "enabled", "disabled"].map { (app: app, cleanup: $0) }
        }
        var lists: [[(app: String, cleanup: String)]] = [[]]
        var longest = lists
        for _ in 0..<3 {
            longest = longest.flatMap { list in choices.map { list + [$0] } }
            lists += longest
        }
        XCTAssertEqual(lists.count, 820)

        for list in lists {
            for setting in [nil, true, false] as [Bool?] {
                defaults.set(setting, forKey: "bedrockCleanupEnabled")
                defaults.removeObject(forKey: RemovedAppRules.key)
                try save(list.map { rule($0.app, "App", cleanup: $0.cleanup) })
                RemovedAppRules.migrate(in: defaults)
                for app in ["com.apple.notes", "com.apple.mail", "com.apple.textedit"] {
                    // The first rule for an app was the one that counted, whatever its letter case.
                    let sentBefore: Bool = switch list.first(where: { $0.app.lowercased() == app })?.cleanup {
                    case "enabled": true
                    case "disabled": false
                    default: setting ?? true
                    }
                    if cleanupIsOn, !sentBefore {
                        return XCTFail("\(app) is now sent to cleanup: \(list), cleanup \(String(describing: setting))")
                    }
                }
            }
        }
    }

    func testTheNoticeGivesBackEachStyleAndGoesForGood() throws {
        let long = String(String(repeating: "Short sentences, no jargon, dates first. ", count: 13).prefix(499)) + "!"
        try save([rule("com.apple.Notes", "Notes", cleanup: "disabled", style: "Keep bullet points short."),
                  rule("com.apple.mail", "Mail", style: long),
                  rule("com.tinyspeck.slackmacgap", "Slack", paste: "copyOnly")])
        AppPreferences.migrateOldPreferences(in: defaults)

        var copied: [String] = []
        let host = OffscreenHost(RemovedAppRulesNotice(defaults: defaults) { copied.append($0) }, size: CGSize(width: 780, height: 420))
        let texts = AccessibilityTree.withSwiftUITree { AccessibilityTree.texts(in: host.host) }
        XCTAssertTrue(texts.contains { $0.hasPrefix("A rule kept Notes out of AI cleanup, so this update left AI cleanup off.") }, "\(texts)")
        XCTAssertTrue(texts.contains("Dictations into Slack now follow the same paste and cleanup settings as every other app."), "\(texts)")
        XCTAssertTrue(texts.contains("To keep a style, copy it into a filter’s rules and add the app under its Auto conditions."), "\(texts)")
        XCTAssertTrue(texts.contains("Notes: Keep bullet points short."), "\(texts)")
        XCTAssertTrue(texts.contains("Mail: \(long)"), "The whole 500 characters: \(texts)")

        XCTAssertTrue(press("Copy the style for Mail", in: host))
        XCTAssertEqual(copied, [long])

        XCTAssertTrue(press("Got It", in: host))
        XCTAssertNil(RemovedAppRules.pending(in: defaults))
        XCTAssertEqual(AccessibilityTree.withSwiftUITree { AccessibilityTree.texts(in: host.host) }, [])
        withExtendedLifetime(host) {}
    }

    private func press(_ label: String, in host: OffscreenHost<RemovedAppRulesNotice>) -> Bool {
        let pressed = AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: host.host) { HostedAction.spokenText(of: $0) == label }?.press() ?? false
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        host.host.layoutSubtreeIfNeeded()
        return pressed
    }

    func testHistoryRowsAnAppRuleMadeStillOpen() async throws {
        let database = try DatabaseQueue()
        let store = try RecordingStore(
            database: database, recordingsDirectory: Recording.recordingsDirectory,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        for (saved, shown) in [("saved_only", "Saved to History only"), ("copied_only", "Copied")] {
            let row = Recording(id: UUID(), timestamp: Date(), fileName: "\(saved).wav", transcription: "Milk and eggs.",
                                duration: 2, status: .completed, progress: 1)
            try await database.write { db in
                try row.insert(db)
                try DictationSource(recordingID: row.id, disposition: .pasteSent, filter: .builtIn(.everyday), cleanupSource: .disabled).insert(db)
                try db.execute(sql: "UPDATE dictation_sources SET disposition = ? WHERE recordingID = ?", arguments: [saved, row.id])
            }
            let source = try await database.read { try DictationSource.fetchOne($0, key: row.id) }
            let host = OffscreenHost(HistoryInspector(
                recording: row, source: try XCTUnwrap(source), sourceLoaded: true, isPlaying: false, regenerationFilters: [],
                actions: HistoryItemActions(), tab: .constant(.written)
            ), size: CGSize(width: 320, height: 600))
            let texts = AccessibilityTree.withSwiftUITree { AccessibilityTree.texts(in: host.host) }.joined(separator: "\n")
            XCTAssertTrue(texts.contains("Milk and eggs."), texts)
            XCTAssertTrue(texts.contains(shown), texts)
        }
        withExtendedLifetime(store) {}
    }
}
