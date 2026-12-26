import AppKit
import GRDB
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
        suiteName = testSuiteName("HistoryDeleteImportTests")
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
        try saveAudio(for: rows[1])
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
        XCTAssertTrue(exists(rows[1].url), "and its audio")

        XCTAssertTrue(deleteRow(rows[1], in: window))
        window.settle { dialogs.shown.count == 2 }
        try XCTUnwrap(dialogs.shown.last).press("Delete")
        window.settle { stored(window) == rows.count - 1 && !exists(rows[1].url) }
        XCTAssertFalse(window.viewModel.recordings.contains { $0.id == rows[1].id }, "Delete deletes that recording")
        XCTAssertFalse(exists(rows[1].url), "and its audio")
        XCTAssertEqual(stored(window), rows.count - 1, "and no other")
    }

    func testTheInspectorsDeleteAsksToo() throws {
        let rows = MainWindowFixtures.history()
        try saveAudio(for: rows[0])
        let window = try open(rows)
        let dialogs = CapturedDialogs()
        defer { dialogs.stop() }

        XCTAssertTrue(press("Delete Recording", in: window.host))
        window.settle { !dialogs.shown.isEmpty }
        XCTAssertEqual(stored(window), rows.count, "Nothing is deleted before the answer")
        XCTAssertTrue(exists(rows[0].url))
        try XCTUnwrap(dialogs.shown.last, "The inspector's Delete asks first").press("Delete")
        window.settle { stored(window) == rows.count - 1 && !exists(rows[0].url) }
        XCTAssertFalse(exists(rows[0].url), "Its audio is deleted")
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
        XCTAssertTrue(press("Delete replacement from work flow to WorkFlow", in: page.host))
        spin()
        XCTAssertEqual(VocabularyStore.load(), [words[2]])
        save(try XCTUnwrap(bitmap(page.host)), "word-deleted")
        XCTAssertTrue(press("Undo", in: page.host), "A deleted word can be undone")
        spin()
        XCTAssertEqual(VocabularyStore.load(), [words[0], words[2]], "The newest comes back first")
        XCTAssertTrue(press("Undo", in: page.host), "So can the one before it")
        spin()
        XCTAssertEqual(VocabularyStore.load(), words, "Both are back in their places")
        XCTAssertNil(element("Undo", in: page.host))
    }

    /// The rule: undoing every deletion, newest first, gives back exactly
    /// the words there were, in their order. Bounded: every list of up to
    /// five words in use, each with one of two Heard as phrases or none, and
    /// every order of deleting any number of them.
    func testUndoingEveryDeletionGivesTheListBack() {
        var cases = 0, wrong: String?
        func check(_ words: [VocabularyEntry], _ remaining: [VocabularyEntry], _ deleted: DeletedWords, count: Int) {
            guard wrong == nil else { return }
            var undone = remaining, stack = deleted
            for _ in 0..<count { stack.undo(in: &undone) }
            cases += 1
            if undone != words || stack.last != nil {
                wrong = "\(words) came back as \(undone) after \(count) deletions"
            }
            for word in remaining {
                var fewer = remaining, more = deleted
                more.delete(word.id, from: &fewer)
                check(words, fewer, more, count: count + 1)
            }
        }
        var lists: [[VocabularyEntry]] = [[]]
        for length in 0...5 {
            for words in lists { check(words, words, DeletedWords(), count: 0) }
            lists = lists.flatMap { words in
                ["mary lou", "jay son", ""].map { words + [VocabularyEntry(spoken: $0, replacement: "Word \(length)")] }
            }
        }
        XCTAssertNil(wrong)
        XCTAssertEqual(cases, 1 + 3 * 2 + 9 * 5 + 27 * 16 + 81 * 65 + 243 * 326, "Every ordered choice of up to n of n words, in every list")
    }

    /// Adding a word keeps one in use for its Heard as, so a corrected one
    /// added after the deletion stays the one in use when Undo is pressed.
    func testUndoKeepsTheNewSpellingInUse() throws {
        let old = VocabularyEntry(spoken: "mary lou", replacement: "Marylou")
        let new = VocabularyEntry(spoken: "Mary Lou", replacement: "Mary-Lou")
        VocabularyStore.save([old])
        let page = OffscreenHost(WordsPage(findLookupKey: { true }).defaultAppStorage(suite), size: CGSize(width: 780, height: 640))
        XCTAssertTrue(press("Delete replacement from mary lou to Marylou", in: page.host))
        spin()
        XCTAssertTrue(VocabularyStore.add(new))
        spin()
        XCTAssertTrue(press("Undo", in: page.host))
        spin()
        save(try XCTUnwrap(bitmap(page.host)), "word-back-switched-off")
        var switchedOff = old
        switchedOff.isEnabled = false
        XCTAssertEqual(VocabularyStore.load(), [switchedOff, new])
    }

    /// The rule: Undo always brings the deleted word back, and never puts a
    /// second word in use for a Heard as; a word with none comes back in use.
    /// Bounded: every order of up to eight steps, each adding a word with one
    /// Heard as or with none, deleting any word, or pressing Undo.
    func testUndoNeverLeavesTwoWordsInUseForOneHeardAs() {
        var switchedOff = 0, wrong: String?
        func check(_ words: [VocabularyEntry], _ deleted: DeletedWords, _ steps: [String]) {
            guard wrong == nil else { return }
            let inUse = words.filter { $0.isEnabled && !$0.spoken.isEmpty }.map(\.spoken)
            if Set(inUse).count != inUse.count { wrong = "Two words in use after \(steps)" }
            guard steps.count < 8 else { return }
            for heard in ["mary lou", ""] {
                let word = VocabularyEntry(spoken: heard, replacement: "Spelling \(steps.count)")
                if let added = VocabularyStore.adding(word, to: words) { check(added, deleted, steps + ["add \"\(heard)\""]) }
            }
            for (index, word) in words.enumerated() {
                var fewer = words, more = deleted
                more.delete(word.id, from: &fewer)
                check(fewer, more, steps + ["delete \(index)"])
            }
            if let last = deleted.last {
                var undone = words, rest = deleted
                rest.undo(in: &undone)
                let back = undone.first { $0.id == last.id }
                if back == nil { wrong = "Not back after \(steps + ["undo"])" }
                if back?.isEnabled == false {
                    switchedOff += 1
                    if last.spoken.isEmpty { wrong = "Back switched off after \(steps + ["undo"])" }
                }
                check(undone, rest, steps + ["undo"])
            }
        }
        check([], DeletedWords(), [])
        XCTAssertNil(wrong)
        XCTAssertGreaterThan(switchedOff, 0, "The orders reach a word that was added again")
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
            // Pressed in this window: a page request can be taken by the window before it.
            XCTAssertTrue(press("Settings", in: window.host))
            window.settle { self.element("Shortcut", in: window.host) != nil }
            save(try window.render(), "settings-without-\(name)")
            XCTAssertNotNil(element("Shortcut", in: window.host), "Settings opens, with \(name) missing")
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

    func testDeletingAnImportLeavesThePersonsFile() throws {
        let engine = ControlledTranscriptionEngine { _ in }
        let window = try open([], engine: engine)
        let original = try audio("Interview.wav")
        let dialogs = CapturedDialogs()
        defer { dialogs.stop() }
        add([original], in: window)
        window.settle(timeout: 10) { engine.enteredURLs.count == 1 }
        engine.finish(try XCTUnwrap(engine.enteredURLs.first), text: "the interview")
        window.settle(timeout: 5) { window.viewModel.recordings.first?.status == .completed }
        let row = try XCTUnwrap(window.viewModel.recordings.first)
        XCTAssertTrue(exists(row.url), "History has its own copy")

        XCTAssertTrue(deleteRow(row, in: window))
        window.settle { !dialogs.shown.isEmpty }
        try XCTUnwrap(dialogs.shown.last, "Deleting an import asks first").press("Delete")
        window.settle { stored(window) == 0 && !exists(row.url) }
        XCTAssertFalse(exists(row.url), "History's copy is deleted")
        XCTAssertEqual(try? Data(contentsOf: original), try Data(contentsOf: jfk), "The person's file is untouched")
    }

    func testAFileThatCannotBeImportedSaysSo() throws {
        let window = try open([])
        add([scratch.appendingPathComponent("Interview.mp3")], in: window)
        window.settle(timeout: 5) { element(containing: "Couldn’t import “Interview.mp3”", in: window.host) != nil }
        save(try window.render(), "import-failed")
        XCTAssertNotNil(element(containing: "Couldn’t import “Interview.mp3”", in: window.host))
        XCTAssertEqual(stored(window), 0, "No row is left that can never be transcribed")
    }

    /// Such as two albums' first tracks.
    func testTwoFailedFilesWithOneNameAreBothNamed() throws {
        let window = try open([])
        let files = ["First album", "Second album"].map { scratch.appendingPathComponent("\($0)/Track 1.mp3") }
        add(files, in: window)
        window.settle(timeout: 5) { element(containing: "Couldn’t import 2 files.", in: window.host) != nil }
        XCTAssertNotNil(element(containing: "Couldn’t import 2 files.", in: window.host), "Neither failure hides the other")

        add([files[0]], in: window)
        window.settle(timeout: 1) { false }
        XCTAssertNotNil(element(containing: "Couldn’t import 2 files.", in: window.host), "The same file tried again is still one failure")
    }

    /// The database's own words quote its SQL statement.
    func testAnImportHistoryRefusesSaysSoInPlainWords() async throws {
        let database = try DatabaseQueue()
        let store = try RecordingStore(
            database: database, recordingsDirectory: Recording.recordingsDirectory,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        try await database.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse_rows BEFORE INSERT ON \(Recording.databaseTableName)
                BEGIN SELECT RAISE(ABORT, 'refused in this test'); END
                """)
        }
        let queue = TranscriptionQueue(
            transcriptionService: TranscriptionService(engine: ControlledTranscriptionEngine { _ in }),
            recordingStore: store, cleanupPipeline: BesideQueueFixtures.localPipeline()
        )
        let files = { Set((try? FileManager.default.contentsOfDirectory(atPath: Recording.recordingsDirectory.path)) ?? []) }
        let before = files()
        let original = try audio("Interview.wav")
        await queue.addFileToQueue(url: original)

        XCTAssertEqual(ImportFailure.message(queue.importFailures), "Couldn’t import “Interview.wav”: History couldn’t save it.")
        XCTAssertEqual(files(), before, "No copy without a row is left")
        XCTAssertTrue(exists(original))
        let full = DatabaseError(resultCode: .SQLITE_FULL, message: "database or disk is full", sql: "INSERT INTO recordings")
        XCTAssertEqual(ImportFailure(name: "Interview.wav", error: full).reason, "the disk is full")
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
        let (headings, texts) = AccessibilityTree.withSwiftUITree {
            (AccessibilityTree.labels(in: window.host, roles: [NSAccessibility.Role(rawValue: "AXHeading")]),
             AccessibilityTree.texts(in: window.host))
        }
        XCTAssertTrue(headings.contains("Your meetings will appear here"), "\(headings)")
        XCTAssertTrue(texts.contains("Select a meeting to see what was said."), "\(texts)")
        // Beside Start meeting, this note is about dictating during a meeting.
        let others = texts.filter { $0 != "Dictation keeps working." }
        XCTAssertFalse(others.contains { $0.localizedCaseInsensitiveContains("dictation") || $0.contains("drop") }, "\(texts)")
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

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Gives a made-up row the audio file its name points at.
    private func saveAudio(for recording: Recording) throws {
        try FileManager.default.createDirectory(at: Recording.recordingsDirectory, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: recording.url)
        try FileManager.default.copyItem(at: jfk, to: recording.url)
        addTeardownBlock { try? FileManager.default.removeItem(at: recording.url) }
    }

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
