import AppKit
import XCTest
@testable import OpenSuperWhisper

final class DiskSpaceUtilTests: XCTestCase {

    func testHasEnoughFreeSpace_aboveThreshold_returnsTrue() {
        XCTAssertTrue(DiskSpaceUtil.hasEnoughFreeSpace(freeSpace: 10_000_000_001))
    }

    func testHasEnoughFreeSpace_exactlyThreshold_returnsTrue() {
        XCTAssertTrue(DiskSpaceUtil.hasEnoughFreeSpace(freeSpace: 10_000_000_000))
    }

    func testHasEnoughFreeSpace_belowThreshold_returnsFalse() {
        XCTAssertFalse(DiskSpaceUtil.hasEnoughFreeSpace(freeSpace: 9_999_999_999))
        XCTAssertFalse(DiskSpaceUtil.hasEnoughFreeSpace(freeSpace: 0))
    }

    func testDiskSpaceError_hasUserFacingMessage() {
        let message = DiskSpaceError().errorDescription
        XCTAssertNotNil(message)
        XCTAssertTrue(message!.contains("10 GB"))
    }
}

final class RenamedAppMigrationTests: XCTestCase {

    func testPreferencesMigrationCopiesLegacyValuesWithoutOverwritingWorkFlowValues() throws {
        let suiteName = testSuiteName("workflow-migration-test")
        let target = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { target.removePersistentDomain(forName: suiteName) }

        target.set("eu-west-1", forKey: "bedrockRegion")
        RenamedAppMigration.migratePreferences(
            target: target,
            legacyDomains: [
                (
                    identifier: "com.picturesuo.Chat",
                    values: ["bedrockRegion": "us-east-1", "launchAtLogin": true]
                )
            ]
        )

        XCTAssertEqual(target.string(forKey: "bedrockRegion"), "eu-west-1")
        XCTAssertTrue(target.bool(forKey: "launchAtLogin"))

        target.set(false, forKey: "launchAtLogin")
        RenamedAppMigration.migratePreferences(
            target: target,
            legacyDomains: [
                (identifier: "com.picturesuo.Chat", values: ["launchAtLogin": true])
            ]
        )
        XCTAssertFalse(target.bool(forKey: "launchAtLogin"))
        XCTAssertTrue(target.bool(forKey: RenamedAppMigration.didMigrateFromChatKey))
    }

    private func openHistory(in root: URL) throws -> [String] {
        let suiteName = testSuiteName("workflow-migration-test")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var folders = OldAppFolders(applicationSupport: root, defaults: defaults)
        folders.isRunning = { _ in false }
        return try folders.openHistory().read { try String.fetchAll($0, sql: "SELECT transcription FROM recordings") }
    }

    func testApplicationSupportMigrationCopiesMissingDataWithoutDeletingLegacyData() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("workflow-migration-test-\(UUID().uuidString)")
        let currentDirectory = root.appendingPathComponent(AppIdentity.bundleIdentifier)
        defer { try? fileManager.removeItem(at: root) }
        let legacyDirectory = try OldAppFixture.make(
            "com.picturesuo.Chat", in: root, texts: ["book the dentist"], others: ["notes.txt": "legacy notes"]
        )
        try fileManager.createDirectory(at: currentDirectory, withIntermediateDirectories: true)
        let currentNotes = currentDirectory.appendingPathComponent("notes.txt")
        try Data("workflow notes".utf8).write(to: currentNotes)

        XCTAssertEqual(try openHistory(in: root), ["book the dentist"])

        XCTAssertEqual(try Data(contentsOf: currentNotes), Data("workflow notes".utf8))
        XCTAssertTrue(fileManager.fileExists(atPath: legacyDirectory.appendingPathComponent("recordings.sqlite").path))
    }

    func testApplicationSupportMigrationMergesLegacyChainWithoutOverwriting() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("workflow-chain-test-\(UUID().uuidString)")
        let glowDirectory = root.appendingPathComponent("com.picturesuo.GlowScribe")
        let currentDirectory = root.appendingPathComponent(AppIdentity.bundleIdentifier)
        defer { try? fileManager.removeItem(at: root) }
        let chatDirectory = try OldAppFixture.make("com.picturesuo.Chat", in: root, texts: ["book the dentist"])
        try fileManager.createDirectory(at: glowDirectory, withIntermediateDirectories: true)
        try Data("glow".utf8).write(to: glowDirectory.appendingPathComponent("model.bin"))

        XCTAssertEqual(try openHistory(in: root), ["book the dentist"])

        XCTAssertEqual(
            try Data(contentsOf: currentDirectory.appendingPathComponent("model.bin")),
            Data("glow".utf8)
        )
        XCTAssertTrue(fileManager.fileExists(atPath: chatDirectory.path))
        XCTAssertTrue(fileManager.fileExists(atPath: glowDirectory.path))
    }
}

final class AppPreferencesMigrationTests: XCTestCase {

    /// Intent: dropping the Whisper engine takes its languages with it, so
    /// someone who used one starts with a language Parakeet speaks. Parakeet
    /// v3 is the only model now, so a saved v2 never takes a language away.
    func testALanguageParakeetDoesNotSpeakBecomesEnglish() throws {
        let cases: [(language: String, version: String?, expected: String)] = [
            ("zh", nil, "en"), ("ja", "v3", "en"), ("ko", "v3", "en"), ("auto", "v3", "en"),
            ("de", "v3", "de"), ("uk", nil, "uk"), ("de", "v2", "de"),
        ]
        for (language, version, expected) in cases {
            let suiteName = testSuiteName("workflow-preferences-test")
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set("whisper", forKey: "selectedEngine")
            defaults.set("Names: Ada", forKey: "initialPrompt")
            defaults.set(language, forKey: "whisperLanguage")
            if let version { defaults.set(version, forKey: "fluidAudioModelVersion") }

            AppPreferences.migrateOldPreferences(in: defaults)

            XCTAssertEqual(defaults.string(forKey: "whisperLanguage"), expected, "\(language) with \(version ?? "no model") saved")
            XCTAssertEqual(defaults.string(forKey: "initialPrompt"), "Names: Ada", "Retired settings are left as they were")
        }
    }
}

final class OnboardingShortcutOptionTests: XCTestCase {

    func testFreshInstallUsesPermissionFreeShortcut() {
        XCTAssertEqual(
            OnboardingShortcutOption.initialOption(
                currentModifier: .fn,
                hasCompletedOnboarding: false
            ),
            .keyCombination
        )
    }

    func testReturningFnUserKeepsFnShortcut() {
        XCTAssertEqual(
            OnboardingShortcutOption.initialOption(
                currentModifier: .fn,
                hasCompletedOnboarding: true
            ),
            .fn
        )
    }

    func testOnboardingChoicesMapToStoredModifier() {
        XCTAssertEqual(OnboardingShortcutOption.keyCombination.modifierKey, .none)
        XCTAssertEqual(OnboardingShortcutOption.fn.modifierKey, .fn)
        XCTAssertEqual(OnboardingShortcutOption.rightOption.modifierKey, .rightOption)
        XCTAssertFalse(OnboardingShortcutOption.keyCombination.requiresInputMonitoring)
        XCTAssertTrue(OnboardingShortcutOption.fn.requiresInputMonitoring)
        XCTAssertTrue(OnboardingShortcutOption.rightOption.requiresInputMonitoring)
    }

    func testRecommendedModelShowsExpectedDownloadSize() throws {
        let parakeet = try XCTUnwrap(
            OnboardingUnifiedModels.availableModels.first(where: { $0.name == "Parakeet v3" })
        )
        XCTAssertTrue(parakeet.sizeString.hasPrefix("483"), parakeet.sizeString)
    }
}

final class RecordingRetentionTests: XCTestCase {

    func testRetentionCutoffDate_subtractsDays() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cutoff = try XCTUnwrap(RecordingStore.retentionCutoffDate(daysToKeep: 30, now: now))

        let expected = Calendar.current.date(byAdding: .day, value: -30, to: now)!
        XCTAssertEqual(cutoff, expected)
        XCTAssertLessThan(cutoff, now)
    }

    func testRetentionCutoffDate_separatesOldAndFreshRecordings() throws {
        let now = Date()
        let cutoff = try XCTUnwrap(RecordingStore.retentionCutoffDate(daysToKeep: 7, now: now))

        let oldTimestamp = now.addingTimeInterval(-8 * 24 * 3600)
        let freshTimestamp = now.addingTimeInterval(-6 * 24 * 3600)

        XCTAssertTrue(oldTimestamp < cutoff)
        XCTAssertFalse(freshTimestamp < cutoff)
    }

    func testRetentionCutoffDate_nonPositiveDays_returnsNil() {
        XCTAssertNil(RecordingStore.retentionCutoffDate(daysToKeep: 0))
        XCTAssertNil(RecordingStore.retentionCutoffDate(daysToKeep: -5))
    }

    func testIsDeletableRecordingURL_insideRecordingsDirectory_returnsTrue() {
        let url = Recording.recordingsDirectory.appendingPathComponent("recording.wav")
        XCTAssertTrue(RecordingStore.isDeletableRecordingURL(url))
    }

    func testIsDeletableRecordingURL_outsideRecordingsDirectory_returnsFalse() {
        XCTAssertFalse(RecordingStore.isDeletableRecordingURL(URL(fileURLWithPath: "/tmp/recording.wav")))
        XCTAssertFalse(RecordingStore.isDeletableRecordingURL(Recording.recordingsDirectory))

        let escaping = Recording.recordingsDirectory.appendingPathComponent("../../Documents/important.wav")
        XCTAssertFalse(RecordingStore.isDeletableRecordingURL(escaping))
    }
}

final class LanguageSupportTests: XCTestCase {

    func testSupportedLanguages_parakeetV2_isEnglishOnly() {
        let languages = LanguageUtil.supportedLanguages(fluidAudioModelVersion: "v2")
        XCTAssertEqual(languages, ["en"])
    }

    func testSupportedLanguages_parakeetV3_excludesUnsupportedLanguages() {
        let languages = LanguageUtil.supportedLanguages(fluidAudioModelVersion: "v3")

        for unsupported in ["auto", "zh", "ja", "ko", "ar", "tr", "he", "hi", "id", "ca"] {
            XCTAssertFalse(languages.contains(unsupported), "\(unsupported) must not be offered for Parakeet v3")
        }
        for supported in ["en", "de", "ru", "uk", "pl", "mt"] {
            XCTAssertTrue(languages.contains(supported), "\(supported) must be offered for Parakeet v3")
        }
        XCTAssertEqual(languages.count, 25)
    }

    func testAllParakeetV3LanguagesHaveDisplayNames() {
        for code in LanguageUtil.parakeetV3Languages {
            XCTAssertNotNil(LanguageUtil.languageNames[code], "Missing display name for \(code)")
        }
    }
}

final class CountLabelTests: XCTestCase {

    func testCountLabel_singularAndPlural() {
        XCTAssertEqual(countLabel(1, singular: "day", plural: "days"), "1 day")
        XCTAssertEqual(countLabel(7, singular: "day", plural: "days"), "7 days")
        XCTAssertEqual(countLabel(1, singular: "recording", plural: "recordings"), "1 recording")
        XCTAssertEqual(countLabel(0, singular: "recording", plural: "recordings"), "0 recordings")
    }
}

@MainActor
final class IndicatorPanelFullScreenTests: XCTestCase {

    func testIndicatorPanel_isVisibleOverFullScreenApps() throws {
        let manager = IndicatorWindowManager.shared
        manager.warmUp()

        let window = try XCTUnwrap(manager.window)

        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenAuxiliary),
                      "Panel must join full-screen spaces as an auxiliary window")
        XCTAssertTrue(window.collectionBehavior.contains(.canJoinAllSpaces),
                      "Panel must follow the user across all spaces")
        XCTAssertGreaterThanOrEqual(window.level.rawValue, NSWindow.Level.statusBar.rawValue)
    }
}

final class ClipboardRestoreTests: XCTestCase {

    private var pasteboard: NSPasteboard!
    // The missing-target test pastes to the general pasteboard; hold it so
    // tests in other processes that watch its change count stay deterministic.
    private let generalPasteboardLock = GeneralPasteboardLock()

    override func setUp() {
        super.setUp()
        generalPasteboardLock.lock()
        pasteboard = NSPasteboard(name: NSPasteboard.Name("osw-clipboard-test-\(UUID().uuidString)"))
    }

    override func tearDown() {
        pasteboard.releaseGlobally()
        pasteboard = nil
        generalPasteboardLock.unlock()
        super.tearDown()
    }

    private func setString(_ string: String) -> Int {
        pasteboard.declareTypes([.string], owner: nil)
        pasteboard.setString(string, forType: .string)
        return pasteboard.changeCount
    }

    func testRestoreIfUnchanged_pasteboardUntouched_restoresOriginal() throws {
        _ = setString("original")
        let saved = try XCTUnwrap(ClipboardUtil.saveCurrentPasteboardContents(from: pasteboard))

        let changeCount = setString("transcription")

        let restored = ClipboardUtil.restoreIfUnchanged(saved, expectedChangeCount: changeCount, pasteboard: pasteboard)

        XCTAssertTrue(restored)
        XCTAssertEqual(pasteboard.string(forType: .string), "original")
    }

    func testRestoreIfUnchanged_pasteboardChangedMeanwhile_keepsNewContents() throws {
        _ = setString("original")
        let saved = try XCTUnwrap(ClipboardUtil.saveCurrentPasteboardContents(from: pasteboard))

        let changeCount = setString("transcription")
        _ = setString("copied by user during the delay")

        let restored = ClipboardUtil.restoreIfUnchanged(saved, expectedChangeCount: changeCount, pasteboard: pasteboard)

        XCTAssertFalse(restored)
        XCTAssertEqual(pasteboard.string(forType: .string), "copied by user during the delay")
    }

    /// Pastes into the private pasteboard and counts the Cmd+V posts instead
    /// of sending them. Each is read at once, as an app that is not busy does.
    private func insert(_ text: String, posts: inout Int) -> Bool {
        var posted = 0
        let inserted = ClipboardUtil.insertText(text, pasteboard: pasteboard, restoreDelay: 0.2) { _ in
            posted += 1
            _ = self.pasteboard.string(forType: .string)
            return true
        }
        posts += posted
        return inserted
    }

    private func waitForRestore() {
        let restored = expectation(description: "Restore delay elapsed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { restored.fulfill() }
        wait(for: [restored], timeout: 2)
    }

    func testBackToBackPastesRestoreTheUsersClipboardNotTheFirstTranscript() {
        _ = setString("user's own clipboard")
        var posts = 0

        XCTAssertTrue(insert("first dictation", posts: &posts))
        XCTAssertTrue(insert("second dictation", posts: &posts))
        XCTAssertEqual(pasteboard.string(forType: .string), "second dictation")
        waitForRestore()

        XCTAssertEqual(posts, 2)
        XCTAssertEqual(pasteboard.string(forType: .string), "user's own clipboard")
    }

    // The setting's words, "Keep it on the clipboard" off: the dictation is
    // not left there, also when nothing was there before it.
    func testAnEmptyClipboardIsEmptyAgainAfterPastes() {
        pasteboard.clearContents()
        var posts = 0

        XCTAssertTrue(insert("first dictation", posts: &posts))
        XCTAssertTrue(insert("second dictation", posts: &posts))
        XCTAssertEqual(pasteboard.string(forType: .string), "second dictation")
        waitForRestore()

        XCTAssertEqual(posts, 2)
        XCTAssertEqual(pasteboard.types, [])
    }

    /// A clipboard that holds something unreadable is not an empty one: it
    /// cannot be put back, and the dictation is not wiped in its place.
    func testTheDictationStaysWhereTheClipboardCouldNotBeRead() {
        pasteboard.declareTypes([.string], owner: nil)
        XCTAssertNil(pasteboard.data(forType: .string), "Something is announced there and nothing can be read")
        var posts = 0

        XCTAssertTrue(insert("first dictation", posts: &posts))
        waitForRestore()

        XCTAssertEqual(pasteboard.string(forType: .string), "first dictation")
    }

    func testWhatIsCopiedAfterAPasteOverAnEmptyClipboardStays() {
        pasteboard.clearContents()
        var posts = 0

        XCTAssertTrue(insert("first dictation", posts: &posts))
        _ = setString("copied by user during the delay")
        waitForRestore()

        XCTAssertEqual(pasteboard.string(forType: .string), "copied by user during the delay")
    }

    func testBackToBackPastesKeepWhatTheUserCopiedAfterThem() {
        _ = setString("user's own clipboard")
        var posts = 0

        XCTAssertTrue(insert("first dictation", posts: &posts))
        XCTAssertTrue(insert("second dictation", posts: &posts))
        _ = setString("copied by user during the delay")
        waitForRestore()

        XCTAssertEqual(posts, 2)
        XCTAssertEqual(pasteboard.string(forType: .string), "copied by user during the delay")
    }

    func testSeparatePastesEachRestoreTheUsersClipboard() {
        _ = setString("user's own clipboard")
        var posts = 0

        XCTAssertTrue(insert("first dictation", posts: &posts))
        waitForRestore()
        XCTAssertEqual(pasteboard.string(forType: .string), "user's own clipboard")
        _ = setString("user's next clipboard")
        XCTAssertTrue(insert("second dictation", posts: &posts))
        waitForRestore()

        XCTAssertEqual(posts, 2)
        XCTAssertEqual(pasteboard.string(forType: .string), "user's next clipboard")
    }

    func testFailedPasteKeepsTheNewestTranscriptAndRestoresNothing() {
        _ = setString("user's own clipboard")
        var posts = 0

        XCTAssertTrue(insert("first dictation", posts: &posts))
        XCTAssertFalse(ClipboardUtil.insertText("second dictation", pasteboard: pasteboard, restoreDelay: 0.2) { _ in false })
        waitForRestore()

        XCTAssertEqual(pasteboard.string(forType: .string), "second dictation")
    }

    func testRestoreDelay_coversSlowPasteConsumers() {
        XCTAssertGreaterThanOrEqual(ClipboardUtil.clipboardRestoreDelay, 1.0,
                                    "An app can read a second type of the paste hundreds of ms after the first")
    }

    /// Intent: the user's ask that a paste is really what they said. An app
    /// busy past the restore delay takes Cmd+V late, as TextEdit did in Build
    /// Check run 51793863396, and must still get the dictation.
    func testAnAppThatTakesThePasteLateGetsTheDictationNotTheOldClipboard() {
        _ = setString("user's own clipboard")
        var pasted: String?
        let taken = expectation(description: "The busy app takes the paste")
        XCTAssertTrue(ClipboardUtil.insertText("the dictated words", pasteboard: pasteboard, restoreDelay: 0.2) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                pasted = self.pasteboard.string(forType: .string)
                taken.fulfill()
            }
            return true
        })
        wait(for: [taken], timeout: 5)
        XCTAssertEqual(pasted, "the dictated words")

        waitForRestore()
        XCTAssertEqual(pasteboard.string(forType: .string), "user's own clipboard")
    }

    /// The rule behind that ask, in every order of a read, a copy by the user
    /// and a second dictation: the earlier clipboard comes back once the words
    /// were read or the limit passed, never sooner, and never over a copy.
    /// Waiting is watched by change count, since looking at the text is a read.
    func testTheOldClipboardWaitsForTheReadInEveryOrder() {
        enum Step: CaseIterable { case read, copy, dictate }
        func orders(of steps: [Step]) -> [[Step]] {
            [[]] + steps.flatMap { step in orders(of: steps.filter { $0 != step }).map { [step] + $0 } }
        }
        let restoreDelay = 0.05, unreadLimit = 0.4

        for order in orders(of: Step.allCases) {
            var users = "user's own clipboard"
            _ = setString(users)
            var words = ""
            var changeCount = 0
            var earliestReturn = Date.distantFuture

            func dictate(_ text: String) {
                words = text
                earliestReturn = Date(timeIntervalSinceNow: unreadLimit)
                XCTAssertTrue(ClipboardUtil.insertText(text, pasteboard: pasteboard, restoreDelay: restoreDelay,
                                                       unreadLimit: unreadLimit) { _ in true })
                changeCount = pasteboard.changeCount
            }
            func checkNothingCameBackEarly() {
                let isUnchanged = pasteboard.changeCount == changeCount
                if Date() < earliestReturn { XCTAssertTrue(isUnchanged, "\(order): came back early") }
            }

            dictate("first dictation")
            for step in order {
                checkNothingCameBackEarly()
                switch step {
                case .read:
                    let isDictation = earliestReturn != .distantFuture
                    let readAt = Date()
                    let text = pasteboard.string(forType: .string)
                    if Date() < earliestReturn { XCTAssertEqual(text, isDictation ? words : users, "\(order)") }
                    if isDictation { earliestReturn = min(earliestReturn, readAt.addingTimeInterval(restoreDelay)) }
                case .copy:
                    users = "copied by user"
                    changeCount = setString(users)
                    earliestReturn = .distantFuture
                case .dictate:
                    dictate("second dictation")
                }
                checkNothingCameBackEarly()
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
            }

            let deadline = Date(timeIntervalSinceNow: earliestReturn == .distantFuture ? unreadLimit + 0.1 : 5)
            while pasteboard.changeCount == changeCount, Date() < deadline {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
            }
            checkNothingCameBackEarly()
            XCTAssertEqual(pasteboard.string(forType: .string), users, "\(order): in the end")
        }
    }

    func testMissingTargetDoesNotRedirectPasteAndKeepsTranscriptOnClipboard() {
        let generalPasteboard = NSPasteboard.general
        let previousContents = ClipboardUtil.saveCurrentPasteboardContents(from: generalPasteboard)
        defer {
            if let previousContents {
                ClipboardUtil.restorePasteboardContents(previousContents, to: generalPasteboard)
            } else {
                generalPasteboard.clearContents()
            }
        }

        let transcript = "newest dictation \(UUID().uuidString)"
        let pasted = ClipboardUtil.insertText(transcript, targetPID: pid_t.max)

        XCTAssertFalse(pasted)
        XCTAssertEqual(generalPasteboard.string(forType: .string), transcript)
    }
}

@MainActor
final class MainWindowResolutionTests: XCTestCase {

    func testTitledWindow_isMainAppWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 450, height: 650),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        XCTAssertTrue(AppDelegate.isMainAppWindow(window))
    }

    func testBorderlessPanel_isNotMainAppWindow() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        XCTAssertFalse(AppDelegate.isMainAppWindow(panel))
    }

    func testBorderlessWindow_isNotMainAppWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        XCTAssertFalse(AppDelegate.isMainAppWindow(window))
    }
}

final class StartHiddenPreferenceTests: XCTestCase {

    private let key = "startHiddenInMenuBar"
    private var originalValue: Any?

    override func setUp() {
        super.setUp()
        originalValue = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
    }

    override func tearDown() {
        if let originalValue {
            UserDefaults.standard.set(originalValue, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
        super.tearDown()
    }

    func testStartHiddenInMenuBar_defaultsToTrue() {
        XCTAssertTrue(AppPreferences.shared.startHiddenInMenuBar)
    }

    func testStartHiddenInMenuBar_persistsChanges() {
        AppPreferences.shared.startHiddenInMenuBar = true
        XCTAssertTrue(AppPreferences.shared.startHiddenInMenuBar)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: key))

        AppPreferences.shared.startHiddenInMenuBar = false
        XCTAssertFalse(AppPreferences.shared.startHiddenInMenuBar)
    }
}
