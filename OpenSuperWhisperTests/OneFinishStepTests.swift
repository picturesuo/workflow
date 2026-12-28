import GRDB
import XCTest
@testable import OpenSuperWhisper

/// The ask: the shortcut's capsule and the main window's record button
/// finish a dictation the same way, so a fix to one reaches both. The same
/// recording through each start saves the same History row; only the
/// capsule pastes. The microphone, recognizer and AI provider are scripted.
@MainActor
final class OneFinishStepTests: XCTestCase {
    private static let spoken = "And so, my fellow Americans, ask not what your country can do for you, ask what you can do for your country."
    private static let cleaned = "And so, my fellow Americans: ask not what your country can do for you; ask what you can do for your country."
    private static let short = "Um, send the slides to Maya before lunch."

    private var scratch: URL!
    private var savedAudio: [URL] = []

    override func setUp() async throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("one-finish-step-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for url in savedAudio { try? FileManager.default.removeItem(at: url) }
        try? FileManager.default.removeItem(at: scratch)
    }

    func testASpokenSentenceIsCleanedAndSavedAlikeThroughBothStarts() async throws {
        let (capsule, window) = try await bothStarts(recognized: .success(Self.spoken))

        XCTAssertEqual(capsule.pasted, [Self.cleaned])
        XCTAssertEqual(window.pasted, [], "The main window never pastes")
        XCTAssertEqual(window.row?.transcription, Self.cleaned)
        XCTAssertEqual(window.row?.cleanupSource, .anthropic)
        XCTAssertEqual(window.disposition, .notInserted)
        XCTAssertEqual(capsule.disposition, .pasteSent)
        XCTAssertEqual(window.sent, [Self.spoken])
        XCTAssertNotNil(window.source?.recordingStartedAt, "Before, the main window saved no start time")
        XCTAssertEqual(capsule.comparable, window.comparable)
    }

    func testAShortDictationSkipsTheAIThroughBothStarts() async throws {
        let (capsule, window) = try await bothStarts(recognized: .success(Self.short))

        XCTAssertEqual(window.sent, [], "Before, the main window sent short dictations to the AI")
        XCTAssertEqual(window.row?.cleanupSource, .shortSkipped)
        XCTAssertEqual(window.row?.transcription, "Send the slides to Maia before lunch.")
        XCTAssertEqual(capsule.comparable, window.comparable)
    }

    func testACleanupFailureSavesTheWordsAsHeardThroughBothStarts() async throws {
        let (capsule, window) = try await bothStarts(recognized: .success(Self.spoken), cleanupFails: true)

        XCTAssertEqual(window.row?.transcription, Self.spoken)
        XCTAssertEqual(window.row?.cleanupSource, .rawFallback)
        XCTAssertEqual(capsule.pasted, [Self.spoken])
        XCTAssertEqual(capsule.comparable, window.comparable)
    }

    func testARecognizerFailureKeepsTheAudioThroughBothStarts() async throws {
        let (capsule, window) = try await bothStarts(recognized: .failure(TranscriptionError.processingFailed))

        XCTAssertEqual(window.row?.status, .failed)
        XCTAssertEqual(window.row?.transcription, "Failed to transcribe: The speech model could not process the audio.")
        XCTAssertEqual(window.disposition, .pending)
        XCTAssertEqual(capsule.audioKept, true)
        XCTAssertEqual(window.audioKept, true)
        XCTAssertEqual(capsule.comparable, window.comparable)
    }

    func testAnEmptyRecordingSavesNothingThroughBothStarts() async throws {
        let (capsule, window) = try await bothStarts(recognized: .success(""))

        XCTAssertNil(capsule.row)
        XCTAssertNil(window.row)
    }

    // MARK: - Harness

    private struct Finished {
        var pasted: [String] = []
        var sent: [String] = []
        var row: Recording?
        var source: DictationSource?
        var audioKept: Bool?
        var disposition: DictationDisposition? { source?.disposition }

        /// What both starts must agree on: the row and its evidence, less
        /// identity, times, paths and what pasting changes.
        var comparable: NSDictionary {
            func fields<T: Encodable>(_ value: T?, less keys: [String]) -> NSDictionary {
                guard let value, let data = try? JSONEncoder().encode(value),
                      var dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
                for key in keys { dict.removeValue(forKey: key) }
                return dict as NSDictionary
            }
            return [
                "row": fields(row, less: ["id", "timestamp", "fileName", "sourceFileURL"]),
                "source": fields(source, less: ["recordingID", "capturedAt", "recordingStartedAt", "processingSeconds", "disposition", "insertedText"]),
            ]
        }
    }

    private func bothStarts(recognized: Result<String, Error>, cleanupFails: Bool = false) async throws -> (Finished, Finished) {
        let microphones = MicrophoneService.shared
        let savedMicrophone = microphones.currentMicrophone
        microphones.currentMicrophone = MainWindowFixtures.microphone
        defer { microphones.currentMicrophone = savedMicrophone }
        return (
            try await viaCapsule(recognized: recognized, cleanupFails: cleanupFails),
            try await viaWindow(recognized: recognized, cleanupFails: cleanupFails)
        )
    }

    private func viaCapsule(recognized: Result<String, Error>, cleanupFails: Bool) async throws -> Finished {
        let store = try makeStore()
        let provider = Provider(fails: cleanupFails)
        let hardware = ScriptedRecordingHardware()
        let recorder = AudioRecorder(hardware: hardware, temporaryDirectory: scratch, stopTail: 0.05)
        var pasted: [String] = []
        let done = DoneSpy()
        let capsule = IndicatorViewModel(
            latestDictationGate: LatestDictationGate(),
            transcriptionService: TranscriptionService(engine: Engine(recognized)),
            recordingStore: store,
            cleanupPipeline: pipeline(provider),
            delivery: { pasted.append($0); return .pasteSent },
            passwordFieldHasFocus: { _ in false }
        )
        defer { capsule.cleanup() }
        capsule.delegate = done
        capsule.recorder = recorder
        capsule.startRecording()
        try await until { recorder.isRecording && !hardware.captures.isEmpty }
        hardware.captures[0].feed(seconds: 2)
        capsule.startDecoding()
        try await until { done.count > 0 || capsule.state == .transcriptionFailed }
        var finished = try await saved(in: store)
        finished.pasted = pasted
        finished.sent = provider.sent
        return finished
    }

    private func viaWindow(recognized: Result<String, Error>, cleanupFails: Bool) async throws -> Finished {
        let store = try makeStore()
        let provider = Provider(fails: cleanupFails)
        let hardware = ScriptedRecordingHardware()
        let window = ContentViewModel(
            transcriptionService: TranscriptionService(engine: Engine(recognized)),
            recordingStore: store,
            recorder: AudioRecorder(hardware: hardware, temporaryDirectory: scratch, stopTail: 0.05)
        )
        window.cleanupPipeline = pipeline(provider)
        window.startRecording()
        try await until { window.isRecording && !hardware.captures.isEmpty }
        // The window hears the recorder's state one main-queue hop after the
        // recorder sets it; until then it still holds the reset from the
        // recorder's first, not-yet-recording state, with no start time.
        await mainQueueHop()
        hardware.captures[0].feed(seconds: 2)
        window.startDecoding()
        try await until { window.state == .idle }
        var finished = try await saved(in: store)
        finished.sent = provider.sent
        return finished
    }

    /// History saves after delivery, so a row may land just after the start
    /// reports done; it measures the saved audio's speech after that, so the
    /// row is read once its source no longer reads measuring. A start that
    /// saves nothing has no row 0.5 s on.
    private func saved(in store: RecordingStore) async throws -> Finished {
        let noRowBy = Date().addingTimeInterval(0.5)
        let measuredBy = Date().addingTimeInterval(5)
        while Date() < measuredBy {
            if let row = try await store.fetchRecordings(limit: 1, offset: 0).first {
                let source = try await store.dictationSource(for: row.id)
                if source?.speechActivity != .measuring {
                    let audio = row.sourceFileURL ?? row.url.path
                    savedAudio.append(URL(fileURLWithPath: audio))
                    return Finished(row: row, source: source, audioKept: FileManager.default.fileExists(atPath: audio))
                }
            } else if Date() >= noRowBy {
                return Finished()
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Speech was still being measured after 5 s")
        return Finished()
    }

    private func mainQueueHop() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    private func until(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out") }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func makeStore() throws -> RecordingStore {
        try RecordingStore(
            database: DatabaseQueue(), recordingsDirectory: scratch,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }, speechDetector: FixedSpeechDetector()
        )
    }

    private func pipeline(_ provider: Provider) -> TranscriptCleanupPipeline {
        TranscriptCleanupPipeline(
            isEnabled: { true },
            providerResolver: { provider },
            vocabularyProvider: { [VocabularyEntry(spoken: "Maya", replacement: "Maia")] },
            bedrockBudgetProvider: { nil },
            filterProvider: { .builtIn(.everyday) },
            trainedRulesProvider: { _ in [] },
            typedRulesProvider: { _ in [] },
            autoConfigProvider: { nil },
            languageProvider: { "en" },
            failureRecorder: { _ in },
            shortWordLimit: TranscriptCleanupPipeline.shortDictationWordLimit
        )
    }
}

@MainActor
private final class DoneSpy: IndicatorViewDelegate {
    var count = 0
    func didFinishDecoding(_ viewModel: IndicatorViewModel) { count += 1 }
}

private final class Engine: TranscriptionEngine, @unchecked Sendable {
    let isModelLoaded = true
    let engineName = "Scripted fixture"
    private let result: Result<String, Error>

    init(_ result: Result<String, Error>) { self.result = result }

    func initialize() async throws {}
    func getSupportedLanguages() -> [String] { ["en"] }
    func cancelTranscription() {}
    func transcribeAudio(url: URL, settings: OpenSuperWhisper.Settings) async throws -> String { try result.get() }
}

/// Answers as Anthropic would, or times out.
private final class Provider: TranscriptCleanupProviding, @unchecked Sendable {
    let providerID: CleanupProviderID = .anthropic
    private let fails: Bool
    private(set) var sent: [String] = []

    init(fails: Bool) { self.fails = fails }

    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        sent.append(transcript)
        if fails { throw URLError(.timedOut) }
        let replies = [
            "And so, my fellow Americans, ask not what your country can do for you, ask what you can do for your country.":
                "And so, my fellow Americans: ask not what your country can do for you; ask what you can do for your country.",
        ]
        return CleanupProviderResult(
            text: try XCTUnwrap(replies[transcript], "Sent a transcript this file never dictated"),
            inputTokens: 40, outputTokens: 30, modelID: "claude-haiku-5-5"
        )
    }
}
