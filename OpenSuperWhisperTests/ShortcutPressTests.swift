import KeyboardShortcuts
import XCTest
@testable import OpenSuperWhisper

/// What a press of the dictation shortcut does. First the bug: while the
/// capsule showed Processing, No microphone or Recording
/// failed, the next press of the dictation shortcut did nothing.
///
/// Presses enter where every trigger's callback does. The shortcut manager,
/// the capsule and its panel, the recorder and the transcription service are
/// the app's own; the microphone and the speech engine are scripted, and
/// pasting is read at the capsule's delivery call. The panel stays invisible
/// and Esc is never taken from the person using the Mac.
@MainActor
final class ShortcutPressTests: XCTestCase {
    private var app: ShortcutPressFixture!

    override func setUp() async throws { app = try ShortcutPressFixture() }

    override func tearDown() async throws {
        try await app.tearDown()
        app = nil
    }

    func testAPressOnNoMicrophoneStartsOnceThereIsOne() async throws {
        app.connectMicrophone(false)
        await app.tap()
        XCTAssertEqual(app.capsule, .noMicrophone)

        app.connectMicrophone(true)
        await app.tap()
        try await app.recording(1).feed(seconds: 1)

        await app.tap()
        XCTAssertEqual(app.capsule, .decoding, "The next press stops it")
    }

    func testAPressOnRecordingFailedStartsOnceTheMicrophoneOpens() async throws {
        app.hardware.failStandardCapture(with: CocoaError(.fileWriteUnknown))
        await app.tap()
        await app.wait("the notice") { self.app.capsule == .recordingFailed }

        app.hardware.failStandardCapture(with: nil)
        await app.tap()
        try await app.recording(1)
    }

    /// While the earlier words are still being recognized a press is
    /// answered with Processing again; it starts as soon as they are in.
    func testAPressOnProcessingStartsOnceTheEarlierWordsAreIn() async throws {
        await app.tap()
        try await app.recording(1).feed(seconds: 1)
        await app.tap()
        await app.wait("recognition") { !self.app.engine.enteredURLs.isEmpty }
        await app.tap()
        XCTAssertEqual(app.capsule, .busy)
        let notice = app.indicator.viewModel
        await app.tap()
        XCTAssertEqual(app.capsule, .busy)
        XCTAssertFalse(app.indicator.viewModel === notice, "The press was answered, not dropped")

        app.engine.finish(try XCTUnwrap(app.engine.enteredURLs.first), text: "send the notes to the team")
        await app.wait("the earlier words to be pasted") { self.app.pasted == ["send the notes to the team"] }
        XCTAssertEqual(app.capsule, .busy, "The notice outlives the recognition it was about")
        await app.tap()
        try await app.recording(2)
    }

    func testAPressAfterTheRecordingEndedOnItsOwnStartsANewOne() async throws {
        await app.tap()
        let capture = try await app.recording(1)
        capture.feed(seconds: 1)
        capture.endOnItsOwn()
        await app.wait("recognition") { !self.app.engine.enteredURLs.isEmpty }
        app.engine.finish(try XCTUnwrap(app.engine.enteredURLs.first), text: "the words before it ended")
        await app.wait("the notice") { self.app.capsule == .recordingCutShort }

        await app.tap()
        try await app.recording(2)
    }

    func testHoldingDuringANoticeRecordsUntilTheRelease() async throws {
        app.connectMicrophone(false)
        await app.tap()
        app.connectMicrophone(true)

        await app.press()
        let capture = try await app.recording(1)
        capture.feed(seconds: 1)
        await app.passHoldThreshold()
        XCTAssertEqual(app.capsule, .recording)
        await app.release()
        await app.wait("the release to stop it") { capture.finishCount == 1 }
    }

    func testADoublePressDuringANoticeStarts() async throws {
        AppPreferences.shared.doublePressToTrigger = true
        app.connectMicrophone(false)
        await app.tap()
        await app.tap()
        XCTAssertEqual(app.capsule, .noMicrophone)
        app.connectMicrophone(true)

        await app.tap()
        XCTAssertEqual(app.capsule, .noMicrophone, "One press of two starts nothing")
        await app.tap()
        try await app.recording(1)
    }

    /// The trigger key used in another shortcut, such as Fn with an arrow.
    func testAChordTakesBackTheNoticeItsPressShowed() async {
        app.connectMicrophone(false)
        await app.press()
        XCTAssertEqual(app.capsule, .noMicrophone)
        await app.chord()
        // Sooner than the notice's own 2 seconds.
        await app.wait("the notice to go", timeout: 1.5) { self.app.capsule == nil }
    }

    func testEscTakesBackANoticeAndCancelsARecording() async throws {
        app.connectMicrophone(false)
        await app.tap()
        XCTAssertEqual(app.capsule, .noMicrophone)
        app.escape()
        // Sooner than the notice's own 2 seconds.
        await app.wait("the notice to go", timeout: 1.5) { self.app.capsule == nil }

        app.connectMicrophone(true)
        await app.tap()
        let capture = try await app.recording(1)
        app.escape()
        await app.wait("the capture to close") { capture.finishCount == 1 }
        await app.wait("the capsule to go") { self.app.capsule == nil }
    }

    /// The cancelled dictation still says it records while its capsule fades out.
    func testAPressRightAfterACancelStartsANewDictation() async throws {
        await app.tap()
        try await app.recording(1)
        await app.wait("the capsule") { self.app.indicator.window?.isVisible == true }
        app.escape()

        await app.tap()
        try await app.recording(2)
    }

    /// Nobody dragged the capsule: the press itself opens it at the top
    /// center, with no wait to look up the text cursor.
    func testAPressOpensTheCapsuleAtItsFixedPlaceAtOnce() async throws {
        await app.press()
        let panel = try XCTUnwrap(app.indicator.window)
        XCTAssertTrue(panel.isVisible)
        let screen = try XCTUnwrap(NSScreen.screens.first { $0.frame.intersects(panel.frame) }).frame
        XCTAssertEqual(panel.frame.midX, screen.midX, accuracy: 1)
        XCTAssertEqual(panel.frame.midY + IndicatorWindow.cardSize.height / 2, screen.maxY - 100, accuracy: 1)
    }

    func testAPressOpensADraggedCapsuleWhereItWasDropped() async throws {
        let panel = try XCTUnwrap(app.indicator.window)
        let screen = try XCTUnwrap(NSScreen.screens.first).visibleFrame
        let dropped = CGPoint(x: screen.minX + 300, y: screen.minY + 200)
        panel.setFrameOrigin(IndicatorPlacement.windowOrigin(forCardCenter: dropped, windowSize: panel.frame.size))
        app.indicator.windowDidMove(byUser: true)
        panel.setFrameOrigin(.zero)

        await app.press()
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.frame.midX, dropped.x, accuracy: 1)
        XCTAssertEqual(panel.frame.midY, dropped.y, accuracy: 1)
    }
}

/// WorkFlow from the shortcut to the pasted words, on scripted hardware.
@MainActor
final class ShortcutPressFixture {
    let hardware = ScriptedRecordingHardware()
    let engine = ControlledTranscriptionEngine { _ in }
    let indicator: IndicatorWindowManager
    private(set) var pasted: [String] = []

    private let shortcut: ShortcutManager
    private let store: RecordingStore
    private let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-shortcut-press-\(UUID())")
    private let defaultsName = "ShortcutPressTests-\(UUID())"
    private let savedMicrophone = MicrophoneService.shared.currentMicrophone
    private let savedHold = AppPreferences.shared.holdToRecord
    private let savedDoublePress = AppPreferences.shared.doublePressToTrigger

    init() throws {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        KeyboardShortcuts.setShortcut(nil, for: .escape)
        AppPreferences.shared.holdToRecord = true
        AppPreferences.shared.doublePressToTrigger = false

        let recorder = AudioRecorder(hardware: hardware, temporaryDirectory: scratch, stopTail: 0.05)
        let service = TranscriptionService(engine: engine)
        let gate = LatestDictationGate()
        let store = try BesideQueueFixtures.store(recordingsDirectory: scratch)
        self.store = store
        var paste: (String) -> Void = { _ in }
        indicator = IndicatorWindowManager(defaults: UserDefaults(suiteName: defaultsName)!) { target in
            let dictation = IndicatorViewModel(
                pasteTarget: target, latestDictationGate: gate, transcriptionService: service, recordingStore: store,
                cleanupPipeline: BesideQueueFixtures.localPipeline(),
                delivery: { paste($0); return .pasteSent }
            )
            dictation.recorder = recorder
            return dictation
        }
        shortcut = ShortcutManager(indicator: indicator)
        indicator.warmUp()
        indicator.window?.alphaValue = 0
        indicator.window?.ignoresMouseEvents = true
        connectMicrophone(true)
        paste = { [weak self] in self?.pasted.append($0) }
    }

    func tearDown() async throws {
        indicator.stopForce()
        await wait("the capsule to go") { self.capsule == nil }
        for row in try await store.fetchRecordings(limit: 10, offset: 0) { try? FileManager.default.removeItem(at: row.url) }
        try? FileManager.default.removeItem(at: scratch)
        UserDefaults.standard.removePersistentDomain(forName: defaultsName)
        MicrophoneService.shared.currentMicrophone = savedMicrophone
        AppPreferences.shared.holdToRecord = savedHold
        AppPreferences.shared.doublePressToTrigger = savedDoublePress
        KeyboardShortcuts.reset(.escape)
        // Resetting also registers Esc as a system-wide hot key.
        KeyboardShortcuts.disable(.escape)
    }

    /// What the capsule shows, nil once it is gone.
    var capsule: RecordingState? { indicator.viewModel?.state }

    func connectMicrophone(_ connected: Bool) {
        MicrophoneService.shared.currentMicrophone = connected ? MainWindowFixtures.microphone : nil
    }

    func press() async { shortcut.handleKeyDown(); await mainQueue() }
    func release() async { shortcut.handleKeyUp(); await mainQueue() }
    func chord() async { shortcut.handleChord(); await mainQueue() }
    func escape() { shortcut.handleEscape() }

    func tap() async {
        await press()
        await release()
    }

    /// Runs after the hold timer of a press already made, which has the same delay.
    func passHoldThreshold() async {
        await withCheckedContinuation { done in DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { done.resume() } }
    }

    private func mainQueue() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    /// The `number`th capture the presses opened, with the capsule listening.
    @discardableResult
    func recording(_ number: Int, file: StaticString = #filePath, line: UInt = #line) async throws -> ScriptedCapture {
        await wait("recording \(number)", file: file, line: line) {
            self.hardware.captures.count == number && self.capsule == .recording
        }
        return try XCTUnwrap(hardware.captures.last, file: file, line: line)
    }

    func wait(
        _ what: String, timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), "Timed out waiting for \(what)", file: file, line: line)
    }
}
