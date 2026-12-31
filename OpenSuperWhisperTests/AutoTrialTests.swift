import XCTest
@testable import OpenSuperWhisper

// Try a sentence on Auto's page. The ask: show how Auto picks a filter and
// let a person check it "really figures out what you're trying to do", by
// running the real selector on typed words without saving or sending
// anything. Filters and settings live in a private preferences suite.
@MainActor
final class AutoTrialTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    private let calculus = CustomCleanupFilter(
        name: "Calculus", baseMode: .homework, instructions: "Write math notation compactly.", writesDigits: true,
        triggers: ["derivative", "integral", "limit"]
    )
    private let release = CustomCleanupFilter(
        name: "Release notes", baseMode: .technical, instructions: "Use present tense.",
        triggers: ["changelog", "release"]
    )

    override func setUp() {
        super.setUp()
        suiteName = testSuiteName("AutoTrialTests")
        defaults = UserDefaults(suiteName: suiteName)
        CustomCleanupFilterStore.save([calculus, release], to: defaults)
        // Selected with Auto off, so Writing is the hand-picked filter and
        // not a pick waiting for the next dictation.
        FilterAutoSettings.setEnabled(false, in: defaults)
        CustomCleanupFilterStore.select(.builtIn(.writing), in: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func turnAutoOn() {
        FilterAutoSettings.setEnabled(true, in: defaults)
    }

    /// What a dictation of the same words gets: the Vocabulary rewrite, then
    /// the plan a dictation captures, as TranscriptCleanupPipeline.finalize does.
    private func dictationChoice(_ text: String, vocabulary: [VocabularyEntry] = []) -> FilterChoice {
        FilterAutoSettings.currentPlan(in: defaults).resolve(text: VocabularyRewriter.apply(text, entries: vocabulary))
    }

    func testVocabularyRewritesTheWordsBeforeAutoReadsThem() throws {
        turnAutoOn()
        let vocabulary = [VocabularyEntry(spoken: "change log", replacement: "changelog")]
        let text = "update the change log before the release"
        let trial = try XCTUnwrap(AutoTrial.run(text, in: defaults, vocabulary: vocabulary))
        XCTAssertEqual(trial.choice.filter.displayName, "Release notes")
        XCTAssertEqual(trial.choice.reason, .triggers(["changelog", "release"]))
        XCTAssertEqual(trial.choice, dictationChoice(text, vocabulary: vocabulary))
        let unrewritten = try XCTUnwrap(AutoTrial.run(text, in: defaults, vocabulary: []))
        XCTAssertNotEqual(unrewritten.decidingCheck, .autoWords, "Without the entry only one Auto word is heard")
        XCTAssertEqual(unrewritten.choice, dictationChoice(text))
    }

    func testTwoAutoWordsOfOneFilterPickItAsADictationWould() throws {
        turnAutoOn()
        let text = "Draft the changelog for this release and thank the testers"
        let trial = try XCTUnwrap(AutoTrial.run(text, in: defaults, vocabulary: []))
        XCTAssertEqual(trial.choice.filter.displayName, "Release notes")
        XCTAssertEqual(trial.choice.reason, .triggers(["changelog", "release"]))
        XCTAssertEqual(trial.decidingCheck, .autoWords)
        XCTAssertTrue(trial.isAutoOn)
        XCTAssertEqual(trial.choice, dictationChoice(text))
    }

    /// What Auto learned picks Math & science for math homework, and Try
    /// says how sure it is and what counted.
    func testMathHomeworkPicksTheMathFilterAndSaysHowSure() throws {
        turnAutoOn()
        let text = "the derivative of x squared equals two x"
        let trial = try XCTUnwrap(AutoTrial.run(text, in: defaults, vocabulary: []))
        XCTAssertEqual(trial.choice.filter.displayName, CustomCleanupFilterStore.mathStarter.name)
        guard case .learned(_, let percent, let cues) = trial.choice.reason else {
            return XCTFail("Expected what Auto learned to decide, got \(trial.choice.reason)")
        }
        XCTAssertGreaterThanOrEqual(percent, AutoLearner.thresholdPercent)
        XCTAssertFalse(cues.isEmpty)
        XCTAssertEqual(trial.decidingCheck, .learner)
        XCTAssertEqual(trial.guess?.guess.percent, percent)
        XCTAssertEqual(trial.choice, dictationChoice(text))
    }

    func testOneWordEachOfTwoFiltersLeavesItToWhatAutoLearned() throws {
        turnAutoOn()
        let text = "the derivative lawsuit was dismissed and the release is next week"
        let trial = try XCTUnwrap(AutoTrial.run(text, in: defaults, vocabulary: []))
        XCTAssertNotEqual(trial.decidingCheck, .autoWords)
        XCTAssertEqual(trial.choice, dictationChoice(text))
    }

    func testWhenUnsureStartsAsEverydayNotTheHandPick() throws {
        turnAutoOn()
        let trial = try XCTUnwrap(AutoTrial.run("ok", in: defaults, vocabulary: [], learner: AutoLearner(bags: [:])))
        XCTAssertEqual(trial.choice.reason, .fallback)
        XCTAssertEqual(trial.decidingCheck, .whenUnsure)
        XCTAssertEqual(trial.choice.filter.displayName, CleanupMode.everyday.displayName)
    }

    func testTwoWordsEachOfTwoFiltersIsATieThatAutoWordsLeaveAlone() throws {
        turnAutoOn()
        let text = "the integral and the limit go in the changelog before the release"
        let trial = try XCTUnwrap(AutoTrial.run(text, in: defaults, vocabulary: []))
        XCTAssertNotEqual(trial.decidingCheck, .autoWords, "A tie of Auto words picks neither filter")
        XCTAssertEqual(trial.choice, dictationChoice(text))
    }

    func testAutoOffSaysTheHandPickWinsAndShowsWhatAutoWouldPick() throws {
        FilterAutoSettings.setEnabled(false, in: defaults)
        let trial = try XCTUnwrap(AutoTrial.run("Draft the changelog for this release", in: defaults, vocabulary: []))
        XCTAssertFalse(trial.isAutoOn)
        XCTAssertEqual(trial.decidingCheck, .handPick)
        XCTAssertEqual(trial.handPicked.displayName, CleanupMode.writing.displayName)
        XCTAssertEqual(trial.choice.filter.displayName, "Release notes")
        XCTAssertEqual(dictationChoice("Draft the changelog for this release").reason, .manual, "A dictation uses the hand pick")
    }

    func testTryingSavesNothing() throws {
        // The Math & science starter is not saved in this suite yet: Try must
        // not save it, change Auto, or set a When unsure filter.
        let before = try XCTUnwrap(defaults.persistentDomain(forName: suiteName)) as NSDictionary
        for text in ["the derivative of x squared equals two x", "Draft the changelog for this release", "pick up groceries"] {
            _ = AutoTrial.run(text, in: defaults, vocabulary: [])
        }
        let after = try XCTUnwrap(defaults.persistentDomain(forName: suiteName)) as NSDictionary
        XCTAssertEqual(before, after)
    }

    func testBlankTextHasNoResult() {
        XCTAssertNil(AutoTrial.run("  \n ", in: defaults, vocabulary: []))
    }

    // Use in: the ask was that Auto also reads "the app and window title you
    // dictate into", and that Try shows it. The title is Chrome's real form.
    private let chromeHomework = DictationContext(
        bundleID: "com.google.Chrome", appName: "Google Chrome", windowTitle: "Bio HW 4 - Google Docs - Google Chrome"
    )

    private func saveBioHomework() throws {
        let bio = CustomCleanupFilter(
            name: "Bio homework", baseMode: .homework, instructions: "Answer each question in full sentences.",
            useIn: [FilterUseRule(bundleID: "com.google.Chrome", appName: "Google Chrome", titleWords: "HW")]
        )
        try CustomCleanupFilterStore.upsert(bio, in: defaults)
    }

    func testAUseInWindowLightsCheckTwoAsADictationThereWould() throws {
        turnAutoOn()
        try saveBioHomework()
        let text = "the derivative of x squared equals two x"
        let trial = try XCTUnwrap(AutoTrial.run(text, context: chromeHomework, in: defaults, vocabulary: []))
        XCTAssertEqual(trial.decidingCheck, .useIn)
        XCTAssertEqual(trial.decidingCheck.rawValue, 2, "Use in is drawn second, after the hand pick")
        XCTAssertEqual(trial.choice.filter.displayName, "Bio homework")
        XCTAssertEqual(trial.choice.reason, .useIn(app: "Google Chrome", titleWords: "HW"))
        XCTAssertEqual(trial.choice, FilterAutoSettings.currentPlan(in: defaults).applying(chromeHomework).resolve(text: text))
        let notes = DictationContext(bundleID: "com.google.Chrome", appName: "Google Chrome", windowTitle: "Bio Notes - Google Docs - Google Chrome")
        XCTAssertEqual(try XCTUnwrap(AutoTrial.run(text, context: notes, in: defaults, vocabulary: [])).decidingCheck, .learner)
    }

    func testAnAppAloneCanBeTriedAndTheTriedTitleIsNotSaved() throws {
        turnAutoOn()
        try saveBioHomework()
        let before = try XCTUnwrap(defaults.persistentDomain(forName: suiteName)) as NSDictionary
        let trial = try XCTUnwrap(AutoTrial.run("", context: chromeHomework, in: defaults, vocabulary: []))
        XCTAssertEqual(trial.choice.filter.displayName, "Bio homework")
        let after = try XCTUnwrap(defaults.persistentDomain(forName: suiteName)) as NSDictionary
        XCTAssertEqual(before, after)
    }
}
