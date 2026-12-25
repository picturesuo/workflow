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

/// Esc pressed on the keyboard while the shortcut is held, through macOS's own
/// hot keys. On a GitHub Mac only: the keys go to whichever app is in front.
@MainActor
final class HeldEscapeKeyTests: XCTestCase {
    private var app: ShortcutPressFixture!
    private let savedIgnore = AppPreferences.shared.ignoreEscWhileRecording
    private var flags: CGEventFlags = []

    override func setUp() async throws {
        guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else {
            throw XCTSkip("Runs only on a GitHub Actions runner: it presses keys")
        }
        XCTAssertTrue(CGPreflightPostEventAccess(), "macOS drops this host's key presses")
        app = try ShortcutPressFixture(escape: .init(.escape), combination: .init(.backtick, modifiers: .option))
        app.useTrigger(modifierKey: .none)
        app.listen()
    }

    override func tearDown() async throws {
        guard app != nil else { return }
        AppPreferences.shared.ignoreEscWhileRecording = savedIgnore
        KeyboardShortcuts.removeAllHandlers()
        try await app.tearDown()
        app = nil
    }

    func testEscCancelsWhileTheCombinationIsHeld() async throws {
        press(.maskAlternate, 58)
        key(50, down: true)
        let capture = try await app.recording(1)
        capture.feed(seconds: 1)

        tapEsc()
        await app.wait("the capture to close") { capture.finishCount == 1 }
        await app.wait("the capsule to go") { self.app.capsule == nil }
        key(50, down: false)
        release(.maskAlternate, 58)
        let rows = try await app.history()
        XCTAssertTrue(rows.isEmpty)
        XCTAssertEqual(app.pasted, [])

        press(.maskAlternate, 58)
        key(50, down: true)
        try await app.recording(2)
        key(50, down: false)
        release(.maskAlternate, 58)
    }

    /// The press comes from the test, since the host may not read the keyboard;
    /// Esc goes through macOS with the modifiers of the keys held.
    func testEscCancelsWhileAModifierShortcutIsHeld() async throws {
        let shortcuts: [(ModifierKey, ModifierChord, CGEventFlags)] = [
            (.fn, .none, .maskSecondaryFn),
            (.leftControl, .none, .maskControl),
            (.none, .controlFn, [.maskControl, .maskSecondaryFn]),
        ]
        for (index, (modifierKey, chord, held)) in shortcuts.enumerated() {
            app.useTrigger(modifierKey: modifierKey, chord: chord)
            await app.press()
            let capture = try await app.recording(index + 1)
            await app.wait("Esc to be taken") { !self.app.heldEscapes.isEmpty }

            flags = held
            tapEsc()
            flags = []
            await app.wait("the capture to close with \(held) held") { capture.finishCount == 1 }
            await app.wait("the capsule to go") { self.app.capsule == nil }
            await app.release()
        }
        XCTAssertEqual(app.pasted, [])
    }

    func testIgnoreEscKeepsTheHeldDictation() async throws {
        AppPreferences.shared.ignoreEscWhileRecording = true
        press(.maskAlternate, 58)
        key(50, down: true)
        let capture = try await app.recording(1)
        capture.feed(seconds: 1)
        await app.passHoldThreshold()

        tapEsc()
        try await Task.sleep(for: .seconds(0.5))
        XCTAssertEqual(app.capsule, .recording)
        key(50, down: false)
        release(.maskAlternate, 58)
        await app.wait("recognition") { !self.app.engine.enteredURLs.isEmpty }
        app.engine.finish(try XCTUnwrap(app.engine.enteredURLs.first), text: "kept words")
        await app.wait("the paste") { self.app.pasted == ["kept words"] }
    }

    func testALongHeldDictationAsksBeforeEscCancels() async throws {
        press(.maskAlternate, 58)
        key(50, down: true)
        let capture = try await app.recording(1)
        let dictation = try XCTUnwrap(app.indicator.viewModel)
        dictation.recordingStartedAt = Date().addingTimeInterval(-15)

        tapEsc()
        await app.wait("the question") { dictation.isConfirmingCancel }
        XCTAssertEqual(capture.finishCount, 0)
        tapEsc()
        await app.wait("the capture to close") { capture.finishCount == 1 }
        key(50, down: false)
        release(.maskAlternate, 58)
    }

    private func press(_ flag: CGEventFlags, _ code: UInt16) { flags.insert(flag); key(code, down: true) }
    private func release(_ flag: CGEventFlags, _ code: UInt16) { flags.remove(flag); key(code, down: false) }
    private func tapEsc() { key(53, down: true); key(53, down: false) }

    private func key(_ code: UInt16, down: Bool) {
        let event = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: code, keyDown: down)!
        event.flags = flags
        event.post(tap: .cghidEventTap)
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

    private let shortcut: ShortcutManager
    /// Has no event tap: tests hand it events that are never posted.
    private let keys = ModifierKeyMonitor()
    private let store: RecordingStore
    private let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-shortcut-press-\(UUID())")
    private let defaultsName = "ShortcutPressTests-\(UUID())"
    private let savedMicrophone = MicrophoneService.shared.currentMicrophone
    private let savedHold = AppPreferences.shared.holdToRecord
    private let savedDoublePress = AppPreferences.shared.doublePressToTrigger
    private let savedTrigger = ["mouseButtonHotkey", "modifierChordHotkey", "modifierOnlyHotkey", "secondaryModifierOnlyHotkey"]
        .map { ($0, UserDefaults.standard.object(forKey: $0)) }

    init(escape: KeyboardShortcuts.Shortcut = .init(.f20), combination: KeyboardShortcuts.Shortcut = .init(.f19, modifiers: .option)) throws {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        KeyboardShortcuts.setShortcut(escape, for: .escape)
        KeyboardShortcuts.setShortcut(combination, for: .toggleRecord)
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
        keys.onKeyDown = { [shortcut] in shortcut.handleKeyDown() }
        keys.onKeyUp = { [shortcut] in shortcut.handleKeyUp() }
        keys.onChord = { [shortcut] in shortcut.handleChord() }
        indicator.warmUp()
        indicator.window?.alphaValue = 0
        indicator.window?.ignoresMouseEvents = true
        connectMicrophone(true)
        paste = { [weak self] in self?.pasted.append($0) }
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

    /// The app's own hot keys and event tap, as at launch.
    func listen() { shortcut.listenForTriggers() }

    /// Without a modifier key, the shortcut is the key combination.
    func useTrigger(modifierKey: ModifierKey, second: ModifierKey = .none, chord: ModifierChord = .none) {
        let preferences = AppPreferences.shared
        preferences.mouseButtonHotkey = MouseButton.none.rawValue
        preferences.modifierChordHotkey = chord.rawValue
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
