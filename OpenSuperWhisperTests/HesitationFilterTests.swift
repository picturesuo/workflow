import XCTest
@testable import OpenSuperWhisper

/// The ask: "If I say um it should not be in there", in every filter and when
/// cleanup fails. The lines keep the shape of real dictations a cleanup model
/// left the sound in; their subjects are changed.
final class HesitationFilterTests: XCTestCase {
    private func assertWrites(_ cases: [(String, String)], file: StaticString = #filePath, line: UInt = #line) {
        for (spoken, written) in cases {
            XCTAssertEqual(HesitationFilter.apply(spoken, spoken: spoken), written, "From: \(spoken)", file: file, line: line)
        }
    }

    func testTheSoundGoesAndTheSentenceAroundItIsRepaired() {
        assertWrites([
            ("Here um Yeah, we should name the club first.", "Here yeah, we should name the club first."),
            ("Okay, um wanna turn to the second page later on.", "Okay, wanna turn to the second page later on."),
            ("Update the workers. um whatever is newest. Um you can bring that up.", "Update the workers. Whatever is newest. You can bring that up."),
            ("I was just trying to clear um. Would have worked.", "I was just trying to clear. Would have worked."),
            ("Is it ready? Um Yeah, open the page, uh, for me", "Is it ready? Yeah, open the page, for me"),
            ("Two keys. Um Um I mean the shortcut, er, thing, umm, erm, uhm, uhh.", "Two keys. I mean the shortcut, thing."),
            ("Whether it froze. Hmm. Understand?", "Whether it froze. Understand?"),
            ("Um... it works, I think uh", "It works, I think"),
            ("Um, uh.", ""),
        ])
    }

    func testASentenceEndAfterASymbolOrAClosingMarkStays() {
        assertWrites([
            ("It grew 50% um. Then it fell.", "It grew 50%. Then it fell."),
            ("It grew (a lot) um. Then it fell.", "It grew (a lot). Then it fell."),
            ("He called it “done” um. Then he left.", "He called it “done”. Then he left."),
            ("“It fell.” Um. Then it rose.", "“It fell.” Then it rose."),
            ("He asked \"why?\" um and left.", "He asked \"why?\" and left."),
        ])
    }

    func testAOneLetterAnswerOrVariableKeepsItsCase() {
        assertWrites([
            ("The answer is, um, A.", "The answer is, A."),
            ("Pick um A or B.", "Pick A or B."),
            ("Um, x equals two.", "x equals two."),
            ("I met um A friend.", "I met a friend."),
            ("Um, a friend called.", "A friend called."),
        ])
    }

    func testWordsThatOnlyLookLikeTheSoundStay() {
        let kept = "Uh-huh, mm-hmm. Take the ER exit to UH, open um.txt, and err on the side of a summer album."
        assertWrites([
            (kept + " Um", kept),
            ("Uh huh, that works, um, well.", "Uh huh, that works, well."),
            ("Mm hmm, that um works.", "Mm hmm, that works."),
            ("Uh oh, I think we lost the file.", "Uh oh, I think we lost the file."),
            ("Um, uh oh, the, uh, page is gone.", "Uh oh, the, page is gone."),
            ("Uh, open the page.", "Open the page."),
            ("Say \"um\" less, um, okay?", "Say \"um\" less, okay?"),
            ("Open um iPhone settings and read um The Hobbit.", "Open iPhone settings and read The Hobbit."),
        ])
        for spoken in ["It is five micrometers thick.", "It is, um, five micrometers thick."] {
            XCTAssertEqual(HesitationFilter.apply("It is 5 um thick.", spoken: spoken), "It is 5 um thick.")
        }
        XCTAssertEqual(HesitationFilter.apply("It is 5, um, microns.", spoken: "It is five, um, microns."), "It is 5, microns.")
    }

    func testLineBreaksStay() {
        assertWrites([("First point.\n\num second point\n- Uh, milk", "First point.\n\nSecond point\n- Milk")])
    }

    func testOtherLanguagesKeepTheirWords() {
        let german = "Er fährt um acht Uhr nach Hause und ruft dann seine Mutter an."
        XCTAssertFalse(HesitationFilter.applies(toLanguage: "de", text: german))
        XCTAssertFalse(HesitationFilter.applies(toLanguage: "auto", text: german))
        XCTAssertTrue(HesitationFilter.applies(toLanguage: "auto", text: "Um, I think we should leave at eight and call them later."))
        XCTAssertTrue(HesitationFilter.applies(toLanguage: "en", text: "Um."))
    }

    // MARK: - Through the pipeline

    /// Replies as Nova Micro did: the words back, the sound still in them.
    private final class LeavesTheSound: TranscriptCleanupProviding {
        var providerID: CleanupProviderID = .ollama
        var prompts: [String] = []
        var fails = false

        func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
            prompts.append(systemPrompt)
            if fails { throw URLError(.notConnectedToInternet) }
            return CleanupProviderResult(text: transcript, inputTokens: 1, outputTokens: 1, modelID: "fixture")
        }
    }

    private let spoken = "Okay, um wanna turn to the second page later on."
    private let written = "Okay, wanna turn to the second page later on."

    private func pipeline(
        _ provider: LeavesTheSound, enabled: Bool = true, budget: BedrockBudgetStatus? = nil, language: String = "en"
    ) -> TranscriptCleanupPipeline {
        TranscriptCleanupPipeline(
            isEnabled: { enabled }, providerResolver: { provider }, vocabularyProvider: { [] }, appRuleProvider: { _ in nil },
            bedrockBudgetProvider: { budget }, trainedRulesProvider: { _ in [] }, typedRulesProvider: { _ in [] },
            autoConfigProvider: { nil }, languageProvider: { language }, failureRecorder: { _ in }
        )
    }

    func testEveryFilterSendsTheRuleAndReturnsNoSound() async {
        let filters = CleanupMode.allCases.map { CleanupFilterSnapshot.builtIn($0) }
            + [CleanupFilterSnapshot(filter: CustomCleanupFilterStore.mathStarter)]
        for filter in filters {
            let provider = LeavesTheSound()
            let outcome = await pipeline(provider).finalize(spoken, filterOverride: filter)
            XCTAssertEqual(outcome.source, .ollama, filter.displayName)
            XCTAssertEqual(outcome.text, written, filter.displayName)
            XCTAssertEqual(outcome.cleanupInput, spoken, "Learning still sees what was heard")
            XCTAssertEqual(provider.prompts.count, 1)
            XCTAssertTrue(
                CleanupPromptBuilder.instructions(filter: filter).contains {
                    $0.source == .safety && $0.text.contains("hesitation sounds") && provider.prompts[0].contains($0.text)
                },
                filter.displayName
            )
        }
    }

    func testAnySkippedCleanupReturnsNoSoundUnlessCleanupIsOff() async {
        let failing = LeavesTheSound()
        failing.fails = true
        let failed = await pipeline(failing).finalize(spoken, filterOverride: .builtIn(.everyday))
        XCTAssertEqual(failed.source, .rawFallback)
        XCTAssertEqual(failed.text, written)

        let paid = LeavesTheSound()
        paid.providerID = .bedrock
        let limited = await pipeline(paid, budget: BedrockBudgetStatus(spentUSD: 1, limitUSD: 1))
            .finalize(spoken, filterOverride: .builtIn(.everyday))
        XCTAssertEqual(limited.source, .budgetLimited)
        XCTAssertEqual(limited.text, written)

        let off = await pipeline(LeavesTheSound(), enabled: false).finalize(spoken, filterOverride: .builtIn(.everyday))
        XCTAssertEqual(off.source, .disabled)
        XCTAssertEqual(off.text, spoken)

        let german = "Wir treffen uns um acht."
        let kept = await pipeline(LeavesTheSound(), language: "de").finalize(german, filterOverride: .builtIn(.everyday))
        XCTAssertEqual(kept.text, german)
    }
}
