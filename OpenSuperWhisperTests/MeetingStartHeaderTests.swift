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
        appStorageSuite = "MeetingStartHeaderTests-\(UUID().uuidString)"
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

    func testStatusFollowsTheMeetingAndTheDictation() {
        let started = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(MeetingStartHeader.Status.of(meeting: .idle, startedAt: nil, dictationState: .idle), .ready)
        XCTAssertEqual(MeetingStartHeader.Status.of(meeting: .idle, startedAt: nil, dictationState: .recording),
                       .unavailable(reason: "A dictation is recording. Start the meeting once it ends."))
        XCTAssertEqual(MeetingStartHeader.Status.of(meeting: .idle, startedAt: nil, dictationState: .connecting),
                       .unavailable(reason: "A dictation is recording. Start the meeting once it ends."))
        XCTAssertEqual(MeetingStartHeader.Status.of(meeting: .idle, startedAt: nil, dictationState: .decoding),
                       .unavailable(reason: "A dictation is being transcribed. Start the meeting once it finishes."))
        XCTAssertEqual(MeetingStartHeader.Status.of(meeting: .recording(title: "Sync"), startedAt: nil, dictationState: .idle),
                       .connecting(title: "Sync"), "No clock until the microphone delivers audio")
        XCTAssertEqual(MeetingStartHeader.Status.of(meeting: .recording(title: "Sync"), startedAt: started, dictationState: .idle),
                       .recording(title: "Sync", startedAt: started))
        XCTAssertEqual(MeetingStartHeader.Status.of(meeting: .saving(title: "Sync"), startedAt: nil, dictationState: .idle),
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

    func testStartIsOffWithItsReasonWhileADictationRecords() throws {
        let window = try host()
        openMeetings(window)
        window.viewModel.state = .recording
        window.settle()

        XCTAssertEqual(window.headerButtonEnabled(MeetingStartHeader.startTitle), false)
        XCTAssertTrue(window.headerText.contains("A dictation is recording. Start the meeting once it ends."),
                      "The reason shows: \(window.headerText)")
        _ = window.pressHeaderButton(MeetingStartHeader.startTitle)
        XCTAssertEqual(meeting.state, .idle, "Pressing Start meeting starts no meeting over a dictation")
        window.pressReturnInNameField()
        XCTAssertEqual(meeting.state, .idle, "Return in the name field starts no meeting over a dictation")

        window.viewModel.state = .idle
        window.settle()
        XCTAssertEqual(window.headerButtonEnabled(MeetingStartHeader.startTitle), true)
        window.pressReturnInNameField()
        window.settle { self.meeting.isRecording }
        XCTAssertTrue(meeting.isRecording, "Once the dictation ends, Return in the name field starts the meeting")
        window.close()
    }

    // MARK: - Entry points

    func testMoreMenuOpensMeetingsWithTheNameFocused() throws {
        let window = try host()
        XCTAssertEqual(window.viewModel.scope, .all)
        // SwiftUI fills a Menu's items only as it opens, from its menu delegate's
        // popUpButtonCell:willShowMenu:; menu update() and menuWillOpen: leave it
        // empty. Calling that method fills the items without showing the menu.
        let willShowMenu = NSSelectorFromString("popUpButtonCell:willShowMenu:")
        for popUp in window.popUps {
            guard let menu = popUp.menu, let delegate = menu.delegate as? NSObject,
                  delegate.responds(to: willShowMenu) else { continue }
            _ = delegate.perform(willShowMenu, with: popUp.cell, with: menu)
        }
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
