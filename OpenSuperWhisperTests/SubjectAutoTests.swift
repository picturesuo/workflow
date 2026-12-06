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
        let signals = SubjectSignals()
        for file in ["recognized-parakeet-v3.tsv", "recognized-whisper-tiny-en.tsv"] {
            let heard = try SubjectFixtures.recognized(file)
            XCTAssertEqual(heard.count, 50, file)
            func routed(_ label: String) throws -> [String] {
                try heldOut.filter { $0.label == label }.compactMap { sentence in
                    signals.verdict(try XCTUnwrap(heard[sentence.id], sentence.id)) == .math ? sentence.id : nil
                }
            }
            XCTAssertGreaterThanOrEqual(try routed("math").count, 18, "\(file): math routed \(try routed("math"))")
            XCTAssertEqual(try routed("everyday"), [], "\(file): everyday switched")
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

    /// The person's own trigger phrases outrank the general subject check;
    /// math without two of them still reaches the math filter.
    func testTwoTriggerPhrasesOutrankTheSubjectCheck() {
        FilterAutoSettings.setEnabled(true, in: defaults)
        let phrases = resolve("the derivative and the integral of x squared equals two x")
        XCTAssertEqual(phrases.reason, .triggers(["derivative", "integral"]))
        XCTAssertEqual(phrases.filter.customName, "Calculus")

        let subject = resolve("the derivative of x squared equals two x")
        XCTAssertEqual(subject.filter.customName, "Math & science")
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
                       "2 moles of hydrogen react with one mole of oxygen.")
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
/// production queue, Auto and History. It needs the cached model and the
/// voices, so it skips elsewhere. Set `WF_SUBJECT_OUT` to also write what
/// Parakeet heard as `recognized-parakeet-v3.tsv`, the fixture above.
/// `recognized-whisper-tiny-en.tsv` came from the same clips through
/// whisper-cli with the repository's ggml-tiny.en.bin on one thread.
@MainActor
final class SubjectSignalsRecognizedSpeechTests: XCTestCase {
    private var directory: URL!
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
        try XCTSkipUnless(FileManager.default.fileExists(atPath: modelDirectory.path), "The cached Parakeet v3 model is required")
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-subject-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for key in Self.keys {
            suiteKeys[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    override func tearDown() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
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
            let before = try await store.fetchRecordings(limit: 100, offset: 0).count
            await queue.addFileToQueue(url: try speak(sentence), cleanupRequested: true)
            var row: Recording?
            for _ in 0..<3_000 {
                let rows = try await store.fetchRecordings(limit: 100, offset: 0)
                if rows.count > before, let newest = rows.first, !newest.isPending, !queue.isProcessing { row = newest; break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let done = try XCTUnwrap(row, sentence.id)
            let recognized = engine.heard.last ?? ""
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

    func testRecognizeMathRowsFitTheSettingsWidth() throws {
        for scheme in [ColorScheme.light, .dark] {
            let size = try render(
                AutoFilterSettingsGroup(writingFilter: WritingFilterPreferences()), width: 600, scheme: scheme,
                name: "subject-auto-settings-\(scheme == .dark ? "dark" : "light")"
            )
            XCTAssertLessThanOrEqual(size.width, 600, "No row pushes the group wider than the pane")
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
