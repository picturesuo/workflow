import GRDB
import XCTest
@testable import OpenSuperWhisper

/// A stopped hotkey dictation must not vanish. When the recognizer throws,
/// the audio is kept as a failed History row the user can regenerate, the
/// way the queue keeps its failures; when the audio cannot move into History,
/// the transcript is still delivered and saved. Every dictation runs through
/// `IndicatorViewModel` with a scripted recognizer, a private in-memory
/// History, and a delivery stub: no microphone, model, provider, pasteboard,
/// or keystroke is used.
@MainActor
final class DictationFailureRecoveryTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DictationFailureRecoveryTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testRecognizerFailureKeepsTheAudioAsAFailedHistoryRowLikeTheQueue() async throws {
        let audio = try makeAudio()
        let fixture = try Fixture(engine: ScriptedEngine(.failure(TranscriptionError.contextInitializationFailed)))
        let startedAt = Date(timeIntervalSince1970: 1_000)

        await fixture.viewModel.finishDictation(audioAt: audio, generation: fixture.gate.begin(), recordingStartedAt: startedAt)

        XCTAssertEqual(fixture.delivery.texts, [], "Nothing was transcribed, so nothing is pasted")
        XCTAssertEqual(fixture.viewModel.state, .transcriptionFailed, "The indicator says it failed instead of vanishing")
        let rows = try await fixture.rows(count: 1)
        let row = try XCTUnwrap(rows.first, "Before the fix the audio was deleted and History stayed empty")
        defer { try? FileManager.default.removeItem(at: row.url) }
        XCTAssertEqual(row.status, .failed)
        XCTAssertEqual(row.transcription, "Failed to transcribe: The speech model could not be loaded.")
        XCTAssertEqual(row.transcription, TranscriptionQueue.failedTranscriptionText(TranscriptionError.contextInitializationFailed),
                       "Same History text as a queued failure")
        XCTAssertEqual(row.mode, .dictation)
        XCTAssertTrue(FileManager.default.fileExists(atPath: row.url.path), "The audio moved into History")
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertEqual(
            TranscriptionQueue.recoverPendingAudioSource(
                sourceURL: row.sourceFileURL.map { URL(fileURLWithPath: $0) },
                savedAudioURL: row.url
            ),
            row.url,
            "Regenerate finds the audio through the queue's own lookup"
        )
        let source = try await fixture.store.dictationSource(for: row.id)
        let evidence = try XCTUnwrap(source)
        XCTAssertEqual(evidence.disposition, .pending, "Filled on the first successful regeneration, as queued rows are")
        XCTAssertNil(evidence.recognizerText)
        XCTAssertEqual(evidence.selectedMode, .everyday)
        XCTAssertEqual(evidence.recordingStartedAt, startedAt)
        fixture.viewModel.cleanup()
    }

    /// Voice processing stopped mid-dictation: the indicator stops showing
    /// recording at once, ends the session through its own stop, still
    /// delivers the audio recorded until then, and says so only briefly.
    func testCaptureThatStoppedOnItsOwnEndsTheDictationAndSaysSoBriefly() async throws {
        let audio = try makeAudio()
        let fixture = try Fixture(engine: ScriptedEngine(.success("Before the AirPods connected.")))
        let viewModel = fixture.viewModel
        let session = UUID()
        viewModel.recorderSessionID = session
        viewModel.state = .recording

        AudioRecorder.shared.captureStopped.send(UUID())
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(viewModel.state, .recording, "Another session's stopped capture is not this one")
        XCTAssertEqual(viewModel.recorderSessionID, session)

        AudioRecorder.shared.captureStopped.send(session)
        for _ in 0..<100 where viewModel.state != .recordingCutShort {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(viewModel.state, .recordingCutShort, "Never shows recording while nothing is captured")
        XCTAssertNil(viewModel.recorderSessionID, "The session was ended through the indicator's own stop")
        XCTAssertEqual(fixture.finish.count, 0, "The notice shows before the indicator hides")

        AudioRecorder.shared.captureStopped.send(session)
        await viewModel.finishDictation(audioAt: audio, generation: fixture.gate.begin(), recordingStartedAt: nil)
        XCTAssertEqual(fixture.delivery.texts, ["Before the AirPods connected."], "The audio so far is still delivered, once")
        XCTAssertEqual(viewModel.state, .recordingCutShort)
        let rows = try await fixture.rows(count: 1)
        let row = try XCTUnwrap(rows.first)
        defer { try? FileManager.default.removeItem(at: row.url) }

        for _ in 0..<300 where fixture.finish.count == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertGreaterThanOrEqual(fixture.finish.count, 1, "The notice dismisses itself")
        viewModel.cleanup()
    }

    func testCancelledTranscriptionIsStillDiscarded() async throws {
        let audio = try makeAudio()
        let fixture = try Fixture(engine: ScriptedEngine(.failure(CancellationError())))

        await fixture.viewModel.finishDictation(audioAt: audio, generation: fixture.gate.begin(), recordingStartedAt: nil)

        XCTAssertNotEqual(fixture.viewModel.state, .transcriptionFailed)
        XCTAssertEqual(fixture.finish.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path), "A cancelled dictation keeps nothing")
        let rows = try await fixture.rows(count: 0)
        XCTAssertEqual(rows.count, 0)
        XCTAssertEqual(fixture.delivery.texts, [])
    }

    func testAnOlderFailureIsKeptWithoutCoveringTheNewerDictation() async throws {
        let audio = try makeAudio()
        let fixture = try Fixture(engine: ScriptedEngine(.failure(TranscriptionError.processingFailed)))
        let older = fixture.gate.begin()
        _ = fixture.gate.begin()

        await fixture.viewModel.finishDictation(audioAt: audio, generation: older, recordingStartedAt: nil)

        XCTAssertNotEqual(fixture.viewModel.state, .transcriptionFailed, "The newer dictation owns the indicator")
        XCTAssertEqual(fixture.finish.count, 1)
        let rows = try await fixture.rows(count: 1)
        let row = try XCTUnwrap(rows.first)
        defer { try? FileManager.default.removeItem(at: row.url) }
        XCTAssertEqual(row.status, .failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: row.url.path), "Its audio is kept all the same")
    }

    func testTranscriptSurvivesWhenItsAudioCannotMoveIntoHistory() async throws {
        // The temporary file is gone (swept or removed) before it can move.
        let missing = directory.appendingPathComponent("swept.wav")
        let fixture = try Fixture(engine: ScriptedEngine(.success("Ship the fix today")))

        await fixture.viewModel.finishDictation(audioAt: missing, generation: fixture.gate.begin(), recordingStartedAt: nil)

        XCTAssertEqual(fixture.delivery.texts, ["Ship the fix today"], "Before the fix the transcript was dropped unpasted")
        let rows = try await fixture.rows(count: 1)
        let row = try XCTUnwrap(rows.first, "Before the fix nothing reached History")
        XCTAssertEqual(row.status, .completed)
        XCTAssertEqual(row.transcription, "Ship the fix today")
        XCTAssertNil(row.sourceFileURL, "No audio is claimed")
        let source = try await fixture.store.dictationSource(for: row.id)
        XCTAssertEqual(source?.disposition, .pasteSent)
        XCTAssertEqual(source?.recognizerText, "Ship the fix today")
        XCTAssertEqual(fixture.finish.count, 1)
    }

    func testAudioThatCannotMoveStaysAtItsTemporaryPath() throws {
        let audio = try makeAudio()
        let fixture = try Fixture(engine: ScriptedEngine(.success("")))
        let blocker = directory.appendingPathComponent("not-a-folder")
        try Data().write(to: blocker)

        XCTAssertEqual(fixture.viewModel.recorder.keepTemporaryRecording(audio, at: blocker.appendingPathComponent("a.wav")), audio,
                       "A History folder that cannot be created leaves the audio in place")
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        let destination = directory.appendingPathComponent("History/b.wav")
        XCTAssertEqual(fixture.viewModel.recorder.keepTemporaryRecording(audio, at: destination), destination)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertNil(fixture.viewModel.recorder.keepTemporaryRecording(audio, at: directory.appendingPathComponent("c.wav")), "Nothing is left to keep")
    }

    // The main window's own record button stops into `ContentViewModel`, which
    // had the same loss: a recognizer failure deleted the audio.
    func testMainWindowRecognizerFailureKeepsTheAudioAndSaysWhereItIs() async throws {
        let audio = try makeAudio()
        let store = try makeIsolatedStore()
        let model = ContentViewModel()
        model.recordingStore = store
        model.transcriptionService = TranscriptionService(engine: ScriptedEngine(.failure(TranscriptionError.processingFailed)))
        model.cleanupPipeline = makeLocalPipeline()

        await model.finishRecording(audioAt: audio)

        XCTAssertEqual(model.state, .idle)
        XCTAssertEqual(
            model.recordingError,
            "WorkFlow couldn’t transcribe this recording. Its audio is saved in History, so you can select Regenerate to try again."
        )
        let rows = try await store.fetchRecordings(limit: 10, offset: 0)
        let row = try XCTUnwrap(rows.first, "Before the fix the audio was deleted and History stayed empty")
        defer { try? FileManager.default.removeItem(at: row.url) }
        XCTAssertEqual(row.status, .failed)
        XCTAssertEqual(row.transcription, "Failed to transcribe: The speech model could not process the audio.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: row.url.path))
        let source = try await store.dictationSource(for: row.id)
        XCTAssertEqual(source?.disposition, .pending)
    }

    func testMainWindowTranscriptSurvivesAFailedAudioMove() async throws {
        let store = try makeIsolatedStore()
        let model = ContentViewModel()
        model.recordingStore = store
        model.transcriptionService = TranscriptionService(engine: ScriptedEngine(.success("Book the room for Friday")))
        model.cleanupPipeline = makeLocalPipeline()

        await model.finishRecording(audioAt: directory.appendingPathComponent("swept.wav"))

        XCTAssertNil(model.recordingError, "Before the fix the transcript was dropped with an error")
        let rows = try await store.fetchRecordings(limit: 10, offset: 0)
        XCTAssertEqual(rows.map(\.transcription), ["Book the room for Friday"])
        XCTAssertEqual(rows.first?.status, .completed)
    }

    // The ask: a disk that fills stops the recording, keeps what was
    // recorded and says so. The window's own record button, on the real
    // recorder with a scripted microphone and disk.
    func testMainWindowRecordingOnADiskThatFillsIsTranscribedAndSaysWhyItStopped() async throws {
        let hardware = ScriptedRecordingHardware()
        let store = try makeIsolatedStore()
        let model = ContentViewModel(
            transcriptionService: TranscriptionService(engine: ScriptedEngine(.success("The words before the disk filled"))),
            recordingStore: store,
            recorder: AudioRecorder(hardware: hardware, temporaryDirectory: directory, stopTail: 0.05)
        )
        model.cleanupPipeline = makeLocalPipeline()
        let savedMicrophone = MicrophoneService.shared.currentMicrophone
        MicrophoneService.shared.currentMicrophone = MainWindowFixtures.microphone
        defer { MicrophoneService.shared.currentMicrophone = savedMicrophone }

        hardware.setFreeDiskSpace(0)
        model.startRecording()
        await wait("the refusal") { model.recordingError != nil }
        XCTAssertEqual(model.recordingErrorTitle, "Recording failed")
        XCTAssertEqual(model.recordingError, "This Mac’s disk is full. Free up some space, then record again.")
        XCTAssertEqual(model.state, .idle)
        model.recordingError = nil

        hardware.setFreeDiskSpace(nil)
        model.startRecording()
        await wait("the microphone to open") { model.isRecording && hardware.captures.count == 1 }
        hardware.captures[0].feed(seconds: 2)
        hardware.setFreeDiskSpace(0)
        await wait("the recording to be transcribed") { model.recordingError != nil && model.state == .idle }

        XCTAssertEqual(model.recordingErrorTitle, "Recording stopped early")
        XCTAssertEqual(
            model.recordingError,
            "This Mac’s disk is full, so the recording stopped. The audio recorded until then is being transcribed."
        )
        let rows = try await store.fetchRecordings(limit: 10, offset: 0)
        let row = try XCTUnwrap(rows.first)
        defer { try? FileManager.default.removeItem(at: row.url) }
        XCTAssertEqual(row.transcription, "The words before the disk filled")
        XCTAssertEqual(rows.count, 1)
    }

    // Every dictation start opens the cleanup connection early, the main
    // window's own record button too, not only the shortcut's capsule.
    func testMainWindowRecordButtonOpensTheCleanupConnectionAsItStarts() async throws {
        let hardware = ScriptedRecordingHardware()
        let store = try makeIsolatedStore()
        let model = ContentViewModel(
            transcriptionService: TranscriptionService(engine: ScriptedEngine(.success("Book the room for Friday"))),
            recordingStore: store,
            recorder: AudioRecorder(hardware: hardware, temporaryDirectory: directory, stopTail: 0.05)
        )
        let warmed = expectation(description: "the connection is opened")
        model.cleanupPipeline = TranscriptCleanupPipeline(
            isEnabled: { true },
            providerResolver: { throw CleanupProviderError.missingCredential("Anthropic") },
            vocabularyProvider: { [] }, bedrockBudgetProvider: { nil },
            filterProvider: { .builtIn(.everyday) }, failureRecorder: { _ in },
            selectedProviderID: { .anthropic },
            workingKeyProvider: { .anthropic },
            connectionWarmer: { providerID in
                XCTAssertEqual(providerID, .anthropic)
                warmed.fulfill()
            }
        )
        let savedMicrophone = MicrophoneService.shared.currentMicrophone
        MicrophoneService.shared.currentMicrophone = MainWindowFixtures.microphone
        defer { MicrophoneService.shared.currentMicrophone = savedMicrophone }

        model.startRecording()
        await fulfillment(of: [warmed], timeout: 2)

        await wait("the microphone to open") { model.isRecording && hardware.captures.count == 1 }
        hardware.captures[0].feed(seconds: 1)
        model.startDecoding()
        await wait("the recording to be saved") { model.state == .idle }
        let rows = try await store.fetchRecordings(limit: 10, offset: 0)
        for row in rows { try? FileManager.default.removeItem(at: row.url) }
    }

    // Esc cancels a dictation that is still transcribing (the indicator's
    // contract, see EscapeCancelConfirmationTests): nothing is pasted, and the
    // words are kept in History.
    func testEscWhileTranscribingSavesTheDictationWithoutPasting() async throws {
        let audio = try makeAudio()
        let entered = expectation(description: "Transcription started")
        let engine = ControlledTranscriptionEngine { _ in entered.fulfill() }
        let fixture = try Fixture(engine: engine)
        fixture.viewModel.state = .decoding
        let generation = fixture.gate.begin()
        let finishing = Task {
            await fixture.viewModel.finishDictation(audioAt: audio, generation: generation, recordingStartedAt: nil)
        }
        await fulfillment(of: [entered], timeout: 2)

        XCTAssertTrue(ShortcutManager.escapeCancels(activeRecording: false, indicatorState: .decoding),
                      "Before the fix Esc was swallowed once the recording stopped")
        // What IndicatorWindowManager.requestCancel does when Esc is accepted.
        XCTAssertTrue(fixture.viewModel.handleCancelRequest())
        fixture.viewModel.cancelRecording()
        fixture.viewModel.cleanup()
        engine.finish(audio, text: "Send the draft to the team")
        await finishing.value

        XCTAssertEqual(fixture.delivery.texts, [], "Nothing is pasted after Esc")
        let rows = try await fixture.rows(count: 1)
        let row = try XCTUnwrap(rows.first, "The words are kept in History")
        defer { try? FileManager.default.removeItem(at: row.url) }
        XCTAssertEqual(row.transcription, "Send the draft to the team")
        let source = try await fixture.store.dictationSource(for: row.id)
        XCTAssertEqual(source?.disposition.rawValue, "cancelled")
        XCTAssertNil(source?.insertedText)
        XCTAssertEqual(fixture.finish.count, 1)
    }

    // The ask: Esc after a stop, before cleanup starts, sends nothing to the
    // AI provider, and the words heard on this Mac are still saved, with
    // Words applied. The row keeps its filter and says cleanup did not run,
    // so Regenerate can still clean it up. Esc once the provider has the
    // words only stops the paste, as before.
    func testEscBeforeCleanupSendsNothingToTheProvider() async throws {
        enum Esc { case transcribing, cleaning, never }
        for esc in [Esc.transcribing, .cleaning, .never] {
            let audio = try makeAudio()
            let entered = expectation(description: "Transcription started")
            let engine = ControlledTranscriptionEngine { _ in entered.fulfill() }
            let provider = SentTranscripts()
            let filter = CleanupFilterSnapshot(mode: .writing, customName: "Work mail", customInstructions: "Sign with my name.")
            let pipeline = makeLocalPipeline(
                provider: provider, vocabulary: [VocabularyEntry(spoken: "versel", replacement: "Vercel")], filter: filter
            )
            let fixture = try Fixture(engine: engine, pipeline: pipeline)
            fixture.viewModel.state = .decoding
            let generation = fixture.gate.begin()
            let finishing = Task {
                await fixture.viewModel.finishDictation(audioAt: audio, generation: generation, recordingStartedAt: nil)
            }
            await fulfillment(of: [entered], timeout: 2)
            if esc == .transcribing { fixture.viewModel.cancelRecording() }
            if esc == .cleaning { provider.whileAnswering = { fixture.viewModel.cancelRecording() } }
            engine.finish(audio, text: "Send the draft to versel")
            await finishing.value

            XCTAssertEqual(provider.sent.count, esc == .transcribing ? 0 : 1, "\(esc)")
            XCTAssertEqual(fixture.delivery.texts, esc == .never ? ["Send the draft to Vercel"] : [], "\(esc)")
            let rows = try await fixture.rows(count: 1)
            defer { rows.forEach { try? FileManager.default.removeItem(at: $0.url) } }
            XCTAssertEqual(rows.map(\.transcription), ["Send the draft to Vercel"])
            let row = try XCTUnwrap(rows.first)
            XCTAssertEqual(row.status, .completed)
            XCTAssertEqual(row.cleanupMode, .writing)
            XCTAssertEqual(row.cleanupFilterName, "Work mail")
            XCTAssertEqual(row.cleanupFilterInstructions, "Sign with my name.")
            XCTAssertTrue(TranscriptionQueue.regenerateUsesCleanup(row, pipeline: pipeline))
            if esc == .transcribing {
                XCTAssertEqual(DictationFacts(recording: row).cleanupBadgeLabel, "Not cleaned up")
            }
            fixture.viewModel.cleanup()
        }
    }

    /// Esc cancels a dictation, or takes back a notice that no words were
    /// recorded, that the recording ended early or that the disk is full. It
    /// does nothing to the message of a dictation already delivered.
    func testWhatEscReaches() {
        XCTAssertTrue(ShortcutManager.escapeCancels(activeRecording: true, indicatorState: .recording))
        XCTAssertTrue(ShortcutManager.escapeCancels(activeRecording: false, indicatorState: .decoding))
        for notice in [RecordingState.busy, .noMicrophone, .passwordField, .recordingFailed, .recordingCutShort, .diskFull] {
            XCTAssertTrue(ShortcutManager.escapeCancels(activeRecording: false, indicatorState: notice), "\(notice)")
        }
        XCTAssertFalse(ShortcutManager.escapeCancels(activeRecording: false, indicatorState: nil), "No indicator, nothing to cancel")
        XCTAssertFalse(ShortcutManager.escapeCancels(activeRecording: false, indicatorState: .pasteFailed),
                       "A delivered dictation's message is not a cancel target")
    }

    private func wait(_ what: String, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), "Timed out waiting for \(what)", file: file, line: line)
    }

    private func makeAudio() throws -> URL {
        let url = directory.appendingPathComponent("\(UUID().uuidString).wav")
        try Data("synthetic audio bytes".utf8).write(to: url)
        return url
    }
}

/// One isolated hotkey-dictation path: private History, local-only cleanup,
/// and recorded delivery.
@MainActor
private final class Fixture {
    let store: RecordingStore
    let gate: LatestDictationGate
    let delivery: DeliverySpy
    let finish: FinishSpy
    let viewModel: IndicatorViewModel

    init(engine: any TranscriptionEngine, pipeline: TranscriptCleanupPipeline = makeLocalPipeline()) throws {
        let store = try makeIsolatedStore()
        let gate = LatestDictationGate()
        let delivery = DeliverySpy()
        let finish = FinishSpy()
        let viewModel = IndicatorViewModel(
            latestDictationGate: gate,
            transcriptionService: TranscriptionService(engine: engine),
            recordingStore: store,
            cleanupPipeline: pipeline,
            delivery: { delivery.texts.append($0); return .pasteSent }
        )
        viewModel.delegate = finish
        self.store = store
        self.gate = gate
        self.delivery = delivery
        self.finish = finish
        self.viewModel = viewModel
    }

    /// History saves successful dictations asynchronously, so wait briefly for them.
    func rows(count: Int) async throws -> [Recording] {
        for _ in 0..<100 {
            let rows = try await store.fetchRecordings(limit: 10, offset: 0)
            if rows.count >= max(count, 1) { return rows }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return try await store.fetchRecordings(limit: 10, offset: 0)
    }
}

/// A private in-memory History; audio goes to the test recordings folder.
@MainActor
private func makeIsolatedStore() throws -> RecordingStore {
    try RecordingStore(
        database: DatabaseQueue(),
        recordingsDirectory: Recording.recordingsDirectory,
        cancelQueuedRecording: { _ in },
        stopPlayback: { _ in }
    )
}

/// Records what cleanup would have sent, and sends nothing.
private final class SentTranscripts: TranscriptCleanupProviding {
    let providerID: CleanupProviderID = .bedrock
    var sent: [String] = []
    var whileAnswering: @MainActor () -> Void = {}

    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        sent.append(transcript)
        await whileAnswering()
        return CleanupProviderResult(text: transcript, inputTokens: 1, outputTokens: 1, modelID: "fixture")
    }
}

/// Cleanup off unless given a stand-in, so no provider can be reached.
private func makeLocalPipeline(
    provider: SentTranscripts? = nil, vocabulary: [VocabularyEntry] = [], filter: CleanupFilterSnapshot = .builtIn(.everyday)
) -> TranscriptCleanupPipeline {
    TranscriptCleanupPipeline(
        isEnabled: { provider != nil },
        providerResolver: {
            guard let provider else { throw CleanupProviderError.missingCredential("none") }
            return provider
        },
        vocabularyProvider: { vocabulary },
        bedrockBudgetProvider: { nil },
        filterProvider: { filter },
        failureRecorder: { _ in }
    )
}

@MainActor
private final class DeliverySpy {
    var texts: [String] = []
}

@MainActor
private final class FinishSpy: IndicatorViewDelegate {
    var count = 0
    func didFinishDecoding(_ viewModel: IndicatorViewModel) { count += 1 }
}

/// Returns one scripted result without reading the audio file.
private final class ScriptedEngine: TranscriptionEngine {
    let isModelLoaded = true
    let engineName = "Scripted fixture"
    var result: Result<String, Error>

    init(_ result: Result<String, Error>) {
        self.result = result
    }

    func initialize() async throws {}
    func getSupportedLanguages() -> [String] { ["en"] }
    func cancelTranscription() {}
    func transcribeAudio(url: URL, settings: Settings) async throws -> String {
        try result.get()
    }
}

/// Queued failures (meetings, imports, dictations stopped while the queue was
/// busy) keep their audio where the temporary sweep cannot reach it, and
/// History-referenced temporary audio survives the launch sweep.
@MainActor
final class QueuedAudioRetentionTests: XCTestCase {
    private var temporaryAudio: [URL] = []

    override func tearDownWithError() throws {
        for url in temporaryAudio { try? FileManager.default.removeItem(at: url) }
    }

    func testFailedQueuedAudioMovesIntoHistoryAndRegeneratesAfterTheSweep() async throws {
        let store = try makeIsolatedStore()
        let engine = ScriptedEngine(.failure(TranscriptionError.processingFailed))
        let queue = TranscriptionQueue(
            transcriptionService: TranscriptionService(engine: engine),
            recordingStore: store,
            cleanupPipeline: makeLocalPipeline()
        )
        try FileManager.default.createDirectory(at: AudioRecorder.temporaryRecordingsDirectory, withIntermediateDirectories: true)
        let recorded = AudioRecorder.temporaryRecordingsDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        try Data("synthetic meeting audio".utf8).write(to: recorded)
        temporaryAudio.append(recorded)

        await queue.addFileToQueue(url: recorded, mode: .meeting)
        var row = try await settledRow(in: store, queue: queue)
        defer { try? FileManager.default.removeItem(at: row.url) }
        XCTAssertEqual(row.status, .failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: row.url.path),
                      "Before the fix the audio stayed in the temporary folder")
        XCTAssertFalse(FileManager.default.fileExists(atPath: recorded.path))
        XCTAssertEqual(row.sourceFileURL, row.url.path)

        // A day later the launch sweep runs; History's audio is outside its reach.
        if FileManager.default.fileExists(atPath: recorded.path) {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 86_400)], ofItemAtPath: recorded.path)
        }
        let referenced = try await store.referencedAudioPaths()
        AudioRecorder.sweepTemporaryRecordings(
            in: AudioRecorder.temporaryRecordingsDirectory, olderThan: AudioRecorder.temporaryFileMaxAge, keeping: referenced
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: row.url.path))

        engine.result = .success("We agreed to ship on Friday")
        await queue.requeueRecording(row)
        row = try await settledRow(in: store, queue: queue)
        XCTAssertEqual(row.status, .completed)
        XCTAssertEqual(row.transcription, "We agreed to ship on Friday")
        XCTAssertTrue(FileManager.default.fileExists(atPath: row.url.path))

        try await store.deleteRecordingSync(row)
        XCTAssertFalse(FileManager.default.fileExists(atPath: row.url.path), "Deleting the History item deletes its audio")
    }

    func testLaunchSweepKeepsTemporaryAudioThatHistoryStillUses() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QueuedAudioRetentionTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func file(_ name: String, daysOld: Double) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try Data([1]).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-daysOld * 86_400)], ofItemAtPath: url.path)
            return url
        }
        let kept = try file("kept-after-failed-move.wav", daysOld: 3)
        let stale = try file("abandoned.wav", daysOld: 3)
        let fresh = try file("recording-now.wav", daysOld: 0)

        AudioRecorder.sweepTemporaryRecordings(in: directory, olderThan: AudioRecorder.temporaryFileMaxAge, keeping: [kept.path])

        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path), "Before the fix History's audio was swept after a day")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
    }

    func testHistoryReportsTheTemporaryAudioItStillUses() async throws {
        let store = try makeIsolatedStore()
        let kept = Recording(id: UUID(), timestamp: Date(), fileName: "a.wav", transcription: "Kept", duration: 1,
                             status: .completed, progress: 1, sourceFileURL: "/private/tmp/x/../x/kept.wav")
        let plain = Recording(id: UUID(), timestamp: Date(), fileName: "b.wav", transcription: "Plain", duration: 1,
                              status: .completed, progress: 1)
        try await store.addRecordingSync(kept)
        try await store.addRecordingSync(plain)
        let referenced = try await store.referencedAudioPaths()
        XCTAssertEqual(referenced, ["/private/tmp/x/kept.wav"])
    }

    func testRegenerateNeverReplacesATranscriptWhoseAudioIsGone() async throws {
        let store = try makeIsolatedStore()
        let queue = TranscriptionQueue(
            transcriptionService: TranscriptionService(engine: ScriptedEngine(.success("unused"))),
            recordingStore: store,
            cleanupPipeline: makeLocalPipeline()
        )
        let row = Recording(id: UUID(), timestamp: Date(), fileName: "\(UUID().uuidString).wav", transcription: "Call the vendor at noon",
                            duration: 4, status: .completed, progress: 1)
        try await store.addRecordingSync(row)
        XCTAssertNil(row.playableAudioURL, "No audio is offered for playback")

        await queue.requeueRecording(row)

        let saved = try await store.fetchRecordings(limit: 1, offset: 0).first
        XCTAssertEqual(saved?.transcription, "Call the vendor at noon", "Before the fix the transcript became an error message")
        XCTAssertEqual(saved?.status, .completed)
        let notice = try XCTUnwrap(queue.regenerationNotices.first, "Before the fix nothing said why")
        XCTAssertTrue(notice.message.hasPrefix("Couldn’t regenerate the dictation from "), notice.message)
        XCTAssertTrue(notice.message.hasSuffix(". Its audio file is missing. Its text is unchanged."), notice.message)
        queue.dismissRegenerationNotice(notice.id)
        XCTAssertEqual(queue.regenerationNotices, [])
    }

    /// Asked for: "When Regenerate fails, finds no audio file or hears no
    /// speech, the recording keeps its old text and a notice says it failed."
    func testARegenerateThatFailsKeepsTheTextAndSaysWhy() async throws {
        struct Stopped: LocalizedError { var errorDescription: String? { "The speech model stopped." } }
        let store = try makeIsolatedStore()
        let engine = ScriptedEngine(.failure(Stopped()))
        let queue = makeQueue(store, engine)
        let row = try await addMeeting(to: store, text: "We agreed to ship on Friday")

        await queue.requeueRecording(row)
        var saved = try await settledRow(in: store, queue: queue)
        XCTAssertEqual(saved.transcription, "We agreed to ship on Friday")
        XCTAssertEqual(saved.status, .completed)
        XCTAssertNil(saved.regeneration)
        XCTAssertEqual(queue.regenerationNotices.map(\.message), [
            "Couldn’t regenerate the meeting “Planning sync”. The speech model stopped. Its text is unchanged.",
        ])

        engine.result = .success("  ")
        await queue.requeueRecording(saved)
        saved = try await settledRow(in: store, queue: queue)
        XCTAssertEqual(saved.transcription, "We agreed to ship on Friday")
        XCTAssertEqual(saved.status, .completed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: row.url.path))
        XCTAssertEqual(queue.regenerationNotices.map(\.message), [
            "Couldn’t regenerate the meeting “Planning sync”. No speech was heard in its audio. Its text is unchanged.",
        ], "One notice for each recording, the newest")

        engine.result = .success("We agreed to ship on Monday")
        await queue.requeueRecording(saved)
        saved = try await settledRow(in: store, queue: queue)
        XCTAssertEqual(saved.transcription, "We agreed to ship on Monday")
        XCTAssertEqual(queue.regenerationNotices, [], "Trying again takes the notice away")
    }

    /// The same promise across a quit: the next launch ends the Regenerate.
    func testARegenerateCutOffByAQuitKeepsTheTextWhenItsAudioIsGone() async throws {
        let store = try makeIsolatedStore()
        let row = try await addMeeting(to: store, text: "We agreed to ship on Friday")
        guard case .claimed = try store.claimForRegeneration(row.id, pick: nil) else { return XCTFail("Claimed") }
        try FileManager.default.removeItem(at: row.url)

        let relaunched = makeQueue(store, ScriptedEngine(.success("unused")))
        relaunched.startProcessingQueue()
        let saved = try await settledRow(in: store, queue: relaunched)

        XCTAssertEqual(saved.transcription, "We agreed to ship on Friday")
        XCTAssertEqual(saved.status, .completed)
        XCTAssertEqual(relaunched.regenerationNotices.map(\.message), [
            "Couldn’t regenerate the meeting “Planning sync”. Its audio file is missing. Its text is unchanged.",
        ])
    }

    /// A row that never had text has none to keep, so it says what happened,
    /// and its audio stays for another try. The audio is still in the
    /// temporary folder, where a new dictation without words is discarded.
    func testAFailedDictationRegeneratedInSilenceKeepsItsAudio() async throws {
        let store = try makeIsolatedStore()
        let queue = makeQueue(store, ScriptedEngine(.success("")))
        try FileManager.default.createDirectory(at: AudioRecorder.temporaryRecordingsDirectory, withIntermediateDirectories: true)
        let recorded = AudioRecorder.temporaryRecordingsDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        try Data("synthetic audio".utf8).write(to: recorded)
        temporaryAudio.append(recorded)
        let row = Recording(id: UUID(), timestamp: Date(), fileName: "\(UUID().uuidString).wav",
                            transcription: "Failed to transcribe: The speech model stopped.", duration: 4, status: .failed, progress: 0,
                            sourceFileURL: recorded.path)
        try await store.addRecordingSync(row)

        await queue.requeueRecording(row)
        let saved = try await settledRow(in: store, queue: queue)
        temporaryAudio.append(row.url)

        XCTAssertEqual(saved.status, .failed)
        XCTAssertEqual(saved.transcription, "No speech was detected. The audio was saved for playback or retry.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: row.url.path))
        XCTAssertEqual(queue.regenerationNotices, [], "The row itself says so")
    }

    /// "A finished recording is never deleted or overwritten by another
    /// WorkFlow": this one fails after the other has finished the row.
    func testAFailureNeverReplacesARowThatIsAlreadyFinished() async throws {
        let store = try makeIsolatedStore()
        let row = try await addMeeting(to: store, text: "We agreed to ship on Friday")

        let kept = try await store.failRecording(row.id, message: "Failed to transcribe: The speech model stopped.")

        XCTAssertNil(kept, "No Regenerate failed here, so there is nothing to say")
        let saved = try await store.recording(row.id)
        XCTAssertEqual(saved?.transcription, "We agreed to ship on Friday")
        XCTAssertEqual(saved?.status, .completed)
    }

    private func makeQueue(_ store: RecordingStore, _ engine: ScriptedEngine) -> TranscriptionQueue {
        TranscriptionQueue(
            transcriptionService: TranscriptionService(engine: engine),
            recordingStore: store,
            cleanupPipeline: makeLocalPipeline()
        )
    }

    private func addMeeting(to store: RecordingStore, text: String) async throws -> Recording {
        let row = Recording(id: UUID(), timestamp: Date(), fileName: "\(UUID().uuidString).wav", transcription: text,
                            duration: 4, status: .completed, progress: 1, title: "Planning sync", mode: .meeting)
        try await store.addRecordingSync(row)
        try writeAudio(for: row)
        return row
    }

    private func writeAudio(for row: Recording) throws {
        try FileManager.default.createDirectory(at: Recording.recordingsDirectory, withIntermediateDirectories: true)
        try Data("synthetic audio".utf8).write(to: row.url)
        temporaryAudio.append(row.url)
    }

    /// Waits for the queue to finish and returns the newest row.
    private func settledRow(in store: RecordingStore, queue: TranscriptionQueue) async throws -> Recording {
        for _ in 0..<300 {
            if let row = try await store.fetchRecordings(limit: 1, offset: 0).first, !row.isPending, !queue.isProcessing {
                return row
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let newest = try await store.fetchRecordings(limit: 1, offset: 0).first
        return try XCTUnwrap(newest)
    }
}
