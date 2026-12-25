import AppKit
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// The Meetings page's Start meeting button, asked for so a meeting starts
/// from Meetings itself with one click: the whole `ContentView` in an
/// offscreen window, its meeting controller on the real `AudioRecorder` with
/// scripted hardware, so no microphone opens and nothing is transcribed.
@MainActor
final class MeetingStartHeaderTests: XCTestCase {
    private var directory: URL!
    private var hardware: ScriptedRecordingHardware!
    private var recorder: AudioRecorder!
    private var meeting: MeetingSessionController!
    private var queued: [(url: URL, title: String)] = []
    private var appStorage: UserDefaults!
    private var appStorageSuite = ""

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-meeting-header-\(UUID())")
        hardware = ScriptedRecordingHardware()
        recorder = AudioRecorder(hardware: hardware, temporaryDirectory: directory, stopTail: 0.05)
        queued = []
        meeting = MeetingSessionController(recorder: recorder) { [weak self] url, title, _ in
            self?.queued.append((url, title))
        }
        appStorageSuite = testSuiteName("MeetingStartHeaderTests")
        appStorage = UserDefaults(suiteName: appStorageSuite)
        _ = MainWindowRequest.takeRequest()
    }

    override func tearDown() {
        meeting.cancel()
        meeting = nil
        recorder = nil
        appStorage.removePersistentDomain(forName: appStorageSuite)
        try? FileManager.default.removeItem(at: directory)
        _ = MainWindowRequest.takeRequest()
        super.tearDown()
    }

    private func host() throws -> MainWindowHost {
        try MainWindowHost(recordings: MainWindowFixtures.history(), size: MainWindowPanes.opening, scheme: .light,
                           appStorage: appStorage, meetingController: meeting)
    }

    private func openMeetings(_ window: MainWindowHost) {
        MainWindowRequest.open(.history(.meetings))
        window.settle { window.viewModel.scope == .meetings && window.nameField != nil }
    }

    // MARK: - Status

    func testStatusFollowsTheMeeting() {
        let started = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(MeetingStartHeader.Status.of(meeting: .idle, startedAt: nil), .ready)
        XCTAssertEqual(MeetingStartHeader.Status.of(meeting: .recording(title: "Sync"), startedAt: nil),
                       .connecting(title: "Sync"), "No clock until the microphone delivers audio")
        XCTAssertEqual(MeetingStartHeader.Status.of(meeting: .recording(title: "Sync"), startedAt: started),
                       .recording(title: "Sync", startedAt: started))
        XCTAssertEqual(MeetingStartHeader.Status.of(meeting: .saving(title: "Sync"), startedAt: nil),
                       .saving(title: "Sync"))
    }

    // MARK: - One click

    func testOneClickStartsTheMeetingUnderTheNameAndStopAndSaveQueuesItOnce() throws {
        let window = try host()
        openMeetings(window)
        let field = try XCTUnwrap(window.nameField, "Meetings shows the name field")
        let defaultPrefix = "Meeting "
        XCTAssertTrue(field.stringValue.hasPrefix(defaultPrefix), "Filled with the default name, got \(field.stringValue)")
        XCTAssertNotNil(window.headerButton(MeetingStartHeader.startTitle), "Meetings shows Start meeting")
        XCTAssertNil(window.headerButton(MeetingStartHeader.stopTitle))

        window.type("Planning sync", into: field)
        XCTAssertEqual(window.pressHeaderButton(MeetingStartHeader.startTitle), true)
        window.settle { self.meeting.startedAt != nil }

        XCTAssertEqual(meeting.state, .recording(title: "Planning sync"), "One click records under the typed name")
        XCTAssertNil(window.window.attachedSheet, "No name dialog or alert")
        XCTAssertNotNil(meeting.startedAt)
        XCTAssertNotNil(window.headerButton(MeetingStartHeader.stopTitle), "Recording shows Stop and save")
        XCTAssertNil(window.headerButton(MeetingStartHeader.startTitle))
        XCTAssertTrue(window.headerText.contains { $0.hasPrefix("Recording 0:0") }, "The clock runs: \(window.headerText)")
        XCTAssertTrue(window.headerText.contains("Planning sync"))

        hardware.captures[0].feed(seconds: 2)
        XCTAssertEqual(window.pressHeaderButton(MeetingStartHeader.stopTitle), true)
        window.settle { self.meeting.state == .idle && self.queued.count == 1 }

        XCTAssertEqual(queued.map(\.title), ["Planning sync"], "Saved once, under its name")
        XCTAssertNil(meeting.issue)
        XCTAssertNotNil(window.headerButton(MeetingStartHeader.startTitle), "Back to Start meeting")
        let refreshed = try XCTUnwrap(window.nameField)
        XCTAssertTrue(refreshed.stringValue.hasPrefix(defaultPrefix), "The next meeting gets a fresh default name, got \(refreshed.stringValue)")
        window.close()
    }

    /// The approved plan's meeting-alongside part removes the dictation lock:
    /// "you can't start a meeting while you're having other chats, so try
    /// and make it so that you can do both at once".
    func testStartMeetingWorksWhileADictationRecordsAndSaysTheMeetingKeepsRecording() throws {
        let window = try host()
        openMeetings(window)
        XCTAssertTrue(window.headerText.contains(MeetingStartHeader.dictationNote), "The header says dictation keeps working: \(window.headerText)")
        let dictation = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: dictation))
        window.viewModel.state = .recording
        window.settle { self.recorder.isRecording }

        XCTAssertEqual(window.headerButtonEnabled(MeetingStartHeader.startTitle), true, "Start meeting stays on during a dictation")
        XCTAssertEqual(window.pressHeaderButton(MeetingStartHeader.startTitle), true)
        window.settle { self.meeting.startedAt != nil }
        XCTAssertTrue(meeting.isRecording, "The meeting starts beside the dictation")
        XCTAssertTrue(recorder.ownsRecordingSession(dictation), "The dictation keeps its session")
        XCTAssertTrue(window.headerText.contains(MeetingStartHeader.dictatingNote),
                      "The recording bar says the meeting keeps recording while you dictate: \(window.headerText)")

        recorder.cancelRecording(sessionID: dictation)
        window.viewModel.state = .idle
        window.settle { !self.recorder.isRecording }
        window.settle()
        XCTAssertFalse(window.headerText.contains(MeetingStartHeader.dictatingNote), "The note goes with the dictation: \(window.headerText)")
        XCTAssertTrue(meeting.isRecording, "Ending the dictation leaves the meeting recording")
        window.close()
    }

    // MARK: - Entry points

    func testMoreMenuOpensMeetingsWithTheNameFocused() throws {
        let window = try host()
        XCTAssertEqual(window.viewModel.scope, .all)
        window.popUps.forEach { $0.fillSwiftUIItems() }
        let more = try XCTUnwrap(window.popUps.first { $0.itemTitles.contains("Start Meeting Recording…") },
                                 "More lists Start Meeting Recording…; menus hold \(window.popUps.map(\.itemTitles))")
        let index = more.indexOfItem(withTitle: "Start Meeting Recording…")
        XCTAssertEqual(more.item(at: index)?.isEnabled, true)
        more.menu?.performActionForItem(at: index)
        window.settle { window.viewModel.scope == .meetings && window.nameFieldIsFocused }

        XCTAssertEqual(window.viewModel.scope, .meetings, "More opens Meetings")
        XCTAssertTrue(window.nameFieldIsFocused, "with the name field focused")
        XCTAssertEqual(meeting.state, .idle, "and starts nothing on its own")
        XCTAssertNil(window.window.attachedSheet, "No name dialog")
        window.close()
    }

    func testMenuBarItemOpensMeetingsFocusedAndStopsARecordingMeeting() throws {
        let window = try host()
        var shownWindow = 0
        AppDelegate.performMeetingMenuItem(meeting) { shownWindow += 1 }
        window.settle { window.viewModel.scope == .meetings && window.nameFieldIsFocused }

        XCTAssertEqual(shownWindow, 1, "The menu bar brings the window forward")
        XCTAssertEqual(window.viewModel.scope, .meetings)
        XCTAssertTrue(window.nameFieldIsFocused)
        XCTAssertEqual(meeting.state, .idle)

        XCTAssertTrue(meeting.start(title: "Standup"))
        window.settle { self.meeting.startedAt != nil }
        hardware.captures[0].feed(seconds: 1)
        AppDelegate.performMeetingMenuItem(meeting) { shownWindow += 1 }
        window.settle { self.meeting.state == .idle && self.queued.count == 1 }
        XCTAssertEqual(queued.map(\.title), ["Standup"], "While recording, the menu bar item stops and saves")
        XCTAssertEqual(shownWindow, 1)
        window.close()
    }

    /// Asked for: "The menu bar's meeting item and microphone list show the
    /// present state, not the one before."
    func testMenuBarShowsTheMeetingAndMicrophonesAsTheyAreNow() async throws {
        let microphones = MicrophoneService.shared
        let saved = (microphones.availableMicrophones, microphones.currentMicrophone)
        defer { (microphones.availableMicrophones, microphones.currentMicrophone) = saved }
        let app = AppDelegate(meeting: meeting)
        app.observeMeetingChanges()
        app.observeMicrophoneChanges()

        func settle(until condition: () -> Bool = { false }) async throws {
            for _ in 0..<100 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        func shows(_ title: String) -> Bool { app.statusMenu?.items.contains { $0.title == title } == true }
        func microphoneItems() -> [NSMenuItem] {
            app.statusMenu?.items.first { $0.title == "Microphone" }?.submenu?.items.filter { !$0.isSeparatorItem } ?? []
        }

        try await settle { shows("Start Meeting Recording…") }
        XCTAssertTrue(shows("Start Meeting Recording…"))
        XCTAssertTrue(meeting.start(title: "Standup"))
        try await settle { self.meeting.startedAt != nil }
        try await settle { !shows("Start Meeting Recording…") }
        XCTAssertFalse(shows("Start Meeting Recording…"), "Before the fix a running meeting still read Start")
        XCTAssertTrue(shows(meeting.statusLabel), "\(app.statusMenu?.items.map(\.title) ?? [])")

        hardware.captures[0].feed(seconds: 1)
        await meeting.stop()
        XCTAssertEqual(meeting.state, .idle)
        try await settle { shows("Start Meeting Recording…") }
        XCTAssertTrue(shows("Start Meeting Recording…"), "Before the fix a saved meeting still read as saving")

        let desk = MicrophoneService.AudioDevice(id: "fixture-desk", name: "Desk Microphone", manufacturer: nil, isBuiltIn: false)
        microphones.availableMicrophones = [MainWindowFixtures.microphone, desk]
        microphones.currentMicrophone = MainWindowFixtures.microphone
        // Waits for the names, since the Mac running this may have two microphones of its own.
        try await settle { microphoneItems().map(\.title) == ["Fixture Microphone", "Desk Microphone"] }
        XCTAssertEqual(microphoneItems().map(\.title), ["Fixture Microphone", "Desk Microphone"])
        XCTAssertEqual(microphoneItems().filter { $0.state == .on }.map(\.title), ["Fixture Microphone"])

        microphones.currentMicrophone = desk
        try await settle { microphoneItems().last?.state == .on }
        XCTAssertEqual(microphoneItems().filter { $0.state == .on }.map(\.title), ["Desk Microphone"])

        microphones.availableMicrophones = [desk]
        try await settle { microphoneItems().count == 1 }
        XCTAssertEqual(microphoneItems().map(\.title), ["Desk Microphone"], "Before the fix an unplugged microphone stayed listed")
    }
}

/// What the main window says about Regenerate: the notice when one fails,
/// and where Regenerate With sends the text.
@MainActor
final class RegenerateNoticeTests: XCTestCase {
    /// Synchronous because it turns the run loop, which an async test may not.
    func testTheWindowShowsAFailedRegenerateUntilItIsDismissed() throws {
        let suite = testSuiteName("RegenerateNoticeTests")
        let storage = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { storage.removePersistentDomain(forName: suite) }
        let window = try MainWindowHost(recordings: MainWindowFixtures.history(), size: MainWindowPanes.opening,
                                        scheme: .light, appStorage: storage)
        defer { window.close() }
        let queue = window.viewModel.transcriptionQueue
        let meeting = try XCTUnwrap(window.viewModel.recordings.first { $0.title == "Product review" })
        let message = "Couldn’t regenerate the meeting “Product review”. Its audio file is missing. Its text is unchanged."
        XCTAssertFalse(window.headerText.contains(message))

        Task { await queue.requeueRecording(meeting) }
        window.settle { window.headerText.contains(message) }
        XCTAssertTrue(window.headerText.contains(message), "\(window.headerText)")

        XCTAssertEqual(window.pressHeaderButton("Dismiss"), true)
        window.settle { !window.headerText.contains(message) }
        XCTAssertFalse(window.headerText.contains(message))
        XCTAssertNil(window.headerButton("Dismiss"))
    }

    /// Asked for: with AI cleanup off, "Regenerate With may still send, and
    /// names the provider".
    func testTheRegenerateMenuNamesTheProviderAndFollowsTheSwitch() throws {
        let keys = ["bedrockCleanupEnabled", "cleanupProviderID", "azureOpenAIDeployment", "ollamaModelID"]
        let standard = UserDefaults.standard
        let saved = keys.map { standard.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) {
                if let value { standard.set(value, forKey: key) } else { standard.removeObject(forKey: key) }
            }
        }
        for key in keys { standard.removeObject(forKey: key) }
        standard.set(true, forKey: "bedrockCleanupEnabled")
        standard.set(CleanupProviderID.azureOpenAI.rawValue, forKey: "cleanupProviderID")
        standard.set("cleanup-first", forKey: "azureOpenAIDeployment")
        let recording = try XCTUnwrap(MainWindowFixtures.history().first { $0.cleanupSource == .bedrock })
        var actions = HistoryItemActions()
        actions.regenerateWith = { _ in }
        // One menu for every step: a menu already built must follow Settings.
        let host = OffscreenHost(Menu("Regenerate") {
            RegenerateMenuItems(recording: recording, filters: [], actions: actions)
        }, size: CGSize(width: 200, height: 40))
        let popUp = try XCTUnwrap(host.popUps.first)
        func titles() -> [String] {
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            host.host.layoutSubtreeIfNeeded()
            popUp.fillSwiftUIItems()
            return popUp.itemTitles
        }
        func names(_ line: String, _ model: String, in titles: [String]) -> Bool {
            titles.contains { $0.hasPrefix(line) && $0.contains(model) }
        }

        var shown = titles()
        XCTAssertTrue(shown.contains("Same Filter"), "\(shown)")
        XCTAssertTrue(names("Cleanup sends text to Azure OpenAI", "cleanup-first", in: shown), "\(shown)")

        standard.set(false, forKey: "bedrockCleanupEnabled")
        shown = titles()
        XCTAssertTrue(shown.contains("Without AI Cleanup"), "\(shown)")
        XCTAssertFalse(shown.contains("Same Filter"), "\(shown)")

        standard.set("cleanup-second", forKey: "azureOpenAIDeployment")
        shown = titles()
        XCTAssertTrue(names("Cleanup sends text to Azure OpenAI", "cleanup-second", in: shown), "\(shown)")

        standard.set("local-model", forKey: "ollamaModelID")
        standard.set(CleanupProviderID.ollama.rawValue, forKey: "cleanupProviderID")
        shown = titles()
        XCTAssertTrue(names("Local cleanup:", "local-model", in: shown), "\(shown)")

        // Asked for: a meeting "follows the meeting switch ... whatever the AI
        // cleanup switch for dictations says", which is off here.
        var cleaned = recording
        cleaned.mode = .meeting
        var uncleaned = cleaned
        uncleaned.cleanupRequested = false
        uncleaned.cleanupSource = .disabled
        for (meeting, whenOn) in [(cleaned, "Same Filter"), (uncleaned, "With AI Cleanup")] {
            standard.set(false, forKey: "meetingCleanupEnabled")
            let host = OffscreenHost(Menu("Regenerate") {
                RegenerateMenuItems(recording: meeting, filters: [], actions: actions)
            }, size: CGSize(width: 200, height: 40))
            let popUp = try XCTUnwrap(host.popUps.first)
            for (isOn, expected) in [(false, "Without AI Cleanup"), (true, whenOn)] {
                standard.set(isOn, forKey: "meetingCleanupEnabled")
                RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                host.host.layoutSubtreeIfNeeded()
                popUp.fillSwiftUIItems()
                XCTAssertTrue(popUp.itemTitles.contains(expected), "\(popUp.itemTitles)")
            }
        }
    }
}

private extension MainWindowHost {
    var nameField: NSTextField? {
        allViews().compactMap { $0 as? NSTextField }.first { $0.placeholderString == "Meeting name" }
    }

    var nameFieldIsFocused: Bool {
        guard let field = nameField, let editor = window.firstResponder as? NSTextView else { return false }
        return editor.delegate as? NSTextField === field
    }

    func type(_ text: String, into field: NSTextField) {
        field.stringValue = text
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        settle()
    }

    /// What VoiceOver reads for every element of the window, in tree order.
    var headerText: [String] {
        func spoken(_ element: Any, depth: Int) -> [String] {
            guard depth < 60, let node = element as? NSObject else { return [] }
            let own = HostedAction.spokenText(of: node).map { [$0] } ?? []
            let children = HostedAction.read("accessibilityChildren", of: node) as? [Any] ?? []
            return own + children.flatMap { spoken($0, depth: depth + 1) }
        }
        return AccessibilityTree.withSwiftUITree { spoken(host, depth: 0) }
    }

    func headerButton(_ title: String) -> HostedAction? {
        AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: host) {
                HostedAction.read("accessibilityRole", of: $0) as? String == NSAccessibility.Role.button.rawValue
                    && HostedAction.spokenText(of: $0) == title
            }
        }
    }

    func headerButtonEnabled(_ title: String) -> Bool? {
        AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: host) {
                HostedAction.read("accessibilityRole", of: $0) as? String == NSAccessibility.Role.button.rawValue
                    && HostedAction.spokenText(of: $0) == title
            }?.isEnabled
        }
    }

    /// Presses the button the way VoiceOver does, enabled or not, so a
    /// disabled button is shown to ignore the press; nil when it is not there.
    func pressHeaderButton(_ title: String) -> Bool? {
        let result: Bool? = AccessibilityTree.withSwiftUITree {
            guard let button = HostedAction.first(in: host, where: {
                HostedAction.read("accessibilityRole", of: $0) as? String == NSAccessibility.Role.button.rawValue
                    && HostedAction.spokenText(of: $0) == title
            }) else { return nil }
            return button.press()
        }
        settle()
        return result
    }

    /// Return in the name field, through the field editor as typing sends it.
    func pressReturnInNameField() {
        guard let field = nameField else { return XCTFail("No name field") }
        window.makeFirstResponder(field)
        guard let editor = window.firstResponder as? NSTextView else { return XCTFail("The name field is not being edited") }
        editor.insertNewline(nil)
        settle()
    }
}
