import GRDB
import XCTest
@testable import OpenSuperWhisper

/// A shortcut dictation of 8 recognized words or fewer pastes without AI
/// cleanup, because the cloud round trip was most of its wait. The owner
/// chose 8 words; Regenerate, longer dictations and a cancel keep the AI.
@MainActor
final class ShortDictationSkipTests: XCTestCase {
    /// Recognized as Parakeet writes it: 8 words, the "um" among them.
    private let eightWords = "Um, send the slides to Maya before lunch."
    private let eightWordsPasted = "Send the slides to Maia before lunch."
    private let nineWords = "Um, send the slides to Maya before lunch today."

    private var cleanupURLs: [URL] = []

    override func tearDown() {
        for url in cleanupURLs { try? FileManager.default.removeItem(at: url) }
        cleanupURLs.removeAll()
    }

    private func pipeline(_ provider: CountingCleanup, filter: CleanupFilterSnapshot = .builtIn(.everyday)) -> TranscriptCleanupPipeline {
        TranscriptCleanupPipeline(
            isEnabled: { true },
            providerResolver: { provider },
            vocabularyProvider: { [VocabularyEntry(spoken: "Maya", replacement: "Maia")] },
            bedrockBudgetProvider: { nil },
            filterProvider: { filter },
            trainedRulesProvider: { _ in [] },
            typedRulesProvider: { _ in [] },
            autoConfigProvider: { nil },
            languageProvider: { "en" },
            failureRecorder: { _ in },
            shortWordLimit: TranscriptCleanupPipeline.shortDictationWordLimit
        )
    }

    private func makeStore() throws -> RecordingStore {
        try RecordingStore(
            database: DatabaseQueue(),
            recordingsDirectory: FileManager.default.temporaryDirectory,
            cancelQueuedRecording: { _ in },
            stopPlayback: { _ in },
            speechDetector: FixedSpeechDetector()
        )
    }

    private func audio() throws -> URL {
        try FileManager.default.createDirectory(at: AudioRecorder.temporaryRecordingsDirectory, withIntermediateDirectories: true)
        let url = AudioRecorder.temporaryRecordingsDirectory.appendingPathComponent("short-\(UUID().uuidString).wav")
        try writeSilentWAV(to: url, seconds: 1)
        cleanupURLs.append(url)
        return url
    }

    /// Finishes one shortcut dictation of the recognized words, optionally
    /// after Esc, and returns what was pasted.
    private func dictate(
        _ recognized: String, provider: CountingCleanup, store: RecordingStore, cancelFirst: Bool = false,
        filter: CleanupFilterSnapshot = .builtIn(.everyday)
    ) async throws -> [String] {
        var pasted: [String] = []
        let gate = LatestDictationGate()
        let viewModel = IndicatorViewModel(
            latestDictationGate: gate,
            transcriptionService: TranscriptionService(engine: RecognizedWords(recognized)),
            recordingStore: store,
            cleanupPipeline: pipeline(provider, filter: filter),
            delivery: { pasted.append($0); return .pasteSent }
        )
        defer { viewModel.cleanup() }
        if cancelFirst { viewModel.cancelRecording() }
        await viewModel.finishDictation(audioAt: try audio(), generation: gate.begin(), recordingStartedAt: Date())
        return pasted
    }

    private func newestRow(_ store: RecordingStore, where predicate: (Recording) -> Bool = { !$0.isPending }) async throws -> Recording {
        for _ in 0..<300 {
            if let row = try await store.fetchRecordings(limit: 1, offset: 0).first, predicate(row) {
                cleanupURLs.append(row.url)
                return row
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return try XCTUnwrap(nil as Recording?, "History saved the row")
    }

    /// The owner picked 8 words. Only the shared pipeline, the one the app
    /// uses, has a limit; read without calling it, which could reach a provider.
    func testTheAppSkipsCleanupAtEightWordsOrFewer() {
        XCTAssertEqual(TranscriptCleanupPipeline.shared.shortWordLimit, 8)
    }

    func testEightWordsPasteTheOnMacTextWithoutARequest() async throws {
        let provider = CountingCleanup()
        let store = try makeStore()

        let pasted = try await dictate(eightWords, provider: provider, store: store)

        XCTAssertEqual(pasted, [eightWordsPasted], "Words spelling applied, um removed, recognizer punctuation kept")
        XCTAssertEqual(provider.transcripts, [], "No cleanup request")
        let row = try await newestRow(store)
        XCTAssertEqual(row.transcription, eightWordsPasted)
        XCTAssertEqual(row.cleanupSource, .shortSkipped)
        XCTAssertTrue(row.cleanupRequested, "Cleanup was on, so Regenerate cleans it up")
        XCTAssertNil(row.cleanupInputTokens)
        XCTAssertNil(row.cleanupOutputTokens)
        XCTAssertNil(row.cleanupModelID)
        XCTAssertNil(row.cleanupDisposition)
        let facts = DictationFacts(recording: row)
        XCTAssertEqual(facts.shortSkippedChip, "Short · AI skipped")
        XCTAssertNil(facts.filterChip, "No filter wrote it")
        XCTAssertNil(facts.warningChip, "Nothing failed")
    }

    /// The owner chose to keep a filter's digits on short dictations: that
    /// step runs on the Mac and needs no AI.
    func testAShortHomeworkDictationStillGetsDigits() async throws {
        let provider = CountingCleanup()
        let store = try makeStore()

        let pasted = try await dictate("Um, it went up fifteen percent.", provider: provider, store: store, filter: .builtIn(.homework))

        XCTAssertEqual(pasted, ["It went up 15%."])
        XCTAssertEqual(provider.transcripts, [])
        let row = try await newestRow(store)
        XCTAssertEqual(row.cleanupSource, .shortSkipped)
    }

    // Review finding: digits written before the um is removed split
    // "one hundred um twenty" into 100 and 20.
    func testAnUmInsideAShortNumberDoesNotSplitIt() async throws {
        let provider = CountingCleanup()
        let store = try makeStore()

        let pasted = try await dictate("It rose one hundred um twenty percent.", provider: provider, store: store, filter: .builtIn(.homework))

        XCTAssertEqual(pasted, ["It rose 120%."])
        XCTAssertEqual(provider.transcripts, [])
    }

    func testNineWordsAreCleanedUpAsBefore() async throws {
        let provider = CountingCleanup()
        let store = try makeStore()

        let pasted = try await dictate(nineWords, provider: provider, store: store)

        XCTAssertEqual(provider.transcripts, ["Um, send the slides to Maia before lunch today."])
        XCTAssertEqual(pasted, ["Send the slides to Maia before lunch today."])
        let row = try await newestRow(store)
        XCTAssertEqual(row.cleanupSource, .anthropic)
        XCTAssertEqual(row.cleanupInputTokens, 40)
    }

    func testOnlyAnUmPastesNothingAndSendsNothing() async throws {
        let provider = CountingCleanup()
        let store = try makeStore()

        let pasted = try await dictate("Um.", provider: provider, store: store)

        XCTAssertEqual(pasted, [])
        XCTAssertEqual(provider.transcripts, [])
        let rows = try await store.fetchRecordings(limit: 10, offset: 0)
        XCTAssertEqual(rows.count, 0, "An empty dictation is discarded")
    }

    func testEscBeforeCleanupSavesTheWordsAsHeardLikeBefore() async throws {
        let provider = CountingCleanup()
        let store = try makeStore()

        let pasted = try await dictate(eightWords, provider: provider, store: store, cancelFirst: true)

        XCTAssertEqual(pasted, [])
        XCTAssertEqual(provider.transcripts, [])
        let row = try await newestRow(store)
        XCTAssertEqual(row.cleanupSource, .disabled, "A cancel is not a short skip")
        XCTAssertTrue(row.cleanupRequested)
        XCTAssertEqual(row.transcription, "Um, send the slides to Maia before lunch.")
    }

    func testRegenerateSendsASkippedDictationToTheAI() async throws {
        let provider = CountingCleanup()
        let store = try makeStore()
        _ = try await dictate(eightWords, provider: provider, store: store)
        let skipped = try await newestRow(store)
        XCTAssertEqual(skipped.cleanupSource, .shortSkipped)

        let queue = TranscriptionQueue(
            transcriptionService: TranscriptionService(engine: RecognizedWords(eightWords)),
            recordingStore: store,
            cleanupPipeline: pipeline(provider)
        )
        await queue.requeueRecording(skipped)
        let regenerated = try await newestRow(store) { $0.status == .completed && !queue.isProcessing && $0.cleanupSource != .shortSkipped }

        XCTAssertEqual(provider.transcripts, ["Um, send the slides to Maia before lunch."])
        XCTAssertEqual(regenerated.cleanupSource, .anthropic)
        XCTAssertEqual(regenerated.cleanupInputTokens, 40)
        XCTAssertEqual(regenerated.transcription, eightWordsPasted)
    }
}

/// Returns the same recognized words for any audio.
private final class RecognizedWords: TranscriptionEngine {
    let isModelLoaded = true
    let engineName = "Recognized words fixture"
    private let text: String

    init(_ text: String) { self.text = text }

    func initialize() async throws {}
    func getSupportedLanguages() -> [String] { ["en"] }
    func cancelTranscription() {}
    func transcribeAudio(url: URL, settings: OpenSuperWhisper.Settings) async throws -> String { text }
}

/// A cloud provider that keeps every transcript it was sent and answers
/// the two this file sends as Anthropic would.
private final class CountingCleanup: TranscriptCleanupProviding, @unchecked Sendable {
    let providerID: CleanupProviderID = .anthropic
    private let replies = [
        "Um, send the slides to Maia before lunch.": "Send the slides to Maia before lunch.",
        "Um, send the slides to Maia before lunch today.": "Send the slides to Maia before lunch today.",
    ]
    private let lock = NSLock()
    private var sent: [String] = []

    var transcripts: [String] { lock.withLock { sent } }

    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        lock.withLock { sent.append(transcript) }
        return CleanupProviderResult(
            text: try XCTUnwrap(replies[transcript], "Sent a transcript this file never dictated"),
            inputTokens: 40, outputTokens: 12, modelID: "claude-haiku-5-5"
        )
    }
}
