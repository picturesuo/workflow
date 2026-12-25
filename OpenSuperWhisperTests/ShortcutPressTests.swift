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
/// and Esc is never taken from the person using the Mac: F20 stands in for it.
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

    // The ask: a disk that fills stops the recording, keeps what was
    // recorded and says so.

    func testAPressOnAFullDiskSaysSoAndStartsOnceThereIsRoom() async throws {
        app.hardware.setFreeDiskSpace(0)
        await app.tap()
        await app.wait("the notice") { self.app.capsule == .diskFull }
        XCTAssertEqual(IndicatorWindow.message(for: .diskFull)?.text, "Disk full")
        XCTAssertTrue(app.hardware.captures.isEmpty)

        app.hardware.setFreeDiskSpace(nil)
        await app.tap()
        try await app.recording(1)
    }

    func testADictationOnADiskThatFillsPastesItsWordsAndSaysWhyItEnded() async throws {
        await app.tap()
        try await app.recording(1).feed(seconds: 1)
        app.hardware.setFreeDiskSpace(0)
        await app.wait("recognition") { !self.app.engine.enteredURLs.isEmpty }
        app.engine.finish(try XCTUnwrap(app.engine.enteredURLs.first), text: "the words before the disk filled")

        await app.wait("the notice") { self.app.capsule == .diskFull }
        XCTAssertEqual(app.pasted, ["the words before the disk filled"])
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

    /// Intent (goal): a dictation started while a password field has focus is
    /// not recorded, sent, saved or copied, and the capsule says so for 2 seconds.
    func testAPressInAPasswordFieldRecordsNothingAndSaysSo() async throws {
        app.passwordFieldHasFocus = true
        await app.press()
        let shown = Date()
        XCTAssertEqual(app.capsule, .passwordField)
        XCTAssertEqual(IndicatorWindow.message(for: .passwordField)?.text, "Password field, not recorded")
        await app.passHoldThreshold()
        await app.release()
        XCTAssertEqual(app.capsule, .passwordField, "Letting go keeps the notice")
        await app.wait("the notice to go") { self.app.capsule == nil }
        // `shown` is read just after the notice appears, hence the slack.
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(shown), 1.9, "The notice stays its 2 seconds")
        XCTAssertTrue(app.hardware.captures.isEmpty)
        XCTAssertEqual(app.pasted, [])
        let rows = try await app.history()
        XCTAssertTrue(rows.isEmpty)

        app.passwordFieldHasFocus = false
        await app.tap()
        try await app.recording(1)
    }

    /// Intent (goal): the check comes before a recording starts, so it never
    /// keeps a running one from being stopped.
    func testAPressInAPasswordFieldStillStopsARunningDictation() async throws {
        await app.tap()
        let capture = try await app.recording(1)
        capture.feed(seconds: 1)
        app.passwordFieldHasFocus = true
        await app.tap()
        await app.wait("the capture to close") { capture.finishCount == 1 }
        XCTAssertEqual(app.capsule, .decoding)
    }

    /// Intent (goal): in a password field, no order of presses, releases,
    /// shortcuts and Esc opens the microphone, with one press or two to start.
    /// Every order of four is tried, which covers the shorter ones too.
    func testNoOrderOfPressesRecordsInAPasswordField() async {
        app.passwordFieldHasFocus = true
        let events: [(String, () async -> Void)] = [
            ("press", { await self.app.press() }), ("release", { await self.app.release() }),
            ("shortcut", { await self.app.chord() }), ("Esc", { self.app.escape() }),
        ]
        var notices = 0
        for doublePress in [false, true] {
            AppPreferences.shared.doublePressToTrigger = doublePress
            for order in 0..<256 {
                let chosen = [order / 64, order / 16 % 4, order / 4 % 4, order % 4].map { events[$0] }
                for event in chosen {
                    await event.1()
                    let capsule = app.capsule
                    if capsule == .passwordField { notices += 1 }
                    guard app.hardware.captures.isEmpty, capsule == nil || capsule == .passwordField else {
                        return XCTFail("\(chosen.map(\.0)), double press \(doublePress): \(String(describing: capsule))")
                    }
                }
                // Forgets a first tap, so each order starts from rest.
                await app.chord()
            }
        }
        XCTAssertGreaterThan(notices, 256, "The presses reached the check")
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

    /// The bug: a click or a key at any time while the trigger key was held
    /// deleted the dictation, its History row and its audio.
    func testAClickOrKeyLateInAHoldKeepsTheDictation() async throws {
        for (index, trigger) in HeldTrigger.allCases.enumerated() {
            await app.hold(trigger, at: 100)
            let capture = try await app.recording(index + 1)
            capture.feed(seconds: 1)
            await app.passHoldThreshold()

            await app.click(at: 220)
            await app.typeKey(at: 221)
            XCTAssertEqual(app.capsule, .recording, "\(trigger)")
            XCTAssertEqual(capture.finishCount, 0, "\(trigger)")

            await app.letGo(trigger, at: 222)
            await app.wait("recognition") { self.app.engine.enteredURLs.count == index + 1 }
            app.engine.finish(try XCTUnwrap(app.engine.enteredURLs.last), text: "words held with \(trigger)")
            await app.wait("the paste") { self.app.pasted.last == "words held with \(trigger)" }
            await app.wait("the capsule to go") { self.app.capsule == nil }
            let row = try await app.history().first { $0.transcription == "words held with \(trigger)" }
            let audio = try XCTUnwrap(row, "\(trigger)").url
            XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path), "\(trigger)")
        }
        XCTAssertEqual(app.pasted.count, HeldTrigger.allCases.count)
    }

    /// The trigger key used in another shortcut, such as ⌃C or ⌃-click.
    func testAShortcutAtTheStartOfAHoldStillCancels() async throws {
        for (index, trigger) in HeldTrigger.allCases.enumerated() {
            await app.hold(trigger, at: 100)
            let capture = try await app.recording(index + 1)
            capture.feed(seconds: 0.9)
            if index.isMultiple(of: 2) { await app.click(at: 100.9) } else { await app.typeKey(at: 100.9) }
            await app.wait("the capture to close") { capture.finishCount == 1 }
            await app.wait("the capsule to go") { self.app.capsule == nil }
            await app.letGo(trigger, at: 101)
            XCTAssertNil(app.capsule, "\(trigger)")
        }
        XCTAssertEqual(app.engine.enteredURLs, [])
        XCTAssertEqual(app.pasted, [])
        let rows = try await app.history()
        XCTAssertTrue(rows.isEmpty)
    }

    /// Ignore Esc while recording holds from the first moment of a press, when
    /// any other key still makes it a shortcut.
    func testAnIgnoredKeyAtTheStartOfAHoldKeepsTheDictation() async throws {
        app.ignoreKeys { true }
        for (index, trigger) in HeldTrigger.allCases.enumerated() {
            await app.hold(trigger, at: 100)
            let capture = try await app.recording(index + 1)
            capture.feed(seconds: 1)
            await app.typeKey(at: 100.5)
            await app.passHoldThreshold()
            XCTAssertEqual(app.capsule, .recording, "\(trigger)")

            await app.letGo(trigger, at: 103)
            await app.wait("recognition") { self.app.engine.enteredURLs.count == index + 1 }
            app.engine.finish(try XCTUnwrap(app.engine.enteredURLs.last), text: "words held with \(trigger)")
            await app.wait("the paste") { self.app.pasted.last == "words held with \(trigger)" }
            await app.wait("the capsule to go") { self.app.capsule == nil }
        }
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

    /// The bug: macOS never handed WorkFlow an Esc pressed with ⌥ held, so a
    /// dictation held with ⌥` could not be cancelled until it was let go.
    func testEscIsTakenWithTheHeldCombinationWhileTheCapsuleIsUp() async throws {
        app.useTrigger(modifierKey: .none)
        XCTAssertEqual(app.heldEscapes, [])
        await app.press()
        try await app.recording(1)
        XCTAssertEqual(app.heldEscapes, [.init(.f20, modifiers: .option), .init(.f20, modifiers: [.option, .function])])

        app.escape()
        await app.wait("the capsule to go") { self.app.capsule == nil }
        XCTAssertEqual(app.heldEscapes, [], "Given back to the app in front")
    }

    /// In its first second a press may be another shortcut, such as ⌃Esc, which
    /// belongs to the app in front. After that it is a dictation.
    func testEscWithAHeldModifierKeyIsTakenOnceThePressIsADictation() async throws {
        app.useTrigger(modifierKey: .fn, second: .rightOption)
        let pressed = ContinuousClock.now
        await app.press()
        try await app.recording(1)
        XCTAssertEqual(app.heldEscapes, [])

        await app.wait("Esc to be taken") { !self.app.heldEscapes.isEmpty }
        XCTAssertGreaterThanOrEqual(pressed.duration(to: .now), .seconds(1))
        XCTAssertEqual(app.heldEscapes, [.init(.f20, modifiers: .function), .init(.f20, modifiers: .option)])
    }

    func testAModifierKeyPressThatEndedInItsFirstSecondNeverTakesEsc() async throws {
        app.useTrigger(modifierKey: .leftControl)
        await app.press()
        try await app.recording(1)
        await app.chord()
        await app.wait("the capsule to go") { self.app.capsule == nil }
        try await Task.sleep(for: .seconds(1.1))
        XCTAssertEqual(app.heldEscapes, [])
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
        app.indicator.drag(to: dropped)
        panel.setFrameOrigin(.zero)

        await app.press()
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.frame.midX, dropped.x, accuracy: 1)
        XCTAssertEqual(panel.frame.midY, dropped.y, accuracy: 1)
    }
}

/// The triggers read from the event tap, as a hand holds them.
enum HeldTrigger: CaseIterable {
    case leftControl, fn, controlFn

    var monitored: ModifierKeyMonitor.Trigger {
        switch self {
        case .leftControl: .keys(ModifierKeyTriggerState(modifierKeys: [.leftControl]))
        case .fn: .keys(ModifierKeyTriggerState(modifierKeys: [.fn]))
        case .controlFn: .chord(ModifierChordTriggerState())
        }
    }

    var keys: [ModifierKey] {
        switch self {
        case .leftControl: [.leftControl]
        case .fn: [.fn]
        case .controlFn: [.leftControl, .fn]
        }
    }
}

/// WorkFlow from the shortcut to the pasted words, on scripted hardware.
@MainActor
final class ShortcutPressFixture {
    let hardware = ScriptedRecordingHardware()
    let engine = ControlledTranscriptionEngine { _ in }
    let indicator: IndicatorWindowManager
    private(set) var pasted: [String] = []
    /// What a start is told about the field it would dictate into.
    var passwordFieldHasFocus = false

    private let shortcut: ShortcutManager
    /// Has no event tap: tests hand it events that are never posted.
    private let keys = ModifierKeyMonitor()
    private let store: RecordingStore
    private let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-shortcut-press-\(UUID())")
    private let defaultsName = testSuiteName("ShortcutPressTests")
    private let savedMicrophone = MicrophoneService.shared.currentMicrophone
    private let savedHold = AppPreferences.shared.holdToRecord
    private let savedDoublePress = AppPreferences.shared.doublePressToTrigger
    private let savedTrigger = ["mouseButtonHotkey", "modifierChordHotkey", "modifierOnlyHotkey", "secondaryModifierOnlyHotkey"]
        .map { ($0, UserDefaults.standard.object(forKey: $0)) }

    init(cleanupPipeline: TranscriptCleanupPipeline? = nil) throws {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        KeyboardShortcuts.setShortcut(.init(.f20), for: .escape)
        KeyboardShortcuts.setShortcut(.init(.f19, modifiers: .option), for: .toggleRecord)
        AppPreferences.shared.holdToRecord = true
        AppPreferences.shared.doublePressToTrigger = false

        let recorder = AudioRecorder(hardware: hardware, temporaryDirectory: scratch, stopTail: 0.05)
        let service = TranscriptionService(engine: engine)
        let gate = LatestDictationGate()
        let store = try BesideQueueFixtures.store(recordingsDirectory: scratch)
        self.store = store
        var paste: (String) -> Void = { _ in }
        var isPasswordField: () -> Bool = { false }
        indicator = IndicatorWindowManager(defaults: UserDefaults(suiteName: defaultsName)!) { target in
            let dictation = IndicatorViewModel(
                pasteTarget: target, latestDictationGate: gate, transcriptionService: service, recordingStore: store,
                cleanupPipeline: cleanupPipeline ?? BesideQueueFixtures.localPipeline(),
                delivery: { paste($0); return .pasteSent },
                passwordFieldHasFocus: { _ in isPasswordField() }
            )
            dictation.recorder = recorder
            return dictation
        }
        shortcut = ShortcutManager(indicator: indicator)
        keys.onKeyDown = { [shortcut] in shortcut.handleKeyDown() }
        keys.onKeyUp = { [shortcut] in shortcut.handleKeyUp() }
        keys.onChord = { [shortcut] in shortcut.handleChord() }
        indicator.warmUp()
        indicator.window?.alphaValue = 0
        indicator.window?.ignoresMouseEvents = true
        connectMicrophone(true)
        paste = { [weak self] in self?.pasted.append($0) }
        isPasswordField = { [weak self] in self?.passwordFieldHasFocus == true }
    }

    func tearDown() async throws {
        indicator.stopForce()
        await wait("the capsule to go") { self.capsule == nil }
        for row in try await history() { try? FileManager.default.removeItem(at: row.url) }
        try? FileManager.default.removeItem(at: scratch)
        UserDefaults.standard.removePersistentDomain(forName: defaultsName)
        MicrophoneService.shared.currentMicrophone = savedMicrophone
        AppPreferences.shared.holdToRecord = savedHold
        AppPreferences.shared.doublePressToTrigger = savedDoublePress
        for (key, value) in savedTrigger { UserDefaults.standard.set(value, forKey: key) }
        KeyboardShortcuts.reset(.escape, .toggleRecord)
        // Resetting also registers both as system-wide hot keys.
        KeyboardShortcuts.disable(.escape, .toggleRecord)
    }

    /// Without a modifier key, the shortcut is the key combination.
    func useTrigger(modifierKey: ModifierKey, second: ModifierKey = .none) {
        let preferences = AppPreferences.shared
        preferences.mouseButtonHotkey = MouseButton.none.rawValue
        preferences.modifierChordHotkey = ModifierChord.none.rawValue
        preferences.modifierOnlyHotkey = modifierKey.rawValue
        preferences.secondaryModifierOnlyHotkey = second.rawValue
    }

    /// The cancel keys taken from other apps besides `escape` itself.
    var heldEscapes: [KeyboardShortcuts.Shortcut] {
        KeyboardShortcuts.Name.heldEscapes.compactMap { KeyboardShortcuts.getShortcut(for: $0) }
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

    /// Times are the seconds macOS stamps on the events, so minutes pass at once.
    func hold(_ trigger: HeldTrigger, at seconds: Double) async {
        keys.configureForTesting(trigger.monitored)
        var held: CGEventFlags = []
        for key in trigger.keys {
            held.formUnion(key.cgEventFlag)
            await send(.flagsChanged, keyCode: key.keyCode, flags: held, at: seconds)
        }
    }

    func letGo(_ trigger: HeldTrigger, at seconds: Double) async {
        for key in trigger.keys {
            await send(.flagsChanged, keyCode: key.keyCode, flags: [], at: seconds)
        }
    }

    func ignoreKeys(_ ignores: @escaping () -> Bool) { keys.ignoresKey = ignores }

    func click(at seconds: Double) async { await send(.leftMouseDown, at: seconds) }
    func typeKey(at seconds: Double) async { await send(.keyDown, keyCode: 8, at: seconds) }

    private func send(_ type: CGEventType, keyCode: UInt16 = 0, flags: CGEventFlags = [], at seconds: Double) async {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true)!
        event.type = type
        event.flags = flags
        event.timestamp = CGEventTimestamp(seconds * 1_000_000_000)
        keys.handle(type: type, event: event)
        // The monitor queues its callback, which queues the press.
        await mainQueue()
        await mainQueue()
    }

    func history() async throws -> [Recording] { try await store.fetchRecordings(limit: 10, offset: 0) }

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
