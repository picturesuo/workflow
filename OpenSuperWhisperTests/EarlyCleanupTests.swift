import AVFoundation
import GRDB
import XCTest
@testable import OpenSuperWhisper

/// A long dictation's finished sentences are cleaned up while the person
/// still talks, so after the key is released only the last stretch waits for
/// the AI. The owner asked to make the polish faster and keep short
/// dictations without it. A scripted provider stands in for the AI service
/// and a scripted recognizer for Parakeet; no microphone or network is used.
@MainActor
final class EarlyCleanupTests: XCTestCase {
    /// Pieces as Parakeet writes them: the pause after the first piece cut a
    /// sentence, and the recognizer ended its first half with a period.
    private let firstPiece = "We met the design team on Monday. They liked the plan for the launch. So we walked over to the."
    private let secondPiece = "Store on the corner for lunch. Maya asked about"
    private let lastPiece = "the timeline for March. Thanks."

    private var heardFirst: String { firstPiece }
    private var heardSecond: String { firstPiece + " " + secondPiece }
    private var heardAll: String { heardSecond + " " + lastPiece }

    private var cleanupURLs: [URL] = []

    override func tearDown() {
        for url in cleanupURLs { try? FileManager.default.removeItem(at: url) }
        cleanupURLs.removeAll()
    }

    /// Settings a person can change while a dictation is recorded.
    private final class Switches: @unchecked Sendable {
        var enabled = true
        var onThisMac = false
        /// The selected provider, when another than the one cleaning up.
        var selected: CleanupProviderID?
        var typedRules: [String] = []
    }

    private func pipeline(
        _ provider: PartRecorder,
        enabled: Bool = true,
        onThisMac: Bool = false,
        budget: BedrockBudgetStatus? = nil,
        auto: FilterAutoConfig? = nil,
        switches: Switches = Switches()
    ) -> TranscriptCleanupPipeline {
        switches.enabled = switches.enabled && enabled
        switches.onThisMac = switches.onThisMac || onThisMac
        return TranscriptCleanupPipeline(
            isEnabled: { switches.enabled },
            providerResolver: { provider },
            vocabularyProvider: { [] },
            bedrockBudgetProvider: { budget },
            filterProvider: { .builtIn(.everyday) },
            trainedRulesProvider: { _ in [] },
            typedRulesProvider: { _ in switches.typedRules },
            autoConfigProvider: { auto },
            languageProvider: { "en" },
            failureRecorder: { _ in },
            selectedProviderID: { switches.selected ?? provider.providerID },
            isOnThisMac: { switches.onThisMac },
            shortWordLimit: TranscriptCleanupPipeline.shortDictationWordLimit
        )
    }

    private func waitForRequests(_ provider: PartRecorder, count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while provider.requests.count < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(provider.requests.count, count, "Requests sent: \(provider.requests)")
    }

    func testFinishedSentencesGoOutWhileTalkingAndOnlyTheRestAfterRelease() async throws {
        let provider = PartRecorder()
        let pipeline = pipeline(provider)
        let early = try XCTUnwrap(pipeline.beginEarlyCleanup { nil })

        await early.offer(heardFirst)
        try await waitForRequests(provider, count: 1)
        await early.offer(heardSecond)
        try await waitForRequests(provider, count: 2)
        provider.release()
        let outcome = await pipeline.finalize(heardAll, filterPlan: pipeline.selectedPlan(), skipsShortDictation: true, early: early)

        XCTAssertEqual(provider.requests.map(\.text), [
            "We met the design team on Monday. They liked the plan for the launch.",
            // The held-back half sentence went out with the words after the pause.
            "So we walked over to the. Store on the corner for lunch.",
            "Maya asked about the timeline for March. Thanks.",
        ])
        XCTAssertEqual(provider.requests.map(\.afterRelease), [false, false, true], "Only the last stretch waits for the release")
        XCTAssertEqual(outcome.text, """
        <We met the design team on Monday. They liked the plan for the launch.> \
        <So we walked over to the. Store on the corner for lunch.> \
        <Maya asked about the timeline for March. Thanks.>
        """)
        XCTAssertEqual(outcome.source, .anthropic)
        XCTAssertEqual(outcome.disposition, CleanupDisposition(chunks: 3, failedChunks: 0, retries: 0, reason: nil))
        XCTAssertEqual(outcome.inputTokens, 30)
    }

    /// The capsule's own finish step, with live recognition following a
    /// written recording: the parts go out before the key is released.
    func testTheCapsulePastesPartsCleanedWhileRecording() async throws {
        try FileManager.default.createDirectory(at: AudioRecorder.temporaryRecordingsDirectory, withIntermediateDirectories: true)
        let url = AudioRecorder.temporaryRecordingsDirectory.appendingPathComponent("early-\(UUID().uuidString).wav")
        cleanupURLs.append(url)
        // Pauses every 9.5 s cut it at 9.5 and 19 s; the piece after 19 s is
        // recognized at the release.
        let samples: [Float] = (0..<(30 * 16_000)).map { index in
            let time = Double(index) / 16_000
            return time.truncatingRemainder(dividingBy: 9.5) < 0.3 ? 0 : Float(sin(time * 2 * .pi * 220)) * 0.3
        }
        var writer: AVAudioFile? = try AVAudioFile(
            forWriting: url, settings: GrowingWAVReaderTests.writerSettings(), commonFormat: .pcmFormatFloat32, interleaved: false
        )
        try writer?.write(from: GrowingWAVReaderTests.buffer(samples))
        writer = nil

        let texts = [firstPiece, secondPiece, lastPiece]
        let engine = PieceEngine()
        let provider = PartRecorder(partCharacterLimit: 200)
        let pipeline = pipeline(provider)
        let live = LiveTranscription(
            reader: GrowingWAVReader(url: url),
            transcriber: SegmentedTranscriber { _, start in texts[min(texts.count - 1, Int(start / 9.4))] },
            engine: engine, language: OpenSuperWhisper.Settings().selectedLanguage,
            earlyCleanup: pipeline.beginEarlyCleanup { nil }
        )
        await live.start()
        try await waitForRequests(provider, count: 1)
        provider.release()

        var pasted: [String] = []
        let gate = LatestDictationGate()
        let viewModel = IndicatorViewModel(
            latestDictationGate: gate,
            transcriptionService: TranscriptionService(engine: engine),
            recordingStore: try makeStore(),
            cleanupPipeline: pipeline,
            delivery: { pasted.append($0); return .pasteSent }
        )
        defer { viewModel.cleanup() }
        await viewModel.finishDictation(audioAt: url, generation: gate.begin(), recordingStartedAt: Date(), live: live)

        XCTAssertEqual(engine.files, [], "The live recognition's words were used")
        XCTAssertEqual(provider.requests.map(\.text), [
            "We met the design team on Monday. They liked the plan for the launch. So we walked over to the. Store on the corner for lunch.",
            "Maya asked about the timeline for March. Thanks.",
        ])
        XCTAssertEqual(provider.requests.map(\.afterRelease), [false, true])
        XCTAssertEqual(pasted, ["""
        <We met the design team on Monday. They liked the plan for the launch. So we walked over to the. \
        Store on the corner for lunch.> <Maya asked about the timeline for March. Thanks.>
        """])
    }

    /// Claude Haiku 5.5 pasted sooner than today on 23 of 30 dictations with
    /// parts of 1200 sent while talking, and no sooner with 900: the parts
    /// sent early and the rest at the release take the early part size, and a
    /// dictation with nothing sent early keeps today's.
    func testPartsSentWhileTalkingAndTheirRestTakeTheEarlyPartSize() async throws {
        let provider = PartRecorder(partCharacterLimit: 100, earlyPartCharacterLimit: 200)
        let pipeline = pipeline(provider)
        let early = try XCTUnwrap(pipeline.beginEarlyCleanup { nil })
        let whole = [firstPiece, secondPiece, lastPiece].joined(separator: " ")

        await early.offer(firstPiece + " " + secondPiece)
        try await waitForRequests(provider, count: 1)
        provider.release()
        _ = await pipeline.finalize(whole, early: early)

        XCTAssertEqual(provider.requests.map(\.text), [
            "We met the design team on Monday. They liked the plan for the launch. So we walked over to the. Store on the corner for lunch.",
            "Maya asked about the timeline for March. Thanks.",
        ])
        XCTAssertEqual(provider.requests.map(\.afterRelease), [false, true])

        let atRelease = PartRecorder(partCharacterLimit: 100, earlyPartCharacterLimit: 200)
        atRelease.release()
        _ = await self.pipeline(atRelease).finalize(whole)
        XCTAssertGreaterThan(atRelease.requests.count, 1)
        XCTAssertTrue(atRelease.requests.allSatisfy { $0.text.count <= 100 }, "\(atRelease.requests.map(\.text))")
    }

    /// A correction and the rest of a sentence a pause cut in two are never
    /// cut from the sentence before them, even when a piece ends right after
    /// it; today's parts keep these pairs together for the AI too.
    func testAPartNeverEndsBeforeACorrectionOrTheRestOfACutSentence() async throws {
        let provider = PartRecorder()
        let pipeline = pipeline(provider)
        let early = try XCTUnwrap(pipeline.beginEarlyCleanup { nil })
        let first = "We met the whole design team at the office this morning. Let's meet on Friday. No, Monday works better."
        let second = first + " After that we walked over to the. Store on the corner was closed."
        let whole = second + " Thanks."

        await early.offer(first)
        try await waitForRequests(provider, count: 1)
        await early.offer(second)
        provider.release()
        _ = await pipeline.finalize(whole, early: early)

        XCTAssertEqual(provider.requests.filter { !$0.afterRelease }.map(\.text),
                       ["We met the whole design team at the office this morning."])
        let texts = provider.requests.map(\.text)
        XCTAssertTrue(texts.contains { $0.contains("Let's meet on Friday. No, Monday works better.") }, "\(texts)")
        XCTAssertTrue(texts.contains { $0.contains("walked over to the. Store on the corner") }, "\(texts)")
    }

    /// A part sent early that gets no reply, here a timeout during a network
    /// drop, sends no more parts; the whole text goes out at the release, as
    /// without early parts, instead of keeping words as spoken.
    func testAnEarlyPartWithNoReplyLeavesTheWholeTextForTheRelease() async throws {
        let provider = PartRecorder(failsBeforeRelease: true)
        let pipeline = pipeline(provider)
        let early = try XCTUnwrap(pipeline.beginEarlyCleanup { nil })
        await early.offer(heardFirst)
        try await waitForRequests(provider, count: 1)
        let deadline = ContinuousClock.now + .seconds(10)
        while await !early.failed, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let sentEarly = provider.requests.count
        await early.offer(heardSecond)
        XCTAssertEqual(provider.requests.count, sentEarly, "No part is sent after one failed")
        provider.release()
        let outcome = await pipeline.finalize(heardAll, early: early)

        let afterRelease = provider.requests.filter(\.afterRelease).map(\.text)
        XCTAssertEqual(inSpokenOrder(afterRelease, of: heardAll).joined(separator: " "), heardAll)
        XCTAssertEqual(outcome.disposition?.failedChunks, 0)
        XCTAssertEqual(outcome.source, .anthropic)
    }

    /// Turning cleanup off, picking another provider or one on this Mac
    /// mid-dictation: the words said since are not sent early.
    func testChangingCleanupSettingsWhileTalkingStopsEarlyParts() async throws {
        let changes: [(String, (Switches) -> Void)] = [
            ("cleanup off", { $0.enabled = false }),
            ("another provider", { $0.selected = .openAI }),
            ("a provider on this Mac", { $0.onThisMac = true }),
        ]
        for (name, change) in changes {
            let provider = PartRecorder()
            let switches = Switches()
            let pipeline = pipeline(provider, switches: switches)
            let early = try XCTUnwrap(pipeline.beginEarlyCleanup { nil })
            await early.offer(heardFirst)
            try await waitForRequests(provider, count: 1)
            change(switches)
            await early.offer(heardSecond)
            XCTAssertEqual(provider.requests.count, 1, "After \(name), nothing more went out")
        }
    }

    /// Instructions changed before the release, here a rule typed on the
    /// filter's page: no reply made under the old ones is pasted.
    func testInstructionsChangedBeforeTheReleaseCleanTheWholeText() async throws {
        let provider = PartRecorder()
        let switches = Switches()
        let pipeline = pipeline(provider, switches: switches)
        let early = try XCTUnwrap(pipeline.beginEarlyCleanup { nil })
        await early.offer(heardFirst)
        try await waitForRequests(provider, count: 1)
        switches.typedRules = ["Use more hyphens."]
        provider.release()
        _ = await pipeline.finalize(heardAll, early: early)

        let afterRelease = provider.requests.filter(\.afterRelease).map(\.text)
        XCTAssertEqual(inSpokenOrder(afterRelease, of: heardAll).joined(separator: " "), heardAll)
    }

    /// Recognition that comes back empty or fails after the release cancels
    /// the parts sent while talking, and pastes nothing.
    func testEmptyOrFailedRecognitionCancelsThePartsSentWhileTalking() async throws {
        for fails in [false, true] {
            let provider = PartRecorder(holds: true)
            let pipeline = pipeline(provider)
            let early = try XCTUnwrap(pipeline.beginEarlyCleanup { nil })
            await early.offer(heardFirst)
            try await waitForRequests(provider, count: 1)

            let url = AudioRecorder.temporaryRecordingsDirectory.appendingPathComponent("early-none-\(UUID().uuidString).wav")
            try FileManager.default.createDirectory(at: AudioRecorder.temporaryRecordingsDirectory, withIntermediateDirectories: true)
            try writeSilentWAV(to: url, seconds: 1)
            cleanupURLs.append(url)
            let engine = PieceEngine(fails: fails)
            let live = LiveTranscription(
                reader: GrowingWAVReader(url: url),
                transcriber: SegmentedTranscriber { _, _ in
                    if fails { throw URLError(.cannotDecodeContentData) }
                    return ""
                },
                engine: engine, language: "en", earlyCleanup: early
            )
            var pasted: [String] = []
            let gate = LatestDictationGate()
            let viewModel = IndicatorViewModel(
                latestDictationGate: gate,
                transcriptionService: TranscriptionService(engine: engine),
                recordingStore: try makeStore(),
                cleanupPipeline: pipeline,
                delivery: { pasted.append($0); return .pasteSent }
            )
            await viewModel.finishDictation(audioAt: url, generation: gate.begin(), recordingStartedAt: Date(), live: live)
            viewModel.cleanup()

            let deadline = ContinuousClock.now + .seconds(10)
            while provider.cancelled == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(provider.cancelled, 1, fails ? "Failed recognition" : "Empty recognition")
            XCTAssertEqual(provider.requests.count, 1)
            XCTAssertEqual(pasted, [])
        }
    }

    /// Cleanup off, a provider on this Mac, Bedrock's monthly stop and a
    /// short dictation send nothing ahead, and finish as before.
    func testNothingIsSentAheadWhereCleanupWouldNotRunOrIsLocal() async throws {
        let off = PartRecorder()
        XCTAssertNil(pipeline(off, enabled: false).beginEarlyCleanup { nil })
        XCTAssertNil(pipeline(off, onThisMac: true).beginEarlyCleanup { nil })

        let bedrock = PartRecorder(providerID: .bedrock)
        let stopped = pipeline(bedrock, budget: BedrockBudgetStatus(spentUSD: 5, limitUSD: 5))
        let atStop = try XCTUnwrap(stopped.beginEarlyCleanup { nil })
        await atStop.offer(heardSecond)
        let budgetOutcome = await stopped.finalize(heardAll, skipsShortDictation: true, early: atStop)
        XCTAssertEqual(budgetOutcome.source, .budgetLimited)
        XCTAssertEqual(bedrock.requests.count, 0)

        let short = PartRecorder()
        let shortPipeline = pipeline(short)
        let early = try XCTUnwrap(shortPipeline.beginEarlyCleanup { nil })
        await early.offer("Um, send the slides. To Maya before")
        let outcome = await shortPipeline.finalize("Um, send the slides. To Maya before lunch.", skipsShortDictation: true, early: early)
        XCTAssertEqual(outcome.source, .shortSkipped)
        XCTAssertEqual(outcome.text, "Send the slides. To Maya before lunch.")
        XCTAssertEqual(short.requests.count, 0)
    }

    /// Under Auto the filter is chosen from the first part; when the whole
    /// text picks another, the whole text is cleaned as before.
    func testAutoPickingAnotherFilterForTheWholeTextCleansItWhole() async throws {
        let calculus = CustomCleanupFilter(
            name: "Calculus", baseMode: .everyday, instructions: "Write math notation compactly.",
            triggers: ["derivative", "integral", "limit"]
        )
        let auto = FilterAutoConfig(candidates: [calculus], fallback: .builtIn(.everyday, learned: []))
        let provider = PartRecorder()
        let pipeline = pipeline(provider, auto: auto)
        let early = try XCTUnwrap(pipeline.beginEarlyCleanup { nil })
        await early.offer(heardFirst)
        try await waitForRequests(provider, count: 1)
        provider.release()
        let whole = heardFirst + " Then we took the derivative and the integral. The limit was zero."
        let outcome = await pipeline.finalize(whole, filterPlan: pipeline.selectedPlan(), skipsShortDictation: true, early: early)

        XCTAssertEqual(provider.requests.first?.filterName, nil, "The first part went out under Auto's fallback")
        let afterRelease = provider.requests.filter(\.afterRelease)
        XCTAssertEqual(inSpokenOrder(afterRelease.map(\.text), of: whole).joined(separator: " "), whole,
                       "The whole text was sent again")
        XCTAssertEqual(Set(afterRelease.map(\.filterName)), ["Calculus"])
        XCTAssertEqual(outcome.customFilterName, "Calculus")
        XCTAssertFalse(outcome.text.contains("<We met"), "No reply cleaned with Auto's fallback is pasted")
    }

    /// Words recognized again from the file can differ from what was heard
    /// live; a reply is pasted only for words in the final transcript.
    func testAFinalTranscriptThatNoLongerStartsWithWhatWasSentIsCleanedWhole() async throws {
        let provider = PartRecorder()
        let pipeline = pipeline(provider)
        let early = try XCTUnwrap(pipeline.beginEarlyCleanup { nil })
        await early.offer(heardFirst)
        try await waitForRequests(provider, count: 1)
        provider.release()
        let whole = "We met the design team on Tuesday. They liked the plan for the launch. And then we left."
        let outcome = await pipeline.finalize(whole, skipsShortDictation: true, early: early)

        XCTAssertEqual(provider.requests.filter(\.afterRelease).map(\.text), [whole])
        XCTAssertEqual(outcome.text, "<\(whole)>")
    }

    /// Esc while recording cancels the part on its way and sends no other.
    func testCancelStopsPartsOnTheirWayAndSendsNoMore() async throws {
        let provider = PartRecorder(holds: true)
        let pipeline = pipeline(provider)
        let early = try XCTUnwrap(pipeline.beginEarlyCleanup { nil })
        let live = LiveTranscription(
            reader: GrowingWAVReader(url: URL(fileURLWithPath: "/nonexistent.wav")),
            transcriber: SegmentedTranscriber { _, _ in "" }, engine: NSObject(), language: "en", earlyCleanup: early
        )
        await early.offer(heardFirst)
        try await waitForRequests(provider, count: 1)
        await live.cancel()
        let deadline = ContinuousClock.now + .seconds(10)
        while provider.cancelled == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(provider.cancelled, 1, "The part on its way was cancelled")
        await early.offer(heardSecond)
        XCTAssertEqual(provider.requests.count, 1, "No part is sent after a cancel")
    }

    /// Esc after the release, before cleanup: the parts sent while talking
    /// are cancelled and nothing is pasted.
    func testEscAfterReleaseCancelsThePartsSentWhileTalking() async throws {
        let engine = PieceEngine(text: heardAll)
        let provider = PartRecorder(holds: true)
        let pipeline = pipeline(provider)
        let early = try XCTUnwrap(pipeline.beginEarlyCleanup { nil })
        await early.offer(heardFirst)
        try await waitForRequests(provider, count: 1)

        let url = AudioRecorder.temporaryRecordingsDirectory.appendingPathComponent("early-esc-\(UUID().uuidString).wav")
        try FileManager.default.createDirectory(at: AudioRecorder.temporaryRecordingsDirectory, withIntermediateDirectories: true)
        try writeSilentWAV(to: url, seconds: 1)
        cleanupURLs.append(url)
        let live = LiveTranscription(
            reader: GrowingWAVReader(url: url), transcriber: SegmentedTranscriber { _, _ in "" },
            engine: NSObject(), language: "en", earlyCleanup: early
        )
        var pasted: [String] = []
        let gate = LatestDictationGate()
        let viewModel = IndicatorViewModel(
            latestDictationGate: gate,
            transcriptionService: TranscriptionService(engine: engine),
            recordingStore: try makeStore(),
            cleanupPipeline: pipeline,
            delivery: { pasted.append($0); return .pasteSent }
        )
        defer { viewModel.cleanup() }
        viewModel.cancelRecording()
        await viewModel.finishDictation(audioAt: url, generation: gate.begin(), recordingStartedAt: Date(), live: live)

        let deadline = ContinuousClock.now + .seconds(10)
        while provider.cancelled == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(provider.cancelled, 1)
        XCTAssertEqual(provider.requests.count, 1)
        XCTAssertEqual(pasted, [])
    }

    /// Formal verification: every recognized word reaches the AI in exactly
    /// one part, early or after the release, and the pasted text joins the
    /// replies in spoken order. Property test over seeded made-up dictations
    /// of Parakeet's shape: sentences, some cut by a pause into two that each
    /// end with a period, heard in pieces of 15 to 35 words.
    func testEveryWordGoesOutInExactlyOnePart() async throws {
        var random = SeededRandom(seed: 0x5EED_0422)
        let words = ["we", "met", "the", "team", "on", "monday", "budget", "plan", "launch", "Maya", "asked",
                     "about", "timeline", "for", "march", "and", "then", "it", "was", "fine", "really", "ship"]
        var casesWithEarlyParts = 0
        let cases = 300
        for index in 0..<cases {
            var sentences: [String] = []
            for _ in 0..<random.next(in: 4...40) {
                let count = random.next(in: 2...22)
                var sentence = (0..<count).map { _ in words[random.next(in: 0...(words.count - 1))] }
                    .joined(separator: " ")
                sentence = sentence.prefix(1).uppercased() + sentence.dropFirst()
                sentences.append(sentence + (random.next(in: 0...4) == 0 ? "?" : "."))
            }
            let allWords = sentences.joined(separator: " ").split(separator: " ").map(String.init)
            var pieces: [String] = []
            var start = 0
            while start < allWords.count {
                let end = min(allWords.count, start + random.next(in: 15...35))
                var piece = allWords[start..<end].joined(separator: " ")
                // A pause mid-sentence: Parakeet ends the piece with a period.
                if let last = piece.last, last != ".", last != "?" { piece += "." }
                pieces.append(piece)
                start = end
            }
            let limit = random.next(in: 100...900)
            let provider = PartRecorder(echoes: true, partCharacterLimit: limit)
            let pipeline = pipeline(provider)
            let early = try XCTUnwrap(pipeline.beginEarlyCleanup { nil })
            for count in 1..<max(1, pieces.count) {
                await early.offer(pieces.prefix(count).joined(separator: " "))
            }
            if await early.partsSent > 0 { casesWithEarlyParts += 1 }
            let whole = pieces.joined(separator: " ")
            let outcome = await pipeline.finalize(whole, early: early)

            XCTAssertEqual(inSpokenOrder(provider.requests.map(\.text), of: whole).joined(separator: " "), whole,
                           "Case \(index), limit \(limit): each word in exactly one part, in order")
            XCTAssertEqual(outcome.text, whole, "Case \(index): replies joined in spoken order with their separators")
        }
        XCTAssertGreaterThan(casesWithEarlyParts, cases / 2, "Most cases sent parts while talking")
    }

    /// Parts go out side by side and can arrive in any order; this puts
    /// them where their words first appear in `whole`.
    private func inSpokenOrder(_ parts: [String], of whole: String) -> [String] {
        parts.sorted { (whole.range(of: $0)?.lowerBound ?? whole.endIndex) < (whole.range(of: $1)?.lowerBound ?? whole.endIndex) }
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
}

/// A deterministic generator, so every run tries the same cases.
private struct SeededRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next(in range: ClosedRange<Int>) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return range.lowerBound + Int((state >> 33) % UInt64(range.count))
    }
}

/// The engine the live recognition belongs to, which reads a file only when
/// the live words cannot be used.
private final class PieceEngine: TranscriptionEngine {
    let isModelLoaded = true
    let engineName = "Piece fixture"
    var files: [URL] = []
    private let text: String
    private let fails: Bool

    init(text: String = "", fails: Bool = false) {
        self.text = text
        self.fails = fails
    }

    func initialize() async throws {}
    func getSupportedLanguages() -> [String] { ["en"] }
    func cancelTranscription() {}
    func transcribeAudio(url: URL, settings: OpenSuperWhisper.Settings) async throws -> String {
        files.append(url)
        if fails { throw URLError(.cannotDecodeContentData) }
        return text
    }
}

/// A cloud provider that keeps every part it is sent, whether the key was
/// released by then, and the filter it came with. It answers each part
/// with its words in angle brackets, after a saved filter's name, or
/// unchanged when it echoes, so the pasted text shows where each part began
/// and ended and what shaped it. With `failsBeforeRelease` every part sent before
/// the release times out.
private final class PartRecorder: TranscriptCleanupProviding, @unchecked Sendable {
    struct Request: Equatable {
        let text: String
        let afterRelease: Bool
        let filterName: String?
    }

    let providerID: CleanupProviderID
    let partCharacterLimit: Int
    let earlyPartCharacterLimit: Int
    private let holds: Bool
    private let echoes: Bool
    private let failsBeforeRelease: Bool
    private let lock = NSLock()
    private var sent: [Request] = []
    private var released = false
    private var cancelCount = 0

    init(
        providerID: CleanupProviderID = .anthropic, holds: Bool = false, echoes: Bool = false,
        failsBeforeRelease: Bool = false, partCharacterLimit: Int = 100, earlyPartCharacterLimit: Int? = nil
    ) {
        self.providerID = providerID
        self.holds = holds
        self.echoes = echoes
        self.failsBeforeRelease = failsBeforeRelease
        self.partCharacterLimit = partCharacterLimit
        self.earlyPartCharacterLimit = earlyPartCharacterLimit ?? partCharacterLimit
    }

    var requests: [Request] { lock.withLock { sent } }
    var cancelled: Int { lock.withLock { cancelCount } }

    func release() { lock.withLock { released = true } }

    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        let afterRelease = lock.withLock {
            sent.append(Request(text: transcript, afterRelease: released, filterName: filter.customName))
            return released
        }
        if failsBeforeRelease, !afterRelease { throw URLError(.timedOut) }
        if holds {
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                lock.withLock { cancelCount += 1 }
                throw error
            }
        }
        return CleanupProviderResult(
            text: echoes ? transcript : "<\(filter.customName.map { "\($0): " } ?? "")\(transcript)>", inputTokens: 10, outputTokens: 10, modelID: "claude-haiku-5-5"
        )
    }
}
