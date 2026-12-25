import AppKit
import GRDB
import XCTest
@testable import OpenSuperWhisper

/// The ask: "When History cannot save a dictation, window recording, meeting
/// or finished import, WorkFlow never deletes the audio, puts finished text on
/// the clipboard, and says plainly what happened. The queue stops trying a row
/// whose status cannot be saved instead of repeating it forever."
///
/// History is a private database that refuses writes, as a full disk makes it.
/// No microphone, model, provider, keystroke or the Mac's own clipboard is used.
@MainActor
final class UnsavedHistoryTests: XCTestCase {
    private var directory: URL!
    private var pasteboard: NSPasteboard!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var ownedRecordings: [URL] = []

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("UnsavedHistoryTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: AudioRecorder.temporaryRecordingsDirectory, withIntermediateDirectories: true
        )
        pasteboard = NSPasteboard(name: NSPasteboard.Name(directory.lastPathComponent))
        suiteName = testSuiteName("UnsavedHistoryTests")
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(Date(timeIntervalSinceNow: -3_600), forKey: RecordingRecovery.activeSinceKey)
    }

    override func tearDownWithError() throws {
        pasteboard.releaseGlobally()
        defaults.removePersistentDomain(forName: suiteName)
        for url in ownedRecordings { try? FileManager.default.removeItem(at: url) }
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - No row was saved

    private enum Maker: CaseIterable { case shortcut, supersededShortcut, window }

    /// Every way a finished recording reaches History, recognized or not.
    func testARefusedRecordingKeepsItsAudioAndWordsAndSaysSo() async throws {
        for maker in Maker.allCases {
            for recognized in [true, false] {
                let name = "\(maker), recognized: \(recognized)"
                let database = try DatabaseQueue()
                let store = try makeStore(database)
                try refuse("INSERT", in: database)
                let audio = try makeAudio(in: directory)
                let recorded = try Data(contentsOf: audio)
                pasteboard.clearContents()
                pasteboard.setString("copied before", forType: .string)
                let service = TranscriptionService(engine: CountingEngine(
                    recognized ? .success("Ship it on Friday") : .failure(TranscriptionError.processingFailed)
                ))

                if maker == .window {
                    let model = ContentViewModel(transcriptionService: service, recordingStore: store)
                    model.cleanupPipeline = BesideQueueFixtures.localPipeline()
                    await model.finishRecording(audioAt: audio)
                    XCTAssertEqual(model.state, .idle, name)
                    XCTAssertFalse(model.live.isAwaiting, "\(name): no saved row will replace the live one")
                } else {
                    let gate = LatestDictationGate()
                    let model = IndicatorViewModel(
                        latestDictationGate: gate, transcriptionService: service, recordingStore: store,
                        cleanupPipeline: BesideQueueFixtures.localPipeline(), delivery: { _ in .pasteSent }
                    )
                    let generation = gate.begin()
                    if maker == .supersededShortcut { _ = gate.begin() }
                    await model.finishDictation(audioAt: audio, generation: generation, recordingStartedAt: nil)
                    if maker == .shortcut {
                        XCTAssertEqual(
                            IndicatorWindow.message(for: model.state)?.text,
                            recognized ? "Not saved, text copied" : "Transcription failed", name
                        )
                    }
                    model.cleanup()
                }

                XCTAssertEqual(try? Data(contentsOf: audio), recorded, "\(name): the audio is where it was recorded")
                XCTAssertEqual(
                    pasteboard.string(forType: .string), recognized ? "Ship it on Friday" : "copied before", name
                )
                XCTAssertEqual(store.saveFailure?.description, recognized
                    ? "History couldn’t save a dictation. Its text is on the clipboard. Its audio is kept, and WorkFlow adds it to History the next time it opens."
                    : "A recording wasn’t transcribed, and WorkFlow couldn’t add it to History. Its audio is kept, and WorkFlow tries again the next time it opens.",
                    name)
                XCTAssertEqual(store.saveFailure?.audio, [audio], "\(name): Show in Finder has the recording")
                try await assertTheNextLaunchAddsIt(audio, in: database, name)
            }
        }
    }

    func testARefusedMeetingKeepsItsAudioAndSaysSo() async throws {
        let database = try DatabaseQueue()
        let store = try makeStore(database)
        try refuse("INSERT", in: database)
        let queue = makeQueue(store, CountingEngine(.success("Notes")))
        let hardware = ScriptedRecordingHardware()
        var stopped: URL?
        let meeting = MeetingSessionController(
            recorder: AudioRecorder(hardware: hardware, temporaryDirectory: directory, stopTail: 0.05)
        ) { url, title, _ in
            stopped = url
            guard await queue.addFileToQueue(url: url, title: title, mode: .meeting) else {
                throw MeetingSessionController.NotSaved()
            }
        }
        XCTAssertTrue(meeting.start(title: "Standup"))
        await wait("the meeting to record") { meeting.startedAt != nil }
        hardware.captures[0].feed(seconds: 2)
        await meeting.stop()

        XCTAssertEqual(meeting.state, .idle)
        XCTAssertEqual(meeting.issue?.title, "Meeting not saved to History")
        XCTAssertEqual(
            meeting.errorMessage,
            "History couldn’t save this meeting. Its audio is kept, and WorkFlow adds it to History the next time it opens."
        )
        XCTAssertEqual(meeting.statusLabel, "Meeting not saved. Open WorkFlow for details")
        XCTAssertNil(store.saveFailure, "Said once")
        try await assertTheNextLaunchAddsIt(try XCTUnwrap(stopped), in: database, "meeting")
    }

    // MARK: - A waiting row's result was refused

    /// The rule: a queue run ends, tries each row whose result History refuses
    /// once, finishes every other row and loses no audio. Checked for every
    /// set of refused rows among three, recognized or not, for imported files
    /// and WorkFlow's own recordings.
    func testAQueueRunTriesEachRefusedRowOnceAndFinishesTheRest() async throws {
        for refused in 0..<8 {
            for recognized in [true, false] {
                for own in [true, false] {
                    try await checkQueueRun(refused: refused, recognized: recognized, own: own)
                }
            }
        }
    }

    private func checkQueueRun(refused: Int, recognized: Bool, own: Bool) async throws {
        let name = "refused set \(refused), recognized: \(recognized), own recordings: \(own)"
        let database = try DatabaseQueue()
        let store = try makeStore(database)
        pasteboard.clearContents()
        var rows: [Recording] = []
        for index in 0..<3 {
            let audio = try makeAudio(in: own ? AudioRecorder.temporaryRecordingsDirectory : directory)
            let id = UUID()
            let row = Recording(
                id: id, timestamp: Date(timeIntervalSince1970: Double(index)), fileName: "\(id.uuidString).wav",
                transcription: "", duration: 1, status: .pending, progress: 0, sourceFileURL: audio.path,
                title: "Standup \(index)", mode: .meeting
            )
            ownedRecordings += [row.url, audio]
            try await store.addRecordingSync(row)
            rows.append(row)
        }
        let refusedRows = rows.indices.filter { refused & (1 << $0) != 0 }.map { rows[$0] }
        if !refusedRows.isEmpty {
            try refuse("UPDATE", in: database, files: refusedRows.map(\.fileName))
        }
        let engine = CountingEngine(recognized ? .success("Ship it on Friday") : .failure(TranscriptionError.processingFailed))
        let queue = makeQueue(store, engine)

        queue.startProcessingQueue()
        await wait("the run to end, \(name)") { !queue.isProcessing }
        // Another file added later starts the queue again.
        queue.startProcessingQueue()
        await wait("the second run to end, \(name)") { !queue.isProcessing }

        XCTAssertEqual(engine.count, 3, "\(name): each row is transcribed once")
        for row in rows {
            let isRefused = refusedRows.contains { $0.id == row.id }
            let saved = try await store.recording(row.id)
            XCTAssertEqual(saved?.status, isRefused ? .pending : recognized ? .completed : .failed, name)
            let kept = [row.url.path, row.sourceFileURL ?? ""].contains { FileManager.default.fileExists(atPath: $0) }
            XCTAssertTrue(kept, "\(name): the audio is kept")
        }
        guard let last = refusedRows.last else {
            XCTAssertNil(store.saveFailure, name)
            return
        }
        let title = try XCTUnwrap(last.title)
        let clipboard = recognized ? ", but only the newest text is on the clipboard." : "."
        let earlier = [
            "",
            " 1 earlier recording wasn’t saved either. Its audio is kept" + clipboard,
            " 2 earlier recordings weren’t saved either. Their audio is kept" + clipboard,
        ][refusedRows.count - 1]
        XCTAssertEqual(store.saveFailure?.description, recognized
            ? "History couldn’t save the text of the meeting “\(title)”. The text is on the clipboard, and WorkFlow tries again the next time it opens." + earlier
            : "WorkFlow couldn’t transcribe the meeting “\(title)”, and History couldn’t save that. WorkFlow tries again the next time it opens." + earlier,
            name)
        XCTAssertEqual(pasteboard.string(forType: .string), recognized ? "Ship it on Friday" : nil, name)

        // The next launch, once History takes writes again.
        try await database.write { try $0.execute(sql: "DROP TRIGGER refuse_update") }
        let next = makeQueue(store, CountingEngine(.success("Ship it on Monday")))
        next.startProcessingQueue()
        await wait("the next launch's run to end, \(name)") { !next.isProcessing }
        for row in refusedRows {
            let saved = try await store.recording(row.id)
            XCTAssertEqual(saved?.transcription, "Ship it on Monday", "\(name): the next launch finishes it")
        }
    }

    // MARK: - The clipboard

    /// With "keep in clipboard" off, a paste puts the old clipboard back a
    /// moment later, which would take away the only copy of unsaved text.
    func testUnsavedTextStaysWhenAPasteWouldRestoreTheOldClipboard() async throws {
        pasteboard.clearContents()
        pasteboard.setString("copied before", forType: .string)
        ClipboardUtil.insertText("Ship it on Friday", pasteboard: pasteboard, restoreDelay: 0.05) { _ in true }

        ClipboardUtil.keepOnClipboard(.plain("Ship it on Friday"), pasteboard: pasteboard)
        let restoreIsDue = expectation(description: "the restore would have run")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { restoreIsDue.fulfill() }
        await fulfillment(of: [restoreIsDue], timeout: 5)

        XCTAssertEqual(pasteboard.string(forType: .string), "Ship it on Friday")
    }

    /// The ask's "puts finished text on the clipboard", without a slow app
    /// that is still reading a newer paste getting an older recording's words.
    func testUnsavedTextWaitsForAPasteOfOtherTextToBeRead() async throws {
        for keepsPastedText in [true, false] {
            let name = "keep in clipboard: \(keepsPastedText)"
            pasteboard.clearContents()
            pasteboard.setString("copied before", forType: .string)
            let newer = ClipboardPayload.plain("See you at noon")
            if keepsPastedText {
                ClipboardUtil.insertTextAndKeepInClipboard(newer, pasteboard: pasteboard, restoreDelay: 0.05) { _ in true }
            } else {
                ClipboardUtil.insertText(newer, pasteboard: pasteboard, restoreDelay: 0.05) { _ in true }
            }

            ClipboardUtil.keepOnClipboard(
                ClipboardPayload(plain: "Ship it on Friday", html: "<b>Ship it on Friday</b>", rtf: nil), pasteboard: pasteboard
            )
            XCTAssertEqual(pasteboard.string(forType: .string), "See you at noon", "\(name): the app may still be reading")
            let delayIsOver = expectation(description: "the paste's delay ended")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { delayIsOver.fulfill() }
            await fulfillment(of: [delayIsOver], timeout: 5)

            XCTAssertEqual(pasteboard.string(forType: .string), "Ship it on Friday", name)
            XCTAssertEqual(pasteboard.string(forType: .html), "<b>Ship it on Friday</b>", "\(name): its style too")
        }
    }

    // MARK: - The notice

    /// The ask's "says plainly what happened", when several are refused.
    func testTheNoticeCountsEarlierRefusalsUntilDismissed() throws {
        let store = try makeStore(DatabaseQueue())
        store.reportUnsaved("The first was not saved.", text: .plain("Ship it on Friday"))
        store.reportUnsaved("The second was not transcribed.")
        XCTAssertEqual(
            store.saveFailure?.description,
            "The second was not transcribed. 1 earlier recording wasn’t saved either. Its audio is kept, but only the newest text is on the clipboard."
        )
        XCTAssertEqual(pasteboard.string(forType: .string), "Ship it on Friday")

        store.saveFailure = nil
        store.reportUnsaved("The third was not transcribed.")
        XCTAssertEqual(store.saveFailure?.description, "The third was not transcribed.")
    }

    // MARK: - Fixtures

    private func makeStore(_ database: DatabaseQueue) throws -> RecordingStore {
        try RecordingStore(
            database: database, recordingsDirectory: Recording.recordingsDirectory,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }, speechDetector: FixedSpeechDetector(),
            pasteboard: pasteboard
        )
    }

    private func makeQueue(_ store: RecordingStore, _ engine: CountingEngine) -> TranscriptionQueue {
        TranscriptionQueue(
            transcriptionService: TranscriptionService(engine: engine), recordingStore: store,
            cleanupPipeline: BesideQueueFixtures.localPipeline()
        )
    }

    private func makeAudio(in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(AudioRecorder.recordingFileName())
        try writeSilentWAV(to: url, seconds: 1)
        return url
    }

    private func refuse(_ write: String, in database: DatabaseQueue, files: [String]? = nil) throws {
        let only = files.map { "WHEN OLD.fileName IN (\($0.map { "'\($0)'" }.joined(separator: ", ")))" } ?? ""
        try database.write {
            try $0.execute(sql: """
                CREATE TRIGGER refuse_\(write.lowercased()) BEFORE \(write) ON \(Recording.databaseTableName) \(only)
                BEGIN SELECT RAISE(ABORT, 'database or disk is full'); END
                """)
        }
    }

    private func assertTheNextLaunchAddsIt(
        _ audio: URL, in database: DatabaseQueue, _ name: String
    ) async throws {
        let store = try makeStore(database)
        try await database.write { try $0.execute(sql: "DROP TRIGGER refuse_insert") }
        let outcome = await RecordingRecovery.adoptOrphans(
            in: [directory], launchedAt: Date(timeIntervalSinceNow: 1), defaults: defaults, store: store,
            cleanupPipeline: BesideQueueFixtures.localPipeline(), anotherWorkFlowIsRunning: { false },
            keepAudio: AudioRecorder.shared.keepTemporaryRecording
        )
        XCTAssertEqual(outcome?.adopted, 1, name)
        let rows = try await store.fetchRecordings(limit: 10, offset: 0)
        let row = try XCTUnwrap(rows.first, name)
        ownedRecordings.append(row.url)
        XCTAssertNotNil(TranscriptionQueue.existingAudio(of: row), "\(name): Regenerate has its audio")
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path), name)
    }

    private func wait(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), "Timed out waiting for \(what)")
    }
}

/// Answers every recording alike and counts them.
private final class CountingEngine: TranscriptionEngine, @unchecked Sendable {
    let isModelLoaded = true
    let engineName = "Counting"
    private let result: Result<String, Error>
    private let lock = NSLock()
    private var calls = 0
    var count: Int { lock.withLock { calls } }

    init(_ result: Result<String, Error>) { self.result = result }
    func initialize() async throws {}
    func getSupportedLanguages() -> [String] { ["en"] }
    func cancelTranscription() {}
    func transcribeAudio(url: URL, settings: Settings) async throws -> String {
        lock.withLock { calls += 1 }
        return try result.get()
    }
}
