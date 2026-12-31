import AppKit
import GRDB
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// The Settings page with every group, alone in an offscreen window, read and
/// used the way VoiceOver does.
@MainActor
private final class SettingsPageHost: HostedControls {
    let window: NSWindow
    let host: NSView

    init<Content: View>(_ content: Content, size: CGSize = CGSize(width: 784, height: 2_000)) {
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        host = NSHostingView(rootView: content.environment(\.colorScheme, .light))
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        settle()
    }

    func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(window.isVisible, "The page stays offscreen")
    }

    func close() {
        window.contentView = nil
        window.close()
    }
}

private struct SpokenControl: Equatable, CustomStringConvertible {
    let role: NSAccessibility.Role
    let name: String
    let value: String
    var frame = CGRect.zero

    var description: String { "\(name) = \(value)" }
    static func == (a: Self, b: Self) -> Bool { a.role == b.role && a.name == b.name && a.value == b.value }
}

@MainActor
private extension HostedControls {
    var hostWindow: NSWindow { host.window! }

    /// Every control VoiceOver finds, in its order.
    func controls(_ roles: Set<NSAccessibility.Role> = [.popUpButton, .checkBox, .textField]) -> [SpokenControl] {
        AccessibilityTree.withSwiftUITree {
            // SwiftUI names a text field only once its tree has been read.
            _ = AccessibilityTree.texts(in: host)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            var found: [SpokenControl] = []
            collect(host, roles, 0, &found)
            return found
        }
    }

    private func collect(_ element: Any, _ roles: Set<NSAccessibility.Role>, _ depth: Int, _ found: inout [SpokenControl]) {
        guard depth < 60, let node = element as? NSObject else { return }
        if let raw = HostedAction.read("accessibilityRole", of: node) as? String, roles.contains(NSAccessibility.Role(rawValue: raw)) {
            let value: String = switch HostedAction.read("accessibilityValue", of: node) {
            case let text as String: text
            case let text as NSAttributedString: text.string
            case let number as NSNumber: number.boolValue ? "on" : "off"
            default: ""
            }
            let frame = node.responds(to: NSSelectorFromString("accessibilityFrame"))
                ? (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue ?? .zero : .zero
            found.append(SpokenControl(role: NSAccessibility.Role(rawValue: raw), name: HostedAction.spokenText(of: node) ?? "",
                                       value: value, frame: frame))
        }
        for child in HostedAction.read("accessibilityChildren", of: node) as? [Any] ?? [] {
            collect(child, roles, depth + 1, &found)
        }
    }

    func value(_ name: String) -> String? { controls().first { $0.name == name }?.value }

    func pageTexts() -> [String] { AccessibilityTree.withSwiftUITree { AccessibilityTree.texts(in: host) } }

    /// The pop-up button behind the picker VoiceOver calls `name`.
    func popUp(_ name: String) throws -> NSPopUpButton {
        let names = controls([.popUpButton]).map(\.name)
        let drawn = popUps.sorted { frameInHost($0).minY < frameInHost($1).minY }
        XCTAssertEqual(names.count, drawn.count, "\(names)")
        return drawn[try XCTUnwrap(names.firstIndex(of: name), "\(name) in \(names)")]
    }

    /// Chooses an item as a click would: SwiftUI's picker listens to its menu
    /// items, not to the button's action.
    func pick(_ title: String, in name: String) throws {
        let picker = try popUp(name)
        let index = picker.indexOfItem(withTitle: title)
        XCTAssertGreaterThanOrEqual(index, 0, "\(title) in \(picker.itemTitles)")
        picker.menu?.performActionForItem(at: index)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        host.layoutSubtreeIfNeeded()
    }

    func press(_ name: String) {
        let pressed = AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: host) {
                HostedAction.read("accessibilityRole", of: $0) as? String == NSAccessibility.Role.button.rawValue
                    && HostedAction.spokenText(of: $0) == name
            }?.press()
        }
        XCTAssertEqual(pressed, true, "The \(name) button takes a press")
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        host.layoutSubtreeIfNeeded()
    }

    func field(_ name: String) throws -> NSTextField {
        _ = controls([.textField])
        return try XCTUnwrap(allViews().compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.accessibilityLabel() == name },
                             "The \(name) field")
    }

    /// Types through the field's editor.
    func type(_ text: String, into name: String) throws {
        let field = try field(name)
        XCTAssertTrue(hostWindow.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        hostWindow.makeFirstResponder(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        host.layoutSubtreeIfNeeded()
    }
}

/// Intent: the approved plan for Settings as one page of the main window. Its
/// section B lists the groups, the controls, the values a Mac already has, the
/// eight providers' fields and the two pickers that replaced a switch and a
/// number each.
@MainActor
final class SettingsPageTests: XCTestCase {
    /// The values the plan was approved with, read on a Mac in daily use.
    private static let dailyUse: [String: Any] = [
        "modifierOnlyHotkey": "leftControl", "secondaryModifierOnlyHotkey": "fn", "whisperLanguage": "en",
        "autoPasteTranscription": true, "autoCopyToClipboard": true, "ignoreEscWhileRecording": true,
        "launchAtLogin": true, "startHiddenInMenuBar": false, "bedrockCleanupEnabled": true, "cleanupProviderID": "bedrock",
        "bedrockMonthlyBudgetEnabled": true, "bedrockMonthlyBudgetUSD": 0.25,
        "autoDeleteRecordingsEnabled": false, "autoDeleteRecordingsAfterDays": 7,
    ]
    private static let otherKeys = [
        "ollamaModelID", "openAICompatibleBaseURL", "openAICompatibleModelID", "azureOpenAIEndpoint", "azureOpenAIDeployment",
        "azureOpenAIReasoningDeployment", "chatGPTPlanModelID", "bedrockLastErrorMessage", "bedrockLastErrorDate",
    ]
    private var saved: [String: Any] = [:]
    private var suiteName = ""
    private var colors: UserDefaults!
    private var hosts: [SettingsPageHost] = []
    private var mainWindows: [MainWindowHost] = []

    override func setUp() async throws {
        let standard = UserDefaults.standard
        for key in Array(Self.dailyUse.keys) + Self.otherKeys {
            saved[key] = standard.object(forKey: key)
            standard.removeObject(forKey: key)
        }
        for (key, value) in Self.dailyUse { standard.set(value, forKey: key) }
        suiteName = testSuiteName("SettingsPageTests")
        colors = UserDefaults(suiteName: suiteName)
        _ = SettingsRequest.take()
    }

    override func tearDown() async throws {
        hosts.forEach { $0.close() }
        mainWindows.forEach { $0.close() }
        hosts = []
        mainWindows = []
        colors.removePersistentDomain(forName: suiteName)
        for key in Array(Self.dailyUse.keys) + Self.otherKeys {
            if let value = saved[key] { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
    }

    private func credentials(plan: ChatGPTPlanSession? = nil) -> StoredCredentialStatus {
        StoredCredentialStatus(bedrock: { true }, cleanup: { _ in false }, chatGPTPlan: ChatGPTPlanStandIn.account(plan))
    }

    private func page(
        target: Binding<SettingsPageGroup?> = .constant(nil), credentials: StoredCredentialStatus? = nil,
        unsavedKeys: UnsavedKeys = UnsavedKeys(), size: CGSize = CGSize(width: 784, height: 2_000)
    ) -> SettingsPageHost {
        let host = SettingsPageHost(SettingsView(
            target: target, credentials: credentials ?? self.credentials(), unsavedKeys: unsavedKeys
        ).defaultAppStorage(colors), size: size)
        hosts.append(host)
        return host
    }

    /// History rows whose totals for this month are about 930 minutes saved,
    /// 4.6 times faster: 475 words spoken in 155 seconds, a hundred times.
    private func mainWindow(size: CGSize = MainWindowPanes.opening, scheme: ColorScheme = .light,
                            permissions: PermissionsManager? = nil) throws -> MainWindowHost {
        var rows = MainWindowFixtures.history()
        var sources: [DictationSource] = []
        let words = (0..<475).map { _ in "word" }.joined(separator: " ")
        // After the other rows, which stop at midday.
        let newest = StillPicture.today(at: 13)
        for index in 0..<100 {
            let id = UUID()
            rows.append(Recording(id: id, timestamp: newest.addingTimeInterval(-Double(index)), fileName: "s\(index).wav",
                                  transcription: "Fixture words.", duration: 200, status: .completed, progress: 1))
            var source = DictationSource(recordingID: id, recognizerText: words, emittedText: words, disposition: .pasteSent,
                                         filter: .builtIn(.everyday), captureOrigin: .live, processingSeconds: 1, speechActivity: .measured)
            source.activeSpeechSeconds = 155
            sources.append(source)
        }
        let main = try MainWindowHost(recordings: rows, sources: sources, size: size, scheme: scheme, appStorage: colors,
                                      permissions: permissions, credentials: credentials(), isStill: true)
        mainWindows.append(main)
        main.settle(timeout: 8) { main.viewModel.speakingSummary.counted.count == 100 }
        return main
    }

    // MARK: Controls and values

    func testThePageHoldsTheApprovedGroupsAndControlsInOrder() {
        let page = page()
        let groups = ["Shortcut", "Dictation", "Recording capsule", "Startup", "AI", "Storage", "This month"]
        XCTAssertEqual(page.pageTexts().filter(groups.contains), groups)
        XCTAssertEqual(page.controls().map(\.name), [
            "Dictation key", "Second key", "Language", "Paste where you’re typing", "Keep it on the clipboard",
            "Learn from what you change after a paste", "Ignore Esc while recording", "Color the", "Launch at login", "Start in the menu bar", "AI cleanup", "Provider",
            "Amazon Bedrock API key", "Monthly stop", "Delete old recordings",
        ])
        let swatches = ["Default", "Follow macOS accent", "Blue", "Purple", "Pink", "Red", "Orange", "Yellow", "Green", "Graphite", "Custom"]
        XCTAssertEqual(page.controls([.button]).map(\.name).filter(swatches.contains), swatches)
        XCTAssertFalse(page.controls([.button]).map(\.name).contains("Done"))
    }

    func testEachRowShowsTheValueAlreadySaved() {
        let page = page()
        let expected = [
            "Dictation key": "Left ⌃ Control", "Second key": "Fn", "Language": "English",
            "Paste where you’re typing": "on", "Keep it on the clipboard": "on", "Learn from what you change after a paste": "off",
            "Ignore Esc while recording": "on",
            "Color the": "Waveform", "Launch at login": "on", "Start in the menu bar": "off",
            "AI cleanup": "on", "Provider": "Amazon Bedrock", "Monthly stop": "$0.25", "Delete old recordings": "Never",
        ]
        for control in page.controls() where control.name != "Amazon Bedrock API key" {
            XCTAssertEqual(control.value, expected[control.name], control.name)
        }
        XCTAssertTrue(page.pageTexts().contains("The standard capsule, with no color."))
    }

    func testTheKeyCombinationRecorderTakesTheSecondKeysPlace() throws {
        let page = page()
        try page.pick("Key combination", in: "Dictation key")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "modifierOnlyHotkey"), "none")
        XCTAssertTrue(page.pageTexts().contains("Needs no extra permission."))
        XCTAssertFalse(page.controls().map(\.name).contains("Second key"))
        XCTAssertEqual(UserDefaults.standard.string(forKey: "secondaryModifierOnlyHotkey"), "fn", "The second key is kept for later")
    }

    func testOpeningThePageChangesNoSavedValue() throws {
        let domain = try XCTUnwrap(Bundle.main.bundleIdentifier)
        // AppKit saves its own window and scroll bar keys here.
        func preferences() -> NSDictionary {
            (UserDefaults.standard.persistentDomain(forName: domain) ?? [:])
                .filter { !$0.key.hasPrefix("NS") && !$0.key.hasPrefix("Apple") } as NSDictionary
        }
        // What an earlier version saved for settings without a control now.
        let retired: [String: Any] = [
            "holdToRecord": false, "fluidAudioModelVersion": "v2", "typingBaselineWPM": 65.0, "bedrockRegion": "eu-west-1",
            "bedrockModelID": "us.amazon.nova-lite-v1:0", "bedrockTimeoutSeconds": 9.0, "mouseButtonHotkey": "middle",
        ]
        let standard = UserDefaults.standard
        let earlier = retired.keys.map { ($0, standard.object(forKey: $0)) }
        defer { for (key, value) in earlier { standard.set(value, forKey: key) } }
        for (key, value) in retired { standard.set(value, forKey: key) }
        let before = preferences()
        XCTAssertGreaterThan(before.count, retired.count)
        _ = page()
        XCTAssertEqual(preferences(), before)
    }

    func testTheKeychainIsAskedOnceForEachKeyAndItsErrorIsShown() {
        var bedrock = 0
        var asked: [CleanupCredentialAccount] = []
        let page = page(credentials: StoredCredentialStatus(
            bedrock: { bedrock += 1; throw BedrockCredentialStoreError.keychain(-25308) },
            cleanup: { asked.append($0); return false }, chatGPTPlan: ChatGPTPlanStandIn.account()
        ))
        XCTAssertEqual(bedrock, 1)
        XCTAssertEqual(asked, CleanupCredentialAccount.allCases)
        let error = BedrockCredentialStoreError.keychain(-25308).localizedDescription
        XCTAssertTrue(page.pageTexts().contains { $0.contains(error) }, "\(page.pageTexts())")
    }

    // MARK: Providers

    func testEachProviderShowsOnlyItsOwnFields() throws {
        let page = page(credentials: credentials(plan: ChatGPTPlanStandIn.session()))
        let providers: [(name: String, id: String, fields: [String])] = [
            ("Amazon Bedrock", "bedrock", ["Amazon Bedrock API key"]),
            ("ChatGPT plan", "chatgpt_plan", ["Model"]),
            ("Claude plan credits", "claude_plan", ["Claude plan credits API key"]),
            ("OpenAI", "openai", ["OpenAI API key"]),
            ("Anthropic", "anthropic", ["Anthropic API key"]),
            ("Azure OpenAI", "azure_openai",
             ["Azure OpenAI endpoint", "Azure OpenAI deployment name", "Azure OpenAI API key", "Reasoning deployment"]),
            ("Ollama (local, free)", "ollama", ["Ollama model"]),
            ("OpenAI-compatible", "openai_compatible", ["Base URL", "OpenAI-compatible model", "OpenAI-compatible API key"]),
        ]
        XCTAssertEqual(try page.popUp("Provider").itemTitles, providers.map(\.name))
        // The first is picked last, from another, so its pick is a change too.
        for provider in providers.dropFirst() + providers.prefix(1) {
            try page.pick(provider.name, in: "Provider")
            XCTAssertEqual(UserDefaults.standard.string(forKey: "cleanupProviderID"), provider.id)
            func shown() -> [String] {
                let names = page.controls().map(\.name)
                guard let start = names.firstIndex(of: "Provider"), let end = names.firstIndex(of: "Monthly stop") else { return names }
                return Array(names[(start + 1)..<end])
            }
            let deadline = Date().addingTimeInterval(5)
            while shown() != provider.fields, Date() < deadline { page.settle() }
            XCTAssertEqual(shown(), provider.fields, provider.name)
        }
    }

    // MARK: A key typed and not saved

    func testATypedKeyIsStillThereAfterLeavingSettings() throws {
        let main = try mainWindow()
        main.press("Settings")
        try main.type("made-up-unsaved", into: "Amazon Bedrock API key")
        main.press("History")
        XCTAssertFalse(main.controls().map(\.name).contains("Amazon Bedrock API key"), "Settings was left")
        main.press("Settings")
        XCTAssertEqual(try main.field("Amazon Bedrock API key").stringValue, "made-up-unsaved")
    }

    func testEachProvidersTypedKeyIsKeptApart() throws {
        let page = page()
        let names = ["Amazon Bedrock", "Claude plan credits", "OpenAI", "Anthropic", "Azure OpenAI", "OpenAI-compatible"]
        for name in names {
            try page.pick(name, in: "Provider")
            try page.type("made-up \(name)", into: "\(name) API key")
        }
        for name in names {
            try page.pick(name, in: "Provider")
            XCTAssertEqual(try page.field("\(name) API key").stringValue, "made-up \(name)")
        }
    }

    func testSavingAKeyForgetsItButNotWhatWasTypedSince() {
        let keys = UnsavedKeys()
        keys.bedrock = " made-up-1 \n"
        keys.cleanup[.openAI] = "made-up-2"
        keys.forget("made-up-1", for: nil)
        XCTAssertEqual(keys.bedrock, "")
        keys.cleanup[.openAI] = "made-up-3"
        keys.forget("made-up-2", for: .openAI)
        XCTAssertEqual(keys.cleanup[.openAI], "made-up-3")
    }

    // MARK: Monthly stop

    /// Rule: any amount an earlier version could save is kept, is offered once
    /// and reads back as it was written. Every amount from $0.05 to $20 in the
    /// old stepper's $0.05 steps is tried on the page's own model, reached both
    /// by multiplying and by adding up as the stepper did, on and off.
    func testMonthlyStopKeepsAndOffersEverySavedAmount() {
        let standard = UserDefaults.standard
        let offered = ["$0.25", "$0.50", "$1", "$2", "$5"]
        let credentials = self.credentials()
        var stepped = 0.0
        for step in 1...400 {
            stepped += 0.05
            for amount in [Double(step) * 0.05, stepped] {
                let cents = step * 5
                let title = cents % 100 == 0 ? "$\(cents / 100)" : "$\(cents / 100).\(cents % 100 < 10 ? "0" : "")\(cents % 100)"
                for isOn in [true, false] {
                    standard.set(amount, forKey: "bedrockMonthlyBudgetUSD")
                    standard.set(isOn, forKey: "bedrockMonthlyBudgetEnabled")
                    let model = SettingsViewModel(credentials: credentials)
                    XCTAssertEqual(model.monthlyStop.title, isOn ? title : "Never")
                    XCTAssertEqual(model.monthlyStop.choices.filter { $0 == model.monthlyStop }.count, 1, title)
                    let titles = model.monthlyStop.choices.map(\.title)
                    XCTAssertEqual(Set(titles), Set(["Never", title] + offered), title)
                    XCTAssertEqual(titles.count, Set(titles).count, "\(titles)")
                    XCTAssertEqual(standard.double(forKey: "bedrockMonthlyBudgetUSD"), amount, "Reading changes nothing")
                    for choice in model.monthlyStop.choices {
                        model.monthlyStop = choice
                        XCTAssertEqual(standard.bool(forKey: "bedrockMonthlyBudgetEnabled"), choice.title != "Never")
                        let again = SettingsViewModel(credentials: credentials)
                        XCTAssertEqual(again.monthlyStop, choice)
                    }
                }
            }
        }
    }

    func testMonthlyStopIsOnePickerOverTheTwoSavedValues() throws {
        UserDefaults.standard.set(0.35, forKey: "bedrockMonthlyBudgetUSD")
        let page = page()
        XCTAssertEqual(try page.popUp("Monthly stop").itemTitles, ["Never", "$0.25", "$0.35", "$0.50", "$1", "$2", "$5"])
        XCTAssertEqual(page.value("Monthly stop"), "$0.35")
        try page.pick("Never", in: "Monthly stop")
        XCTAssertFalse(UserDefaults.standard.bool(forKey: "bedrockMonthlyBudgetEnabled"))
        XCTAssertEqual(UserDefaults.standard.double(forKey: "bedrockMonthlyBudgetUSD"), 0.35, "Never forgets no amount")
        try page.pick("$2", in: "Monthly stop")
        XCTAssertTrue(UserDefaults.standard.bool(forKey: "bedrockMonthlyBudgetEnabled"))
        XCTAssertEqual(UserDefaults.standard.double(forKey: "bedrockMonthlyBudgetUSD"), 2)
    }

    // MARK: Delete old recordings

    private func store(oldestDaysAgo days: Double?) async throws -> RecordingStore {
        let store = try RecordingStore(database: DatabaseQueue(), recordingsDirectory: FileManager.default.temporaryDirectory,
                                       cancelQueuedRecording: { _ in }, stopPlayback: { _ in })
        if let days {
            let id = UUID()
            try await store.addRecordingSync(Recording(
                id: id, timestamp: Date().addingTimeInterval(-days * 86_400), fileName: "\(id).wav", transcription: "Send the report.",
                duration: 3, status: .completed, progress: 1))
        }
        return store
    }

    private func storagePage(_ store: RecordingStore) -> SettingsPageHost {
        let host = SettingsPageHost(StorageSettingsSection(viewModel: SettingsViewModel(credentials: credentials()), store: store),
                                    size: CGSize(width: 700, height: 300))
        hosts.append(host)
        return host
    }

    /// Rule: a number of days in use is always offered, once, and any other
    /// choice is one of the six approved ones. Every number from 1 to 365.
    func testDeleteOldRecordingsOffersEverySavedNumberOfDays() {
        let approved = [0, 1, 7, 14, 30, 90]
        XCTAssertEqual(StorageSettingsSection.choices(inUse: nil), approved)
        for days in 1...365 {
            let choices = StorageSettingsSection.choices(inUse: days)
            XCTAssertEqual(choices.filter { $0 == days }.count, 1)
            XCTAssertEqual(Set(choices), Set(approved + [days]))
            XCTAssertEqual(choices, choices.sorted())
        }
    }

    func testDeleteOldRecordingsIsOnePickerOverTheTwoSavedValues() async throws {
        let page = storagePage(try await store(oldestDaysAgo: 3))
        XCTAssertEqual(page.value("Delete old recordings"), "Never", "The old switch is off, whatever its number of days")
        XCTAssertEqual(try page.popUp("Delete old recordings").itemTitles,
                       ["Never", "After 1 day", "After 7 days", "After 14 days", "After 30 days", "After 90 days"])
        // Nothing is 30 days old, so there is nothing to ask about.
        try page.pick("After 30 days", in: "Delete old recordings")
        let deadline = Date().addingTimeInterval(5)
        while !UserDefaults.standard.bool(forKey: "autoDeleteRecordingsEnabled"), Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(UserDefaults.standard.bool(forKey: "autoDeleteRecordingsEnabled"))
        XCTAssertEqual(UserDefaults.standard.integer(forKey: "autoDeleteRecordingsAfterDays"), 30)
        page.settle()
        XCTAssertEqual(page.value("Delete old recordings"), "After 30 days")
        try page.pick("Never", in: "Delete old recordings")
        XCTAssertFalse(UserDefaults.standard.bool(forKey: "autoDeleteRecordingsEnabled"))
    }

    func testARecordingOldEnoughToGoIsAskedAboutFirst() async throws {
        let store = try await store(oldestDaysAgo: 40)
        let found = try await StorageSettingsSection.deletionToConfirm(days: 30, in: store)
        let pending = try XCTUnwrap(found)
        XCTAssertEqual(pending.days, 30)
        XCTAssertEqual(pending.count, 1)
        let none = try await StorageSettingsSection.deletionToConfirm(days: 90, in: store)
        XCTAssertNil(none)

        // The question is a window of its own, so it is asked only on a build Mac.
        guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else { return }
        let page = storagePage(store)
        try page.pick("After 30 days", in: "Delete old recordings")
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: "autoDeleteRecordingsEnabled"), "Nothing is saved before the answer")
        let left = try await store.recordingsOlderThan(days: 30)
        XCTAssertEqual(left.count, 1, "Nothing is deleted before the answer")
    }

    // MARK: Reaching the page

    private func scrollView(_ page: HostedControls) throws -> NSScrollView {
        try XCTUnwrap(page.allViews().compactMap { $0 as? NSScrollView }
            .filter { !($0.documentView is NSTextView) }
            .max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) })
    }

    func testATargetGroupIsScrolledToOnce() throws {
        var target: SettingsPageGroup? = .month
        let page = page(target: Binding(get: { target }, set: { target = $0 }), size: CGSize(width: 784, height: 500))
        page.settle()
        let scroll = try scrollView(page)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 500, "This month is at the end of a page longer than two screens")
        XCTAssertNil(target, "A later visit starts at the top")
    }

    func testTheSidebarsTimeSavedOpensSettingsAtThisMonth() throws {
        let main = try mainWindow()
        main.press(try XCTUnwrap(SpeakingPresentation(summary: main.viewModel.speakingSummary, typingWPM: 40).stripText))
        main.settle { main.controls().map(\.name).contains("Monthly stop") }
        XCTAssertTrue(main.controls().map(\.name).contains("Monthly stop"), "Settings is open")
        XCTAssertGreaterThan(try scrollView(main).contentView.bounds.minY, 500)
    }

    /// Intent: the page was asked for because Settings had too many words, so
    /// the window's own request for a missing permission is the only one.
    func testSettingsAsksForInputMonitoringOnce() throws {
        let main = try mainWindow(permissions: PermissionsManager(microphone: true, accessibility: true, inputMonitoring: false))
        main.press("Settings")
        main.settle { main.controls().map(\.name).contains("Monthly stop") }
        XCTAssertEqual(main.value("Dictation key"), "Left ⌃ Control", "A modifier key needs the permission")
        XCTAssertEqual(main.controls([.button]).map(\.name).filter { $0.contains("Input Monitoring") }, ["Enable Input Monitoring"])
        XCTAssertEqual(main.pageTexts().filter { $0.contains("Input Monitoring") && !$0.hasPrefix("Enable Input Monitoring") }, [])
    }

    /// Settings fits the opening window and the narrowest one in both looks.
    /// `WF_RENDER_DIR` collects the pictures.
    func testTheMainWindowShowsSettingsWithinItsWidth() throws {
        for (size, name) in [(MainWindowPanes.opening, "opening"), (CGSize(width: 440, height: 460), "narrow")] {
            for scheme in [ColorScheme.light, .dark] {
                let main = try mainWindow(size: size, scheme: scheme)
                try write(main.render(), "after-history-\(name)-\(scheme)")
                main.popUps.forEach { $0.fillSwiftUIItems() }
                let more = try XCTUnwrap(main.popUps.first { $0.itemTitles.contains("Settings…") }, "More lists Settings…")
                more.menu?.performActionForItem(at: more.indexOfItem(withTitle: "Settings…"))
                main.settle { main.controls().map(\.name).contains("Monthly stop") }
                let controls = main.controls([.popUpButton, .checkBox, .textField, .button])
                XCTAssertTrue(controls.map(\.name).contains("Monthly stop"), "Settings is open in the \(name) window")
                XCTAssertTrue(controls.map(\.name).contains("Save API key and test Amazon Bedrock"))
                for control in controls where control.frame.width > 0 {
                    XCTAssertGreaterThanOrEqual(control.frame.minX, main.window.frame.minX - 0.5, "\(control.name) in the \(name) window")
                    XCTAssertLessThanOrEqual(control.frame.maxX, main.window.frame.maxX + 0.5, "\(control.name) in the \(name) window")
                }
                try write(main.render(), "after-settings-\(name)-\(scheme)")
            }
        }
    }

    private func write(_ bitmap: NSBitmapImageRep, _ name: String) throws {
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if ProcessInfo.processInfo.environment["WF_RENDER_DIR"] != nil {
            try png.write(to: MainWindowHost.renderDirectory.appendingPathComponent("\(name).png"))
        }
    }
}
