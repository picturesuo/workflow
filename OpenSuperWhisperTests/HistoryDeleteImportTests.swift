import AppKit
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// The ask: deleting one recording asks first wherever it can be deleted, a
/// deleted word can be undone, a missing permission shows a notice above
/// History, a file that cannot be imported says so, an import is copied
/// before it waits, and the empty Meetings page talks about meetings.
///
/// Each test presses the real window's controls offscreen and reads what
/// VoiceOver reads there. Nothing is shown, recorded or sent.
@MainActor
final class HistoryDeleteImportTests: XCTestCase {
    private var scratch: URL!
    private var suite: UserDefaults!
    private var suiteName: String!
    private var savedWords: Data?
    private var window: MainWindowHost?
    private let jfk = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("jfk.wav")

    override func setUp() {
        super.setUp()
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-delete-import-\(UUID())")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        suiteName = "HistoryDeleteImportTests-\(UUID())"
        suite = UserDefaults(suiteName: suiteName)
        savedWords = UserDefaults.standard.data(forKey: VocabularyStore.dataKey)
    }

    override func tearDown() {
        window?.close()
        window = nil
        UserDefaults.standard.set(savedWords, forKey: VocabularyStore.dataKey)
        suite.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: scratch)
        super.tearDown()
    }

    // MARK: Deleting one recording

    func testDeletingARowAsksFirstAndCancelKeepsIt() throws {
        let rows = MainWindowFixtures.history()
        let window = try open(rows)
        let dialogs = CapturedDialogs()
        defer { dialogs.stop() }

        XCTAssertTrue(deleteRow(rows[1], in: window))
        window.settle { !dialogs.shown.isEmpty }
        save(try window.render(), "delete-row-pressed")
        XCTAssertEqual(stored(window), rows.count, "Nothing is deleted before the answer")
        let dialog = try XCTUnwrap(dialogs.shown.last, "Delete Recording asks first")
        XCTAssertEqual(dialog.buttons, ["Delete", "Cancel"])
        save(dialog.render(), "delete-dialog")

        dialog.press("Cancel")
        window.settle()
        XCTAssertEqual(stored(window), rows.count, "Cancel keeps the recording")

        XCTAssertTrue(deleteRow(rows[1], in: window))
        window.settle { dialogs.shown.count == 2 }
        try XCTUnwrap(dialogs.shown.last).press("Delete")
        window.settle { stored(window) == rows.count - 1 }
        XCTAssertFalse(window.viewModel.recordings.contains { $0.id == rows[1].id }, "Delete deletes that recording")
        XCTAssertEqual(stored(window), rows.count - 1, "and no other")
    }

    func testTheInspectorsDeleteAsksToo() throws {
        let rows = MainWindowFixtures.history()
        let window = try open(rows)
        let dialogs = CapturedDialogs()
        defer { dialogs.stop() }

        XCTAssertTrue(press("Delete Recording", in: window.host))
        window.settle { !dialogs.shown.isEmpty }
        XCTAssertEqual(stored(window), rows.count, "Nothing is deleted before the answer")
        try XCTUnwrap(dialogs.shown.last, "The inspector's Delete asks first").press("Delete")
        window.settle { stored(window) == rows.count - 1 }
        XCTAssertFalse(window.viewModel.recordings.contains { $0.id == rows[0].id }, "The shown recording is deleted")
    }

    // MARK: Words

    func testDeletedWordsComeBackWithUndo() throws {
        let words = [("work flow", "WorkFlow"), ("mary lou", "Marylou"), ("jay son", "Jason")]
            .map { VocabularyEntry(spoken: $0.0, replacement: $0.1) }
        VocabularyStore.save(words)
        let page = OffscreenHost(WordsPage(findLookupKey: { true }).defaultAppStorage(suite), size: CGSize(width: 780, height: 640))
        XCTAssertNil(element("Undo", in: page.host), "Nothing to undo yet")

        XCTAssertTrue(press("Delete replacement from mary lou to Marylou", in: page.host))
        spin()
        XCTAssertEqual(VocabularyStore.load(), [words[0], words[2]])
        save(try XCTUnwrap(bitmap(page.host)), "word-deleted")
        XCTAssertTrue(press("Undo", in: page.host), "A deleted word can be undone")
        spin()
        XCTAssertEqual(VocabularyStore.load(), words, "It is back in its place")
        XCTAssertNil(element("Undo", in: page.host))
    }

    /// The rule: undoing every deletion, newest first, gives back exactly
    /// the words there were, in their order. Bounded: every list of up to
    /// five words, with every order of deleting any number of them.
    func testUndoingEveryDeletionGivesTheListBack() {
        var cases = 0
        func check(_ words: [VocabularyEntry], _ remaining: [VocabularyEntry], _ deleted: DeletedWords, count: Int) {
            var undone = remaining, stack = deleted
            for _ in 0..<count { stack.undo(in: &undone) }
            cases += 1
            if undone != words || stack.last != nil {
                XCTFail("\(words.map(\.replacement)) came back as \(undone.map(\.replacement)) after \(count) deletions")
            }
            for word in remaining {
                var fewer = remaining, more = deleted
                more.delete(word.id, from: &fewer)
                check(words, fewer, more, count: count + 1)
            }
        }
        for length in 0...5 {
            let words = (0..<length).map { VocabularyEntry(spoken: "heard \($0)", replacement: "Word \($0)") }
            check(words, words, DeletedWords(), count: 0)
        }
        XCTAssertEqual(cases, 1 + 2 + 5 + 16 + 65 + 326, "Every ordered choice of up to n of n words")
    }

    // MARK: Permissions

    func testAMissingPermissionKeepsHistoryAndShowsANotice() throws {
        let rows = MainWindowFixtures.history()
        for (name, microphone, accessibility) in [("microphone", false, true), ("accessibility", true, false), ("both", false, false)] {
            let window = try open(rows, permissions: PermissionsManager(
                microphone: microphone, accessibility: accessibility, inputMonitoring: true
            ))
            save(try window.render(), "permission-\(name)")
            XCTAssertNotNil(window.historyScrollView, "History stays, with \(name) missing")
            XCTAssertEqual(element("Enable Microphone", in: window.host) != nil, !microphone, name)
            XCTAssertEqual(element("Enable Accessibility", in: window.host) != nil, !accessibility, name)
            window.close()
        }
    }

    /// macOS records silence without the permission, so Record asks for it.
    func testRecordAsksForAMissingMicrophoneInsteadOfRecording() throws {
        let permissions = AskedPermissions(microphone: false, accessibility: true, inputMonitoring: true)
        // Scripted, so a press that did record would open no microphone here.
        let hardware = ScriptedRecordingHardware()
        let recorder = AudioRecorder(hardware: hardware, temporaryDirectory: scratch, stopTail: 0.05)
        let meeting = MeetingSessionController(recorder: recorder) { _, _, _ in }
        defer { meeting.cancel() }
        let microphones = MicrophoneService.shared
        let savedMicrophone = microphones.currentMicrophone
        microphones.currentMicrophone = MainWindowFixtures.microphone
        defer { microphones.currentMicrophone = savedMicrophone }
        let window = try open(MainWindowFixtures.history(), permissions: permissions, recorder: recorder, meeting: meeting)

        try XCTUnwrap(window.recordButton).performClick(nil)
        window.settle()
        XCTAssertEqual(permissions.asked, 1)

        MainWindowRequest.open(.history(.meetings))
        window.settle { window.viewModel.scope == .meetings }
        XCTAssertTrue(press("Start meeting", in: window.host))
        window.settle()
        XCTAssertEqual(permissions.asked, 2)
        XCTAssertEqual(window.viewModel.state, .idle)
        XCTAssertEqual(meeting.state, .idle)
        XCTAssertTrue(hardware.captures.isEmpty, "Nothing records")
    }

    // MARK: Imports

    func testAnImportIsCopiedBeforeItWaits() throws {
        let engine = ControlledTranscriptionEngine { _ in }
        let window = try open([], engine: engine)
        let first = try audio("first.wav"), memo = try audio("Interview.wav")
        add([first, memo], in: window)
        window.settle(timeout: 10) { stored(window) == 2 && engine.enteredURLs.count == 1 }

        // Such as a disk that is ejected, or a download that is cleaned up.
        try FileManager.default.removeItem(at: memo)
        engine.finish(try XCTUnwrap(engine.enteredURLs.first), text: "the first file")
        window.settle(timeout: 5) { engine.enteredURLs.count == 2 || !window.viewModel.transcriptionQueue.isProcessing }
        if engine.enteredURLs.count == 2 { engine.finish(engine.enteredURLs[1], text: "the interview") }
        window.settle(timeout: 5) { !window.viewModel.transcriptionQueue.isProcessing }
        window.settle(timeout: 5) { window.viewModel.recordings.allSatisfy { !$0.isPending } }
        save(try window.render(), "import-original-removed")

        let row = try XCTUnwrap(window.viewModel.recordings.first { $0.sourceFileName == "Interview.wav" })
        XCTAssertEqual(row.transcription, "the interview")
        XCTAssertEqual(row.status, .completed)
    }

    func testAFileThatCannotBeImportedSaysSo() throws {
        let window = try open([])
        add([scratch.appendingPathComponent("Interview.mp3")], in: window)
        window.settle(timeout: 5) { element(containing: "Couldn’t import “Interview.mp3”", in: window.host) != nil }
        save(try window.render(), "import-failed")
        XCTAssertNotNil(element(containing: "Couldn’t import “Interview.mp3”", in: window.host))
        XCTAssertEqual(stored(window), 0, "No row is left that can never be transcribed")
    }

    func testADroppedItemThatIsNotAFileSaysSo() throws {
        let window = try open([], shared: true)
        let provider = NSItemProvider()
        provider.suggestedName = "New Recording"
        provider.registerDataRepresentation(forTypeIdentifier: "public.mp3", visibility: .all) { done in
            done(Data("not a file".utf8), nil)
            return nil
        }
        var isDone = false
        Task { await FileDropHandler.shared.handleDrop(of: [provider]); isDone = true }
        window.settle(timeout: 5) { isDone }
        window.settle(timeout: 2) { element(containing: "Couldn’t import “New Recording", in: window.host) != nil }
        save(try window.render(), "import-drop-not-a-file")
        XCTAssertNotNil(element(containing: "Couldn’t import “New Recording", in: window.host))
        XCTAssertTrue(press("Dismiss", in: window.host))
        window.settle()
        XCTAssertNil(element(containing: "Couldn’t import", in: window.host))
    }

    func testSeveralFailedFilesShareOneNotice() {
        let failures = ["a.mp3", "b.mp3", "c.mp3", "d.mp3", "e.mp3"].map { ImportFailure(name: $0, error: CocoaError(.fileWriteOutOfSpace)) }
        XCTAssertNil(ImportFailure.message([]))
        XCTAssertEqual(ImportFailure.message(Array(failures.prefix(1))), "Couldn’t import “a.mp3”: the disk is full.")
        XCTAssertEqual(
            ImportFailure.message(failures),
            "Couldn’t import 5 files. “a.mp3”: the disk is full. “b.mp3”: the disk is full. “c.mp3”: the disk is full. And 2 more."
        )
    }

    // MARK: Empty Meetings

    func testTheEmptyMeetingsPageTalksAboutMeetings() throws {
        let window = try open([])
        MainWindowRequest.open(.history(.meetings))
        window.settle { window.viewModel.scope == .meetings }
        window.settle()
        save(try window.render(), "meetings-empty")
        let texts = AccessibilityTree.withSwiftUITree { AccessibilityTree.texts(in: window.host) }
        XCTAssertTrue(texts.contains("Your meetings will appear here"), "\(texts)")
        XCTAssertFalse(texts.contains { $0.localizedCaseInsensitiveContains("dictation") || $0.contains("drop") }, "\(texts)")
    }

    // MARK: Helpers

    private func open(
        _ rows: [Recording], permissions: PermissionsManager? = nil,
        engine: ControlledTranscriptionEngine = ControlledTranscriptionEngine { _ in }, shared: Bool = false,
        recorder: AudioRecorder? = nil, meeting: MeetingSessionController? = nil
    ) throws -> MainWindowHost {
        let host = try MainWindowHost(
            recordings: rows, size: MainWindowPanes.opening, scheme: .light, appStorage: suite, permissions: permissions,
            meetingController: meeting
        ) { _, _, store in
            if shared { return ContentViewModel() }
            let service = TranscriptionService(engine: engine)
            return ContentViewModel(
                transcriptionService: service,
                transcriptionQueue: TranscriptionQueue(
                    transcriptionService: service, recordingStore: store, cleanupPipeline: BesideQueueFixtures.localPipeline()
                ),
                recordingStore: store,
                recorder: recorder
            )
        }
        window?.close()
        window = host
        return host
    }

    private func stored(_ window: MainWindowHost) -> Int { window.viewModel.recordings.count }

    /// Presses Delete Recording among a row's own actions, as VoiceOver and
    /// the row's menus do.
    private func deleteRow(_ recording: Recording, in window: MainWindowHost) -> Bool {
        AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: window.host) { node in
                HostedAction(node: node).customActionNames.contains("Delete Recording")
                    && HostedAction.first(in: node) { HostedAction.spokenText(of: $0) == recording.transcription } != nil
            }?.perform(customAction: "Delete Recording") ?? false
        }
    }

    private func add(_ urls: [URL], in window: MainWindowHost) {
        let queue = window.viewModel.transcriptionQueue
        Task { for url in urls { await queue.addFileToQueue(url: url) } }
    }

    private func audio(_ name: String) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try FileManager.default.copyItem(at: jfk, to: url)
        return url
    }

    private func element(_ name: String, in host: NSView) -> HostedAction? {
        AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: host) { HostedAction.spokenText(of: $0) == name }
        }
    }

    private func element(containing text: String, in host: NSView) -> HostedAction? {
        AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: host) { HostedAction.spokenText(of: $0)?.contains(text) == true }
        }
    }

    private func press(_ name: String, in host: NSView) -> Bool {
        AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: host) {
                HostedAction.spokenText(of: $0) == name
                    && HostedAction.read("accessibilityRole", of: $0) as? String == NSAccessibility.Role.button.rawValue
            }?.press() ?? false
        }
    }

    private func spin() { RunLoop.main.run(until: Date().addingTimeInterval(0.3)) }

    private func bitmap(_ view: NSView) -> NSBitmapImageRep? {
        view.layoutSubtreeIfNeeded()
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        bitmap.map { view.cacheDisplay(in: view.bounds, to: $0) }
        return bitmap
    }

    private func save(_ bitmap: NSBitmapImageRep, _ name: String) {
        let folder = MainWindowHost.renderDirectory
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name).png"))
    }
}

/// Counts the asks, which would otherwise reach macOS.
private final class AskedPermissions: PermissionsManager {
    private(set) var asked = 0
    override func requestMicrophonePermissionOrOpenSystemPreferences() { asked += 1 }
}

/// Takes the alerts and confirmation dialogs SwiftUI asks AppKit to show, so
/// a test reads and answers the real dialog and nothing appears on screen.
@MainActor
final class CapturedDialogs {
    struct Dialog {
        let alert: NSAlert
        fileprivate let answer: (NSApplication.ModalResponse) -> Void

        var buttons: [String] { alert.buttons.map(\.title) }

        /// Ends the dialog as a click on that button does.
        func press(_ title: String) {
            guard let index = buttons.firstIndex(of: title) else { return XCTFail("No \(title) among \(buttons)") }
            answer(NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index))
        }

        func render() -> NSBitmapImageRep {
            alert.layout()
            let view = alert.window.contentView!
            view.layoutSubtreeIfNeeded()
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: bitmap)
            return bitmap
        }
    }

    private(set) var shown: [Dialog] = []
    private let method: Method
    private let original: IMP

    init() {
        method = class_getInstanceMethod(NSAlert.self, #selector(NSAlert.beginSheetModal(for:completionHandler:)))!
        original = method_getImplementation(method)
        let capture: @convention(block) (NSAlert, NSWindow, ((NSApplication.ModalResponse) -> Void)?) -> Void = { [weak self] alert, _, answer in
            MainActor.assumeIsolated { self?.shown.append(Dialog(alert: alert, answer: { answer?($0) })) }
        }
        method_setImplementation(method, imp_implementationWithBlock(capture))
    }

    func stop() { method_setImplementation(method, original) }
}
