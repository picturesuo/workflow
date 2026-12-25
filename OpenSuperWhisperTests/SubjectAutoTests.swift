import AVFoundation
import AppKit
import FluidAudio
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
        // Place value is a count, not a decade such as "the nineteen hundreds".
        XCTAssertEqual(HomeworkNumberFormatter.format("Use three hundreds, four tens and two ones.", everyQuantity: true),
                       "Use 3 hundreds, 4 tens and 2 ones.")
        XCTAssertEqual(HomeworkNumberFormatter.format("Count from zero to one hundred.", everyQuantity: true), "Count from 0 to 100.")
        XCTAssertEqual(HomeworkNumberFormatter.format("Two moles of hydrogen react with one mole of oxygen.", everyQuantity: true),
                       "2 moles of hydrogen react with 1 mole of oxygen.")
    }

    /// Review finding: "oh" and spelled-out codes are not quantities.
    func testOhAndDigitRunsStayWords() {
        XCTAssertEqual(HomeworkNumberFormatter.format("Oh, the derivative equals three.", everyQuantity: true),
                       "Oh, the derivative equals 3.")
        XCTAssertEqual(HomeworkNumberFormatter.format("The access code is four seven two one.", everyQuantity: true),
                       "The access code is four seven two one.")
        XCTAssertEqual(HomeworkNumberFormatter.format("Use code four, seven, two, one.", everyQuantity: true),
                       "Use code four, seven, two, one.")
        XCTAssertEqual(HomeworkNumberFormatter.format("Use the one, then solve for x.", everyQuantity: true),
                       "Use the one, then solve for x.")
        XCTAssertEqual(HomeworkNumberFormatter.format("Add one mole, then x equals three.", everyQuantity: true),
                       "Add 1 mole, then x equals 3.")
        XCTAssertEqual(HomeworkNumberFormatter.format("Plot the point (two, three) and the point (one, four).", everyQuantity: true),
                       "Plot the point (2, 3) and the point (1, 4).")
        XCTAssertEqual(HomeworkNumberFormatter.format("Plot the point (two, one, three).", everyQuantity: true),
                       "Plot the point (2, 1, 3).")
        XCTAssertEqual(HomeworkNumberFormatter.format("Then use code (four, seven, two, one).", everyQuantity: true),
                       "Then use code (four, seven, two, one).")
        XCTAssertEqual(HomeworkNumberFormatter.format("The code is (four, seven, two, one).", everyQuantity: true),
                       "The code is (four, seven, two, one).")
        XCTAssertEqual(
            HomeworkNumberFormatter.format("The access code you should enter is (four, seven, two, one).", everyQuantity: true),
            "The access code you should enter is (four, seven, two, one)."
        )
        XCTAssertEqual(HomeworkNumberFormatter.format("The result is a number. Plot (two, one, three).", everyQuantity: true),
                       "The result is a number. Plot (2, 1, 3).")
        XCTAssertEqual(HomeworkNumberFormatter.format("Plot point number two at (four, one, three).", everyQuantity: true),
                       "Plot point number 2 at (4, 1, 3).")
        XCTAssertEqual(
            HomeworkNumberFormatter.format("Use the code at the end of the page: (four, seven, two, one).", everyQuantity: true),
            "Use the code at the end of the page: (four, seven, two, one)."
        )
        XCTAssertEqual(HomeworkNumberFormatter.format("The graph number is (four, seven, two, one).", everyQuantity: true),
                       "The graph number is (four, seven, two, one).")
        XCTAssertEqual(HomeworkNumberFormatter.format("The point number is (four, seven, two, one).", everyQuantity: true),
                       "The point number is (four, seven, two, one).")
        XCTAssertEqual(
            HomeworkNumberFormatter.format("The two students solved the equation. One, however, got x squared equals four.", everyQuantity: true),
            "The 2 students solved the equation. One, however, got x squared equals 4."
        )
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
    private(set) var requests = 0

    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        requests += 1
        return CleanupProviderResult(text: transcript, inputTokens: 1, outputTokens: 1, modelID: "echo")
    }
}

/// The held-out sentences spoken by macOS voices and recognized by the real
/// Parakeet v3 model through WorkFlow's own engine, then sent through the
/// production queue, Auto and History. It needs the cached model, or
/// `WF_ALLOW_MODEL_DOWNLOAD=1` to download it, and the voices; without
/// them it skips, unless one of those two variables asked for the run, when
/// it fails. Set `WF_SUBJECT_OUT` to also write what Parakeet heard in the
/// shape of `recognized-parakeet-v3.tsv`, the fixture above. That fixture
/// holds the recognize-first texts of the same 50 clips, voices and spoken
/// sentences from the Parakeet v3 baseline in
/// `Scripts/dictation-benchmark/numbers-vs-math/baseline-parakeet-v3.jsonl`.
/// `recognized-whisper-tiny-en.tsv` came from the same clips through
/// whisper-cli with whisper.cpp's ggml-tiny.en.bin on one thread.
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
        let environment = ProcessInfo.processInfo.environment
        let mayDownload = environment["WF_ALLOW_MODEL_DOWNLOAD"] == "1"
        // Asking for the fixture or a download makes a missing prerequisite
        // a failure; an ordinary run without them skips.
        let requested = mayDownload || !(environment["WF_SUBJECT_OUT"] ?? "").isEmpty
        var gaps: [String] = []
        if !mayDownload && !AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: .v3), version: .v3) {
            gaps.append("the complete cached Parakeet v3 model, or WF_ALLOW_MODEL_DOWNLOAD=1")
        }
        let missing = Set(try SubjectFixtures.sentences().filter { $0.set == "heldout" }.map(\.voice)).subtracting(try Self.installedVoices())
        if !missing.isEmpty { gaps.append("the voices \(missing.sorted())") }
        if !gaps.isEmpty {
            let message = "This Mac lacks \(gaps.joined(separator: " and "))"
            if requested { throw HarnessFailure(description: message) }
            throw XCTSkip(message)
        }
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

    private struct HarnessFailure: Error, CustomStringConvertible {
        let description: String
    }

    /// The voice names `say -v ?` lists before each locale.
    private static func installedVoices() throws -> Set<String> {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        process.arguments = ["-v", "?"]
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, !data.isEmpty else {
            throw HarnessFailure(description: "say -v ? could not list this Mac's voices (status \(process.terminationStatus))")
        }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        // "Eddy (English (US)) en_US    # Hello" also answers to plain "Eddy".
        return Set(lines.flatMap { line -> [String] in
            guard let locale = line.range(of: #"\s+[a-z]{2,3}_[A-Z0-9]{2,3}\s+#"#, options: .regularExpression) else { return [] }
            let name = String(line[..<locale.lowerBound])
            return [name, String(name.prefix { $0 != "(" }).trimmingCharacters(in: .whitespaces)]
        })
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
            // Every voice passed the preflight, so a failure here is a real one.
            guard process.terminationStatus == 0 else {
                throw HarnessFailure(description: "\(tool) could not make \(sentence.id) with \(sentence.voice)")
            }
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
            XCTAssertFalse(recognized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(sentence.id) was heard as nothing")
            XCTAssertFalse(done.transcription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(sentence.id) saved no text")
            guard !recognized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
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

/// The Auto page’s settings: each binding and
/// word field saves a preference that the next dictation's Auto uses.
final class SubjectSettingsBindingTests: AutoPreferencesTestCase {
    private func next(_ text: String) -> FilterChoice { FilterAutoSettings.currentPlan().resolve(text: text) }

    private func pane() -> OffscreenHost<some View> {
        OffscreenHost(
            AutoFilterPage(writingFilter: WritingFilterPreferences(), onOpen: { _ in }),
            size: CGSize(width: 600, height: 1_400)
        )
    }
    private static let inset: CGFloat = WFSpace.xl

    private func settle(_ host: OffscreenHost<some View>) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        host.host.layoutSubtreeIfNeeded()
    }

    private func field(_ title: String, in host: OffscreenHost<some View>) throws -> NSTextField {
        try XCTUnwrap(
            host.allViews().compactMap { $0 as? NSTextField }
                .first { $0.isEditable && ($0.placeholderString == title || $0.accessibilityLabel() == title) },
            "The \(title) field"
        )
    }

    /// Types into the field the way the keyboard does, through its editor.
    private func enter(_ text: String, into field: NSTextField, in host: OffscreenHost<some View>) {
        host.window.makeFirstResponder(field)
        if let editor = field.currentEditor() as? NSTextView {
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
        } else {
            field.stringValue = text
            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        }
        settle(host)
    }

    private func mathPicker(in host: OffscreenHost<some View>) throws -> NSPopUpButton {
        try XCTUnwrap(host.popUps.first { $0.itemTitles.contains("Math & science (starter)") }, "The math filter picker")
    }

    private func pick(_ title: String, in popUp: NSPopUpButton, host: OffscreenHost<some View>) throws {
        let menu = try XCTUnwrap(popUp.menu)
        menu.performActionForItem(at: try XCTUnwrap(menu.items.firstIndex { $0.title == title }, "\(title) is offered"))
        settle(host)
    }

    /// Every AppKit control of the rows sits inside the pane's inset.
    private func assertControlsFit(_ host: OffscreenHost<some View>, _ state: String) {
        let controls: [NSView] = host.popUps + host.segmentedControls
            + host.allViews().compactMap { $0 as? NSTextField }.filter(\.isEditable)
        XCTAssertGreaterThanOrEqual(controls.count, 5, "The rows' pickers and fields were found (\(state))")
        for control in controls {
            let frame = host.frameInHost(control)
            XCTAssertGreaterThanOrEqual(frame.minX, Self.inset - 0.5, "\(type(of: control)) starts inside the pane (\(state))")
            XCTAssertLessThanOrEqual(frame.maxX, 600 - Self.inset + 0.5, "\(type(of: control)) ends inside the pane (\(state))")
            XCTAssertGreaterThan(frame.width, 0)
        }
        // Bug fix: a menu narrower than its frame's maximum width was centered
        // in it and ended short of the switches.
        func trailingEdge(_ view: NSView) -> CGFloat {
            view.convert(view.alignmentRect(forFrame: view.bounds), to: host.host).maxX
        }
        let switches = host.allViews().filter { $0 is NSSwitch }
        for menu in host.popUps {
            let above = switches.filter { host.frameInHost($0).maxY <= host.frameInHost(menu).minY }
                .max { host.frameInHost($0).maxY < host.frameInHost($1).maxY }
            XCTAssertEqual(trailingEdge(menu), above.map(trailingEdge) ?? 0, accuracy: 1,
                           "\(menu.titleOfSelectedItem ?? "") lines up with the switch above it (\(state))")
        }
    }

    /// Paste in Learn teaches the viewed filter without changing the one used for dictation.
    func testPasteInLearnTargetsTheViewedFilterOnlyForThatVisit() throws {
        CustomCleanupFilterStore.select(.builtIn(.technical))
        let window = try MainWindowHost(recordings: [], size: CGSize(width: 1_100, height: 820),
                                        scheme: .light, appStorage: .standard)
        defer { window.close() }
        func press(_ title: String) throws {
            try AccessibilityTree.withSwiftUITree {
                let button = try XCTUnwrap(HostedAction.first(in: window.host) {
                    HostedAction.spokenText(of: $0) == title
                }, title)
                XCTAssertTrue(button.press(), title)
            }
            window.settle()
        }
        func teachingTarget() throws -> String {
            let picker = try XCTUnwrap(window.popUps.first { $0.accessibilityLabel() == "Filter to teach" })
            return try XCTUnwrap(picker.titleOfSelectedItem)
        }

        try press("Writing")
        try press("Teach from file")
        try press("Paste in Learn")
        XCTAssertEqual(try teachingTarget(), "Writing")
        try press("All filters")
        try press("Learn")
        XCTAssertEqual(try teachingTarget(), "Technical")
        XCTAssertEqual(CustomCleanupFilterStore.currentSelection(), .builtIn(.technical))
    }

    /// The simplified overview must navigate without silently changing the filter.
    func testOverviewRoutesAndAutoFallbackWorkBeforeOpeningSettings() throws {
        CustomCleanupFilterStore.select(.builtIn(.technical))
        var opened: [MainWindowPage] = []
        let overview = OffscreenHost(
            FiltersOverviewPage(writingFilter: WritingFilterPreferences(), onOpen: { opened.append($0) }),
            size: CGSize(width: 780, height: 760)
        )
        func press(_ name: String, in host: OffscreenHost<some View>) {
            let pressed = AccessibilityTree.withSwiftUITree {
                HostedAction.first(in: host.host) { HostedAction.spokenText(of: $0) == name }?.press()
            }
            XCTAssertEqual(pressed, true, name)
            settle(host)
        }
        press("New filter", in: overview)
        press("Writing filter", in: overview)
        press("Auto settings", in: overview)
        XCTAssertEqual(opened, [.newFilter, .filter(.builtIn(.writing)), .auto])
        XCTAssertEqual(CustomCleanupFilterStore.currentSelection(), .builtIn(.technical))
        XCTAssertFalse(FilterAutoSettings.isEnabled())
        press("Use Auto", in: overview)
        XCTAssertTrue(FilterAutoSettings.isEnabled())
        let host = pane()
        let fallback = try XCTUnwrap(host.popUps.first)
        try pick("Homework", in: fallback, host: host)
        XCTAssertEqual(next("Please call me on Friday.").filter.mode, .homework)
        press("Choose a filter automatically", in: host)
        XCTAssertFalse(fallback.isEnabled)
        XCTAssertEqual(next("Please call me on Friday.").reason, .manual)
        XCTAssertEqual(FilterAutoSettings.fallback(), .builtIn(.homework))
        host.window.close()
        overview.window.close()
    }

    func testEachControlReachesTheNextDictation() throws {
        let prefs = WritingFilterPreferences()
        prefs.autoBinding.wrappedValue = true
        XCTAssertTrue(prefs.recognizesMathBinding.wrappedValue)
        let host = pane()
        XCTAssertTrue(host.segmentedControls.isEmpty, "Math settings start folded on Auto")
        let opened = AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: host.host) { HostedAction.spokenText(of: $0) == "Math settings" }?.press()
        }
        XCTAssertEqual(opened, true)
        settle(host)
        assertControlsFit(host, "normal")

        let borderline = "The slope between the points one comma two and five comma ten is two."
        XCTAssertEqual(next(borderline).reason, .fallback)
        let sensitivity = try XCTUnwrap(host.segmentedControls.first, "How sure before switching")
        sensitivity.selectedSegment = try XCTUnwrap((0..<sensitivity.segmentCount).first { sensitivity.label(forSegment: $0) == "Eager" })
        sensitivity.sendAction(sensitivity.action, to: sensitivity.target)
        settle(host)
        XCTAssertEqual(FilterAutoSettings.sensitivity(), .eager)
        guard case .subject = next(borderline).reason else { return XCTFail("Eager switches the borderline sentence") }

        let math = "x squared plus three x minus ten equals zero"
        try pick(CleanupMode.technical.displayName, in: try mathPicker(in: host), host: host)
        XCTAssertEqual(next(math).filter.mode, .technical)
        prefs.mathDigitsBinding.wrappedValue = false
        XCTAssertFalse(next(math).filter.everyQuantityAsDigits)

        sensitivity.selectedSegment = try XCTUnwrap((0..<sensitivity.segmentCount).first { sensitivity.label(forSegment: $0) == "Balanced" })
        sensitivity.sendAction(sensitivity.action, to: sensitivity.target)
        settle(host)
        let water = "Write the H2O formula on the board."
        XCTAssertEqual(next(water).reason, .fallback)
        enter("stoichiometry, H2O, molarity", into: try field("More subject words", in: host), in: host)
        XCTAssertEqual(FilterAutoSettings.subjectWords(), ["stoichiometry", "H2O", "molarity"])
        guard case .subject = next(water).reason else { return XCTFail("An added subject word starts a switch") }

        // "carpool" is one of the approved default everyday words.
        let carpool = "The carpool needs seven times three equals twenty one seats."
        let everyday = try field("Words that mean everyday", in: host)
        XCTAssertEqual(next(carpool).reason, .fallback, "The default everyday word stops a switch")
        enter("groceries", into: everyday, in: host)
        XCTAssertEqual(FilterAutoSettings.everydayWords(), ["groceries"])
        guard case .subject = next(carpool).reason else { return XCTFail("Math wins without the everyday word") }
        enter("groceries, carpool", into: everyday, in: host)
        XCTAssertEqual(FilterAutoSettings.everydayWords(), ["groceries", "carpool"])
        XCTAssertEqual(next(carpool).reason, .fallback, "Typing the everyday word back stops the switch again")

        // A saved filter picked for math, then deleted: the picker says so
        // and Auto stops switching until another is picked.
        let lab = CustomCleanupFilter(name: "Lab notes", baseMode: .homework, instructions: "Keep units.")
        CustomCleanupFilterStore.save(CustomCleanupFilterStore.load() + [lab])
        settle(host)
        try pick("Lab notes", in: try mathPicker(in: host), host: host)
        XCTAssertEqual(next(math).filter.customName, "Lab notes")
        _ = CustomCleanupFilterStore.delete(id: lab.id)
        settle(host)
        XCTAssertEqual(try mathPicker(in: host).titleOfSelectedItem, "Deleted filter: pick another")
        XCTAssertEqual(next(math).reason, .fallback, "A deleted math filter never quietly becomes another one")
        assertControlsFit(host, "deleted filter")
        try pick("Math & science (starter)", in: try mathPicker(in: host), host: host)
        XCTAssertEqual(next(math).filter.customName, "Math & science")

        prefs.recognizesMathBinding.wrappedValue = false
        XCTAssertEqual(next(math).reason, .fallback)
        host.window.close()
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
        let provider = EchoProvider()
        let engine = FixedTextEngine(spoken)
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { true }, providerResolver: { provider }, vocabularyProvider: { [] },
            appRuleProvider: { _ in nil }, bedrockBudgetProvider: { nil }, failureRecorder: { _ in }
        )
        let queue = TranscriptionQueue(
            transcriptionService: TranscriptionService(engine: engine), recordingStore: store, cleanupPipeline: pipeline
        )
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent("subject-regenerate-\(UUID()).wav")
        try FileManager.default.copyItem(
            at: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("jfk.wav"),
            to: audio
        )
        defer { try? FileManager.default.removeItem(at: audio) }

        struct NotSettled: Error, CustomStringConvertible { let description: String }
        /// The row once the queue is idle and it is completed; a row that
        /// stops anywhere else fails the test with where it stopped.
        func settled() async throws -> Recording {
            var last: Recording?
            for _ in 0..<1_000 {
                last = try await store.fetchRecordings(limit: 1, offset: 0).first
                if let row = last, !row.isRegeneration, !row.isPending, !queue.isProcessing {
                    guard row.status == .completed else { throw NotSettled(description: "The row ended as \(row.status)") }
                    return row
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            throw NotSettled(description: "The queue never finished; the row was last \(last.map { "\($0.status)" } ?? "missing")")
        }

        // The math choice is captured when the dictation is queued: settings
        // changed after that, and before Regenerate, must not reach it.
        engine.isReleased = false
        await queue.addFileToQueue(url: audio, cleanupRequested: true)
        FilterAutoSettings.setMathFilter(.filter(.builtIn(.technical)))
        FilterAutoSettings.setWritesEveryQuantityAsDigits(false)
        engine.isReleased = true
        let first = try await settled()
        XCTAssertEqual(first.cleanupFilterName, "Math & science")
        XCTAssertEqual(engine.calls, 1, "The dictation was recognized")
        XCTAssertEqual(provider.requests, 1, "The dictation was cleaned")
        defer { try? FileManager.default.removeItem(at: first.url) }
        XCTAssertEqual(first.transcription, "x squared plus 3 x minus 10 equals 0")
        XCTAssertTrue(first.cleanupFilterEveryQuantityAsDigits)

        await queue.requeueRecording(first)
        let again = try await settled()
        XCTAssertEqual(again.cleanupFilterName, "Math & science", "Regenerate keeps the saved math filter, not today's setting")
        XCTAssertTrue(again.cleanupFilterEveryQuantityAsDigits)
        XCTAssertEqual(engine.calls, 2, "Regenerate recognized the audio again")
        XCTAssertEqual(provider.requests, 2, "Regenerate cleaned it again")
        XCTAssertEqual(again.transcription, "x squared plus 3 x minus 10 equals 0", "Regenerate writes the same quantities")
        guard case .subject = again.cleanupFilterReason else { return XCTFail("\(String(describing: again.cleanupFilterReason))") }

        await queue.requeueRecording(again, with: .builtIn(.homework))
        let picked = try await settled()
        XCTAssertEqual(engine.calls, 3, "Regenerate With recognized the audio again")
        XCTAssertEqual(provider.requests, 3, "Regenerate With cleaned it again")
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
    private(set) var calls = 0
    /// While false, recognition waits, so a test can change settings after
    /// a dictation is queued and before it is processed.
    var isReleased = true

    func transcribeAudio(url: URL, settings: OpenSuperWhisper.Settings) async throws -> String {
        while !isReleased { try await Task.sleep(nanoseconds: 5_000_000) }
        calls += 1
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

    private func render<V: View>(_ view: V, width: CGFloat, inset: CGFloat = 16, scheme: ColorScheme, name: String) throws -> NSSize {
        let content = view
            .padding(inset)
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

    /// Renders the rows for review in both appearances; whether they fit
    /// the pane is checked against the live controls above.
    func testRecognizeMathRowsRenderInBothAppearances() throws {
        for scheme in [ColorScheme.light, .dark] {
            let size = try render(
                SettingsGroup { RecognizeMathSettingsRows(writingFilter: WritingFilterPreferences()) },
                width: 600, inset: 28, scheme: scheme,
                name: "subject-auto-settings-\(scheme == .dark ? "dark" : "light")"
            )
            XCTAssertGreaterThan(size.height, 300, "The rows were drawn")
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

    /// Review finding: an "over" that is not between two operands does not
    /// license a division sign elsewhere in the reply.
    func testAProseOverDoesNotLicenseADivision() async {
        let (outcome, _) = await finalize(
            "x equals three plus four and the lamp is over the desk", reply: "x = 3 / 4 and the lamp is over the desk"
        )
        XCTAssertEqual(outcome.source, .rawFallback)
    }

    /// Review finding: a division is grounded only by the spoken pair it
    /// writes, so a cue for one pair never licenses a sign for another.
    func testADivisionCueOnlyLicensesItsOwnOperands() async {
        let spoken = "x equals three plus four and y equals six over seven"
        let (moved, _) = await finalize(spoken, reply: "x = 3 / 4 and y = 6 + 7")
        XCTAssertEqual(moved.source, .rawFallback)
        let (kept, _) = await finalize(spoken, reply: "x = 3 + 4 and y = 6 / 7")
        XCTAssertEqual(kept.source, .ollama)
        XCTAssertEqual(kept.text, "x = 3 + 4 and y = 6 / 7")
        let (grouped, _) = await finalize("x equals three plus four", reply: "x = 3 ÷ ( 4 )")
        XCTAssertEqual(grouped.source, .rawFallback)
    }

    /// Review finding: every written division is compared with a spoken or
    /// written pair, compact or spaced, and a decimal operand stays whole.
    func testEachWrittenDivisionNeedsItsOwnOperands() async {
        let (compact, _) = await finalize("z squared equals x plus y", reply: "z² = x/y")
        XCTAssertEqual(compact.source, .rawFallback)
        let (decimal, _) = await finalize("x equals three over four point five", reply: "x = 3 / 4.5")
        XCTAssertEqual(decimal.source, .ollama)
        XCTAssertEqual(decimal.text, "x = 3 / 4.5")
        let (signed, _) = await finalize("x equals three plus negative four", reply: "x = 3 / −4")
        XCTAssertEqual(signed.source, .rawFallback)
        let (named, _) = await finalize("the ratio is width plus height", reply: "the ratio is width / height")
        XCTAssertEqual(named.source, .rawFallback)
        let (words, _) = await finalize("x equals three plus four", reply: "x = three/four")
        XCTAssertEqual(words.source, .rawFallback)
    }

    /// Review finding: a rate the speaker said keeps its standard unit form,
    /// power included.
    func testASpokenUnitRateMayBeAbbreviatedWithItsPower() async {
        let spoken = "The acceleration is three meters per second squared"
        let (rate, _) = await finalize(spoken, reply: "The acceleration is 3 m/s²")
        XCTAssertEqual(rate.selectedFilter?.customName, "Math & science")
        XCTAssertEqual(rate.source, .ollama)
        XCTAssertEqual(rate.text, "The acceleration is 3 m/s²")
        let (dropped, _) = await finalize(spoken, reply: "The acceleration is 3 m/s")
        XCTAssertEqual(dropped.selectedFilter?.customName, "Math & science")
        XCTAssertEqual(dropped.source, .rawFallback)
        let area = "The area increases at three square meters per second squared"
        let (squareMeters, _) = await finalize(area, reply: "The area increases at 3 m²/s²")
        XCTAssertEqual(squareMeters.source, .ollama)
        let (lostSquare, _) = await finalize(area, reply: "The area increases at 3 m/s²")
        XCTAssertEqual(lostSquare.source, .rawFallback)
    }

    /// Review finding: a division keeps its grouping, and a single-letter
    /// prose slash is not exempt inside a formula.
    func testADivisionKeepsItsGroupingAndFormulaLettersAreChecked() async {
        let (ungrouped, _) = await finalize("x equals twelve over four plus two", reply: "x = 12 / (4 + 2)")
        XCTAssertEqual(ungrouped.source, .rawFallback)
        let (letters, _) = await finalize("a squared equals a plus b", reply: "a² = a/b")
        XCTAssertEqual(letters.source, .rawFallback)
        let (movedPower, _) = await finalize("x = 12 / (4 + 2)^2", reply: "x = 12^2 / (4 + 2)")
        XCTAssertEqual(movedPower.source, .rawFallback)
        let (lostGroup, _) = await finalize("x = (4 + 2)^2 / 3", reply: "x = 4 + 2^2 / 3")
        XCTAssertEqual(lostGroup.source, .rawFallback)
    }

    /// Review finding: a power belongs to its whole operand in every
    /// spelling, and a unit keeps the power the speaker gave it.
    func testPowersStayWithTheirOperandsAndUnits() {
        XCTAssertTrue(MathNotationGuard.isGrounded("x = 12 / (4 + 2)²", source: "x = 12 / (4 + 2) ^ 2"))
        XCTAssertFalse(MathNotationGuard.isGrounded("x = 12 / (4 + 2)", source: "x = 12 / (4 + 2) ^ 2"))
        XCTAssertTrue(MathNotationGuard.isGrounded(
            "The density is 3 g/cm³", source: "The density is three grams per cubic centimeter"
        ))
        XCTAssertFalse(MathNotationGuard.isGrounded(
            "The density is 3 g/cm", source: "The density is three grams per cubic centimeter"
        ))
        XCTAssertFalse(MathNotationGuard.isGrounded(
            "The acceleration is 2 m/s", source: "The acceleration is two meters per second to the power of two"
        ))
        XCTAssertFalse(MathNotationGuard.isGrounded("The square frame is marked x²", source: "The square frame is marked x"))
        XCTAssertFalse(MathNotationGuard.isGrounded("x = 12 / 2^-3 and y = 3", source: "x = 12 / 2^-2 and y = 3"))
        XCTAssertTrue(MathNotationGuard.isGrounded("x = 12 / 2²³", source: "x = 12 / 2^23"))
        XCTAssertFalse(MathNotationGuard.isGrounded(
            "The acceleration is 3 m/s", source: "The acceleration is three meters per second (squared)"
        ))
        XCTAssertTrue(MathNotationGuard.isGrounded("The flow is 3 m²/s", source: "The flow is three square meters per second"))
        XCTAssertFalse(MathNotationGuard.isGrounded(
            "The flow is three square meters per second and the label is x²",
            source: "The flow is three square meters per second and the label is x"
        ))
    }

    /// Review finding: a division inside parentheses is checked against its
    /// own operands.
    func testADivisionInsideAGroupNeedsItsOwnOperands() {
        XCTAssertFalse(MathNotationGuard.isGrounded("x = (3 / 4)", source: "x = (3 + 4)"))
        XCTAssertFalse(MathNotationGuard.isGrounded("x = (3 ÷ 4)", source: "x = (3 + 4)"))
        XCTAssertTrue(MathNotationGuard.isGrounded("x = (3 / 4)", source: "x equals (three over four)"))
        XCTAssertFalse(MathNotationGuard.isGrounded("x = 2^(3 / 4)", source: "x = 2^(3 + 4)"))
        XCTAssertFalse(MathNotationGuard.isGrounded("x = 2^(3 ÷ 4)", source: "x = 2^(3 + 4)"))
    }

    /// Review finding: bars and brackets group an operand as parentheses do,
    /// and a path slash is still no division.
    func testADivisionBesideBarsOrBracketsNeedsItsOwnOperands() {
        XCTAssertFalse(MathNotationGuard.isGrounded("x = 3 / |4|", source: "x equals three plus the absolute value of four"))
        XCTAssertFalse(MathNotationGuard.isGrounded("x = 3 / [4 + 2]", source: "x = 3 + [4 + 2]"))
        XCTAssertFalse(MathNotationGuard.isGrounded("x = [3 / 4]", source: "x = [3 + 4]"))
        XCTAssertTrue(MathNotationGuard.isGrounded("x = 3 / | 4 |", source: "x = 3 / |4|"))
        XCTAssertTrue(MathNotationGuard.isGrounded("Open ~/Documents and /usr/bin", source: "Open ~/Documents and /usr/bin"))
    }

    /// Review finding: a leading decimal point is part of the number.
    func testALeadingDecimalPointIsKept() {
        XCTAssertFalse(MathNotationGuard.isGrounded("x = 12 / 5", source: "x = 12 / .5"))
        XCTAssertTrue(MathNotationGuard.isGrounded("x = 12 / .5", source: "x equals twelve over zero point five"))
    }

    /// Review finding: one spoken rate grounds one written rate, a rate the
    /// source already wrote lends no power, and a later clause about power
    /// leaves a plain rate alone.
    func testEachSpokenRateIsWrittenOnceWithOnlyItsOwnPower() {
        let speed = "The speed is 3 meters per second and the length is 4 meters"
        XCTAssertFalse(MathNotationGuard.isGrounded("The speed is 3 m/s and the length is 4 m/sec", source: speed))
        XCTAssertTrue(MathNotationGuard.isGrounded("The speed is 3 m/sec and the length is 4 meters", source: speed))
        let rates = "The rate is 3 m²/s. Another rate is five square meters per second. The label is x."
        XCTAssertFalse(MathNotationGuard.isGrounded(
            "The rate is 3 m²/s. Another rate is five square meters per second. The label is x².", source: rates
        ))
        XCTAssertTrue(MathNotationGuard.isGrounded("The rate is 3 m²/s. Another rate is 5 m²/s. The label is x.", source: rates))
        XCTAssertTrue(MathNotationGuard.isGrounded(
            "The speed is 3 m/s; power is 10 watts", source: "The speed is 3 meters per second; power is 10 watts"
        ))
    }

    /// Review finding: a spoken "A per B" may be written "A/B" with its own
    /// words or their abbreviations, and a currency word as its amount.
    func testASpokenPerRateMayBeWrittenWithASlash() {
        XCTAssertTrue(MathNotationGuard.isGrounded("I earn $25/hour", source: "I earn twenty five dollars per hour"))
        XCTAssertFalse(MathNotationGuard.isGrounded("I earn $30/hour", source: "I earn twenty five dollars per hour"))
        XCTAssertTrue(MathNotationGuard.isGrounded("We meet 3 times/week", source: "We meet 3 times per week"))
        XCTAssertTrue(MathNotationGuard.isGrounded(
            "The spring constant is 50 N/m", source: "The spring constant is fifty newtons per meter"
        ))
        XCTAssertTrue(MathNotationGuard.isGrounded("The dose is 5 mg/kg", source: "The dose is five milligrams per kilogram"))
        XCTAssertTrue(MathNotationGuard.isGrounded("The speed is 3 meters/second", source: "The speed is three meters per second"))
        XCTAssertFalse(MathNotationGuard.isGrounded("The speed is 3 meters/hour", source: "The speed is three meters per second"))
    }

    /// Review finding: a faithful division keeps its spoken power, function,
    /// spoken grouping, units, dotted names and symbol operands, while an
    /// unspoken grouping or power is still refused.
    func testAFaithfulDivisionKeepsWhatWasSaid() {
        XCTAssertTrue(MathNotationGuard.isGrounded("y = 1 / x²", source: "y equals one over x squared"))
        XCTAssertFalse(MathNotationGuard.isGrounded("y = 1 / x", source: "y equals one over x squared"))
        XCTAssertTrue(MathNotationGuard.isGrounded("y = x²/4", source: "y equals x squared over four"))
        XCTAssertTrue(MathNotationGuard.isGrounded("h = f(x) / g(x)", source: "h equals f of x over g of x"))
        XCTAssertTrue(MathNotationGuard.isGrounded("y = (x + 1) / 2", source: "y equals the quantity x plus one over two"))
        XCTAssertTrue(MathNotationGuard.isGrounded("y = (x + 1) / 2", source: "y equals x plus one, all over two"))
        XCTAssertFalse(MathNotationGuard.isGrounded("y = (x + 1) / 2", source: "y equals x plus one over two"))
        XCTAssertTrue(MathNotationGuard.isGrounded(
            "The specific heat is in J/(g·°C)", source: "The specific heat is in joules per gram degree Celsius"
        ))
        XCTAssertFalse(MathNotationGuard.isGrounded(
            "The specific heat is in J/(g·kg)", source: "The specific heat is in joules per gram"
        ))
        XCTAssertTrue(MathNotationGuard.isGrounded("Open src/utils/index.ts", source: "Open src slash utils slash index dot ts"))
        XCTAssertTrue(MathNotationGuard.isGrounded("Go to github.com/picturesuo", source: "Go to github dot com slash picturesuo"))
        XCTAssertTrue(MathNotationGuard.isGrounded("It turns at 90°/s", source: "It turns at ninety degrees per second"))
        XCTAssertTrue(MathNotationGuard.isGrounded("It grows 5%/year", source: "It grows five percent per year"))
        XCTAssertTrue(MathNotationGuard.isGrounded(
            "Visit https://github.com", source: "Visit https colon slash slash github dot com"
        ))
        XCTAssertFalse(MathNotationGuard.isGrounded("Visit https://github.com", source: "Visit https colon github dot com"))
    }

    /// Review finding: spoken operands are compared as they would be
    /// written, Greek names, products with a letter and any spoken power
    /// included, while a dropped or added letter or power is still refused.
    func testASpokenOperandIsComparedAsWritten() {
        XCTAssertTrue(MathNotationGuard.isGrounded("x = π/4", source: "x equals pi over four"))
        XCTAssertTrue(MathNotationGuard.isGrounded("v = Δx/Δt", source: "v equals delta x over delta t"))
        XCTAssertFalse(MathNotationGuard.isGrounded("v = Δx/Δy", source: "v equals delta x over delta t"))
        XCTAssertTrue(MathNotationGuard.isGrounded("y = θ / 2", source: "y equals theta over two"))
        XCTAssertTrue(MathNotationGuard.isGrounded("y = 1 / 2a", source: "y equals one over two a"))
        XCTAssertFalse(MathNotationGuard.isGrounded("y = 1 / 2", source: "y equals one over two a"))
        XCTAssertFalse(MathNotationGuard.isGrounded("y = 1 / 2a", source: "y equals one over two"))
        XCTAssertTrue(MathNotationGuard.isGrounded("f = θ / 2π", source: "f equals theta over two pi"))
        XCTAssertTrue(MathNotationGuard.isGrounded(
            "y = (b − 4ac) / 2a", source: "y equals the quantity b minus four a c, all over two a"
        ))
        XCTAssertTrue(MathNotationGuard.isGrounded("y = 1 / x⁴", source: "y equals one over x to the fourth power"))
        XCTAssertTrue(MathNotationGuard.isGrounded("y = 1 / x^n", source: "y equals one over x to the power of n"))
        XCTAssertTrue(MathNotationGuard.isGrounded("It spins at 3 rad/s", source: "It spins at three radians per second"))
        XCTAssertTrue(MathNotationGuard.isGrounded("Walk 3 / 2 to the east", source: "Walk three over two to the east"))
    }

    /// Review finding: a spoken number is read whole, so "one over
    /// twenty-five" is 1 / 25 and never 1 / 20.
    func testASpokenDivisionReadsWholeNumbers() {
        XCTAssertTrue(MathNotationGuard.isGrounded("y = 1 / 25", source: "y equals one over twenty-five"))
        XCTAssertFalse(MathNotationGuard.isGrounded("y = 1 / 20", source: "y equals one over twenty-five"))
        XCTAssertTrue(MathNotationGuard.isGrounded("y = 25 / 4", source: "y equals twenty-five over four"))
        XCTAssertTrue(MathNotationGuard.isGrounded("y = 3 / 250", source: "y equals three over two hundred and fifty"))
        XCTAssertFalse(MathNotationGuard.isGrounded("y = 3 / 200", source: "y equals three over two hundred and fifty"))
        XCTAssertTrue(MathNotationGuard.isGrounded(
            "y = 3 / 1250", source: "y equals three over one thousand two hundred fifty"
        ))
        XCTAssertTrue(MathNotationGuard.isGrounded("y = x / 1000000", source: "y equals x over one million"))
    }

    /// Review finding: a spoken operand may be any run of written operands
    /// next to the sign, read as written: a whole dotted name, a function's
    /// abbreviation, subscript digits, a root, or a group said with
    /// parentheses.
    func testASpokenOperandMayBeAWrittenRun() {
        XCTAssertTrue(MathNotationGuard.isGrounded("Go to github.com/picturesuo", source: "Go to github.com slash picturesuo"))
        XCTAssertTrue(MathNotationGuard.isGrounded("Open src/utils/index.ts", source: "Open src slash utils slash index.ts"))
        XCTAssertFalse(MathNotationGuard.isGrounded("Open src/utils/main.ts", source: "Open src slash utils slash index.ts"))
        XCTAssertTrue(MathNotationGuard.isGrounded("tan x = sin x / cos x", source: "tan x equals sine x over cosine x"))
        XCTAssertFalse(MathNotationGuard.isGrounded("tan x = sin x / tan x", source: "tan x equals sine x over cosine x"))
        XCTAssertTrue(MathNotationGuard.isGrounded("y = 1 / √2", source: "y equals one over the square root of two"))
        XCTAssertFalse(MathNotationGuard.isGrounded("y = 1 / √3", source: "y equals one over the square root of two"))
        XCTAssertTrue(MathNotationGuard.isGrounded(
            "m = (y₂ − y₁) / (x₂ − x₁)",
            source: "m equals the quantity y two minus y one, all over the quantity x two minus x one"
        ))
        XCTAssertFalse(MathNotationGuard.isGrounded(
            "m = (y₂ − y₁) / (x₂ − x₁)", source: "m equals y two minus y one over x two minus x one"
        ))
        XCTAssertTrue(MathNotationGuard.isGrounded("F = Gm₁m₂/r²", source: "F equals G m one m two over r squared"))
        XCTAssertFalse(MathNotationGuard.isGrounded("F = Gm₁m₂/r²", source: "F equals G m one m two over r"))
        XCTAssertTrue(MathNotationGuard.isGrounded(
            "y = (x + 1) / 2", source: "y equals open paren x plus one close paren over two"
        ))
        XCTAssertFalse(MathNotationGuard.isGrounded("y = (x + 1) / 2", source: "y equals x plus one over two"))
        XCTAssertTrue(MathNotationGuard.isGrounded("Take 3 / 4 a day", source: "Take three over four a day"))
        XCTAssertFalse(MathNotationGuard.isGrounded("Take 3 / 5 a day", source: "Take three over four a day"))
        XCTAssertTrue(MathNotationGuard.isGrounded("∫ 1/x dx", source: "the integral of one over x d x"))
        XCTAssertFalse(MathNotationGuard.isGrounded("∫ 1/y dx", source: "the integral of one over x d x"))
    }

    /// Review finding: a function applied to parentheses reads like the
    /// same function said aloud, a subscript may be said with "sub" or
    /// "naught", a left group without a sum needs no grouping words, and a
    /// power said after "close paren" belongs to the group.
    func testASpokenOperandReadsFunctionCallsSubscriptsAndGroupPowers() {
        XCTAssertTrue(MathNotationGuard.isGrounded("y = sin(x)/x", source: "y equals sine x over x"))
        XCTAssertFalse(MathNotationGuard.isGrounded("y = sin(y)/x", source: "y equals sine x over x"))
        XCTAssertTrue(MathNotationGuard.isGrounded("y = log(x) / log(2)", source: "y equals log x over log two"))
        XCTAssertFalse(MathNotationGuard.isGrounded("y = log(x) / log(3)", source: "y equals log x over log two"))
        XCTAssertTrue(MathNotationGuard.isGrounded("y = x / sin(x)", source: "y equals x over sine x"))
        XCTAssertFalse(MathNotationGuard.isGrounded("y = x / cos(x)", source: "y equals x over sine x"))
        XCTAssertTrue(MathNotationGuard.isGrounded("t = d / v₀", source: "t equals d over v sub zero"))
        XCTAssertTrue(MathNotationGuard.isGrounded("t = d / v₀", source: "t equals d over v naught"))
        XCTAssertFalse(MathNotationGuard.isGrounded("t = d / v₁", source: "t equals d over v naught"))
        XCTAssertTrue(MathNotationGuard.isGrounded("B = μ₀I/(2πr)", source: "B equals mu naught I over two pi r"))
        XCTAssertFalse(MathNotationGuard.isGrounded("B = μ₀I/(2πx)", source: "B equals mu naught I over two pi r"))
        XCTAssertTrue(MathNotationGuard.isGrounded("y = (sin x)/x", source: "y equals sine x over x"))
        XCTAssertFalse(MathNotationGuard.isGrounded("x = 12 / (4 · 2)", source: "x equals twelve over four times two"))
        XCTAssertTrue(MathNotationGuard.isGrounded(
            "y = (x + 1)² / 2", source: "y equals open paren x plus one close paren squared over two"
        ))
        XCTAssertFalse(MathNotationGuard.isGrounded(
            "y = (x + 1)² / 2", source: "y equals open paren x plus one close paren over two"
        ))
        XCTAssertFalse(MathNotationGuard.isGrounded("y = (x + 1)² / 2", source: "y equals the quantity x plus one squared over two"))
    }

    /// Review finding: a left group with "±" or a dash still needs its
    /// grouping said; a power belongs to a group only when said after
    /// "close paren", on either side; an inner group at a group's edge reads
    /// from inside; and unit words compare through their abbreviations.
    func testDivisionGroupsPowersAndUnitsReadAsSaid() {
        XCTAssertFalse(MathNotationGuard.isGrounded("x = (3 ± 4)/2", source: "x equals three plus or minus four over two"))
        XCTAssertFalse(MathNotationGuard.isGrounded("y = (b ± c) / 2", source: "y equals b plus or minus c over two"))
        XCTAssertTrue(MathNotationGuard.isGrounded("x = (4 · 2)/3", source: "x equals four times two over three"))
        XCTAssertTrue(MathNotationGuard.isGrounded(
            "y = e^(−x²/(2σ²))", source: "y equals e to the power of negative x squared over two sigma squared"
        ))
        XCTAssertTrue(MathNotationGuard.isGrounded(
            "x = (−b ± √(b² − 4ac)) / 2a",
            source: "x equals negative b plus or minus the square root of the quantity b squared minus four a c, all over two a"
        ))
        XCTAssertFalse(MathNotationGuard.isGrounded(
            "x = (−b ± √(b² − 4ac)) / 2a",
            source: "x equals negative b plus or minus the square root of b squared minus four a c over two a"
        ))
        XCTAssertTrue(MathNotationGuard.isGrounded(
            "The density is 12 g / 4 mL", source: "The density is twelve grams over four milliliters"
        ))
        XCTAssertFalse(MathNotationGuard.isGrounded(
            "The density is 12 kg / 4 mL", source: "The density is twelve grams over four milliliters"
        ))
        XCTAssertTrue(MathNotationGuard.isGrounded("The density is g/mL", source: "The density is grams over milliliters"))
        XCTAssertTrue(MathNotationGuard.isGrounded(
            "y = 1 / (x + 1)²", source: "y equals one over open paren x plus one close paren squared"
        ))
        XCTAssertFalse(MathNotationGuard.isGrounded(
            "y = 1 / (x + 1)", source: "y equals one over open paren x plus one close paren squared"
        ))
        XCTAssertFalse(MathNotationGuard.isGrounded(
            "y = 1 / (x + 1)²", source: "y equals one over open paren x plus one close paren cubed"
        ))
    }

    /// Review finding: grouping and division cue words count only where
    /// they belong: "the quantity" in another clause groups nothing, and a
    /// "per" the reply still says pays for no slash.
    func testDivisionCuesCountOnlyWhereSaid() {
        XCTAssertFalse(MathNotationGuard.isGrounded(
            "Speed is a scalar quantity. x = 12 / (4 + 2)",
            source: "Speed is a scalar quantity. x equals twelve over four plus two"
        ))
        XCTAssertFalse(MathNotationGuard.isGrounded(
            "5! / 3!, per the textbook", source: "five factorial plus three factorial, per the textbook"
        ))
        XCTAssertTrue(MathNotationGuard.isGrounded(
            "5! / 3!, per the textbook", source: "five factorial over three factorial, per the textbook"
        ))
    }

    /// Review finding: a slash beside a symbol the reader cannot read is
    /// still a division, while a path's slash is not.
    func testADivisionBesideAnUnreadableOperandNeedsASpokenDivision() {
        XCTAssertFalse(MathNotationGuard.isGrounded("x = 5! / 3!", source: "x equals five factorial plus three factorial"))
        XCTAssertTrue(MathNotationGuard.isGrounded("x = 5! / 3!", source: "x equals five factorial over three factorial"))
        XCTAssertFalse(MathNotationGuard.isGrounded("x = 180° / 3", source: "x equals one hundred eighty degrees plus three"))
        XCTAssertFalse(MathNotationGuard.isGrounded("50% / 2", source: "fifty percent plus two"))
        XCTAssertFalse(MathNotationGuard.isGrounded("∂f/∂x", source: "partial f plus partial x"))
        XCTAssertTrue(MathNotationGuard.isGrounded("∂f/∂x", source: "partial f over partial x"))
        XCTAssertFalse(MathNotationGuard.isGrounded(
            "x = 3 / 4 and 5! / 3!", source: "x equals three over four and five factorial plus three factorial"
        ))
        XCTAssertTrue(MathNotationGuard.isGrounded("Open ../lib or src/.", source: "Use the src folder"))
    }

    /// Review finding: "to the" before a direction is no power, while "to
    /// the fourth" still is.
    func testARateBeforeADirectionKeepsItsAbbreviation() {
        XCTAssertTrue(MathNotationGuard.isGrounded(
            "A car moves at 20 m/s to the east.", source: "A car moves at twenty meters per second to the east."
        ))
        XCTAssertFalse(MathNotationGuard.isGrounded("The rate is 3 m/s", source: "The rate is three meters per second to the fourth"))
        XCTAssertFalse(MathNotationGuard.isGrounded("The rate is 3 m/s", source: "The rate is three meters per second to the 4th"))
    }

    /// Review finding: Everyday keeps a slash the speaker's words already had.
    func testEverydayKeepsAnExistingSlashBetweenLetters() async {
        CustomCleanupFilterStore.select(.builtIn(.everyday), in: defaults)
        let (outcome, _) = await finalize("Run an A/B test on the new page.", reply: "Run an A / B test on the new page.")
        XCTAssertEqual(outcome.source, .ollama)
        XCTAssertEqual(outcome.text, "Run an A / B test on the new page.")
    }

    /// Review finding: the division sign is held to the same rule as the slash.
    func testAnInventedDivisionSignFallsBackToTheTranscript() async {
        let (outcome, _) = await finalize("x equals three plus four", reply: "x = 3 ÷ 4")
        XCTAssertEqual(outcome.source, .rawFallback)
        let (spoken, _) = await finalize("x equals three divided by four", reply: "x = 3 ÷ 4")
        XCTAssertEqual(spoken.source, .ollama)
        XCTAssertEqual(spoken.text, "x = 3 ÷ 4")
    }

    /// Review finding: ordinary prose under Everyday keeps a spaced slash
    /// between words, and a compact date still has to match what was said.
    func testEverydayProseKeepsAWordSlashAndDatesStayExact() async {
        CustomCleanupFilterStore.select(.builtIn(.everyday), in: defaults)
        let (sentenceEnd, _) = await finalize("Choose yes or no.", reply: "Choose yes/no.")
        XCTAssertEqual(sentenceEnd.source, .ollama)
        XCTAssertEqual(sentenceEnd.text, "Choose yes/no.")
        let (prose, _) = await finalize("Answer yes or no on the form.", reply: "Answer yes / no on the form.")
        XCTAssertEqual(prose.selectedFilter?.mode, .everyday)
        XCTAssertEqual(prose.source, .ollama)
        XCTAssertEqual(prose.text, "Answer yes / no on the form.")
        let (date, _) = await finalize("The quiz is on March fourth.", reply: "The quiz is on 3/5.")
        XCTAssertEqual(date.source, .rawFallback)
    }

    /// Cleanup never adds a sign nobody said: a "±", or a minus written as an
    /// en dash, for a spoken "plus" falls back to the transcript, and a
    /// spoken "plus or minus" is written "±", never a lone minus.
    func testAPlusOrMinusOrEnDashMinusNobodySaidFallsBackToTheTranscript() async {
        let (plusMinus, _) = await finalize("x equals three plus four", reply: "x = 3 ± 4")
        XCTAssertEqual(plusMinus.selectedFilter?.customName, "Math & science")
        XCTAssertEqual(plusMinus.source, .rawFallback)
        XCTAssertNotEqual(plusMinus.text, "x = 3 ± 4")
        let (enDash, _) = await finalize("x equals three plus four", reply: "x = 3 – 4")
        XCTAssertEqual(enDash.source, .rawFallback)
        XCTAssertNotEqual(enDash.text, "x = 3 – 4")
        // "Squared" with "equals" clears Balanced; "three plus or minus four"
        // alone is no "plus or minus" cue, which needs an operand beside it.
        let (loneMinus, _) = await finalize("x squared equals three plus or minus four", reply: "x² = 3 − 4")
        XCTAssertEqual(loneMinus.selectedFilter?.customName, "Math & science")
        XCTAssertEqual(loneMinus.source, .rawFallback)
        let (said, _) = await finalize("x squared equals three plus or minus four", reply: "x² = 3 ± 4")
        XCTAssertEqual(said.selectedFilter?.customName, "Math & science")
        XCTAssertEqual(said.source, .ollama)
        XCTAssertEqual(said.text, "x² = 3 ± 4")
    }

    /// "∓" is "minus or plus", "plus-minus" is "±", and an en dash is a minus
    /// wherever a hyphen would be one: before a number with nothing joined to
    /// it, or spaced between operands, never inside a range such as "5–10",
    /// "5%–10%" or "20°–30°".
    func testPlusMinusSignsAndEnDashMinusesAreCountedAgainstWhatWasSaid() {
        XCTAssertFalse(MathNotationGuard.isGrounded("x = 3 ∓ 4", source: "x equals three plus or minus four"))
        XCTAssertTrue(MathNotationGuard.isGrounded("x = 3 ∓ 4", source: "x equals three minus or plus four"))
        XCTAssertFalse(MathNotationGuard.isGrounded("x = 3 ± 4", source: "x equals three minus or plus four"))
        XCTAssertTrue(MathNotationGuard.isGrounded("x = 3 ± 4", source: "x equals three plus-minus four"))
        XCTAssertFalse(MathNotationGuard.isGrounded("x = 3 ± 4 ± 5", source: "x equals three plus or minus four plus five"))
        XCTAssertFalse(MathNotationGuard.isGrounded("It was –4 degrees.", source: "it was four degrees"))
        XCTAssertTrue(MathNotationGuard.isGrounded("It was –4 degrees.", source: "it was negative four degrees"))
        XCTAssertTrue(MathNotationGuard.isGrounded("x = 3 – 4", source: "x equals three minus four"))
        XCTAssertFalse(MathNotationGuard.isGrounded("y = x – a", source: "y equals x plus a"))
        XCTAssertTrue(MathNotationGuard.isGrounded("Allow 5–10 minutes.", source: "allow five to ten minutes"))
        XCTAssertTrue(MathNotationGuard.isGrounded("Expect 5%–10% growth.", source: "expect five percent to ten percent growth"))
        XCTAssertTrue(MathNotationGuard.isGrounded("Keep it at 20°–30°.", source: "keep it at twenty degrees to thirty degrees"))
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
