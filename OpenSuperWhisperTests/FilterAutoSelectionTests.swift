import AppKit
import GRDB
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

// Auto filter choice, proven against the shipped selector, store, pipeline,
// queue, History, and views with synthetic fixtures. Recognizer words and
// provider replies are scripted, so this proves the deterministic rules and
// the plumbing, not how well trigger phrases suit real dictations. Nothing
// reaches a microphone, model, paid provider, Keychain, the general
// pasteboard, the user's preferences, or their History, and nothing is shown.

/// A synthetic learned preference for a built-in mode or saved filter.
private func learned(_ kind: LearnedPreference.Kind, mode: CleanupMode, filterID: UUID? = nil) -> LearnedPreference {
    LearnedPreference(
        mode: mode, kind: kind, from: nil, to: nil, origin: .finalEdit, evidence: ["synthetic"], fromLegacyOnly: false,
        learnedAt: Date(), updatedAt: Date(), filterID: filterID
    )
}

/// Synthetic saved filters with trigger phrases.
private enum Fixtures {
    static let calculus = CustomCleanupFilter(
        name: "Calculus", baseMode: .homework, instructions: "Write math notation compactly.", writesDigits: true,
        triggers: ["derivative", "integral", "limit", "calculus"]
    )
    static let spanish = CustomCleanupFilter(
        name: "Spanish class", baseMode: .writing, instructions: "Keep Spanish accents exactly as spoken.",
        triggers: ["subjunctive", "conjugation", "preterite"]
    )
    static let codeReview = CustomCleanupFilter(
        name: "Code review", baseMode: .technical, instructions: "Use backticks around identifiers.",
        triggers: ["pull request", "unit test", "stack trace"]
    )
    static let chemistry = CustomCleanupFilter(
        name: "Chemistry lab", baseMode: .homework, instructions: "Write chemical formulas with subscripts.", writesDigits: true,
        triggers: ["molarity", "titration", "reagent"]
    )
    /// A filter with no phrases: it can only ever be picked by hand.
    static let plain = CustomCleanupFilter(name: "Plain notes", baseMode: .everyday, instructions: "Keep sentences short.")

    static let all = [calculus, spanish, codeReview, chemistry, plain]

    static func config(
        fallback: CapturedFilter = .builtIn(.everyday, learned: [])
    ) -> FilterAutoConfig {
        FilterAutoConfig(
            candidates: all.filter { $0.triggers.count >= FilterTriggers.minimumDistinctHits },
            fallback: fallback
        )
    }

    /// Each contains at most one phrase of any single filter: an ambiguous
    /// word, a repeat of one phrase, one phrase each from two filters, or a
    /// near miss (plural, prefix, split phrase). None may switch filters.
    static let oneHitControls: [String] = [
        "the derivative lawsuit got dismissed this morning",
        "that move was integral to winning the game",
        "there is a limit on how many tickets we can buy",
        "I took calculus years ago and forgot all of it",
        "can you send me the conjugation chart from yesterday",
        "the subjunctive mood of the poem felt heavy",
        "my preterite essay is due tomorrow",
        "please open a pull request when you are ready",
        "the unit test passed on my machine",
        "paste the stack trace into the ticket",
        "molarity came up at trivia night",
        "the titration video went viral",
        "buy more reagent before the lab closes",
        "speed limit signs are posted on the bridge",
        "her contribution was integral to the project",
        "we hit the credit limit again",
        "the derivative work clause in the contract",
        "a pull request for the garden club website",
        "a stack trace showed up in the console",
        "limit limit limit no means no",
        "integral, integral, it's integral",
        "the derivative of the derivative of the joke",
        "the unit test for the derivative",
        "titration and the subjunctive",
        "a pull request about molarity",
        "calculus homework on conjugation",
        "the Limit of my patience",
        "DERIVATIVE markets were calm today",
        "an integral-looking sculpture",
        "reagent, reagent, and more reagent",
        "the preterite and the stack trace",
        "the stack trace from the unit testing run",
        // Near misses with no whole-word phrase at all.
        "derivatives and integrals are plural here",
        "the limitless calculator",
        "unit testing the stack",
        "pull the request back",
        "subjunctives are hard",
        "derivation and integration",
    ]
}

/// The pure selector and trigger rules.
final class FilterAutoSelectorTests: XCTestCase {
    private func resolve(_ text: String, config: FilterAutoConfig = Fixtures.config()) -> FilterChoice {
        FilterAutoSelector.resolve(config, text: text)
    }

    func testTwoDistinctPhrasesOfOneFilterPickIt() {
        let choice = resolve("find the derivative and then the integral of x squared")
        XCTAssertEqual(choice.filter, CleanupFilterSnapshot(filter: Fixtures.calculus))
        XCTAssertEqual(choice.reason, .triggers(["derivative", "integral"]))

        let code = resolve("the unit test failed and the stack trace points at the parser")
        XCTAssertEqual(code.filter.customID, Fixtures.codeReview.id)
        XCTAssertEqual(code.reason, .triggers(["unit test", "stack trace"]))
    }

    func testMatchingIsWholeWordAndIgnoresCaseAccentsAndPunctuation() {
        XCTAssertEqual(resolve("DERIVATIVE, then… Integral!").reason, .triggers(["derivative", "integral"]))
        XCTAssertEqual(resolve("la Dérivative et Intégral").reason, .triggers(["derivative", "integral"]))
        XCTAssertEqual(resolve("a pull-request with a unit test").reason, .triggers(["pull request", "unit test"]))
        XCTAssertEqual(resolve("derivatives and integrals").reason, .fallback, "Plurals are different words")
        XCTAssertEqual(resolve("pull the request, test the unit").reason, .fallback, "A phrase must be contiguous")
    }

    func testOneHitTieAndNoHitKeepTheFallback() {
        let fallback = CapturedFilter.custom(Fixtures.plain)
        let config = Fixtures.config(fallback: fallback)
        XCTAssertEqual(resolve("what a derivative idea", config: config), FilterChoice(filter: fallback.snapshot, reason: .fallback))
        XCTAssertEqual(resolve("nothing specific at all", config: config).reason, .fallback)
        let tie = resolve("the derivative and integral of the titration molarity curve", config: config)
        XCTAssertEqual(tie.reason, .fallback, "Two filters each reaching two phrases is a tie")
        XCTAssertEqual(tie.filter, fallback.snapshot)
        let lopsided = resolve("derivative integral limit and also titration molarity", config: config)
        XCTAssertEqual(lopsided.reason, .fallback, "A tie is any second qualifying filter, never the larger count")
    }

    /// Non-circular: each control is first shown to hold at most one phrase
    /// of any filter, and most hold exactly one, before the selector runs.
    func testThirtyPlusOneHitControlsNeverSwitch() {
        let controls = Fixtures.oneHitControls
        XCTAssertGreaterThanOrEqual(controls.count, 30)
        var withAHit = 0
        for text in controls {
            let words = FilterTriggers.words(text)
            let counts = Fixtures.all.map { FilterTriggers.hits(of: $0.triggers, in: words).count }
            XCTAssertLessThanOrEqual(counts.max() ?? 0, 1, "“\(text)” is a one-hit control")
            if counts.contains(1) { withAHit += 1 }
            let choice = resolve(text)
            XCTAssertEqual(choice.reason, .fallback, "“\(text)” must keep the fallback")
            XCTAssertEqual(choice.filter, CleanupFilterSnapshot.builtIn(.everyday))
        }
        XCTAssertGreaterThanOrEqual(withAHit, 30, "At least 30 controls contain exactly one phrase")
    }

    func testOverlappingPhrasesCountAsOneMention() {
        let overlapping = CustomCleanupFilter(
            name: "Testing", baseMode: .technical, instructions: "Be terse.", triggers: ["unit test", "test", "coverage"]
        )
        let config = FilterAutoConfig(candidates: [overlapping], fallback: .builtIn(.everyday, learned: []))
        XCTAssertEqual(FilterAutoSelector.resolve(config, text: "the unit test is green").reason, .fallback)
        XCTAssertEqual(
            FilterAutoSelector.resolve(config, text: "the unit test is green and so is the test").reason,
            .triggers(["unit test", "test"])
        )
        XCTAssertEqual(
            FilterAutoSelector.resolve(config, text: "unit test coverage").reason,
            .triggers(["unit test", "coverage"])
        )
    }

    func testResolutionIsPureAndRepeatable() {
        let config = Fixtures.config()
        let text = "the preterite and the subjunctive conjugation"
        let first = resolve(text, config: config)
        for _ in 0..<50 { XCTAssertEqual(resolve(text, config: config), first) }
        XCTAssertEqual(first.reason, .triggers(["subjunctive", "conjugation", "preterite"]))
    }

    func testPhraseRulesRefuseTooManyLongCommonAndTakenPhrases() throws {
        XCTAssertEqual(try FilterTriggers.validated(["  Derivative ", "derivative", "", "Integral"], others: []), ["Derivative", "Integral"])
        XCTAssertThrowsError(try FilterTriggers.validated((1...9).map { "term\($0)" }, others: [])) {
            XCTAssertEqual($0 as? CustomCleanupFilterValidationError, .tooManyTriggers)
        }
        XCTAssertThrowsError(try FilterTriggers.validated(["one two three four"], others: [])) {
            XCTAssertEqual($0 as? CustomCleanupFilterValidationError, .triggerTooLong("one two three four"))
        }
        XCTAssertThrowsError(try FilterTriggers.validated([String(repeating: "x", count: 31)], others: []))
        for common in ["the", "and so", "like", "I", "you know", "x"] {
            XCTAssertThrowsError(try FilterTriggers.validated([common], others: []), "“\(common)” is refused") {
                XCTAssertEqual($0 as? CustomCleanupFilterValidationError, .triggerTooCommon(common))
            }
        }
        XCTAssertThrowsError(try FilterTriggers.validated(["Pull-Request"], others: [Fixtures.codeReview])) {
            XCTAssertEqual($0 as? CustomCleanupFilterValidationError, .duplicateTrigger("Pull-Request", otherFilter: "Code review"))
        }
        XCTAssertEqual(FilterTriggers.parse("derivative,  integral ;limit\n,"), ["derivative", "integral", "limit"])
    }

    func testSnapshotsOfAnAutoChoiceCarryTheFilterExactly() {
        let choice = resolve("molarity of the reagent")
        XCTAssertEqual(choice.filter, CleanupFilterSnapshot(filter: Fixtures.chemistry), "Same constructor, same ID and digits flag")
        XCTAssertEqual(choice.filter.customID, Fixtures.chemistry.id)
        XCTAssertEqual(choice.filter.mode, .homework)
    }

    func testReasonAndConfigRoundTripThroughJSON() throws {
        let config = Fixtures.config(fallback: .custom(Fixtures.plain))
        XCTAssertEqual(try JSONDecoder().decode(FilterAutoConfig.self, from: JSONEncoder().encode(config)), config)
        for reason in [FilterChoiceReason.manual, .fallback, .triggers(["a b", "c"])] {
            XCTAssertEqual(try JSONDecoder().decode(FilterChoiceReason.self, from: JSONEncoder().encode(reason)), reason)
        }
        XCTAssertNil(FilterChoiceReason.manual.label, "A filter picked by hand adds nothing to History")
        XCTAssertEqual(FilterChoiceReason.triggers(["derivative", "integral"]).label, "Auto: mentions derivative, integral")
        XCTAssertEqual(FilterChoiceReason.fallback.label, "Auto: unsure")
    }

    func testChoicesCapturedBeforeFiltersLearnedDecodeWithNone() throws {
        var legacy = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(Fixtures.config(fallback: .custom(Fixtures.plain)))
        ) as? [String: Any])
        legacy["filterLearned"] = nil
        let decoded = try JSONDecoder().decode(FilterAutoConfig.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(decoded, Fixtures.config(fallback: .custom(Fixtures.plain)))
        XCTAssertEqual(decoded.filterLearned, [])
        XCTAssertEqual(decoded.fallbackSnapshot, CleanupFilterSnapshot(filter: Fixtures.plain))
    }

    func testAChosenFilterCarriesOnlyItsOwnLearnedPreferences() {
        let mine = learned(.contractions, mode: .homework, filterID: Fixtures.calculus.id)
        let other = learned(.semicolonJoin, mode: .writing, filterID: Fixtures.spanish.id)
        let builtIn = learned(.connectedSentences, mode: .homework)
        var config = Fixtures.config()
        config.filterLearned = [mine, other, builtIn]
        let choice = resolve("find the derivative and then the integral", config: config)
        XCTAssertEqual(choice.filter.customID, Fixtures.calculus.id)
        XCTAssertEqual(choice.filter.learned, [mine], "Never another filter's or a built-in mode's")
        XCTAssertEqual(choice.filter, CleanupFilterSnapshot(filter: Fixtures.calculus, learned: [mine]))
    }
}

/// Saved filters at the new capacity, trigger persistence, and Auto's keys.
final class FilterCollectionStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = testSuiteName("FilterCollectionStoreTests")
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    static func fifty() -> [CustomCleanupFilter] { fiftyFilters }

    private static let fiftyFilters: [CustomCleanupFilter] = {
        (1...50).map { index in
            CustomCleanupFilter(
                name: "Course \(index)",
                baseMode: CleanupMode.allCases[index % CleanupMode.allCases.count],
                instructions: "Rule \(index): use short sentences.",
                writesDigits: index.isMultiple(of: 3),
                triggers: ["topic\(index)a", "topic\(index)b"]
            )
        }
    }()

    func testFiftyFiltersCreateEditDeleteAndRoundTrip() throws {
        XCTAssertEqual(CustomCleanupFilterStore.maximumFilters, 50)
        for filter in Self.fifty() { try CustomCleanupFilterStore.upsert(filter, in: defaults) }
        var loaded = CustomCleanupFilterStore.load(from: defaults)
        XCTAssertEqual(loaded, Self.fifty(), "All 50 round-trip with their phrases, digits, and IDs")

        XCTAssertThrowsError(try CustomCleanupFilterStore.upsert(
            CustomCleanupFilter(name: "Course 51", baseMode: .everyday, instructions: "One too many."), in: defaults
        )) { XCTAssertEqual($0 as? CustomCleanupFilterValidationError, .tooManyFilters) }
        XCTAssertThrowsError(try CustomCleanupFilterStore.upsert(
            CustomCleanupFilter(name: "course 7", baseMode: .everyday, instructions: "Same name."), in: defaults
        )) { XCTAssertEqual($0 as? CustomCleanupFilterValidationError, .duplicateName) }
        XCTAssertThrowsError(try CustomCleanupFilterStore.upsert(
            CustomCleanupFilter(name: "Homework", baseMode: .everyday, instructions: "Reserved."), in: defaults
        ))

        var edited = loaded[24]
        edited.instructions = "Edited rule."
        edited.triggers = ["fresh phrase", "second phrase"]
        try CustomCleanupFilterStore.upsert(edited, in: defaults)
        XCTAssertThrowsError(try CustomCleanupFilterStore.upsert(
            { var other = loaded[3]; other.triggers = ["Fresh Phrase", "unique"]; return other }(), in: defaults
        ), "A phrase already picking another filter is refused")
        loaded = CustomCleanupFilterStore.load(from: defaults)
        XCTAssertEqual(loaded[24], edited, "Full list editable at capacity")

        CustomCleanupFilterStore.delete(id: loaded[0].id, in: defaults)
        XCTAssertEqual(CustomCleanupFilterStore.load(from: defaults).count, 49)
        try CustomCleanupFilterStore.upsert(
            CustomCleanupFilter(name: "Course 51", baseMode: .everyday, instructions: "Now there is room."), in: defaults
        )
        XCTAssertEqual(CustomCleanupFilterStore.load(from: defaults).count, 50)
    }

    func testFiltersSavedBeforePhrasesDecodeWithNoneAndInvalidStoredPhrasesAreDropped() throws {
        let id = UUID()
        let legacy = Data("""
        [{"id":"\(id.uuidString)","name":"Old","baseMode":"everyday","instructions":"Keep it.","writesDigits":true}]
        """.utf8)
        let decoded = CustomCleanupFilterStore.filters(from: legacy)
        XCTAssertEqual(decoded, [CustomCleanupFilter(id: id, name: "Old", baseMode: .everyday, instructions: "Keep it.", writesDigits: true)])
        XCTAssertEqual(decoded.first?.triggers, [])

        let second = UUID()
        let messy = Data("""
        [{"id":"\(id.uuidString)","name":"A","baseMode":"everyday","instructions":"x","triggers":["the","derivative","one two three four","Derivative"]},
         {"id":"\(second.uuidString)","name":"B","baseMode":"technical","instructions":"y","triggers":["derivative","stack trace"]}]
        """.utf8)
        let cleaned = CustomCleanupFilterStore.filters(from: messy)
        XCTAssertEqual(cleaned.map(\.triggers), [["derivative"], ["stack trace"]], "Common, long, repeated, and taken phrases drop; filters stay")
    }

    func testGroupingAndSearchKeepALargeCollectionScannable() {
        let filters = Self.fifty()
        XCTAssertTrue(FilterCollection.isLarge(filters))
        XCTAssertFalse(FilterCollection.isLarge(Array(filters.prefix(8))))
        let groups = FilterCollection.grouped(filters)
        XCTAssertEqual(groups.map(\.mode), CleanupMode.allCases)
        XCTAssertEqual(groups.map(\.filters.count).reduce(0, +), 50, "Every filter is in exactly one group")
        XCTAssertTrue(groups.allSatisfy { group in group.filters.allSatisfy { $0.baseMode == group.mode } })
        XCTAssertEqual(groups[0].filters.prefix(2).map(\.name), ["Course 4", "Course 8"], "Sorted by name, numbers in order")
        XCTAssertEqual(FilterCollection.search(filters, query: "course 17").map(\.name), ["Course 17"])
        XCTAssertEqual(FilterCollection.search(filters, query: "TOPIC33B").map(\.name), ["Course 33"], "Phrases are searchable")
        XCTAssertEqual(FilterCollection.search(filters, query: "rule 44").map(\.name), ["Course 44"])
        XCTAssertEqual(FilterCollection.search(filters, query: "   ").count, 50)
        XCTAssertTrue(FilterCollection.search(filters, query: "nothing like this").isEmpty)
    }

    func testAutoOffAndItsKeysNeverTouchTheHandPickedSelection() throws {
        try CustomCleanupFilterStore.upsert(Fixtures.calculus, in: defaults)
        try CustomCleanupFilterStore.upsert(Fixtures.plain, in: defaults)
        FilterAutoSettings.setEnabled(false, in: defaults)
        CustomCleanupFilterStore.select(.custom(Fixtures.plain.id), in: defaults)
        XCTAssertFalse(FilterAutoSettings.isEnabled(in: defaults))
        XCTAssertNil(FilterAutoSettings.currentConfig(in: defaults))
        XCTAssertEqual(
            FilterAutoSettings.currentPlan(in: defaults),
            .manual(CustomCleanupFilterStore.currentSnapshot(in: defaults)),
            "Off, the plan is exactly the hand-picked snapshot"
        )

        FilterAutoSettings.setEnabled(true, in: defaults)
        XCTAssertEqual(FilterAutoSettings.fallback(in: defaults), .builtIn(.everyday), "Unsure means Everyday, not the hand pick")
        FilterAutoSettings.setFallback(.custom(Fixtures.plain.id), in: defaults)
        XCTAssertEqual(defaults.string(forKey: CustomCleanupFilterStore.selectedIDKey), Fixtures.plain.id.uuidString)
        XCTAssertNotEqual(FilterAutoSettings.enabledKey, CustomCleanupFilterStore.selectedIDKey)
        XCTAssertNotEqual(FilterAutoSettings.fallbackKey, CustomCleanupFilterStore.selectedIDKey)

        // Saving filters, which clears a dangling selected ID, leaves Auto alone.
        var calculus = Fixtures.calculus
        calculus.instructions = "Edited."
        try CustomCleanupFilterStore.upsert(calculus, in: defaults)
        XCTAssertTrue(FilterAutoSettings.isEnabled(in: defaults))
        XCTAssertEqual(defaults.string(forKey: FilterAutoSettings.fallbackKey), CleanupFilterSelection.custom(Fixtures.plain.id).tag)

        // Picking by hand under Auto is for the next dictation only; Auto and its fallback stay.
        CustomCleanupFilterStore.select(.builtIn(.technical), in: defaults)
        XCTAssertTrue(FilterAutoSettings.isEnabled(in: defaults))
        XCTAssertEqual(FilterAutoSettings.nextPick(in: defaults), .builtIn(.technical))
        XCTAssertEqual(FilterAutoSettings.fallback(in: defaults), .custom(Fixtures.plain.id))
        FilterAutoSettings.setEnabled(false, in: defaults)
        FilterAutoSettings.setEnabled(true, in: defaults)
        XCTAssertEqual(FilterAutoSettings.fallback(in: defaults), .custom(Fixtures.plain.id), "A chosen fallback is not overwritten")
    }

    func testDeletedFallbackNeverGuessesAnotherFilter() throws {
        try CustomCleanupFilterStore.upsert(Fixtures.calculus, in: defaults)
        try CustomCleanupFilterStore.upsert(Fixtures.plain, in: defaults)
        try CustomCleanupFilterStore.upsert(Fixtures.spanish, in: defaults)
        FilterAutoSettings.setEnabled(true, in: defaults)
        FilterAutoSettings.setFallback(.custom(Fixtures.plain.id), in: defaults)
        var config = try XCTUnwrap(FilterAutoSettings.currentConfig(in: defaults))
        XCTAssertEqual(config.fallback, .custom(Fixtures.plain))
        XCTAssertEqual(config.candidates.map(\.id), [Fixtures.calculus.id, Fixtures.spanish.id], "Only filters with two or more phrases")

        CustomCleanupFilterStore.delete(id: Fixtures.plain.id, in: defaults)
        config = try XCTUnwrap(FilterAutoSettings.currentConfig(in: defaults))
        XCTAssertEqual(config.fallback, .builtIn(.everyday, learned: []), "A deleted fallback is Everyday")
        XCTAssertEqual(FilterAutoSelector.resolve(config, text: "hello there").reason, .fallback)
        XCTAssertEqual(defaults.string(forKey: FilterAutoSettings.fallbackKey), CleanupFilterSelection.custom(Fixtures.plain.id).tag,
                       "The stored choice is kept, not destroyed")
    }

    func testCapturedConfigIgnoresLaterEdits() throws {
        try CustomCleanupFilterStore.upsert(Fixtures.calculus, in: defaults)
        FilterAutoSettings.setEnabled(true, in: defaults)
        let captured = try XCTUnwrap(FilterAutoSettings.currentConfig(in: defaults))
        var edited = Fixtures.calculus
        edited.triggers = ["vector", "matrix"]
        edited.instructions = "Changed later."
        try CustomCleanupFilterStore.upsert(edited, in: defaults)
        FilterAutoSettings.setFallback(.builtIn(.writing), in: defaults)
        let choice = FilterAutoSelector.resolve(captured, text: "the derivative and the integral")
        XCTAssertEqual(choice.filter.customInstructions, Fixtures.calculus.instructions)
        XCTAssertEqual(FilterAutoSelector.resolve(captured, text: "vector matrix").filter.mode, .everyday)
    }

}

/// Counts every provider request and keeps every prompt.
private final class CountingProvider: TranscriptCleanupProviding {
    let providerID: CleanupProviderID = .ollama
    private let lock = NSLock()
    private(set) var prompts: [String] = []
    private(set) var filters: [CleanupFilterSnapshot] = []

    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        lock.withLock {
            prompts.append(systemPrompt)
            filters.append(filter)
        }
        return CleanupProviderResult(text: transcript.prefix(1).uppercased() + transcript.dropFirst(), inputTokens: 1, outputTokens: 1, modelID: "count")
    }
}

/// The pipeline under Auto: precedence, request counts, and the off path.
final class FilterAutoPipelineTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = testSuiteName("FilterAutoPipelineTests")
        defaults = UserDefaults(suiteName: suiteName)
        for filter in Fixtures.all { _ = try? CustomCleanupFilterStore.upsert(filter, in: defaults) }
        // Auto is on by default; these tests turn it on where they need it.
        FilterAutoSettings.setEnabled(false, in: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func pipeline(_ provider: CountingProvider) -> TranscriptCleanupPipeline {
        let defaults = defaults!
        return TranscriptCleanupPipeline(
            isEnabled: { true },
            providerResolver: { provider },
            vocabularyProvider: { [] },
            bedrockBudgetProvider: { nil },
            filterProvider: { CustomCleanupFilterStore.currentSnapshot(in: defaults) },
            autoConfigProvider: { FilterAutoSettings.currentConfig(in: defaults) },
            failureRecorder: { _ in }
        )
    }

    private static let corpus = [
        "find the derivative and then the integral of x squared",
        "the unit test failed and the stack trace points at the parser",
        "see you at lunch on friday",
        "what a derivative idea",
        "the subjunctive conjugation drill",
    ]

    private var selections: [CleanupFilterSelection] {
        CleanupMode.allCases.map(CleanupFilterSelection.builtIn) + [.custom(Fixtures.calculus.id), .custom(Fixtures.plain.id)]
    }

    private func run(_ text: String) async -> (prompt: String?, text: String, filter: CleanupFilterSnapshot?, reason: FilterChoiceReason?) {
        let provider = CountingProvider()
        let outcome = await pipeline(provider).finalize(text)
        return (provider.prompts.last, outcome.text, outcome.selectedFilter, outcome.filterReason)
    }

    /// Golden: prompts, output, and filter with Auto off from the start
    /// equal those after Auto was on and turned off, with or without a
    /// hand pick waiting, and equal the prompt built straight from the
    /// hand-picked snapshot.
    func testAutoOffIsByteForByteTheHandPickedPath() async throws {
        FilterAutoSettings.setEnabled(false, in: defaults)
        var baseline: [String: [String]] = [:]
        for selection in selections {
            CustomCleanupFilterStore.select(selection, in: defaults)
            for text in Self.corpus {
                let result = await run(text)
                let expected = CleanupPromptBuilder.systemPrompt(filter: CustomCleanupFilterStore.currentSnapshot(in: defaults))
                XCTAssertEqual(result.prompt, expected)
                XCTAssertEqual(result.reason, .manual)
                baseline["\(selection.tag)|\(text)"] = [try XCTUnwrap(result.prompt), result.text, "\(String(describing: result.filter))"]
            }
        }

        for (index, selection) in selections.enumerated() {
            CustomCleanupFilterStore.select(selection, in: defaults)
            FilterAutoSettings.setEnabled(true, in: defaults)
            FilterAutoSettings.setFallback(.builtIn(.writing), in: defaults)
            if !index.isMultiple(of: 2) {
                CustomCleanupFilterStore.select(selection, in: defaults)
            }
            FilterAutoSettings.setEnabled(false, in: defaults)
            XCTAssertFalse(FilterAutoSettings.isEnabled(in: defaults))
            for text in Self.corpus {
                let result = await run(text)
                XCTAssertEqual([result.prompt ?? "", result.text, "\(String(describing: result.filter))"], baseline["\(selection.tag)|\(text)"],
                               "\(selection.tag): “\(text)”")
            }
        }
    }

    /// A saved filter Auto picks uses exactly what the same filter picked by
    /// hand uses, including what it learned, and nothing it did not.
    func testAutoUsesThePickedFiltersLearnedPreferencesLikeAHandPick() async throws {
        let calculusLearned = learned(.contractions, mode: .homework, filterID: Fixtures.calculus.id)
        let spanishLearned = learned(.semicolonJoin, mode: .writing, filterID: Fixtures.spanish.id)
        let plainLearned = learned(.connectedSentences, mode: .everyday, filterID: Fixtures.plain.id)
        let everydayLearned = learned(.noContractions, mode: .everyday)
        LearnedPreferenceStore.save([calculusLearned, spanishLearned, plainLearned, everydayLearned], to: defaults)

        let text = "find the derivative and then the integral of x squared"
        CustomCleanupFilterStore.select(.custom(Fixtures.calculus.id), in: defaults)
        let manual = await run(text)
        XCTAssertEqual(manual.filter?.learned, [calculusLearned])

        FilterAutoSettings.setEnabled(true, in: defaults)
        FilterAutoSettings.setFallback(.builtIn(.everyday), in: defaults)
        let auto = await run(text)
        XCTAssertEqual(auto.reason, .triggers(["derivative", "integral"]))
        XCTAssertEqual(auto.filter, manual.filter)
        XCTAssertEqual(auto.prompt, manual.prompt, "Byte for byte the hand-picked prompt")
        let prompt = try XCTUnwrap(auto.prompt)
        XCTAssertTrue(prompt.contains(calculusLearned.instruction))
        XCTAssertTrue(prompt.contains("Learned preferences for the \"Calculus\" filter"))
        for absent in [spanishLearned, plainLearned, everydayLearned] {
            XCTAssertFalse(prompt.contains(absent.instruction), absent.instruction)
        }

        // Names in no filter's examples, so what Auto learned is unsure too.
        let unsureText = "Wojciechowski Przybylski Szczecin"
        let unsure = await run(unsureText)
        XCTAssertEqual(unsure.reason, .fallback)
        XCTAssertEqual(unsure.filter?.learned, [everydayLearned], "A built-in fallback keeps its mode's own")

        FilterAutoSettings.setFallback(.custom(Fixtures.plain.id), in: defaults)
        let custom = await run(unsureText)
        XCTAssertEqual(custom.filter?.customID, Fixtures.plain.id)
        XCTAssertEqual(custom.filter?.learned, [plainLearned], "A saved fallback keeps its own")

        LearnedPreferenceStore.setLearningEnabled(false, in: defaults)
        let off = await run(text)
        XCTAssertEqual(off.filter?.learned, [], "Learning switched off applies nothing")
    }

    func testRegenerationKeepsOnlyAutoChoicesLearnedPreferencesStillInUse() throws {
        let kept = learned(.contractions, mode: .homework, filterID: Fixtures.calculus.id)
        let switchedOff = learned(.semicolonJoin, mode: .homework, filterID: Fixtures.calculus.id)
        let deleted = learned(.connectedSentences, mode: .everyday, filterID: Fixtures.plain.id)
        let fallbackKept = learned(.noContractions, mode: .everyday)
        let fallbackReset = learned(.inlineEnumeration, mode: .everyday)
        LearnedPreferenceStore.save([kept, switchedOff, deleted, fallbackKept, fallbackReset], to: defaults)
        FilterAutoSettings.setEnabled(true, in: defaults)
        FilterAutoSettings.setFallback(.builtIn(.everyday), in: defaults)
        let captured = try XCTUnwrap(FilterAutoSettings.currentConfig(in: defaults))
        XCTAssertEqual(Set(captured.filterLearned.map(\.id)), [kept.id, switchedOff.id, deleted.id],
                       "Every saved filter's own, since what Auto learned can pick any of them")
        XCTAssertEqual(captured.fallback, .builtIn(.everyday, learned: [fallbackKept, fallbackReset]))

        LearnedPreferenceStore.setEnabled(switchedOff.id, false, in: defaults)
        LearnedPreferenceStore.delete(fallbackReset.id, in: defaults)
        let regenerated = captured.keepingStillActive(in: defaults)
        XCTAssertEqual(Set(regenerated.filterLearned.map(\.id)), [kept.id, deleted.id])
        XCTAssertEqual(regenerated.fallback, .builtIn(.everyday, learned: [fallbackKept]))
        XCTAssertEqual(regenerated.candidates, captured.candidates, "The choices themselves stay as captured")

        let newer = learned(.digits, mode: .homework, filterID: Fixtures.calculus.id)
        LearnedPreferenceStore.save(LearnedPreferenceStore.load(from: defaults) + [newer], to: defaults)
        XCTAssertFalse(captured.keepingStillActive(in: defaults).filterLearned.contains(newer), "Nothing learned after it")
    }

    func testManualPickWinsOverPhrases() async throws {
        CustomCleanupFilterStore.select(.custom(Fixtures.plain.id), in: defaults)
        let provider = CountingProvider()
        let outcome = await pipeline(provider).finalize("the derivative and the integral")
        XCTAssertEqual(outcome.selectedFilter?.customID, Fixtures.plain.id)
        XCTAssertEqual(outcome.filterReason, .manual)
        XCTAssertTrue(try XCTUnwrap(provider.prompts.last).contains(Fixtures.plain.instructions))
    }

    func testAutoChoosesLocallyWithOneRequestPerChunk() async throws {
        FilterAutoSettings.setEnabled(true, in: defaults)
        let words = "find the derivative and then the integral of x squared"
        let first = CountingProvider()
        let firstOutcome = await pipeline(first).finalize(words)
        XCTAssertEqual(firstOutcome.selectedFilter?.customID, Fixtures.calculus.id)
        XCTAssertEqual(firstOutcome.filterReason, .triggers(["derivative", "integral"]))
        XCTAssertEqual(first.prompts.count, TranscriptChunker.chunks(words).count, "No request beyond cleanup's own")
        XCTAssertEqual(first.filters, [try XCTUnwrap(firstOutcome.selectedFilter)])

        let long = Array(repeating: "the derivative and then the integral of the curve keep going.", count: 120).joined(separator: " ")
        XCTAssertGreaterThan(TranscriptChunker.chunks(long).count, 1, "Fixture spans several chunks")
        let provider = CountingProvider()
        let outcome = await pipeline(provider).finalize(long)
        XCTAssertEqual(provider.prompts.count, TranscriptChunker.chunks(long).count)
        XCTAssertTrue(provider.filters.allSatisfy { $0 == CleanupFilterSnapshot(filter: Fixtures.calculus) }, "One choice for every chunk")
        XCTAssertEqual(outcome.filterReason, .triggers(["derivative", "integral"]))

        // Cleanup off: Auto still chooses on this Mac and nothing is sent.
        let off = CountingProvider()
        let disabled = await TranscriptCleanupPipeline(
            isEnabled: { false }, providerResolver: { off }, vocabularyProvider: { [] },
            bedrockBudgetProvider: { nil }, filterProvider: { .builtIn(.everyday) },
            autoConfigProvider: { [defaults] in FilterAutoSettings.currentConfig(in: defaults!) },
            failureRecorder: { _ in }
        ).finalize(words)
        XCTAssertEqual(off.prompts.count, 0)
        XCTAssertEqual(disabled.source, .disabled)
        XCTAssertEqual(disabled.filterReason, .triggers(["derivative", "integral"]))
    }

    func testPhrasesAreReadAfterVocabularyRewrites() async {
        FilterAutoSettings.setEnabled(true, in: defaults)
        let defaults = defaults!
        let provider = CountingProvider()
        let outcome = await TranscriptCleanupPipeline(
            isEnabled: { true }, providerResolver: { provider },
            vocabularyProvider: { [VocabularyEntry(spoken: "tie tray shun", replacement: "titration")] },
            bedrockBudgetProvider: { nil },
            filterProvider: { CustomCleanupFilterStore.currentSnapshot(in: defaults) },
            autoConfigProvider: { FilterAutoSettings.currentConfig(in: defaults) },
            failureRecorder: { _ in }
        ).finalize("the tie tray shun used one reagent")
        XCTAssertEqual(outcome.filterReason, .triggers(["titration", "reagent"]))
    }
}

/// Returns scripted words, optionally holding until released, so the test
/// can edit filters after a dictation is queued and before it is processed.
private final class GatedSpeech: TranscriptionEngine {
    let isModelLoaded = true
    let engineName = "Gated speech"
    var words = ""
    var isReleased = true
    var fails = false

    func initialize() async throws {}
    func getSupportedLanguages() -> [String] { ["en"] }
    func cancelTranscription() {}
    func transcribeAudio(url: URL, settings: OpenSuperWhisper.Settings) async throws -> String {
        while !isReleased { try await Task.sleep(nanoseconds: 5_000_000) }
        if fails { throw TranscriptionError.processingFailed }
        return words
    }
}

/// Cleans the first `cleanedParts` parts to arrive and refuses the rest. The
/// parts arrive side by side, so the count is guarded by a lock.
private final class StoppingCleanup: TranscriptCleanupProviding, @unchecked Sendable {
    private let lock = NSLock()
    let providerID: CleanupProviderID = .bedrock
    var cleanedParts = 0
    var parts = 0
    var isCostStopReached = false

    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        let isCleaned = lock.withLock {
            parts += 1
            return parts <= cleanedParts
        }
        guard isCleaned else { throw BedrockCleanupError.requestFailed(statusCode: 403, message: "synthetic") }
        return CleanupProviderResult(text: transcript, inputTokens: 1, outputTokens: 1, modelID: "scripted")
    }
}

/// What the scripted provider received, and how it replies. URL loading
/// calls it on its own thread, so it is guarded by a lock.
private final class ScriptedReplies: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [(system: String, user: String)] = []
    private var _reply: (String) -> String? = { _ in nil }
    private var _isCleanupOn = true

    var isCleanupOn: Bool {
        get { lock.withLock { _isCleanupOn } }
        set { lock.withLock { _isCleanupOn = newValue } }
    }
    var requests: [(system: String, user: String)] { lock.withLock { _requests } }
    var reply: (String) -> String? {
        get { lock.withLock { _reply } }
        set { lock.withLock { _reply = newValue } }
    }

    func record(system: String, user: String, transcript: String) -> String? {
        lock.withLock {
            _requests.append((system, user))
            return _reply(transcript)
        }
    }
}

/// A stand-in for the Accessibility title read: what it was asked, and one title.
private final class TitleReads: @unchecked Sendable {
    private let lock = NSLock()
    private var _pids: [pid_t] = []
    private let title: String

    init(title: String) { self.title = title }

    var pids: [pid_t] { lock.withLock { _pids } }

    func read(_ pid: pid_t) -> String? {
        lock.withLock { _pids.append(pid) }
        return title
    }
}

/// The real queue, History store, live dictation path, and OpenAI-compatible
/// transport over a scripted URL protocol, reading the host's own per-run
/// preferences, which are saved and restored.
@MainActor
final class FilterAutoQueueAndHistoryTests: XCTestCase {
    private static let savedKeys = [
        CustomCleanupFilterStore.modeKey, CustomCleanupFilterStore.selectedIDKey, CustomCleanupFilterStore.dataKey,
        FilterAutoSettings.enabledKey, FilterAutoSettings.fallbackKey,
        LearnedPreferenceStore.dataKey, LearnedPreferenceStore.enabledKey,
        FilterTrainingStore.dataKey, TypedRuleStore.dataKey,
        FilterAutoSettings.nextPickKey, FilterAutoSettings.mathStarterSavedKey,
    ]
    private var originals: [String: Any?] = [:]
    private var store: RecordingStore!
    private var session: URLSession!
    private var pipeline: TranscriptCleanupPipeline!
    private let replies = ScriptedReplies()
    private var requests: [(system: String, user: String)] { replies.requests }
    private var reply: (String) -> String? {
        get { replies.reply }
        set { replies.reply = newValue }
    }
    private var cleanup: [URL] = []

    override func setUp() async throws {
        try await super.setUp()
        for key in Self.savedKeys {
            originals[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
        for filter in Fixtures.all { try CustomCleanupFilterStore.upsert(filter) }
        CustomCleanupFilterStore.select(.builtIn(.everyday))
        // Auto is on by default, where selecting a filter is a hand pick for
        // the next dictation; these tests start from no pick.
        FilterAutoSettings.setNextPick(nil)
        store = try RecordingStore(
            database: DatabaseQueue(), recordingsDirectory: Recording.recordingsDirectory,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CleanupURLProtocol.self]
        session = URLSession(configuration: configuration)
        let service = OpenAIChatCleanupService(
            providerID: .openAICompatible, baseURL: "https://cleanup.invalid/v1", modelID: "scripted",
            apiKey: "scripted-test", timeout: 5, session: session
        )
        let replies = replies
        CleanupURLProtocol.handler = { request in try Self.handle(request, replies: replies) }
        pipeline = TranscriptCleanupPipeline(
            isEnabled: { replies.isCleanupOn }, providerResolver: { service }, vocabularyProvider: { [] },
            bedrockBudgetProvider: { nil }, failureRecorder: { _ in }
        )
    }

    override func tearDown() async throws {
        session.invalidateAndCancel()
        CleanupURLProtocol.handler = nil
        AppPreferences.shared.fixed = FixedSettings()
        for url in cleanup { try? FileManager.default.removeItem(at: url) }
        for (key, value) in originals {
            if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        try await super.tearDown()
    }

    nonisolated private static func handle(_ request: URLRequest, replies: ScriptedReplies) throws -> (HTTPURLResponse, Data) {
        let body = try XCTUnwrap(Self.body(request))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        let system = messages.first { $0["role"] as? String == "system" }?["content"] as? String ?? ""
        let user = messages.last { $0["role"] as? String == "user" }?["content"] as? String ?? ""
        let transcript = Self.transcript(in: user)
        let text = replies.record(system: system, user: user, transcript: transcript)
            ?? (transcript.prefix(1).uppercased() + transcript.dropFirst() + ".")
        let data = try JSONSerialization.data(withJSONObject: [
            "choices": [["message": ["role": "assistant", "content": text], "finish_reason": "stop"]],
            "usage": ["prompt_tokens": 40, "completion_tokens": 12],
        ])
        return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
    }

    nonisolated private static func transcript(in user: String) -> String {
        for (open, close) in [("<transcript>\n", "\n</transcript>"), ("RAW_TRANSCRIPTION:\n", "")] {
            guard let start = user.range(of: open) else { continue }
            let rest = user[start.upperBound...]
            let end = close.isEmpty ? rest.endIndex : (rest.range(of: close)?.lowerBound ?? rest.endIndex)
            return String(rest[..<end])
        }
        return user
    }

    nonisolated private static func body(_ request: URLRequest) -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    private func queue(_ engine: GatedSpeech) -> TranscriptionQueue {
        TranscriptionQueue(transcriptionService: TranscriptionService(engine: engine), recordingStore: store, cleanupPipeline: pipeline)
    }

    private func queuedAudio() throws -> URL {
        try FileManager.default.createDirectory(at: AudioRecorder.temporaryRecordingsDirectory, withIntermediateDirectories: true)
        let url = AudioRecorder.temporaryRecordingsDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        try Data("synthetic audio".utf8).write(to: url)
        cleanup.append(url)
        return url
    }

    private func settled(_ queue: TranscriptionQueue) async throws -> Recording {
        for _ in 0..<400 {
            if let row = try await store.fetchRecordings(limit: 1, offset: 0).first, !row.isPending, !queue.isProcessing {
                cleanup.append(row.url)
                return row
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let newest = try await store.fetchRecordings(limit: 1, offset: 0).first
        return try XCTUnwrap(newest)
    }

    func testQueuedDictationKeepsTheAutoChoicesCapturedAtEnqueue() async throws {
        FilterAutoSettings.setEnabled(true)
        FilterAutoSettings.setFallback(.custom(Fixtures.plain.id))
        let engine = GatedSpeech()
        engine.words = "find the derivative and then the integral of twenty five"
        engine.isReleased = false
        let queue = queue(engine)
        await queue.addFileToQueue(url: try queuedAudio(), cleanupRequested: true)

        let newest = try await store.fetchRecordings(limit: 1, offset: 0).first
        let pending = try XCTUnwrap(newest)
        XCTAssertNotNil(pending.cleanupFilterAuto, "Auto's choices are stored with the queued row")
        XCTAssertNil(pending.cleanupFilterReason, "Nothing is claimed before the words are known")
        XCTAssertEqual(pending.cleanupFilterName, Fixtures.plain.name, "The provisional filter is the fallback")

        // Edits after enqueue: phrases, fallback, and Auto itself.
        var calculus = Fixtures.calculus
        calculus.triggers = ["vector", "matrix"]
        calculus.instructions = "Edited after the dictation was queued."
        try CustomCleanupFilterStore.upsert(calculus)
        FilterAutoSettings.setFallback(.builtIn(.writing))
        CustomCleanupFilterStore.select(.builtIn(.technical))
        engine.isReleased = true

        var row = try await settled(queue)
        XCTAssertEqual(row.cleanupFilterName, "Calculus")
        XCTAssertEqual(row.cleanupFilterInstructions, Fixtures.calculus.instructions)
        XCTAssertEqual(row.cleanupFilterReason, .triggers(["derivative", "integral"]))
        XCTAssertNil(row.cleanupFilterAuto, "Cleared once the choice is made")
        XCTAssertEqual(row.transcription, "Find the derivative and then the integral of 25.", "Calculus writes digits")
        XCTAssertEqual(requests.count, 1, "One cleanup request, no other")
        XCTAssertTrue(requests[0].system.contains(Fixtures.calculus.instructions))
        let evidence = try await store.dictationSource(for: row.id)
        XCTAssertEqual(evidence?.filterID, Fixtures.calculus.id)
        XCTAssertEqual(evidence?.filterReason, .triggers(["derivative", "integral"]))

        // Regenerate keeps the choice it made, even with Auto now off.
        await queue.requeueRecording(row)
        row = try await settled(queue)
        XCTAssertEqual(row.cleanupFilterName, "Calculus")
        XCTAssertEqual(row.cleanupFilterReason, .triggers(["derivative", "integral"]))
        XCTAssertEqual(requests.count, 2)

        // Regenerate With overrides it by hand; the evidence keeps the original.
        await queue.requeueRecording(row, with: .builtIn(.writing))
        row = try await settled(queue)
        XCTAssertEqual(row.cleanupMode, .writing)
        XCTAssertNil(row.cleanupFilterName)
        XCTAssertEqual(row.cleanupFilterReason, .manual)
        XCTAssertFalse(try XCTUnwrap(requests.last).system.contains(Fixtures.calculus.instructions))
        let original = try await store.dictationSource(for: row.id)
        XCTAssertEqual(original?.filterID, Fixtures.calculus.id)

        await queue.requeueRecording(row, with: .custom(Fixtures.spanish.id))
        row = try await settled(queue)
        XCTAssertEqual(row.cleanupFilterName, Fixtures.spanish.name)
        XCTAssertTrue(try XCTUnwrap(requests.last).system.contains(Fixtures.spanish.instructions))
    }

    func testAutoDictationUsesItsFiltersLearnedPreferencesAndRegenerateDropsRemovedOnes() async throws {
        let contractions = learned(.contractions, mode: .homework, filterID: Fixtures.calculus.id)
        let semicolons = learned(.semicolonJoin, mode: .homework, filterID: Fixtures.calculus.id)
        let spanish = learned(.noContractions, mode: .writing, filterID: Fixtures.spanish.id)
        LearnedPreferenceStore.save([contractions, semicolons, spanish])
        FilterAutoSettings.setEnabled(true)
        let engine = GatedSpeech()
        engine.words = "find the derivative and then the integral of twenty five"
        let queue = queue(engine)
        await queue.addFileToQueue(url: try queuedAudio(), cleanupRequested: true)

        var row = try await settled(queue)
        XCTAssertEqual(row.cleanupFilterName, "Calculus")
        XCTAssertEqual(row.cleanupFilterReason, .triggers(["derivative", "integral"]))
        var system = try XCTUnwrap(requests.last).system
        XCTAssertTrue(system.contains(contractions.instruction))
        XCTAssertTrue(system.contains(semicolons.instruction))
        XCTAssertFalse(system.contains(spanish.instruction), "Never another filter's")
        let evidence = try await store.dictationSource(for: row.id)
        XCTAssertEqual(evidence?.filterID, Fixtures.calculus.id, "Learning later credits the filter Auto picked")
        XCTAssertEqual(Set(evidence?.learnedPreferences.map(\.id) ?? []), [contractions.id, semicolons.id])

        LearnedPreferenceStore.delete(semicolons.id)
        await queue.requeueRecording(row)
        row = try await settled(queue)
        XCTAssertEqual(requests.count, 2)
        system = try XCTUnwrap(requests.last).system
        XCTAssertTrue(system.contains(contractions.instruction))
        XCTAssertFalse(system.contains(semicolons.instruction), "Regenerate never brings back a deleted preference")

        LearnedPreferenceStore.setEnabled(contractions.id, false)
        await queue.requeueRecording(row)
        row = try await settled(queue)
        XCTAssertFalse(try XCTUnwrap(requests.last).system.contains("Learned preferences"), "Nor one switched off")
    }

    /// Regression: a dictation made with Everyday and regenerated with a
    /// saved filter sent none of that filter's learned, kept, or typed rules.
    func testRegenerateWithASavedFilterSendsWhatANewDictationWithItSends() async throws {
        let plain = Fixtures.plain
        let contractions = learned(.contractions, mode: plain.baseMode, filterID: plain.id)
        LearnedPreferenceStore.save([contractions, learned(.percentSign, mode: .everyday)])
        FilterTrainingStore.save([TrainedFile(
            targetKey: LearningTarget.filter(plain).storageKey, name: "Notes.docx", importedAt: Date(), characters: 400,
            partsSent: 1, matchedDictations: 0, contributions: [], reviewed: [],
            rules: [TrainedRule(text: "Put the date first.", status: .approved)]
        )])
        try TypedRuleStore.add("Start each action item with a verb", to: .filter(plain))
        try TypedRuleStore.add("Never use em dashes", to: .mode(.everyday))
        let own = [contractions.instruction, "Put the date first.", "Start each action item with a verb"]
        let engine = GatedSpeech()
        engine.words = "the meeting moved to friday"
        let queue = queue(engine)

        CustomCleanupFilterStore.select(.custom(plain.id))
        await queue.addFileToQueue(url: try queuedAudio(), cleanupRequested: true)
        let madeWithPlain = try await settled(queue)
        let new = try XCTUnwrap(requests.last).system
        for rule in own { XCTAssertTrue(new.contains(rule), rule) }

        CustomCleanupFilterStore.select(.builtIn(.everyday))
        await queue.addFileToQueue(url: try queuedAudio(), cleanupRequested: true)
        var row = try await settled(queue)
        let everyday = try XCTUnwrap(requests.last).system
        XCTAssertTrue(everyday.contains("Never use em dashes"))
        for rule in own { XCTAssertFalse(everyday.contains(rule), rule) }

        await queue.requeueRecording(row, with: .custom(plain.id))
        row = try await settled(queue)
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(try XCTUnwrap(requests.last).system, new)

        // Regenerate keeps the picked filter, less what it no longer has.
        LearnedPreferenceStore.setEnabled(contractions.id, false)
        await queue.requeueRecording(row)
        row = try await settled(queue)
        let again = try XCTUnwrap(requests.last).system
        XCTAssertEqual(requests.count, 4)
        XCTAssertFalse(again.contains(contractions.instruction))
        for rule in own.dropFirst() { XCTAssertTrue(again.contains(rule), rule) }

        for (count, original) in [row, madeWithPlain].enumerated() {
            await queue.requeueRecording(original, with: .builtIn(.everyday))
            _ = try await settled(queue)
            XCTAssertEqual(requests.count, 5 + count)
            XCTAssertEqual(try XCTUnwrap(requests.last).system, everyday)
        }
    }

    /// Regression: the picked filter was recognized by its name, so one that
    /// took another's old name sent the other filter's rules.
    func testRegenerateWithAFilterThatTookAnotherFiltersNameSendsItsOwnRules() async throws {
        var plain = Fixtures.plain
        try TypedRuleStore.add("Rule of the renamed filter", to: .filter(plain))
        CustomCleanupFilterStore.select(.custom(plain.id))
        let engine = GatedSpeech()
        engine.words = "the meeting moved to friday"
        let queue = queue(engine)
        await queue.addFileToQueue(url: try queuedAudio(), cleanupRequested: true)
        let row = try await settled(queue)

        let name = plain.name
        plain.name = "Old notes"
        try CustomCleanupFilterStore.upsert(plain)
        let successor = CustomCleanupFilter(name: name, baseMode: .everyday, instructions: "Keep sentences long.")
        try CustomCleanupFilterStore.upsert(successor)
        try TypedRuleStore.add("Rule of the new filter", to: .filter(successor))

        await queue.requeueRecording(row, with: .custom(successor.id))
        _ = try await settled(queue)
        let system = try XCTUnwrap(requests.last).system
        XCTAssertTrue(system.contains("Rule of the new filter"))
        XCTAssertFalse(system.contains("Rule of the renamed filter"))
    }

    /// Defect found in review: after Regenerate With another filter, the
    /// inspector listed what the first filter had learned beside the picked
    /// filter's name, and the row stayed on the first filter's page.
    func testRegenerateWithMovesTheLearnedRowAndThePageToThePickedFilter() async throws {
        let plain = Fixtures.plain, spanish = Fixtures.spanish
        let contractions = learned(.contractions, mode: plain.baseMode, filterID: plain.id)
        let semicolons = learned(.semicolonJoin, mode: spanish.baseMode, filterID: spanish.id)
        LearnedPreferenceStore.save([contractions, semicolons])
        let engine = GatedSpeech()
        engine.words = "the meeting moved to friday"
        let queue = queue(engine)

        func check(_ step: String, learned: [String], page: RecordingStore.FilterUse) async throws -> Recording {
            let row = try await settled(queue)
            let source = try await store.dictationSource(for: row.id)
            XCTAssertEqual(HistoryInspector.learned(for: row, source: source), learned, step)
            for use in [FilterListing(filter: plain).use, FilterListing(filter: spanish).use, .builtIn(.everyday)] {
                let listed = try await store.recentDictations(by: use, limit: 5).map(\.id)
                XCTAssertEqual(listed, use == page ? [row.id] : [], "\(step): \(use)")
            }
            return row
        }

        CustomCleanupFilterStore.select(.custom(plain.id))
        await queue.addFileToQueue(url: try queuedAudio(), cleanupRequested: true)
        var row = try await check("Made with Plain notes", learned: [contractions.instruction], page: FilterListing(filter: plain).use)

        await queue.requeueRecording(row, with: .custom(spanish.id))
        row = try await check("Regenerated with Spanish class", learned: [semicolons.instruction], page: FilterListing(filter: spanish).use)

        LearnedPreferenceStore.setEnabled(semicolons.id, false)
        await queue.requeueRecording(row)
        row = try await check("Regenerated after the preference was switched off", learned: [], page: FilterListing(filter: spanish).use)

        await queue.requeueRecording(row, with: .builtIn(.everyday))
        _ = try await check("Regenerated with Everyday", learned: [], page: .builtIn(.everyday))
    }

    /// Asked for: after a failed Regenerate "the row's filter, pick and
    /// cleanupLearned go back to the earlier filter together with the text".
    func testAFailedRegenerateWithLeavesTheEarlierFilterInPlace() async throws {
        let plain = Fixtures.plain, spanish = Fixtures.spanish
        let contractions = learned(.contractions, mode: plain.baseMode, filterID: plain.id)
        LearnedPreferenceStore.save([contractions, learned(.semicolonJoin, mode: spanish.baseMode, filterID: spanish.id)])
        CustomCleanupFilterStore.select(.builtIn(.everyday))
        let engine = GatedSpeech()
        engine.words = "the meeting moved to friday"
        let queue = queue(engine)
        await queue.addFileToQueue(url: try queuedAudio(), cleanupRequested: true)
        var row = try await settled(queue)
        await queue.requeueRecording(row, with: .custom(plain.id))
        row = try await settled(queue)
        XCTAssertEqual(row.cleanupLearned, [contractions.instruction])

        func checkUnchanged(_ step: String) async throws {
            let kept = try await settled(queue)
            XCTAssertEqual(kept.transcription, "The meeting moved to friday.", step)
            XCTAssertEqual(kept.status, .completed, step)
            XCTAssertEqual(kept.cleanupFilterName, plain.name, step)
            XCTAssertEqual(kept.cleanupFilterInstructions, plain.instructions, step)
            XCTAssertEqual(kept.cleanupFilterPicked, CleanupFilterSelection.custom(plain.id).tag, step)
            XCTAssertEqual(kept.cleanupLearned, [contractions.instruction], step)
            XCTAssertEqual(kept.cleanupSource, row.cleanupSource, step)
            XCTAssertEqual(queue.regenerationNotices.map(\.id), [row.id], step)
            let onItsPage = try await store.recentDictations(by: FilterListing(filter: plain).use, limit: 5).map(\.id)
            XCTAssertEqual(onItsPage, [row.id], step)
        }

        engine.fails = true
        await queue.requeueRecording(row, with: .custom(spanish.id))
        try await checkUnchanged("The speech model failed")

        engine.fails = false
        engine.words = ""
        await queue.requeueRecording(row, with: .custom(spanish.id))
        try await checkUnchanged("No speech")
        XCTAssertEqual(requests.count, 2, "Neither sent anything")

        engine.words = "the meeting moved to monday"
        reply = { _ in "The meeting moved to May 26." }
        for (step, pick) in [("Its own filter", nil), ("Another filter", CleanupFilterSelection.custom(spanish.id))] {
            await queue.requeueRecording(row, with: pick)
            try await checkUnchanged("Cleanup failed: \(step)")
            let message = queue.regenerationNotices.first?.message ?? ""
            XCTAssertTrue(message.hasSuffix(". Cleanup failed because the reply couldn’t be used. Its text is unchanged."), message)
        }
        reply = { _ in nil }

        engine.words = "the meeting moved to monday"
        await queue.requeueRecording(row)
        row = try await settled(queue)
        XCTAssertEqual(row.transcription, "The meeting moved to monday.")
        XCTAssertTrue(try XCTUnwrap(requests.last).system.contains(plain.instructions), "The next Regenerate uses the filter the row kept")
    }

    /// README's Privacy section: with AI cleanup off, a dictation's text goes
    /// out only when a filter is picked under Regenerate With, which is the person's own yes to one send.
    func testRegenerateSendsNothingWhileCleanupIsOffAndRegenerateWithDoes() async throws {
        let engine = GatedSpeech()
        engine.words = "the meeting moved to friday"
        let queue = queue(engine)
        AppPreferences.shared.meetingCleanupEnabled = true // Must not reach a dictation.
        await queue.addFileToQueue(url: try queuedAudio(), cleanupRequested: true)
        let cleaned = try await settled(queue)
        XCTAssertEqual(requests.count, 1)

        engine.isReleased = false
        await queue.requeueRecording(cleaned)
        replies.isCleanupOn = false
        engine.isReleased = true
        var row = try await settled(queue)
        XCTAssertEqual(requests.count, 1, "Switched off while the Regenerate waited")
        XCTAssertEqual(row.transcription, "the meeting moved to friday")
        XCTAssertEqual(row.cleanupSource, .disabled)
        XCTAssertEqual(
            DictationFacts(recording: row).cleanupBadgeHelp,
            "AI cleanup didn’t run, so this is the recognized text with your vocabulary applied. Regenerate cleans it up while AI cleanup is on.",
            "The text was sent when it was first cleaned up, so nothing says it never left this Mac"
        )

        await queue.requeueRecording(row, with: .custom(Fixtures.spanish.id))
        row = try await settled(queue)
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(try XCTUnwrap(requests.last).system.contains(Fixtures.spanish.instructions))
        XCTAssertEqual(row.cleanupFilterName, Fixtures.spanish.name)

        await queue.requeueRecording(row)
        row = try await settled(queue)
        XCTAssertEqual(requests.count, 2, "The earlier pick was a yes to that one send only")
        XCTAssertEqual(row.transcription, "the meeting moved to friday")
        XCTAssertEqual(row.status, .completed)

        // The row keeps its filter while cleanup is off, without being shown
        // as that filter's work, and is cleaned with it once cleanup is on.
        let page = FilterListing(filter: Fixtures.spanish).use
        var onItsPage = try await store.recentDictations(by: page, limit: 5).map(\.id)
        XCTAssertEqual(onItsPage, [])
        let source = try await store.dictationSource(for: row.id)
        XCTAssertEqual(HistoryInspector.learned(for: row, source: source), [])
        replies.isCleanupOn = true
        await queue.requeueRecording(row)
        row = try await settled(queue)
        XCTAssertEqual(requests.count, 3)
        XCTAssertTrue(try XCTUnwrap(requests.last).system.contains(Fixtures.spanish.instructions))
        XCTAssertEqual(row.transcription, "The meeting moved to friday.")
        onItsPage = try await store.recentDictations(by: page, limit: 5).map(\.id)
        XCTAssertEqual(onItsPage, [row.id])
    }

    /// Sent in four parts, all at once.
    private static let longSpeech = Array(repeating: "we agreed to ship the new version on friday", count: 48).joined(separator: " ")

    private func queue(_ engine: GatedSpeech, _ provider: StoppingCleanup) -> TranscriptionQueue {
        TranscriptionQueue(
            transcriptionService: TranscriptionService(engine: engine), recordingStore: store,
            cleanupPipeline: TranscriptCleanupPipeline(
                isEnabled: { true }, providerResolver: { provider }, vocabularyProvider: { [] },
                bedrockBudgetProvider: { BedrockBudgetStatus(spentUSD: provider.isCostStopReached ? 1 : 0, limitUSD: 1) },
                failureRecorder: { _ in }
            )
        )
    }

    /// Saves a row that had ended this way, then regenerates it with another filter.
    private func regenerateFinished(
        on queue: TranscriptionQueue, _ status: RecordingStatus, _ source: TranscriptCleanupOutcome.Source?,
        disposition: CleanupDisposition? = nil
    ) async throws -> (before: Recording, after: Recording) {
        let id = UUID()
        var row = Recording(
            id: id, timestamp: Date(), fileName: "\(id).wav", transcription: "We agreed to ship on Friday.", duration: 4,
            status: status, progress: 1, cleanupSource: source, cleanupRequested: source != nil && source != .disabled,
            cleanupMode: .everyday, cleanupFilterName: Fixtures.plain.name, cleanupFilterInstructions: Fixtures.plain.instructions,
            cleanupFilterReason: .manual, cleanupLearned: ["Use contractions."]
        )
        row.sourceFileURL = row.url.path
        row.cleanupDisposition = disposition
        try FileManager.default.createDirectory(at: Recording.recordingsDirectory, withIntermediateDirectories: true)
        try Data("synthetic audio".utf8).write(to: row.url)
        try await store.addRecordingSync(row)
        let before = try await store.recording(id)
        await queue.requeueRecording(row, with: .custom(Fixtures.spanish.id))
        let newest = try await settled(queue)
        XCTAssertEqual(newest.id, id)
        let after = try await store.recording(id)
        return (try XCTUnwrap(before), try XCTUnwrap(after))
    }

    /// Asked for: "when only the AI cleanup step of a Regenerate fails, the
    /// recording keeps its old cleaned text, filter and learned preferences and
    /// the existing notice says why". Every way cleanup can end short of whole,
    /// over every kind of finished row.
    func testNoFailedCleanupReplacesAFinishedRow() async throws {
        let provider = StoppingCleanup()
        let engine = GatedSpeech()
        engine.words = Self.longSpeech
        XCTAssertGreaterThan(TranscriptChunker.chunks(engine.words).count, 1, "Sent in parts, so one can fail alone")
        let queue = queue(engine, provider)
        func regenerate(
            _ status: RecordingStatus, _ source: TranscriptCleanupOutcome.Source?
        ) async throws -> (before: Recording, after: Recording) {
            provider.parts = 0
            return try await regenerateFinished(on: queue, status, source)
        }

        let failures: [(cleanedParts: Int, costStop: Bool, reason: String)] = [
            (0, false, "Cleanup failed because the provider rejected the request."),
            (1, false, "Cleanup failed for part of it because the provider rejected the request."),
            (0, true, "This month’s cost stop was reached."),
        ]
        let uncleaned: [TranscriptCleanupOutcome.Source?] = [nil, .disabled, .rawFallback, .budgetLimited, .shortSkipped]
        for failure in failures {
            provider.cleanedParts = failure.cleanedParts
            provider.isCostStopReached = failure.costStop
            for source in [nil] + TranscriptCleanupOutcome.Source.allCases.map(Optional.some) {
                let name = "\(source?.rawValue ?? "not recorded"): \(failure.reason)"
                let (before, after) = try await regenerate(.completed, source)
                let notice = queue.regenerationNotices.first { $0.id == after.id }?.message
                if failure.cleanedParts > 0, uncleaned.contains(source) {
                    XCTAssertEqual(after.cleanupDisposition?.result, .partlyCleaned, "\(name) Some cleanup beats none")
                    XCTAssertEqual(after.cleanupFilterName, Fixtures.spanish.name, name)
                    XCTAssertNil(notice, name)
                } else {
                    XCTAssertTrue(after.hasSameContent(as: before), name)
                    XCTAssertEqual(notice?.hasSuffix(". \(failure.reason) Its text is unchanged."), true, "\(name) \(notice ?? "No notice")")
                    if source == .disabled {
                        XCTAssertEqual(
                            DictationFacts(recording: after).cleanupBadgeHelp,
                            "AI cleanup was off, so this is the recognized text with your vocabulary applied.",
                            "\(name) The text was sent, so nothing says it stayed on this Mac"
                        )
                    }
                }
            }
            // A row that failed before has no text to keep, so it gets the words.
            let (_, after) = try await regenerate(.failed, nil)
            XCTAssertEqual(after.status, .completed, failure.reason)
            XCTAssertTrue(after.transcription.hasPrefix("we agreed to ship the new version on friday"), failure.reason)
            XCTAssertFalse(queue.regenerationNotices.contains { $0.id == after.id }, failure.reason)
        }
    }

    /// The choice made for a recording that is only Partly cleaned: "Save the
    /// retry when a smaller share of its parts failed". Every way a retry sent
    /// in four parts can end, over rows of one to four parts with any of them failed.
    func testAPartlyCleanedRetryIsSavedOnlyWhenASmallerShareOfItFailed() async throws {
        let provider = StoppingCleanup()
        let engine = GatedSpeech()
        engine.words = Self.longSpeech
        XCTAssertEqual(TranscriptChunker.chunks(engine.words).count, 4)
        let queue = queue(engine, provider)
        for parts in 1...4 {
            for failed in 0...parts {
                for failedInRetry in 0...4 {
                    provider.parts = 0
                    provider.cleanedParts = 4 - failedInRetry
                    let (before, after) = try await regenerateFinished(
                        on: queue, .completed, failed == parts ? .rawFallback : .bedrock,
                        disposition: CleanupDisposition(chunks: parts, failedChunks: failed, retries: 0, reason: .rejected)
                    )
                    let name = "\(failed) of \(parts) failed, then \(failedInRetry) of 4"
                    let hasNotice = queue.regenerationNotices.contains { $0.id == after.id }
                    if failedInRetry == 0 || failedInRetry * parts < failed * 4 {
                        XCTAssertEqual(after.cleanupDisposition?.failedChunks, failedInRetry, name)
                        XCTAssertEqual(after.cleanupFilterName, Fixtures.spanish.name, name)
                        XCTAssertFalse(hasNotice, name)
                    } else {
                        XCTAssertTrue(after.hasSameContent(as: before), name)
                        XCTAssertTrue(hasNotice, name)
                    }
                }
            }
        }
    }

    /// Asked for: "Regenerate Transcript on a meeting follows the meeting
    /// switch, Clean up meeting transcripts, as its first transcription does:
    /// on cleans it, off sends nothing, whatever the AI cleanup switch for
    /// dictations says". The switch is now a setting fixed at off. Every value
    /// of the two, over every kind of row.
    func testAMeetingRegenerateFollowsOnlyTheMeetingSetting() async throws {
        enum First: CaseIterable { case cleaned, uncleaned, failed }
        let spoken = "the meeting moved to friday"
        let engine = GatedSpeech()
        engine.words = spoken
        let queue = queue(engine)
        for first in First.allCases {
            for isAICleanupOn in [false, true] {
                for isMeetingCleanupOn in [false, true] {
                    let name = "\(first), AI cleanup \(isAICleanupOn), meeting cleanup \(isMeetingCleanupOn)"
                    CustomCleanupFilterStore.select(.custom(Fixtures.plain.id))
                    engine.fails = first == .failed
                    AppPreferences.shared.meetingCleanupEnabled = first == .cleaned
                    await queue.addFileToQueue(url: try queuedAudio(), mode: .meeting, cleanupRequested: first == .cleaned)
                    var row = try await settled(queue)
                    engine.fails = false
                    CustomCleanupFilterStore.select(.builtIn(.everyday))
                    replies.isCleanupOn = isAICleanupOn

                    func regenerate(meetingCleanup: Bool) async throws {
                        AppPreferences.shared.meetingCleanupEnabled = meetingCleanup
                        let sent = requests.count
                        await queue.requeueRecording(row)
                        row = try await settled(queue)
                        XCTAssertEqual(requests.count - sent, meetingCleanup ? 1 : 0, name)
                        XCTAssertEqual(row.transcription, meetingCleanup ? "The meeting moved to friday." : spoken, name)
                    }
                    try await regenerate(meetingCleanup: isMeetingCleanupOn)
                    if !isMeetingCleanupOn {
                        XCTAssertEqual(
                            DictationFacts(recording: row).cleanupBadgeHelp,
                            "This is the recognized text with your vocabulary applied. Meetings aren’t sent for AI cleanup.",
                            name
                        )
                        try await regenerate(meetingCleanup: true)
                    }
                    // A meeting cleaned before keeps its filter; another takes the one in use.
                    XCTAssertEqual(row.cleanupFilterName, first == .cleaned ? Fixtures.plain.name : nil, name)
                    XCTAssertEqual(requests.last?.system.contains(Fixtures.plain.instructions), first == .cleaned, name)
                }
            }
        }
    }

    /// README's Privacy section: "A meeting's text isn't sent for AI cleanup."
    /// An earlier version saved the ask with the meetings it queued.
    func testAMeetingQueuedToBeCleanedUpIsNotSent() async throws {
        let engine = GatedSpeech()
        engine.words = "the meeting moved to friday"
        let queue = queue(engine)
        await queue.addFileToQueue(url: try queuedAudio(), mode: .meeting, cleanupRequested: true)
        let row = try await settled(queue)
        XCTAssertEqual(requests.count, 0)
        XCTAssertEqual(row.transcription, "the meeting moved to friday")
        XCTAssertEqual(row.cleanupSource, .disabled)
    }

    func testQueuedDictationWithAutoOffKeepsTheHandPickedFilter() async throws {
        CustomCleanupFilterStore.select(.custom(Fixtures.plain.id))
        let engine = GatedSpeech()
        engine.words = "the derivative and the integral"
        let queue = queue(engine)
        await queue.addFileToQueue(url: try queuedAudio(), cleanupRequested: true)
        let row = try await settled(queue)
        XCTAssertEqual(row.cleanupFilterName, Fixtures.plain.name, "Phrases never apply with Auto off")
        XCTAssertEqual(row.cleanupFilterReason, .manual)
        XCTAssertNil(row.cleanupFilterAuto)
    }

    func testLiveDictationRecordsTheAutoChoiceAndTheGuardStillHolds() async throws {
        FilterAutoSettings.setEnabled(true)
        let gate = LatestDictationGate()
        let engine = GatedSpeech()
        var delivered: [String] = []
        let indicator = IndicatorViewModel(
            latestDictationGate: gate, transcriptionService: TranscriptionService(engine: engine),
            recordingStore: store, cleanupPipeline: pipeline,
            delivery: { delivered.append($0); return .pasteSent }
        )
        defer { indicator.cleanup() }

        func dictate(_ words: String) async throws -> (Recording, DictationSource?) {
            engine.words = words
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("FilterAuto-\(UUID().uuidString).wav")
            try Data("synthetic audio".utf8).write(to: url)
            let before = try await store.fetchRecordings(limit: 100, offset: 0).count
            await indicator.finishDictation(audioAt: url, generation: gate.begin(), recordingStartedAt: Date())
            var rows: [Recording] = []
            for _ in 0..<300 {
                rows = try await store.fetchRecordings(limit: 100, offset: 0)
                if rows.count > before { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let row = try XCTUnwrap(rows.first)
            cleanup.append(row.url)
            return (row, try await store.dictationSource(for: row.id))
        }

        var (row, evidence) = try await dictate("the molarity of the reagent was twenty five percent")
        XCTAssertEqual(row.cleanupFilterName, Fixtures.chemistry.name)
        XCTAssertEqual(row.cleanupFilterReason, .triggers(["molarity", "reagent"]))
        XCTAssertEqual(evidence?.filterReason, .triggers(["molarity", "reagent"]))
        XCTAssertEqual(evidence?.filterID, Fixtures.chemistry.id)
        XCTAssertEqual(requests.count, 1, "Auto added no request")
        XCTAssertEqual(row.transcription, "The molarity of the reagent was 25%.")

        // A hostile reply that changes a value is refused for an Auto choice too.
        reply = { _ in "The molarity of the reagent was 26%." }
        (row, _) = try await dictate("the molarity of the reagent was twenty five percent")
        XCTAssertEqual(row.cleanupFilterReason, .triggers(["molarity", "reagent"]))
        XCTAssertNotEqual(row.transcription, "The molarity of the reagent was 26%.", "The numeric guard holds")
        XCTAssertEqual(row.cleanupSource, .rawFallback)

        // A one-hit dictation keeps the fallback, and says so.
        reply = { _ in nil }
        (row, evidence) = try await dictate("we hit the limit on lunch orders")
        XCTAssertEqual(row.cleanupMode, .everyday)
        XCTAssertNil(row.cleanupFilterName)
        XCTAssertEqual(row.cleanupFilterReason, .fallback)
        XCTAssertEqual(evidence?.filterReason, .fallback)
        XCTAssertEqual(HistoryRow(recording: row, searchQuery: "", isPlaying: false, onPlay: {}, onCopy: {}, onDelete: {}, onRegenerate: {})
            .filterChoiceLabel, "Everyday · Auto: unsure")
        XCTAssertEqual(delivered.count, 3)
    }

    // Use in: the window title stays in memory; History records the rule
    // that matched and nothing sends the title.
    private static let bio = CustomCleanupFilter(
        name: "Bio homework", baseMode: .homework, instructions: "Answer each question in full sentences.",
        useIn: [FilterUseRule(bundleID: "com.google.Chrome", appName: "Google Chrome", titleWords: "HW")]
    )
    /// A real Chrome title form with private words the rule does not name.
    private static let privateTitle = "Bio HW 4 grades for Sam - Google Docs - Google Chrome"

    /// Title words are kept lowercased, so the check ignores case; "sam"
    /// and "grades" are in the title and in no dictation these tests make.
    private func assertTitleKeptOut(of row: Recording, file: StaticString = #filePath, line: UInt = #line) async throws {
        func holdsTitle(_ text: String) -> Bool {
            let words = Set(FilterTriggers.words(text))
            return words.contains("sam") || words.contains("grades")
        }
        let saved = String(decoding: try JSONEncoder().encode(row), as: UTF8.self)
        XCTAssertFalse(holdsTitle(saved), "The saved History row holds no title words: \(saved)", file: file, line: line)
        let evidence = try await store.dictationSource(for: row.id)
        let source = String(decoding: try JSONEncoder().encode(evidence), as: UTF8.self)
        XCTAssertFalse(holdsTitle(source), "The saved evidence holds no title words: \(source)", file: file, line: line)
        XCTAssertFalse(requests.contains { holdsTitle($0.system) || holdsTitle($0.user) }, "Nothing sends the title", file: file, line: line)
        let preferences = UserDefaults.standard.dictionaryRepresentation().description.lowercased()
        XCTAssertFalse(preferences.contains("grades for sam"), "Preferences hold no title", file: file, line: line)
    }

    func testQueuedDictationIntoAUseInWindowKeepsTheRuleNeverTheTitle() async throws {
        try CustomCleanupFilterStore.upsert(Self.bio)
        FilterAutoSettings.setEnabled(true)
        let engine = GatedSpeech()
        engine.words = "find the derivative and then the integral of twenty five"
        engine.isReleased = false
        let queue = queue(engine)
        let context = DictationContext(bundleID: "com.google.Chrome", appName: "Google Chrome", windowTitle: Self.privateTitle)
        await queue.addFileToQueue(url: try queuedAudio(), cleanupRequested: true, targetBundleID: context.bundleID, context: context)

        let newest = try await store.fetchRecordings(limit: 1, offset: 0).first
        let pending = try XCTUnwrap(newest)
        XCTAssertNil(pending.cleanupFilterAuto, "Use in is settled at enqueue, so no title-bearing choice waits")
        XCTAssertEqual(pending.cleanupFilterReason, .useIn(app: "Google Chrome", titleWords: "HW"))
        XCTAssertEqual(pending.cleanupFilterName, Self.bio.name)
        engine.isReleased = true

        let row = try await settled(queue)
        XCTAssertEqual(row.cleanupFilterName, Self.bio.name, "Use in beats Calculus' two Auto words")
        XCTAssertEqual(row.cleanupFilterReason, .useIn(app: "Google Chrome", titleWords: "HW"))
        XCTAssertTrue(try XCTUnwrap(requests.last).system.contains(Self.bio.instructions))
        try await assertTitleKeptOut(of: row)
    }

    func testLiveDictationReadsTheTitleOnceAndRecordsOnlyTheRule() async throws {
        try CustomCleanupFilterStore.upsert(Self.bio)
        FilterAutoSettings.setEnabled(true)
        let gate = LatestDictationGate()
        let engine = GatedSpeech()
        engine.words = "find the derivative and then the integral of twenty five"
        let reads = TitleReads(title: Self.privateTitle)
        let indicator = IndicatorViewModel(
            pasteTarget: PasteTarget(pid: 4242, bundleID: "com.google.Chrome", appName: "Google Chrome"),
            latestDictationGate: gate, transcriptionService: TranscriptionService(engine: engine),
            recordingStore: store, cleanupPipeline: pipeline,
            delivery: { _ in .pasteSent },
            windowTitleReader: { reads.read($0) }
        )
        defer { indicator.cleanup() }
        await indicator.readWindowTitle(for: UUID())?.value
        XCTAssertEqual(reads.pids, [4242], "The title is read once, from the app the dictation goes to")

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("FilterUseIn-\(UUID().uuidString).wav")
        try Data("synthetic audio".utf8).write(to: url)
        await indicator.finishDictation(audioAt: url, generation: gate.begin(), recordingStartedAt: Date())
        var rows: [Recording] = []
        for _ in 0..<300 {
            rows = try await store.fetchRecordings(limit: 1, offset: 0)
            if !rows.isEmpty { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let row = try XCTUnwrap(rows.first)
        cleanup.append(row.url)
        XCTAssertEqual(row.cleanupFilterName, Self.bio.name)
        XCTAssertEqual(row.cleanupFilterReason, .useIn(app: "Google Chrome", titleWords: "HW"))
        let evidence = try await store.dictationSource(for: row.id)
        XCTAssertEqual(evidence?.filterReason, .useIn(app: "Google Chrome", titleWords: "HW"))
        XCTAssertEqual(HistoryRow(recording: row, searchQuery: "", isPlaying: false, onPlay: {}, onCopy: {}, onDelete: {}, onRegenerate: {})
            .filterChoiceLabel, "Bio homework · Auto: used in Google Chrome, title has HW")
        try await assertTitleKeptOut(of: row)
    }

    // Review finding: the shared finish step read the title as it began, so a
    // slow app's title that answered while the words were recognized was lost.
    func testATitleThatAnswersDuringRecognitionStillPicksTheUseInFilter() async throws {
        try CustomCleanupFilterStore.upsert(Self.bio)
        FilterAutoSettings.setEnabled(true)
        let gate = LatestDictationGate()
        let engine = GatedSpeech()
        engine.words = "find the derivative and then the integral of twenty five"
        engine.isReleased = false
        let reads = TitleReads(title: Self.privateTitle)
        let indicator = IndicatorViewModel(
            pasteTarget: PasteTarget(pid: 4242, bundleID: "com.google.Chrome", appName: "Google Chrome"),
            latestDictationGate: gate, transcriptionService: TranscriptionService(engine: engine),
            recordingStore: store, cleanupPipeline: pipeline,
            delivery: { _ in .pasteSent },
            windowTitleReader: { reads.read($0) }
        )
        defer { indicator.cleanup() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("FilterUseIn-\(UUID().uuidString).wav")
        try Data("synthetic audio".utf8).write(to: url)

        let finishing = Task { await indicator.finishDictation(audioAt: url, generation: gate.begin(), recordingStartedAt: Date()) }
        await Task.yield()
        await indicator.readWindowTitle(for: UUID())?.value
        engine.isReleased = true
        await finishing.value

        var rows: [Recording] = []
        for _ in 0..<300 {
            rows = try await store.fetchRecordings(limit: 1, offset: 0)
            if !rows.isEmpty { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let row = try XCTUnwrap(rows.first)
        cleanup.append(row.url)
        XCTAssertEqual(row.cleanupFilterName, Self.bio.name)
        XCTAssertEqual(row.cleanupFilterReason, .useIn(app: "Google Chrome", titleWords: "HW"))
    }

    /// The approved answers: a filter picked by hand under Auto is used for
    /// that dictation and teaches Auto, and the window title's words are
    /// saved, as counts, only when the dictation is picked or switched,
    /// never in History.
    func testAHandPickAndALaterSwitchTeachAutoTheTitleWordsHistoryNeverKeeps() async throws {
        FilterAutoSettings.setEnabled(true)
        CustomCleanupFilterStore.select(.builtIn(.technical))
        let auto = AutoLearnedStore.shared
        let gate = LatestDictationGate()
        let engine = GatedSpeech()
        engine.words = "move the quarterly numbers into the shared deck before thursday"
        let reads = TitleReads(title: Self.privateTitle)
        let indicator = IndicatorViewModel(
            pasteTarget: PasteTarget(pid: 4242, bundleID: "com.google.Chrome", appName: "Google Chrome"),
            latestDictationGate: gate, transcriptionService: TranscriptionService(engine: engine),
            recordingStore: store, cleanupPipeline: pipeline,
            delivery: { _ in .pasteSent },
            windowTitleReader: { reads.read($0) }
        )
        defer { indicator.cleanup() }
        await indicator.readWindowTitle(for: UUID())?.value
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("AutoPick-\(UUID().uuidString).wav")
        try Data("synthetic audio".utf8).write(to: url)
        await indicator.finishDictation(audioAt: url, generation: gate.begin(), recordingStartedAt: Date())
        var rows: [Recording] = []
        for _ in 0..<300 {
            rows = try await store.fetchRecordings(limit: 1, offset: 0)
            if !rows.isEmpty { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        var row = try XCTUnwrap(rows.first)
        cleanup.append(row.url)
        defer { auto.removeDictations([row.id]) }
        func taught(_ label: String) -> [AutoLearnedSource] { auto.sources(for: label).filter { $0.recordingID == row.id } }

        XCTAssertEqual(row.cleanupMode, .technical)
        XCTAssertEqual(row.cleanupFilterReason, .manual)
        XCTAssertEqual(taught("technical").map(\.kind), [.picked])
        XCTAssertEqual(taught("technical").first?.bag.apps, ["com.google.chrome": 1])
        XCTAssertEqual(taught("technical").first?.bag.titles["sam"], 1, "The picked dictation's title words, as counts")
        try await assertTitleKeptOut(of: row)

        let queue = queue(engine)
        await queue.requeueRecording(row, with: .builtIn(.writing))
        row = try await settled(queue)
        XCTAssertEqual(row.cleanupMode, .writing)
        XCTAssertEqual(taught("technical"), [], "The switch replaces what the pick taught")
        XCTAssertEqual(taught("writing").map(\.kind), [.switched])
        XCTAssertEqual(taught("writing").first?.bag.titles["sam"], 1, "Remembered from the dictation, not from History")
        try await assertTitleKeptOut(of: row)
    }

    /// Review finding: the cues saved with an Auto choice named the title
    /// words that led it. A dictation Auto picks itself saves no title word;
    /// the reason says only that the window title helped.
    func testATitleThatHelpsAutoChooseIsNamedOnlyAsTheWindowTitle() async throws {
        FilterAutoSettings.setEnabled(true)
        let auto = AutoLearnedStore.shared
        let title = AutoContext(DictationContext(bundleID: "com.google.Chrome", appName: "Google Chrome", windowTitle: Self.privateTitle))
        let taught = (0..<6).map { _ in UUID() }
        for id in taught {
            auto.add(.dictation(.picked, label: "homework", text: "answer the next question in full sentences", context: title, recordingID: id))
        }
        defer { auto.removeDictations(Set(taught)) }
        let gate = LatestDictationGate()
        let engine = GatedSpeech()
        engine.words = "the second part asks about the reading from monday"
        let reads = TitleReads(title: Self.privateTitle)
        let indicator = IndicatorViewModel(
            pasteTarget: PasteTarget(pid: 4242, bundleID: "com.google.Chrome", appName: "Google Chrome"),
            latestDictationGate: gate, transcriptionService: TranscriptionService(engine: engine),
            recordingStore: store, cleanupPipeline: pipeline,
            delivery: { _ in .pasteSent },
            windowTitleReader: { reads.read($0) }
        )
        defer { indicator.cleanup() }
        await indicator.readWindowTitle(for: UUID())?.value
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("AutoTitle-\(UUID().uuidString).wav")
        try Data("synthetic audio".utf8).write(to: url)
        await indicator.finishDictation(audioAt: url, generation: gate.begin(), recordingStartedAt: Date())
        var rows: [Recording] = []
        for _ in 0..<300 {
            rows = try await store.fetchRecordings(limit: 1, offset: 0)
            if !rows.isEmpty { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let row = try XCTUnwrap(rows.first)
        cleanup.append(row.url)

        XCTAssertEqual(row.cleanupMode, .homework)
        guard case .learned(_, _, let cues) = row.cleanupFilterReason else { return XCTFail("\(String(describing: row.cleanupFilterReason))") }
        XCTAssertTrue(cues.contains("window title"), "\(cues)")
        XCTAssertEqual(cues.filter { $0 == "window title" }.count, 1, "Shown once, however many title words led")
        XCTAssertEqual(auto.sources(for: "homework").filter { $0.recordingID == row.id }, [], "Auto's own choice teaches nothing")
        try await assertTitleKeptOut(of: row)
    }

    /// The title is read only for Auto, which learns from its words; with
    /// Auto off nothing reads it, whatever Use in rules a filter has.
    func testWithAutoOffNoTitleIsRead() async throws {
        let reads = TitleReads(title: Self.privateTitle)
        FilterAutoSettings.setEnabled(false)
        try CustomCleanupFilterStore.upsert(CustomCleanupFilter(
            name: "Browser notes", baseMode: .everyday, instructions: "Keep it short.",
            useIn: [FilterUseRule(bundleID: "com.google.Chrome", appName: "Google Chrome")]
        ))
        let indicator = IndicatorViewModel(
            pasteTarget: PasteTarget(pid: 4242, bundleID: "com.google.Chrome", appName: "Google Chrome"),
            recordingStore: store, cleanupPipeline: pipeline,
            windowTitleReader: { reads.read($0) }
        )
        defer { indicator.cleanup() }
        XCTAssertNil(indicator.readWindowTitle(for: UUID()), "Auto is off, so no title is read")
        XCTAssertTrue(reads.pids.isEmpty)
    }

    func testHistoryReadsTheChoiceBackAndLegacyRowsShowNothingNew() async throws {
        let id = UUID()
        let auto = Recording(
            id: id, timestamp: Date(), fileName: "\(id).wav", transcription: "Done.", duration: 1, status: .completed,
            progress: 1, sourceFileURL: nil, cleanupSource: .ollama, cleanupMode: .homework, cleanupFilterName: "Calculus",
            cleanupFilterReason: .triggers(["derivative", "integral"])
        )
        let legacyID = UUID()
        let legacy = Recording(
            id: legacyID, timestamp: Date().addingTimeInterval(-10), fileName: "\(legacyID).wav", transcription: "Old.",
            duration: 1, status: .completed, progress: 1, sourceFileURL: nil, cleanupSource: .ollama, cleanupMode: .everyday
        )
        try await store.addRecordingSync(auto)
        try await store.addRecordingSync(legacy)
        let rows = try await store.fetchRecordings(limit: 10, offset: 0)
        XCTAssertEqual(rows.first { $0.id == id }?.cleanupFilterReason, .triggers(["derivative", "integral"]))
        XCTAssertNil(rows.first { $0.id == legacyID }?.cleanupFilterReason)
        func label(_ row: Recording) -> String? {
            HistoryRow(recording: row, searchQuery: "", isPlaying: false, onPlay: {}, onCopy: {}, onDelete: {}, onRegenerate: {}).filterChoiceLabel
        }
        XCTAssertEqual(label(try XCTUnwrap(rows.first { $0.id == id })), "Calculus · Auto: mentions derivative, integral")
        XCTAssertNil(label(try XCTUnwrap(rows.first { $0.id == legacyID })))
        var manual = auto
        manual.cleanupFilterReason = .manual
        XCTAssertNil(label(manual), "A hand-picked filter adds no label")
    }
}

/// The menu bar's Filter menu at both collection sizes.
@MainActor
final class DictationModeMenuTests: XCTestCase {
    private final class Target: NSObject {
        @objc func select(_ sender: Any?) {}
        @objc func auto() {}
        @objc func manage() {}
    }

    private func menu(_ filters: [CustomCleanupFilter], isAuto: Bool, selection: CleanupFilterSelection) -> NSMenu {
        let menu = NSMenu()
        let target = Target()
        DictationModeMenu.populate(
            menu, filters: filters, isAuto: isAuto, selection: selection, fallback: .builtIn(.writing), target: target,
            select: #selector(Target.select(_:)), selectAuto: #selector(Target.auto), manage: #selector(Target.manage)
        )
        return menu
    }

    func testFewFiltersStayFlatAndAutoIsChecked() {
        let filters = Array(Fixtures.all.prefix(3))
        let flat = menu(filters, isAuto: true, selection: .custom(filters[0].id))
        let titles = flat.items.filter { !$0.isSeparatorItem }.map(\.title)
        XCTAssertEqual(titles, ["Auto"] + CleanupMode.allCases.map(\.displayName) + filters.map(\.name) + ["Manage Filters…"])
        XCTAssertEqual(flat.items.filter { $0.state == .on }.map(\.title), ["Auto"], "Under Auto nothing else is checked")
        XCTAssertTrue(flat.items[0].toolTip?.contains("Writing") == true)
        XCTAssertTrue(flat.items.allSatisfy { $0.submenu == nil })

        let manual = menu(filters, isAuto: false, selection: .custom(filters[1].id))
        XCTAssertEqual(manual.items.filter { $0.state == .on }.map(\.title), [filters[1].name])
    }

    func testFiftyFiltersMoveIntoSubmenusByBaseMode() {
        let filters = FilterCollectionStoreTests.fifty()
        let large = menu(filters, isAuto: false, selection: .custom(filters[10].id))
        let groups = large.items.filter { $0.submenu != nil }
        XCTAssertEqual(groups.map(\.title), FilterCollection.grouped(filters).map { "Based on \($0.mode.displayName) (\($0.filters.count))" })
        XCTAssertLessThan(large.items.count, 16, "The top level stays short")
        XCTAssertEqual(groups.flatMap { $0.submenu?.items ?? [] }.count, 50, "Every filter is reachable")
        XCTAssertEqual(groups.filter { $0.state == .mixed }.count, 1, "The group holding the filter in use is marked")
        XCTAssertEqual(groups.flatMap { $0.submenu?.items ?? [] }.filter { $0.state == .on }.map(\.title), [filters[10].name])
        XCTAssertEqual(groups.first?.submenu?.items.first?.representedObject as? String,
                       CleanupFilterSelection.custom(FilterCollection.grouped(filters)[0].filters[0].id).tag)
    }
}

/// Offscreen renders of the picker, Settings card, editor, Auto settings,
/// and a History row at both collection sizes, in light and dark.
@MainActor
final class FilterCollectionLayoutTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = testSuiteName("FilterCollectionLayoutTests")
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func render(_ view: some View, name: String, width: CGFloat = 560) throws {
        for scheme in [ColorScheme.light, .dark] {
            let content = view
                .padding()
                .frame(width: width)
                .background(Color(.windowBackgroundColor))
                .environment(\.colorScheme, scheme)
                .defaultAppStorage(defaults)
            let host = NSHostingView(rootView: content)
            let size = host.fittingSize
            XCTAssertGreaterThan(size.height, 20)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: width, height: size.height),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            window.contentView = host
            host.frame = NSRect(x: 0, y: 0, width: width, height: size.height)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
            attachment.name = "\(name)-\(scheme == .dark ? "dark" : "light")"
            attachment.lifetime = .keepAlways
            add(attachment)
            if let directory = ProcessInfo.processInfo.environment["WORKFLOW_RENDER_DIR"] {
                try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(attachment.name ?? name).png"))
            }
            XCTAssertFalse(window.isVisible, "Visual verification must stay offscreen")
            window.contentView = nil
        }
    }

    func testFiltersOverviewWithFiftyFiltersSearches() throws {
        CustomCleanupFilterStore.save(FilterCollectionStoreTests.fifty(), to: defaults)
        let host = OffscreenHost(
            FiltersOverviewPage(writingFilter: WritingFilterPreferences(), onOpen: { _ in }).frame(height: 900).defaultAppStorage(defaults),
            size: CGSize(width: 560, height: 3_600)
        )
        let fields = host.allViews().compactMap { $0 as? NSTextField }.filter(\.isEditable)
        XCTAssertTrue(fields.contains { $0.placeholderString?.hasPrefix("Search 50 filters") == true }, "Search appears past eight filters")
        try render(FiltersOverviewPage(writingFilter: WritingFilterPreferences(), onOpen: { _ in }).frame(height: 900), name: "filters-card-large")
    }

    func testFiltersOverviewSmallAndEditorShowPhrases() throws {
        CustomCleanupFilterStore.save(Array(Fixtures.all.prefix(3)), to: defaults)
        let overview = OffscreenHost(
            FiltersOverviewPage(writingFilter: WritingFilterPreferences(), onOpen: { _ in }).frame(height: 900).defaultAppStorage(defaults),
            size: CGSize(width: 560, height: 900)
        )
        XCTAssertFalse(overview.allViews().compactMap { $0 as? NSTextField }.contains { $0.placeholderString?.hasPrefix("Search") == true },
                       "No search for a short list")
        try render(FiltersOverviewPage(writingFilter: WritingFilterPreferences(), onOpen: { _ in }).frame(height: 900), name: "filters-card-small")
        var draft = Fixtures.chemistry
        draft.id = UUID()
        draft.name = "Organic chemistry"
        draft.triggers = ["alkene", "benzene ring"]
        let editor = OffscreenHost(
            FilterEditor(draft: draft) { _ in }.defaultAppStorage(defaults),
            size: CGSize(width: 560, height: 900)
        )
        let phraseField = editor.allViews().compactMap { $0 as? NSTextField }.first { $0.stringValue == "alkene, benzene ring" }
        XCTAssertNotNil(phraseField, "The editor shows the draft's phrases")
        try render(FilterEditor(draft: draft) { _ in }, name: "filters-editor-phrases")
    }

    func testAutoSettingsAndHistoryRowRender() throws {
        CustomCleanupFilterStore.save(Fixtures.all, to: defaults)
        defaults.set(true, forKey: FilterAutoSettings.enabledKey)
        defaults.set(CleanupFilterSelection.custom(Fixtures.plain.id).tag, forKey: FilterAutoSettings.fallbackKey)
        try render(AutoFilterSettingsGroup(writingFilter: WritingFilterPreferences()), name: "filters-auto-settings")

        let id = UUID()
        let row = Recording(
            id: id, timestamp: Date(timeIntervalSince1970: 1_790_000_000), fileName: "\(id).wav",
            transcription: "Find the derivative of x² and then the integral from 0 to 1.", duration: 7, status: .completed,
            progress: 1, sourceFileURL: nil, cleanupSource: .ollama, cleanupMode: .homework, cleanupFilterName: "Calculus",
            cleanupFilterReason: .triggers(["derivative", "integral"])
        )
        try render(
            HistoryRow(
                recording: row, searchQuery: "", isPlaying: false, onPlay: {}, onCopy: {}, onDelete: {}, onRegenerate: {},
                onRegenerateWith: { _ in }, regenerationFilters: Fixtures.all
            ),
            name: "filters-history-auto"
        )
    }
}

/// The assistant may propose phrases inside its existing review-then-save flow.
@MainActor
final class FilterAssistantTriggerTests: XCTestCase {
    /// The saved Calculus fixture's words, as a draft under review.
    private static let calculus = FilterAssistantProposal(
        name: Fixtures.calculus.name, baseMode: Fixtures.calculus.baseMode, instructions: Fixtures.calculus.instructions,
        writesDigits: Fixtures.calculus.writesDigits, triggers: Fixtures.calculus.triggers
    )

    private func reply(_ filter: [String: Any]) throws -> FilterAssistantProposal {
        let data = try JSONSerialization.data(withJSONObject: ["message": "Here is a draft.", "filter": filter])
        return try FilterAssistantPrompt.parse(String(decoding: data, as: UTF8.self))
    }

    func testProposalCarriesValidPhrasesAndOlderRepliesStillParse() throws {
        let base: [String: Any] = ["name": "Calculus", "base_mode": "homework", "instructions": "Write math compactly.", "digits": true]
        XCTAssertEqual(try reply(base).triggers, [], "Replies without phrases still parse")
        var withPhrases = base
        withPhrases["triggers"] = ["derivative", "Integral", "derivative"]
        XCTAssertEqual(try reply(withPhrases).triggers, ["derivative", "Integral"])
        for bad: Any in [["the", "derivative"], ["one two three four"], "derivative", [1, 2], (1...9).map { "term\($0)" }] {
            var invalid = base
            invalid["triggers"] = bad
            XCTAssertThrowsError(try reply(invalid), "\(bad) is rejected whole, never trimmed")
        }
        XCTAssertTrue(FilterAssistantPrompt.systemPrompt.contains("\"triggers\""))
    }

    func testRevisingADraftKeepsItsPhrasesInTheRequest() {
        var draft = Self.calculus
        let message = FilterAssistantPrompt.userMessage(request: "Add more hyphens", example: nil, currentDraft: draft)
        XCTAssertTrue(message.contains("ITS TRIGGER PHRASES:\n<<<\nderivative, integral, limit, calculus\n>>>"))
        draft.triggers = []
        let plain = FilterAssistantPrompt.userMessage(request: "Add more hyphens", example: nil, currentDraft: draft)
        XCTAssertFalse(plain.contains("TRIGGER"), "Drafts without phrases send none")
    }

    func testSavingAProposalStoresItsPhrasesAndAPhraseConflictIsReported() throws {
        let suite = testSuiteName("FilterAssistantTriggerTests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try CustomCleanupFilterStore.upsert(Fixtures.codeReview, in: defaults)
        let session = FilterAssistantSession(defaults: defaults)
        session.proposal = FilterAssistantProposal(
            name: "Calculus", baseMode: .homework, instructions: "Write math compactly.", triggers: ["derivative", "integral"]
        )
        let saved = try XCTUnwrap(session.save())
        XCTAssertEqual(saved.triggers, ["derivative", "integral"])

        let conflicting = FilterAssistantSession(defaults: defaults)
        conflicting.proposal = FilterAssistantProposal(
            name: "Reviews", baseMode: .technical, instructions: "Be terse.", triggers: ["stack trace", "diff"]
        )
        XCTAssertNil(conflicting.save())
        XCTAssertEqual(conflicting.errorMessage, "“stack trace” already picks “Code review”. Each phrase can pick only one filter.")
    }

    /// Replies the assistant gives in order; each is the raw reply text.
    private final class ScriptedDrafter: CleanupChatCompleting {
        let providerID = CleanupProviderID.ollama
        var replies: [String]
        private(set) var requests: [ProviderChatRequest] = []
        init(_ replies: [String]) { self.replies = replies }
        func complete(_ request: ProviderChatRequest) async throws -> CleanupProviderResult {
            requests.append(request)
            return CleanupProviderResult(text: replies.removeFirst(), inputTokens: 10, outputTokens: 10, modelID: "local")
        }
    }

    private func rawReply(_ filter: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["message": "Updated.", "filter": filter], options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    /// Sends one revision of `draft` and returns the session holding the reply.
    private func revise(
        _ draft: FilterAssistantProposal, reply: String, defaults: UserDefaults
    ) async throws -> (FilterAssistantSession, ScriptedDrafter) {
        let drafter = ScriptedDrafter([reply])
        let session = FilterAssistantSession(
            destination: CleanupProviderDestination(providerID: .ollama, model: "m", isOnThisMac: true),
            chatResolver: { drafter }, budgetProvider: { nil }, defaults: defaults
        )
        session.proposal = draft
        session.request = "Also hyphenate compound adjectives."
        session.send()
        for _ in 0..<400 where session.isGenerating { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertFalse(session.isGenerating)
        XCTAssertNil(session.errorMessage)
        return (session, drafter)
    }

    /// A revision reply that leaves out "triggers" or "digits" did not ask to
    /// change them, so the draft's Auto phrases and digit setting stay.
    func testRevisingWithAReplyThatOmitsPhrasesOrDigitsKeepsTheDrafts() async throws {
        let suite = testSuiteName("FilterAssistantTriggerTests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let omitted: [String: Any] = [
            "name": "Calculus", "base_mode": "homework", "instructions": "Write math compactly. Hyphenate compound adjectives."
        ]
        for filter in [omitted, omitted.merging(["triggers": NSNull()]) { $1 }] {
            CustomCleanupFilterStore.save([], to: defaults)
            let (session, drafter) = try await revise(Self.calculus, reply: try rawReply(filter), defaults: defaults)
            XCTAssertTrue(drafter.requests[0].messages[0].content.contains("ITS TRIGGER PHRASES"))
            XCTAssertEqual(session.proposal?.triggers, Fixtures.calculus.triggers, "The reviewed draft shows the phrases it will save")
            XCTAssertEqual(session.proposal?.writesDigits, true)
            let saved = try XCTUnwrap(session.save())
            XCTAssertEqual(saved.triggers, Fixtures.calculus.triggers)
            XCTAssertTrue(saved.writesDigits)
            XCTAssertEqual(saved.instructions, "Write math compactly. Hyphenate compound adjectives.")
        }
    }

    /// The baseline is the draft as the person last edited it, and an
    /// explicit list (even an empty one) is a deliberate, reviewable change.
    func testRevisionsKeepTheEditedDraftAndHonorAnExplicitList() async throws {
        let suite = testSuiteName("FilterAssistantTriggerTests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let base: [String: Any] = ["name": "Calculus", "base_mode": "homework", "instructions": "Write math compactly."]

        var edited = Self.calculus
        edited.triggers = ["derivative", "antiderivative"]
        edited.writesDigits = false
        let (kept, keptDrafter) = try await revise(edited, reply: try rawReply(base), defaults: defaults)
        XCTAssertTrue(keptDrafter.requests[0].messages[0].content.contains("derivative, antiderivative"))
        XCTAssertEqual(kept.proposal?.triggers, ["derivative", "antiderivative"])
        XCTAssertEqual(kept.proposal?.writesDigits, false)

        var cleared = base
        cleared["triggers"] = [String]()
        cleared["digits"] = false
        let (explicit, _) = try await revise(Self.calculus, reply: try rawReply(cleared), defaults: defaults)
        XCTAssertEqual(explicit.proposal?.triggers, [], "An explicit empty list is shown for review, then saved")
        XCTAssertEqual(explicit.proposal?.writesDigits, false)
        XCTAssertEqual(try XCTUnwrap(explicit.save()).triggers, [])

        // A new filter has nothing to keep: omission still means none and false.
        let parsed = try FilterAssistantPrompt.parse(try rawReply(base))
        XCTAssertEqual(parsed.triggers, [])
        XCTAssertFalse(parsed.writesDigits)
    }
}
