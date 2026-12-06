import AVFoundation
import AppKit
import GRDB
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

// Recognize math and science, Auto's subject check. The sentences in
// Fixtures/SubjectSignals were written for this check: a 30-sentence
// development set the rules were tuned on, and a 50-sentence held-out set
// (22 math or science, 22 everyday with numbers, 6 ambiguous) written before
// any rule existed and never tuned on. Their prototype_* columns are the
// frozen prototype's own scores. The recognized-*.tsv files are what real
// recognizers heard when macOS voices spoke the held-out sentences; see
// `SubjectSignalsRecognizedSpeechTests` for how they were made. Everything
// here runs on synthetic voices and sentences, so it proves the rules and
// their wiring, not how a real person's homework dictation scores.

enum SubjectFixtures {
    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/SubjectSignals", isDirectory: true)

    struct Sentence {
        let id: String
        let set: String
        let label: String
        let voice: String
        let text: String
        let prototypeMath: Double
        let prototypeEveryday: Double
        let prototypeVerdict: String
    }

    static func rows(_ name: String) throws -> [[String: String]] {
        let text = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
        let lines = text.split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        guard let header = lines.first else { return [] }
        return lines.dropFirst().map { Dictionary(uniqueKeysWithValues: zip(header, $0)) }
    }

    static func sentences() throws -> [Sentence] {
        try rows("subject-sentences.tsv").map {
            Sentence(
                id: $0["id"]!, set: $0["set"]!, label: $0["label"]!, voice: $0["voice"]!, text: $0["text"]!,
                prototypeMath: Double($0["prototype_math"]!)!, prototypeEveryday: Double($0["prototype_everyday"]!)!,
                prototypeVerdict: $0["prototype_verdict"]!
            )
        }
    }

    /// Recognized text by sentence id.
    static func recognized(_ name: String) throws -> [String: String] {
        Dictionary(uniqueKeysWithValues: try rows(name).map { ($0["id"]!, $0["text"]!) })
    }
}

final class SubjectSignalsTests: XCTestCase {
    /// The approved plan ships the frozen prototype unchanged: every score
    /// and verdict must equal the prototype's own on all 80 sentences.
    func testSwiftRulesEqualTheFrozenPrototypeOnEveryDevelopmentAndHeldOutSentence() throws {
        let sentences = try SubjectFixtures.sentences()
        XCTAssertEqual(sentences.count, 80)
        let signals = SubjectSignals()
        for sentence in sentences {
            let score = signals.score(sentence.text)
            XCTAssertEqual(score.math, sentence.prototypeMath, "\(sentence.id) math: \(sentence.text)")
            XCTAssertEqual(score.everyday, sentence.prototypeEveryday, "\(sentence.id) everyday: \(sentence.text)")
            XCTAssertEqual(signals.verdict(for: score, sensitivity: .balanced).rawValue, sentence.prototypeVerdict, sentence.id)
        }
    }

    /// The task's bar, on recognized speech: at least 18 of 22 held-out math
    /// sentences reach the math filter and none of the 22 everyday ones do.
    func testHeldOutRecognizedSpeechRoutesMathAndNeverSwitchesEveryday() throws {
        let heldOut = try SubjectFixtures.sentences().filter { $0.set == "heldout" }
        XCTAssertEqual(heldOut.count, 50)
        let signals = SubjectSignals()
        for file in ["recognized-parakeet-v3.tsv", "recognized-whisper-tiny-en.tsv"] {
            let heard = try SubjectFixtures.recognized(file)
            XCTAssertEqual(Set(heard.keys), Set(heldOut.map(\.id)), "\(file) holds every held-out sentence and nothing else")
            func routed(_ label: String) throws -> [String] {
                try heldOut.filter { $0.label == label }.compactMap { sentence in
                    signals.verdict(try XCTUnwrap(heard[sentence.id], sentence.id)) == .math ? sentence.id : nil
                }
            }
            let math = try routed("math")
            XCTAssertGreaterThanOrEqual(math.count, 18, "\(file): math routed \(math)")
            XCTAssertEqual(try routed("everyday"), [], "\(file): everyday switched")
            let ambiguous = try routed("ambiguous-math") + routed("ambiguous-everyday")
            print("\(file): math routed \(math.count)/22, everyday switched 0/22, ambiguous switched \(ambiguous)")
        }
    }

    /// Careful, Balanced and Eager are margins 4, 3 and 2.
    func testSensitivityMovesTheMarginAutoNeedsBeforeSwitching() {
        let signals = SubjectSignals()
        // Development sentences: m04-like margin 2 and d11 margin 3.
        let marginTwo = "The slope between the points one comma two and five comma ten is two."
        let marginThree = "The matrix has determinant negative seven."
        XCTAssertEqual(signals.score(marginTwo).margin, 2)
        XCTAssertEqual(signals.score(marginThree).margin, 3)
        XCTAssertEqual(signals.verdict(marginTwo, sensitivity: .eager), .math)
        XCTAssertEqual(signals.verdict(marginTwo, sensitivity: .balanced), .unsure)
        XCTAssertEqual(signals.verdict(marginThree, sensitivity: .balanced), .math)
        XCTAssertEqual(signals.verdict(marginThree, sensitivity: .careful), .unsure)
    }

    /// The two word lists in Cleanup settings: a subject word can start a
    /// switch and an everyday word can stop one.
    func testThePersonsWordListsMoveTheScore() {
        let eigen = "The eigenvalue of the matrix is two."
        XCTAssertEqual(SubjectSignals().verdict(eigen), .unsure)
        XCTAssertEqual(SubjectSignals(subjectWords: ["Eigenvalue"]).verdict(eigen), .math)

        let carpool = "The carpool needs seven times three equals twenty one seats."
        XCTAssertEqual(SubjectSignals().verdict(carpool), .math)
        XCTAssertEqual(SubjectSignals(everydayWords: ["carpool"]).verdict(carpool), .unsure)

        let phrase = "Use the ideal gas law with a pressure of two."
        XCTAssertEqual(SubjectSignals(subjectWords: ["ideal gas law"]).score(phrase).math - SubjectSignals().score(phrase).math, 2,
                       "A phrase counts once, and brings the subject-word-with-a-number point")
    }

    /// Review finding: entries with digits or hyphens match the same words
    /// in a transcript, on both lists.
    func testEntriesWithDigitsAndHyphensMatchAsTyped() {
        let water = "Heat the H2O until it boils."
        XCTAssertEqual(SubjectSignals(subjectWords: ["H2O"]).score(water).cues, ["h2o"])
        XCTAssertEqual(SubjectSignals().score(water).cues, [])

        let axis = "Mark two on the x-axis."
        XCTAssertEqual(SubjectSignals(subjectWords: ["x-axis"]).score(axis).cues, ["x axis"])

        let bus = "Take the 9-B bus there."
        XCTAssertEqual(SubjectSignals(everydayWords: ["9-B"]).score(bus).everyday - SubjectSignals().score(bus).everyday, 1)
    }

    /// History names what counted, strongest first.
    func testCuesNameTheStrongestSignalsFirst() {
        let score = SubjectSignals().score("x squared plus three x minus ten equals zero")
        XCTAssertEqual(Array(score.cues.prefix(3)), ["equals", "squared", "plus or minus"])
        XCTAssertEqual(FilterChoiceReason.subject(score.cues).label, "Auto: sounds like math: equals, squared, plus or minus")
    }
}

/// Auto with Recognize math and science, through the shipped selector,
/// preferences, digits step and pipeline. Provider replies are scripted.
final class SubjectAutoTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    private static let calculus = CustomCleanupFilter(
        name: "Calculus", baseMode: .homework, instructions: "Write math notation compactly.", writesDigits: true,
        triggers: ["derivative", "integral", "limit"]
    )
    private static let math = "x squared plus three x minus ten equals zero"
    private static let everyday = "Remind me to pick up three pizzas for seven dollars at six thirty tonight."

    override func setUp() {
        super.setUp()
        suiteName = "SubjectAutoTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        _ = try? CustomCleanupFilterStore.upsert(Self.calculus, in: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func resolve(_ text: String) -> FilterChoice {
        FilterAutoSettings.currentPlan(in: defaults).resolve(text: text)
    }

    /// The defaults are the settings chosen on the approved plan.
    func testDefaultsAreTheApprovedSettings() {
        XCTAssertTrue(FilterAutoSettings.recognizesMath(in: defaults))
        XCTAssertEqual(FilterAutoSettings.sensitivity(in: defaults), .balanced)
        XCTAssertEqual(FilterAutoSettings.mathFilter(in: defaults), .starter)
        XCTAssertTrue(FilterAutoSettings.writesEveryQuantityAsDigits(in: defaults))
        XCTAssertEqual(FilterAutoSettings.subjectWords(in: defaults), ["stoichiometry", "eigenvalue"])
        XCTAssertEqual(FilterAutoSettings.everydayWords(in: defaults), ["groceries", "carpool"])
    }

    func testMathGoesToTheStarterAndEverydayKeepsTheFallback() throws {
        FilterAutoSettings.setEnabled(true, in: defaults)
        FilterAutoSettings.setFallback(.builtIn(.everyday), in: defaults)

        let saved = CustomCleanupFilterStore.load(from: defaults)
        XCTAssertEqual(saved.filter { $0.id == CustomCleanupFilterStore.mathStarter.id }.count, 1,
                       "Turning Auto on saves the starter once, as an ordinary filter")

        let math = resolve(Self.math)
        XCTAssertEqual(math.filter.customName, "Math & science")
        XCTAssertEqual(math.filter.mode, .homework)
        XCTAssertTrue(math.filter.everyQuantityAsDigits)
        guard case .subject(let cues) = math.reason else { return XCTFail("\(math.reason)") }
        XCTAssertEqual(Array(cues.prefix(2)), ["equals", "squared"])

        let everyday = resolve(Self.everyday)
        XCTAssertEqual(everyday.reason, .fallback)
        XCTAssertEqual(everyday.filter.mode, .everyday)
        XCTAssertFalse(everyday.filter.everyQuantityAsDigits)

        FilterAutoSettings.setEnabled(false, in: defaults)
        FilterAutoSettings.setEnabled(true, in: defaults)
        XCTAssertEqual(CustomCleanupFilterStore.load(from: defaults).count, saved.count, "No second starter")
    }

    /// A filter picked by hand always wins: Auto, and with it the subject check, is not in play.
    func testAHandPickedFilterWins() {
        FilterAutoSettings.setEnabled(true, in: defaults)
        CustomCleanupFilterStore.select(.builtIn(.writing), in: defaults)
        let choice = resolve(Self.math)
        XCTAssertEqual(choice.reason, .manual)
        XCTAssertEqual(choice.filter.mode, .writing)
    }

    /// The approved plan runs the subject check before trigger phrases: clear
    /// math reaches the math filter even when two of a filter's phrases come
    /// up, and phrases still pick their filter when the math is not clear.
    func testTheSubjectCheckRunsBeforeTriggerPhrases() {
        FilterAutoSettings.setEnabled(true, in: defaults)
        let clearMath = resolve("the derivative and the integral of x squared equals two x")
        XCTAssertEqual(clearMath.filter.customName, "Math & science")
        guard case .subject = clearMath.reason else { return XCTFail("\(clearMath.reason)") }

        // Math 4 (derivative, integral) against everyday 2 (Friday, meeting): margin 2, not clear at Balanced.
        let phrases = resolve("review the derivative and integral notes before the Friday meeting")
        XCTAssertEqual(phrases.reason, .triggers(["derivative", "integral"]))
        XCTAssertEqual(phrases.filter.customName, "Calculus")
    }

    func testOffSensitivityAndOtherFiltersFollowTheSettings() throws {
        FilterAutoSettings.setEnabled(true, in: defaults)
        FilterAutoSettings.setRecognizesMath(false, in: defaults)
        XCTAssertEqual(resolve(Self.math).reason, .fallback)

        FilterAutoSettings.setRecognizesMath(true, in: defaults)
        let marginTwo = "The slope between the points one comma two and five comma ten is two."
        XCTAssertEqual(resolve(marginTwo).reason, .fallback)
        FilterAutoSettings.setSensitivity(.eager, in: defaults)
        XCTAssertNotEqual(resolve(marginTwo).reason, .fallback)

        FilterAutoSettings.setMathFilter(.filter(.builtIn(.homework)), in: defaults)
        let homework = resolve(Self.math)
        XCTAssertEqual(homework.filter.mode, .homework)
        XCTAssertNil(homework.filter.customName)
        XCTAssertTrue(homework.filter.everyQuantityAsDigits)

        FilterAutoSettings.setWritesEveryQuantityAsDigits(false, in: defaults)
        XCTAssertFalse(resolve(Self.math).filter.everyQuantityAsDigits)

        FilterAutoSettings.setMathFilter(.filter(.custom(Self.calculus.id)), in: defaults)
        XCTAssertEqual(resolve(Self.math).filter.customName, "Calculus")
        CustomCleanupFilterStore.delete(id: Self.calculus.id, in: defaults)
        XCTAssertEqual(resolve(Self.math).reason, .fallback, "A deleted math filter never guesses another")

        FilterAutoSettings.setMathFilter(.starter, in: defaults)
        FilterAutoSettings.setEverydayWords(FilterAutoSettings.parseList("carpool, seats"), in: defaults)
        XCTAssertEqual(resolve("The carpool needs seven times three equals twenty one seats.").reason, .fallback)
    }

    /// A queued dictation keeps the subject settings captured with it, and a
    /// queue written before this feature decodes without them.
    func testCapturedChoicesSurviveEncodingAndOlderCapturesHaveNone() throws {
        FilterAutoSettings.setEnabled(true, in: defaults)
        let config = try XCTUnwrap(FilterAutoSettings.currentConfig(in: defaults))
        XCTAssertNotNil(config.subject)
        let decoded = try JSONDecoder().decode(FilterAutoConfig.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(decoded, config)

        FilterAutoSettings.setRecognizesMath(false, in: defaults)
        XCTAssertEqual(FilterAutoSelector.resolve(decoded, text: Self.math).filter.customName, "Math & science",
                       "The captured settings, not today's, decide")

        var older = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
        older.removeValue(forKey: "subject")
        let legacy = try JSONDecoder().decode(FilterAutoConfig.self, from: JSONSerialization.data(withJSONObject: older))
        XCTAssertNil(legacy.subject)
        XCTAssertEqual(FilterAutoSelector.resolve(legacy, text: Self.math).reason, .fallback)
    }

    func testTheReasonIsKeptInHistoryForm() throws {
        let reason = FilterChoiceReason.subject(["equals", "squared", "plus or minus", "factor"])
        let data = try JSONEncoder().encode(reason)
        XCTAssertEqual(try JSONDecoder().decode(FilterChoiceReason.self, from: data), reason)
        XCTAssertTrue(reason.isAutomatic)
        XCTAssertEqual(reason.label, "Auto: sounds like math: equals, squared, plus or minus")
    }
}

/// The math digits choice: zero to nine become digits too when Auto heard math.
final class MathDigitsTests: XCTestCase {
    func testEveryQuantityWritesSmallNumbersAsDigits() {
        XCTAssertEqual(
            HomeworkNumberFormatter.format("x squared plus three x minus ten equals zero", everyQuantity: true),
            "x squared plus 3 x minus 10 equals 0"
        )
        XCTAssertEqual(HomeworkNumberFormatter.format("Solve for x when x equals one.", everyQuantity: true), "Solve for x when x equals 1.")
        XCTAssertEqual(HomeworkNumberFormatter.format("Two moles of hydrogen react with one mole of oxygen.", everyQuantity: true),
                       "2 moles of hydrogen react with 1 mole of oxygen.")
    }

    /// Review finding: "oh" and spelled-out codes are not quantities.
    func testOhAndDigitRunsStayWords() {
        XCTAssertEqual(HomeworkNumberFormatter.format("Oh, the derivative equals three.", everyQuantity: true),
                       "Oh, the derivative equals 3.")
        XCTAssertEqual(HomeworkNumberFormatter.format("The access code is four seven two one.", everyQuantity: true),
                       "The access code is four seven two one.")
    }

    func testALoneOneThatIsNotAValueStaysAWord() {
        XCTAssertEqual(HomeworkNumberFormatter.format("Pick the one with the larger slope.", everyQuantity: true),
                       "Pick the one with the larger slope.")
        XCTAssertEqual(HomeworkNumberFormatter.format("This one is steeper.", everyQuantity: true), "This one is steeper.")
    }

    func testHomeworkOnItsOwnStillKeepsZeroToNineAsWords() {
        XCTAssertEqual(HomeworkNumberFormatter.format("x squared plus three x minus ten equals zero"),
                       "x squared plus three x minus 10 equals zero")
    }

    /// After a successful cleanup, the digits step runs with the math filter
    /// Auto chose and the guard still checks it against what was said.
    func testThePipelineFinishesAutoMathWithEveryQuantityAsDigits() async throws {
        let suite = "MathDigitsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        FilterAutoSettings.setEnabled(true, in: defaults)
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { true },
            providerResolver: { EchoProvider() },
            vocabularyProvider: { [] },
            appRuleProvider: { _ in nil },
            bedrockBudgetProvider: { nil },
            filterProvider: { CustomCleanupFilterStore.currentSnapshot(in: defaults) },
            autoConfigProvider: { FilterAutoSettings.currentConfig(in: defaults) },
            failureRecorder: { _ in }
        )
        let math = await pipeline.finalize("x squared plus three x minus ten equals zero")
        XCTAssertEqual(math.text, "x squared plus 3 x minus 10 equals 0")
        XCTAssertEqual(math.selectedFilter?.customName, "Math & science")

        let everyday = await pipeline.finalize("I need three eggs and a sandwich for lunch.")
        XCTAssertEqual(everyday.text, "I need three eggs and a sandwich for lunch.")
        XCTAssertEqual(everyday.filterReason, .fallback)

        // Review finding: with Everyday or Technical as the math filter, the
        // digits choice still applies, and plain Everyday is unchanged.
        for mode in [CleanupMode.everyday, .technical] {
            FilterAutoSettings.setMathFilter(.filter(.builtIn(mode)), in: defaults)
            let routed = await pipeline.finalize("x squared plus three x minus ten equals zero")
            XCTAssertEqual(routed.selectedFilter?.mode, mode)
            XCTAssertEqual(routed.text, "x squared plus 3 x minus 10 equals 0", "\(mode)")
        }
        CustomCleanupFilterStore.select(.builtIn(.everyday), in: defaults)
        let plain = await pipeline.finalize("x squared plus three x minus ten equals zero")
        XCTAssertEqual(plain.filterReason, .manual)
        XCTAssertEqual(plain.text, "x squared plus three x minus ten equals zero")
    }
}

private final class EchoProvider: TranscriptCleanupProviding {
    let providerID: CleanupProviderID = .ollama

    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        CleanupProviderResult(text: transcript, inputTokens: 1, outputTokens: 1, modelID: "echo")
    }
}

/// The held-out sentences spoken by macOS voices and recognized by the real
/// Parakeet v3 model through WorkFlow's own engine, then sent through the
/// production queue, Auto and History. It needs the cached model, or
/// `WF_ALLOW_MODEL_DOWNLOAD=1` to download it, and the voices, so it skips
/// elsewhere. Set `WF_SUBJECT_OUT` to also write what
/// Parakeet heard as `recognized-parakeet-v3.tsv`, the fixture above.
/// `recognized-whisper-tiny-en.tsv` came from the same clips through
/// whisper-cli with the repository's ggml-tiny.en.bin on one thread.
@MainActor
final class SubjectSignalsRecognizedSpeechTests: XCTestCase {
    private var directory: URL!
    private var queueFiles: [URL] = []
    private var suiteKeys: [String: Any?] = [:]
    private static let keys = [
        CustomCleanupFilterStore.modeKey, CustomCleanupFilterStore.selectedIDKey, CustomCleanupFilterStore.dataKey,
        FilterAutoSettings.enabledKey, FilterAutoSettings.fallbackKey, FilterAutoSettings.recognizesMathKey,
        FilterAutoSettings.mathMarginKey, FilterAutoSettings.mathFilterKey, FilterAutoSettings.mathDigitsKey,
        FilterAutoSettings.subjectWordsKey, FilterAutoSettings.everydayWordsKey,
    ]

    override func setUpWithError() throws {
        let modelDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models/parakeet-tdt-0.6b-v3")
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: modelDirectory.path) || ProcessInfo.processInfo.environment["WF_ALLOW_MODEL_DOWNLOAD"] == "1",
            "The cached Parakeet v3 model is required, or WF_ALLOW_MODEL_DOWNLOAD=1 to download it"
        )
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-subject-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for key in Self.keys {
            suiteKeys[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    override func tearDown() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        // The queue keeps its own copy of each clip; only this run's are removed.
        for file in queueFiles { try? FileManager.default.removeItem(at: file) }
        for (key, value) in suiteKeys {
            if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        super.tearDown()
    }

    private func speak(_ sentence: SubjectFixtures.Sentence) throws -> URL {
        let aiff = directory.appendingPathComponent("\(sentence.id).aiff")
        let wav = directory.appendingPathComponent("\(sentence.id).wav")
        for (tool, arguments) in [
            ("/usr/bin/say", ["-v", sentence.voice, "-o", aiff.path, sentence.text]),
            ("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff.path, wav.path]),
        ] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            try XCTSkipUnless(process.terminationStatus == 0, "\(tool) could not make \(sentence.id) with \(sentence.voice)")
        }
        return wav
    }

    func testParakeetHeldOutThroughQueueAutoAndHistory() async throws {
        let heldOut = try SubjectFixtures.sentences().filter { $0.set == "heldout" }
        let prefs = AppPreferences.shared
        let originalVersion = prefs.fluidAudioModelVersion
        let originalLanguage = prefs.whisperLanguage
        defer {
            prefs.fluidAudioModelVersion = originalVersion
            prefs.whisperLanguage = originalLanguage
        }
        prefs.fluidAudioModelVersion = "v3"
        prefs.whisperLanguage = "en"
        FilterAutoSettings.setEnabled(true)
        FilterAutoSettings.setFallback(.builtIn(.everyday))

        let engine = HeardEngine(FluidAudioEngine())
        try await engine.initialize()
        let store = try RecordingStore(
            database: DatabaseQueue(), recordingsDirectory: directory, cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { true }, providerResolver: { EchoProvider() }, vocabularyProvider: { [] },
            appRuleProvider: { _ in nil }, bedrockBudgetProvider: { nil }, failureRecorder: { _ in }
        )
        let queue = TranscriptionQueue(
            transcriptionService: TranscriptionService(engine: engine), recordingStore: store, cleanupPipeline: pipeline
        )

        var heard: [(id: String, text: String)] = []
        var routed: [String: [String]] = [:]
        var labels: [String: String] = [:]
        for sentence in heldOut {
            let earlier = Set(try await store.fetchRecordings(limit: 100, offset: 0).map(\.id))
            let heardBefore = engine.heard.count
            await queue.addFileToQueue(url: try speak(sentence), cleanupRequested: true)
            var row: Recording?
            for _ in 0..<3_000 {
                let fresh = try await store.fetchRecordings(limit: 100, offset: 0).filter { !earlier.contains($0.id) }
                if let only = fresh.first, fresh.count == 1, !only.isPending, !queue.isProcessing { row = only; break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let done = try XCTUnwrap(row, "\(sentence.id) never finished")
            queueFiles.append(done.url)
            XCTAssertEqual(done.status, .completed, "\(sentence.id) did not complete")
            XCTAssertEqual(engine.heard.count, heardBefore + 1, "\(sentence.id) was recognized exactly once")
            guard done.status == .completed, engine.heard.count == heardBefore + 1, let recognized = engine.heard.last else { continue }
            heard.append((sentence.id, recognized.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")))
            if case .subject? = done.cleanupFilterReason { routed[sentence.label, default: []].append(sentence.id) }
            labels[sentence.id] = HistoryRow(
                recording: done, searchQuery: "", isPlaying: false, onPlay: {}, onCopy: {}, onDelete: {}, onRegenerate: {}
            ).filterChoiceLabel
        }

        if let out = ProcessInfo.processInfo.environment["WF_SUBJECT_OUT"], !out.isEmpty {
            let tsv = (["id\ttext"] + heard.map { "\($0.id)\t\($0.text)" }).joined(separator: "\n") + "\n"
            try tsv.write(to: URL(fileURLWithPath: out).appendingPathComponent("recognized-parakeet-v3.tsv"), atomically: true, encoding: .utf8)
            let report = heldOut.map { "\($0.id)\t\($0.label)\t\(labels[$0.id] ?? "-")" }.joined(separator: "\n") + "\n"
            try report.write(to: URL(fileURLWithPath: out).appendingPathComponent("history-labels-parakeet-v3.tsv"), atomically: true, encoding: .utf8)
        }
        print("Parakeet v3 held-out: math routed \(routed["math"]?.count ?? 0)/22 \(routed["math"] ?? []), everyday switched \(routed["everyday"] ?? []), ambiguous sent \((routed["ambiguous-math"] ?? []) + (routed["ambiguous-everyday"] ?? []))")
        XCTAssertGreaterThanOrEqual(routed["math"]?.count ?? 0, 18)
        XCTAssertEqual(routed["everyday"] ?? [], [])
        XCTAssertEqual(labels["m01"]?.hasPrefix("Math & science · Auto: sounds like math: "), true, labels["m01"] ?? "nil")
    }
}

/// The real engine, keeping what it heard before cleanup changes it.
private final class HeardEngine: TranscriptionEngine {
    private let engine: TranscriptionEngine
    private(set) var heard: [String] = []

    init(_ engine: TranscriptionEngine) { self.engine = engine }

    var isModelLoaded: Bool { engine.isModelLoaded }
    var engineName: String { engine.engineName }
    func initialize() async throws { try await engine.initialize() }
    func cancelTranscription() { engine.cancelTranscription() }
    func getSupportedLanguages() -> [String] { engine.getSupportedLanguages() }
    func transcribeAudio(url: URL, settings: OpenSuperWhisper.Settings) async throws -> String {
        let text = try await engine.transcribeAudio(url: url, settings: settings)
        heard.append(text)
        return text
    }
}

/// For tests of code that reads the app's own preferences, which the test
/// host keeps under a per-run identity: Auto's keys start empty and every
/// one is put back afterwards.
@MainActor
class AutoPreferencesTestCase: XCTestCase {
    private var saved: [String: Any?] = [:]
    private static let keys = [
        CustomCleanupFilterStore.modeKey, CustomCleanupFilterStore.selectedIDKey, CustomCleanupFilterStore.dataKey,
        FilterAutoSettings.enabledKey, FilterAutoSettings.fallbackKey, FilterAutoSettings.recognizesMathKey,
        FilterAutoSettings.mathMarginKey, FilterAutoSettings.mathFilterKey, FilterAutoSettings.mathDigitsKey,
        FilterAutoSettings.subjectWordsKey, FilterAutoSettings.everydayWordsKey,
    ]

    override func setUp() {
        super.setUp()
        for key in Self.keys {
            saved[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    override func tearDown() {
        for (key, value) in saved {
            if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        super.tearDown()
    }
}

/// The settings controls as the Cleanup pane wires them: each binding and
/// word field saves a preference that the next dictation's Auto uses.
final class SubjectSettingsBindingTests: AutoPreferencesTestCase {
    private func next(_ text: String) -> FilterChoice { FilterAutoSettings.currentPlan().resolve(text: text) }

    func testEachControlReachesTheNextDictation() {
        let prefs = WritingFilterPreferences()
        prefs.autoBinding.wrappedValue = true
        XCTAssertTrue(prefs.recognizesMathBinding.wrappedValue)

        let borderline = "The slope between the points one comma two and five comma ten is two."
        XCTAssertEqual(next(borderline).reason, .fallback)
        prefs.sensitivityBinding.wrappedValue = .eager
        XCTAssertEqual(FilterAutoSettings.sensitivity(), .eager)
        guard case .subject = next(borderline).reason else { return XCTFail("Eager switches the borderline sentence") }

        let math = "x squared plus three x minus ten equals zero"
        prefs.mathFilterBinding.wrappedValue = .filter(.builtIn(.technical))
        XCTAssertEqual(next(math).filter.mode, .technical)
        prefs.mathDigitsBinding.wrappedValue = false
        XCTAssertFalse(next(math).filter.everyQuantityAsDigits)

        prefs.sensitivityBinding.wrappedValue = .balanced
        // What each word field saves as it is typed in.
        let water = "Write the H2O formula on the board."
        XCTAssertEqual(next(water).reason, .fallback)
        FilterAutoSettings.setSubjectWords(FilterAutoSettings.parseList("stoichiometry, H2O, molarity"))
        XCTAssertEqual(FilterAutoSettings.subjectWords(), ["stoichiometry", "H2O", "molarity"])
        guard case .subject = next(water).reason else { return XCTFail("An added subject word starts a switch") }

        let carpool = "The carpool needs seven times three equals twenty one seats."
        FilterAutoSettings.setEverydayWords(FilterAutoSettings.parseList(""))
        guard case .subject = next(carpool).reason else { return XCTFail("Math wins without the everyday word") }
        FilterAutoSettings.setEverydayWords(FilterAutoSettings.parseList("carpool"))
        XCTAssertEqual(next(carpool).reason, .fallback, "An added everyday word stops a switch")

        prefs.recognizesMathBinding.wrappedValue = false
        XCTAssertEqual(next(math).reason, .fallback)
    }
}

/// Review finding: History's Regenerate writes the same quantities as the
/// dictation did, and only Regenerate With, a filter picked by hand, drops
/// the math digits choice.
final class SubjectRegenerationTests: AutoPreferencesTestCase {
    func testRegenerateKeepsTheMathDigitsChoiceAndRegenerateWithDropsIt() async throws {
        FilterAutoSettings.setEnabled(true)
        let spoken = "x squared plus three x minus ten equals zero"
        let store = try RecordingStore(
            database: DatabaseQueue(), recordingsDirectory: FileManager.default.temporaryDirectory,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { true }, providerResolver: { EchoProvider() }, vocabularyProvider: { [] },
            appRuleProvider: { _ in nil }, bedrockBudgetProvider: { nil }, failureRecorder: { _ in }
        )
        let queue = TranscriptionQueue(
            transcriptionService: TranscriptionService(engine: FixedTextEngine(spoken)), recordingStore: store, cleanupPipeline: pipeline
        )
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent("subject-regenerate-\(UUID()).wav")
        try FileManager.default.copyItem(
            at: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("jfk.wav"),
            to: audio
        )
        defer { try? FileManager.default.removeItem(at: audio) }

        func settled() async throws -> Recording {
            for _ in 0..<1_000 {
                if let row = try await store.fetchRecordings(limit: 1, offset: 0).first,
                   row.status == .completed, !row.isRegeneration, !queue.isProcessing { return row }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            throw XCTSkip("The queue did not finish")
        }

        await queue.addFileToQueue(url: audio, cleanupRequested: true)
        let first = try await settled()
        defer { try? FileManager.default.removeItem(at: first.url) }
        XCTAssertEqual(first.transcription, "x squared plus 3 x minus 10 equals 0")
        XCTAssertTrue(first.cleanupFilterEveryQuantityAsDigits)

        await queue.requeueRecording(first)
        let again = try await settled()
        XCTAssertEqual(again.transcription, "x squared plus 3 x minus 10 equals 0", "Regenerate writes the same quantities")
        guard case .subject = again.cleanupFilterReason else { return XCTFail("\(String(describing: again.cleanupFilterReason))") }

        await queue.requeueRecording(again, with: .builtIn(.homework))
        let picked = try await settled()
        XCTAssertEqual(picked.cleanupFilterReason, .manual)
        XCTAssertFalse(picked.cleanupFilterEveryQuantityAsDigits)
        XCTAssertEqual(picked.transcription, "x squared plus three x minus 10 equals zero", "Homework on its own keeps zero to nine as words")
    }
}

private final class FixedTextEngine: TranscriptionEngine {
    let isModelLoaded = true
    let engineName = "Fixed text"
    private let text: String

    init(_ text: String) { self.text = text }

    func initialize() async throws {}
    func getSupportedLanguages() -> [String] { ["en"] }
    func cancelTranscription() {}
    func transcribeAudio(url: URL, settings: OpenSuperWhisper.Settings) async throws -> String { text }
}

/// The new Cleanup settings rows and a History row, rendered offscreen with
/// Auto on. Preferences live in a private suite; nothing is shown.
@MainActor
final class SubjectSettingsRenderTests: XCTestCase {
    private var suite: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "SubjectSettingsRenderTests-\(UUID().uuidString)"
        suite = UserDefaults(suiteName: suiteName)
        suite.set(true, forKey: FilterAutoSettings.enabledKey)
        CustomCleanupFilterStore.save([CustomCleanupFilterStore.mathStarter], to: suite)
    }

    override func tearDown() {
        suite.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func render<V: View>(_ view: V, width: CGFloat, scheme: ColorScheme, name: String) throws -> NSSize {
        let content = view
            .padding(16)
            .frame(width: width)
            .background(ThemePalette.windowBackground(scheme))
            .environment(\.colorScheme, scheme)
            .defaultAppStorage(suite)
        let host = NSHostingView(rootView: content)
        let fitting = host.fittingSize
        let bitmap = try ShareReadyRenders.render(AnyView(content), size: CGSize(width: width, height: fitting.height), scheme: scheme)
        ShareReadyRenders.save(bitmap, name: name, in: self)
        return fitting
    }

    /// The group's own ideal width, unconstrained, must fit the 600-point
    /// pane less its padding, so no row is squeezed or clipped there.
    func testRecognizeMathRowsFitTheSettingsWidth() throws {
        let group = AutoFilterSettingsGroup(writingFilter: WritingFilterPreferences()).defaultAppStorage(suite)
        let ideal = NSHostingView(rootView: group.fixedSize()).fittingSize
        XCTAssertGreaterThan(ideal.width, 300, "The rows were measured")
        XCTAssertLessThanOrEqual(ideal.width, 600 - 32, "Every row fits the pane at its ideal width")
        for scheme in [ColorScheme.light, .dark] {
            _ = try render(
                AutoFilterSettingsGroup(writingFilter: WritingFilterPreferences()), width: 600, scheme: scheme,
                name: "subject-auto-settings-\(scheme == .dark ? "dark" : "light")"
            )
        }
    }

    func testHistoryShowsWhyAutoUsedTheMathFilter() throws {
        let id = UUID()
        let row = Recording(
            id: id, timestamp: Date(), fileName: "\(id).wav", transcription: "x² + 3x − 10 = 0, so (x + 5)(x − 2) = 0.",
            duration: 4, status: .completed, progress: 1, sourceFileURL: nil, cleanupSource: .ollama, cleanupMode: .homework,
            cleanupFilterName: "Math & science", cleanupFilterReason: .subject(["equals", "squared", "plus or minus", "factor"])
        )
        let view = HistoryRow(recording: row, searchQuery: "", isPlaying: false, onPlay: {}, onCopy: {}, onDelete: {}, onRegenerate: {})
        XCTAssertEqual(view.filterChoiceLabel, "Math & science · Auto: sounds like math: equals, squared, plus or minus")
        for scheme in [ColorScheme.light, .dark] {
            _ = try render(view, width: 640, scheme: scheme, name: "subject-history-row-\(scheme == .dark ? "dark" : "light")")
        }
    }
}

/// The Math & science starter through a real provider adapter, the
/// OpenAI-compatible chat service WorkFlow uses for Ollama, with scripted
/// local replies: the starter's instructions reach the request, notation
/// the speaker said is kept, and an operator nobody said falls back to the
/// transcript. No real provider or key is used.
final class SubjectNotationTransportTests: XCTestCase {
    private var session: URLSession!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CleanupURLProtocol.self]
        session = URLSession(configuration: configuration)
        suiteName = "SubjectNotationTransportTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        FilterAutoSettings.setEnabled(true, in: defaults)
    }

    override func tearDown() {
        session.invalidateAndCancel()
        CleanupURLProtocol.handler = nil
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func finalize(_ spoken: String, reply: String) async -> (TranscriptCleanupOutcome, String) {
        var systemPrompt = ""
        CleanupURLProtocol.handler = { request in
            systemPrompt = try Self.systemMessage(request)
            let body = try JSONSerialization.data(withJSONObject: [
                "message": ["role": "assistant", "content": reply], "prompt_eval_count": 30, "eval_count": 5,
            ])
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        let provider = OpenAIChatCleanupService(
            providerID: .ollama, baseURL: "http://localhost:11434", modelID: "llama3.2:3b", apiKey: nil, timeout: 1, session: session
        )
        let defaults = defaults!
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { true },
            providerResolver: { provider },
            vocabularyProvider: { [] },
            appRuleProvider: { _ in nil },
            bedrockBudgetProvider: { nil },
            filterProvider: { CustomCleanupFilterStore.currentSnapshot(in: defaults) },
            autoConfigProvider: { FilterAutoSettings.currentConfig(in: defaults) },
            failureRecorder: { _ in }
        )
        let outcome = await pipeline.finalize(spoken)
        return (outcome, systemPrompt)
    }

    func testTheStarterReachesTheProviderAndSpokenNotationIsKept() async {
        let (outcome, prompt) = await finalize("x squared plus three x minus ten equals zero", reply: "x² + 3x − 10 = 0")
        XCTAssertTrue(prompt.contains("“three over four” becomes “3 / 4”"), "The starter's instructions are sent")
        XCTAssertEqual(outcome.source, .ollama)
        XCTAssertEqual(outcome.text, "x² + 3x − 10 = 0")
        XCTAssertEqual(outcome.selectedFilter?.customName, "Math & science")
    }

    /// Review finding: the starter's fraction form passes the guard when
    /// "over" was said.
    func testASpokenFractionInTheStartersFormIsKept() async {
        let (outcome, _) = await finalize("x equals three over four", reply: "x = 3 / 4")
        XCTAssertEqual(outcome.source, .ollama)
        XCTAssertEqual(outcome.text, "x = 3 / 4")
    }

    func testADivisionNobodySaidFallsBackToTheTranscript() async {
        let (outcome, _) = await finalize("x equals three plus four", reply: "x = 3 / 4")
        XCTAssertEqual(outcome.source, .rawFallback)
        XCTAssertNotEqual(outcome.text, "x = 3 / 4")
    }

    private static func systemMessage(_ request: URLRequest) throws -> String {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        return try XCTUnwrap(messages.first { $0["role"] as? String == "system" }?["content"] as? String)
    }
}
