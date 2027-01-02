import XCTest
@testable import OpenSuperWhisper

/// A filter's page lists what the filter demands: its Rules card reads
/// every instruction cleanup sends for it, each with its source.
@MainActor
final class FilterInsightTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var savedVocabulary: [VocabularyEntry] = []

    private static let calculus = CustomCleanupFilter(
        name: "Calculus", baseMode: .homework,
        instructions: "Write math notation compactly, with exponents as superscripts.",
        writesDigits: true, triggers: ["derivative", "integral"]
    )

    override func setUp() {
        super.setUp()
        suiteName = testSuiteName("FilterInsightTests")
        defaults = UserDefaults(suiteName: suiteName)
        savedVocabulary = VocabularyStore.load()
    }

    override func tearDown() {
        VocabularyStore.save(savedVocabulary)
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // MARK: What it asks for

    /// The card's list and the request cleanup sends come from one builder:
    /// every card line is in the system prompt the provider receives, and
    /// every sentence of that prompt is on the card, each with its source,
    /// apart from section labels and the <<< >>> delimiters.
    func testTheCardListsEveryRuleTheCleanupRequestSendsWithItsSource() async throws {
        try CustomCleanupFilterStore.upsert(Self.calculus, in: defaults)
        CustomCleanupFilterStore.select(.custom(Self.calculus.id), in: defaults)
        try FilterRules.keep("Use contractions.", for: .filter(Self.calculus), in: defaults)
        FilterRules.suggest(["Number each step."], for: .filter(Self.calculus), in: defaults)
        VocabularyStore.save([VocabularyEntry(spoken: "lopital", replacement: "L'Hôpital")])

        let provider = PromptCapturingProvider()
        let defaults = defaults!
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { true }, providerResolver: { provider },
            bedrockBudgetProvider: { nil },
            filterProvider: { CustomCleanupFilterStore.currentSnapshot(in: defaults) },
            autoConfigProvider: { nil }, failureRecorder: { _ in }
        )
        _ = await pipeline.finalize("the derivative of x squared is two x")
        let prompt = try XCTUnwrap(provider.prompts.first)

        let card = try XCTUnwrap(FilterPage.requestInstructions(for: .custom(Self.calculus.id), in: defaults))
        for instruction in card {
            XCTAssertTrue(prompt.contains(instruction.text), "Sent: \(instruction.text)")
        }
        let ruleLines = prompt.split(separator: "\n").filter { $0.hasPrefix("- ") }.map { String($0.dropFirst(2)) }
        XCTAssertEqual(ruleLines.count, 18, "10 safety, 5 Homework, 2 rules and 1 Vocabulary lines are bullets")
        XCTAssertFalse(prompt.contains("Number each step."), "A suggestion is not a rule")
        for line in ruleLines {
            XCTAssertTrue(card.contains { $0.text == line }, "On the card: \(line)")
        }
        var unlisted = prompt
        for text in card.map(\.text).sorted(by: { $0.count > $1.count }) {
            unlisted = unlisted.replacingOccurrences(of: text, with: "")
        }
        let leftover = Set(unlisted.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
            .subtracting(["", "-", "<<<", ">>>"])
        XCTAssertEqual(leftover, [
            "Safety rules:",
            "Homework mode:",
            "Custom filter \"Calculus\", based on Homework mode. The user saved these style preferences:",
            "The user's vocabulary: names and terms they use, spelled as they want them written.",
        ], "Only section labels are sent without being listed")

        func sources(_ text: String) -> [CleanupInstruction.Source] { card.filter { $0.text.contains(text) }.map(\.source) }
        XCTAssertEqual(sources(Self.calculus.instructions), [.written])
        XCTAssertEqual(sources("writes numerical quantities as digits"), [.digitsSetting])
        XCTAssertEqual(sources("Use contractions"), [.written])
        XCTAssertEqual(sources("L'Hôpital"), [.vocabulary])
        XCTAssertEqual(card.filter { $0.source == .builtIn(.homework) }.count, 5)
        // 10 safety rules, the opening, and the guards after the filter's
        // rules and Vocabulary.
        XCTAssertEqual(card.filter { $0.source == .safety }.count, 13)
        XCTAssertEqual(sources("Return only the final rewritten text."), [.safety])
    }

    /// A built-in filter asks for its own lines, its rules list and the
    /// safety rules.
    func testABuiltInFilterAsksForItsOwnLinesAndItsRules() throws {
        VocabularyStore.save([])
        try FilterRules.keep("Remove the filler word “um”.", for: .mode(.everyday), in: defaults)

        let card = try XCTUnwrap(FilterPage.requestInstructions(for: .builtIn(.everyday), in: defaults))
        // The opening and 10 safety rules, Everyday's 3 lines, the rule and
        // the guard after it.
        XCTAssertEqual(card.map(\.source), Array(repeating: .safety, count: 11) + Array(repeating: .builtIn(.everyday), count: 3)
            + [.written, .safety])
        XCTAssertEqual(card.dropLast().last?.text, "Remove the filler word “um”.")
        XCTAssertNil(FilterPage.requestInstructions(for: .custom(UUID()), in: defaults), "A deleted filter asks for nothing")
    }
}

/// Records each system prompt and returns the transcript unchanged.
private final class PromptCapturingProvider: TranscriptCleanupProviding, @unchecked Sendable {
    let providerID: CleanupProviderID = .ollama
    private(set) var prompts: [String] = []

    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        prompts.append(systemPrompt)
        return CleanupProviderResult(text: transcript, inputTokens: nil, outputTokens: nil, modelID: "captured")
    }
}
