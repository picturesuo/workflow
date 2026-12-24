import AppKit
import XCTest
@testable import OpenSuperWhisper

/// The bug: a dictation started with a quick tap keeps listening until the
/// shortcut is pressed again, so one stray tap kept the microphone on for
/// 50.7 hours across five lid closes. A Mac about to sleep, a locked screen
/// and a switch to another user each end an open dictation the way a lost
/// microphone does, keeping its audio and words.
///
/// The capsule, the recorder, the transcription service and History are the
/// app's own. The microphone and the speech engine are scripted, and pasting
/// is read at the capsule's delivery call. The sleep and user-switch
/// notifications are the ones macOS posts; this does not sleep the Mac or
/// switch its user. The lock is posted under a name of the test's own, since
/// every app on the Mac would hear the real one.
@MainActor
final class DictationEndsOnItsOwnTests: XCTestCase {
    private var scratch: URL!
    private var historyAudio: [URL] = []

    override func setUp() async throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-ends-on-its-own-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for url in historyAudio { try? FileManager.default.removeItem(at: url) }
        historyAudio = []
        try? FileManager.default.removeItem(at: scratch)
    }

    func testSleepEndsADictationAndDeliversItsWords() async throws {
        try await assertADictationEndsAndDeliversItsWords {
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: NSWorkspace.shared)
        }
    }

    func testSwitchingUserEndsADictationAndDeliversItsWords() async throws {
        try await assertADictationEndsAndDeliversItsWords {
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.sessionDidResignActiveNotification, object: NSWorkspace.shared)
        }
    }

    /// AppKit suspends distributed notifications while an app is not the
    /// front one, and WorkFlow almost never is while someone dictates.
    func testLockingTheScreenEndsADictationWhileAnotherAppIsInFront() async throws {
        let screenLock = Notification.Name("com.picturesuo.WorkFlow.tests.screenIsLocked.\(UUID())")
        let center = DistributedNotificationCenter.default()
        let wasSuspended = center.suspended
        center.suspended = true
        defer { center.suspended = wasSuspended }
        try await assertADictationEndsAndDeliversItsWords(screenLock: screenLock) {
            center.postNotificationName(screenLock, object: nil, userInfo: nil, deliverImmediately: false)
        }
    }

    private func assertADictationEndsAndDeliversItsWords(
        screenLock: Notification.Name = AudioRecorder.screenIsLockedNotification,
        when event: () -> Void
    ) async throws {
        let engine = ControlledTranscriptionEngine { _ in }
        let service = TranscriptionService(engine: engine)
        let store = try BesideQueueFixtures.store(recordingsDirectory: scratch)
        let microphones = MicrophoneService.shared
        let savedMicrophone = microphones.currentMicrophone
        microphones.currentMicrophone = MainWindowFixtures.microphone
        defer { microphones.currentMicrophone = savedMicrophone }
        let hardware = ScriptedRecordingHardware()
        let recorder = AudioRecorder(hardware: hardware, temporaryDirectory: scratch, stopTail: 0.05, screenLockNotification: screenLock)
        var pasted: [String] = []
        let capsule = IndicatorViewModel(
            latestDictationGate: LatestDictationGate(),
            transcriptionService: service,
            recordingStore: store,
            cleanupPipeline: BesideQueueFixtures.localPipeline(),
            delivery: { text in
                pasted.append(text)
                return .pasteSent
            }
        )
        defer { capsule.cleanup() }
        capsule.recorder = recorder

        capsule.startRecording()
        await wait("the dictation's microphone to open") { recorder.isRecording }
        let capture = try XCTUnwrap(hardware.captures.first)
        capture.feed(seconds: 1)

        event()

        await wait("the dictation to reach recognition") { !engine.enteredURLs.isEmpty }
        XCTAssertEqual(capsule.state, .decoding, "The recording stopped; nobody pressed the shortcut")
        engine.finish(try XCTUnwrap(engine.enteredURLs.first), text: "the words spoken before the Mac was left")
        await wait("the dictation to be delivered") { !pasted.isEmpty }
        XCTAssertEqual(pasted, ["the words spoken before the Mac was left"])
        XCTAssertEqual(capture.finishCount, 1, "The microphone is closed")
        XCTAssertFalse(recorder.isRecording)

        let row = try await row(in: store) { $0.mode == .dictation && !$0.isPending }
        XCTAssertEqual(row.status, .completed)
        XCTAssertEqual(row.transcription, "the words spoken before the Mac was left")
        XCTAssertEqual(row.duration, 1, accuracy: 0.1, "The audio recorded until then is kept")
    }

    private func row(in store: RecordingStore, where predicate: (Recording) -> Bool) async throws -> Recording {
        for _ in 0..<500 {
            if let row = try await store.fetchRecordings(limit: 10, offset: 0).first(where: predicate) {
                if !historyAudio.contains(row.url) { historyAudio.append(row.url) }
                return row
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return try XCTUnwrap(nil as Recording?, "History holds the row")
    }

    private func wait(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(condition(), "Timed out waiting for \(what)", file: file, line: line)
    }
}
