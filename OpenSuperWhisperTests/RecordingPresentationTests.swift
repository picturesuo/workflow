import Combine
import XCTest
@testable import OpenSuperWhisper

@MainActor
final class RecordingPresentationTests: XCTestCase {
    func testCancelledMicrophoneConnectionReturnsToIdle() {
        let model = ContentViewModel()
        model.updateRecorderState(isRecording: false, isConnecting: true)
        XCTAssertEqual(model.state, .connecting)

        model.updateRecorderState(isRecording: false, isConnecting: false)
        XCTAssertEqual(model.state, .idle)
        XCTAssertNil(model.recordingStartedAt)
    }

    func testRepeatedRecorderEventsDoNotRestartClockOrInvalidateHistory() throws {
        let model = ContentViewModel()
        model.updateRecorderState(isRecording: true, isConnecting: false)
        let startedAt = try XCTUnwrap(model.recordingStartedAt)
        var changes = 0
        let subscription = model.objectWillChange.sink { changes += 1 }

        for _ in 0..<100 {
            model.updateRecorderState(isRecording: true, isConnecting: false)
        }
        XCTAssertEqual(model.recordingStartedAt, startedAt)
        XCTAssertEqual(changes, 0)
        withExtendedLifetime(subscription) {}

        model.updateRecorderState(isRecording: false, isConnecting: false)
        XCTAssertEqual(model.state, .idle)
        XCTAssertNil(model.recordingStartedAt)
    }

    func testLateRecorderEventsDoNotDismissDecodingState() {
        let model = ContentViewModel()
        model.state = .decoding
        model.updateRecorderState(isRecording: false, isConnecting: false)
        model.updateRecorderState(isRecording: true, isConnecting: false)
        XCTAssertEqual(model.state, .decoding)
        XCTAssertNil(model.recordingStartedAt)
    }

    /// The hotkey capsule and meetings share this recorder. Their recording
    /// must not turn the main window's dock on or let its Stop take the audio.
    func testARecordingStartedElsewhereLeavesTheMainWindowIdle() async {
        let recorder = AudioRecorder.shared
        let model = ContentViewModel()
        defer { recorder.isRecording = false }

        recorder.isRecording = true
        // The model hears the recorder through the main run loop, in order, so
        // it has handled the change once this later block runs.
        await withCheckedContinuation { continuation in
            RunLoop.main.perform { continuation.resume() }
        }
        XCTAssertFalse(model.isRecording, "The dock must not offer Stop for a recording it does not own")
        XCTAssertEqual(model.state, .idle)
        XCTAssertNil(model.recordingStartedAt)

        model.startDecoding()
        XCTAssertEqual(model.state, .idle, "Stop must not transcribe audio it does not own")
    }
}
