import AppKit
import XCTest
@testable import OpenSuperWhisper

/// The bug: a dictation started with a quick tap keeps listening until the
/// shortcut is pressed again, so one stray tap kept the microphone on for
/// 50.7 hours across five lid closes. A Mac about to sleep now ends an open
/// dictation the way a lost microphone does, keeping its audio and words.
///
/// The capsule, the recorder, the transcription service and History are the
/// app's own. The microphone and the speech engine are scripted, and pasting
/// is read at the capsule's delivery call. The notification is the one
/// macOS posts before it sleeps; this does not sleep the Mac.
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
        let engine = ControlledTranscriptionEngine { _ in }
        let service = TranscriptionService(engine: engine)
        let store = try BesideQueueFixtures.store(recordingsDirectory: scratch)
        let microphones = MicrophoneService.shared
        let savedMicrophone = microphones.currentMicrophone
        microphones.currentMicrophone = MainWindowFixtures.microphone
        defer { microphones.currentMicrophone = savedMicrophone }
        let hardware = ScriptedRecordingHardware()
        let recorder = AudioRecorder(hardware: hardware, temporaryDirectory: scratch, stopTail: 0.05)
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

        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: NSWorkspace.shared)

        await wait("the dictation to reach recognition") { !engine.enteredURLs.isEmpty }
        XCTAssertEqual(capsule.state, .decoding, "Sleep stops the recording; nobody pressed the shortcut")
        engine.finish(try XCTUnwrap(engine.enteredURLs.first), text: "the words spoken before the lid closed")
        await wait("the dictation to be delivered") { !pasted.isEmpty }
        XCTAssertEqual(pasted, ["the words spoken before the lid closed"])
        XCTAssertEqual(capture.finishCount, 1, "The microphone is closed")
        XCTAssertFalse(recorder.isRecording)

        let row = try await row(in: store) { $0.mode == .dictation && !$0.isPending }
        XCTAssertEqual(row.status, .completed)
        XCTAssertEqual(row.transcription, "the words spoken before the lid closed")
        XCTAssertEqual(row.duration, 1, accuracy: 0.1, "The audio recorded before sleep is kept")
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
