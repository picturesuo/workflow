import AppKit
import XCTest
@testable import OpenSuperWhisper

/// Asked for: while a meeting records, the menu bar item shows WorkFlow's
/// icon, a red dot and the running time, updated once a minute, with a
/// VoiceOver label that says the same, and goes back when the meeting ends;
/// quitting while a meeting records asks first and keeps its name.
///
/// The app's own delegate, with a button of the test's in place of the menu
/// bar's, on the real `AudioRecorder` with scripted hardware.
@MainActor
final class MeetingMenuBarSignTests: XCTestCase {
    private var directory: URL!
    private var hardware: ScriptedRecordingHardware!
    private var meeting: MeetingSessionController!
    private var queued: [String] = []
    /// While set, a stopped meeting is still being saved.
    private var savingIsHeld = false
    private let button = NSButton()

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-meeting-sign-\(UUID())")
        hardware = ScriptedRecordingHardware()
        queued = []
        savingIsHeld = false
        let recorder = AudioRecorder(hardware: hardware, temporaryDirectory: directory, stopTail: 0.05)
        meeting = MeetingSessionController(recorder: recorder) { [weak self] _, title, _ in
            while self?.savingIsHeld == true { try? await Task.sleep(nanoseconds: 5_000_000) }
            self?.queued.append(title)
        }
    }

    override func tearDown() async throws {
        meeting.cancel()
        meeting = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func wait(_ what: String, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), "Timed out waiting for \(what)", file: file, line: line)
    }

    private func startMeeting() async {
        XCTAssertTrue(meeting.start(title: "Standup"))
        await wait("the meeting's clock to start") { meeting.startedAt != nil }
        hardware.captures[0].feed(seconds: 1)
    }

    func testTheItemShowsTheMeetingsTimeAndGoesBackWhenItEnds() async throws {
        // The meeting starts two seconds before it has run for 1 hour 24 minutes.
        var ahead: TimeInterval = 0
        let app = AppDelegate(meeting: meeting, now: { Date().addingTimeInterval(ahead) })
        app.statusButton = button
        app.observeMeetingChanges()
        await wait("the plain icon") { button.image != nil }
        XCTAssertEqual(button.title, "")
        XCTAssertEqual(button.accessibilityLabel(), "WorkFlow")

        ahead = 84 * 60 - 2
        await startMeeting()
        await wait("the dot and the time") { button.title == "● 1:23" }
        XCTAssertEqual(button.accessibilityLabel(), "Meeting recording, 1 hour 23 minutes")
        XCTAssertNotNil(button.image, "Beside the icon")
        let dot = button.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertEqual(dot, .systemRed)
        await wait("the next minute, with nothing else changing") { button.title == "● 1:24" }
        XCTAssertEqual(button.accessibilityLabel(), "Meeting recording, 1 hour 24 minutes")

        await meeting.stop()
        await wait("the plain icon again") { button.title.isEmpty }
        XCTAssertEqual(button.accessibilityLabel(), "WorkFlow")
        XCTAssertNotNil(button.image)
    }

    func testTimesReadAsHoursAndMinutes() {
        for (seconds, time, spoken) in [
            (0.0, "0:00", "0 minutes"), (59.9, "0:00", "0 minutes"), (60, "0:01", "1 minute"),
            (3_600, "1:00", "1 hour 0 minutes"), (50.7 * 3_600, "50:42", "50 hours 42 minutes"),
        ] {
            XCTAssertEqual(MeetingMenuBarSign.time(seconds), time)
            XCTAssertEqual(MeetingMenuBarSign.spoken(seconds), "Meeting recording, \(spoken)")
        }
    }

    // MARK: Quitting

    func testQuittingDuringAMeetingAsksAndThenSavesItUnderItsName() async {
        var asked: [String] = []
        var answer = false
        var quits = 0
        let app = AppDelegate(
            meeting: meeting,
            confirmsEndingMeeting: { asked.append($0); return answer },
            finishQuitting: { quits += 1 }
        )
        XCTAssertEqual(app.applicationShouldTerminate(NSApplication.shared), .terminateNow, "Nothing records, nothing to ask")
        XCTAssertEqual(asked, [])

        await startMeeting()
        XCTAssertEqual(app.applicationShouldTerminate(NSApplication.shared), .terminateCancel, "Keep Recording")
        XCTAssertEqual(asked, ["Standup"])
        XCTAssertTrue(meeting.isRecording)

        answer = true
        savingIsHeld = true
        XCTAssertEqual(app.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        await wait("the meeting to stop") { meeting.isSaving }
        XCTAssertEqual(quits, 0, "WorkFlow stays until the meeting is saved")
        savingIsHeld = false
        await wait("WorkFlow to quit") { quits == 1 }
        XCTAssertEqual(queued, ["Standup"], "Saved once, under its name, before the quit")
    }

    func testQuittingWhileAStoppedMeetingIsSavedWaitsWithoutAsking() async {
        var quits = 0
        let app = AppDelegate(
            meeting: meeting,
            confirmsEndingMeeting: { _ in XCTFail("The meeting has already ended"); return false },
            finishQuitting: { quits += 1 }
        )
        await startMeeting()
        savingIsHeld = true
        let stop = Task { await meeting.stop() }
        await wait("the save to begin") { meeting.isSaving }
        XCTAssertEqual(app.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        savingIsHeld = false
        await wait("WorkFlow to quit") { quits == 1 }
        XCTAssertEqual(queued, ["Standup"])
        await stop.value
    }
}
