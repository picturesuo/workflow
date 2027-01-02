import XCTest
@testable import OpenSuperWhisper

/// A cleanup stand-in that applies learned spellings and filler removals
/// literally (the worst case for over-application), can ignore its prompt
/// entirely, and can inject one violation; the real guard checks it all.
final class LiteralCleanup: TranscriptCleanupProviding {
    let providerID: CleanupProviderID = .ollama
    var readsPrompt = true
    var inject: ((String) -> String)?
    private(set) var prompts: [String] = []

    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        prompts.append(systemPrompt)
        var text = transcript
        if readsPrompt {
            for (from, to) in Self.matches(#"Write “([^”]+)” as “([^”]+)”\."#, in: systemPrompt) {
                text = text.replacingOccurrences(of: "\\b\(NSRegularExpression.escapedPattern(for: from))\\b", with: to, options: [.regularExpression, .caseInsensitive])
            }
            for (word, _) in Self.matches(#"Remove the filler word “([^”]+)”\.()"#, in: systemPrompt) {
                text = text.replacingOccurrences(of: "\\b\(word)\\b ?", with: "", options: [.regularExpression, .caseInsensitive])
            }
        }
        if let inject { text = inject(text) }
        text = text.prefix(1).uppercased() + text.dropFirst()
        if let last = text.last, !".!?".contains(last) { text += "." }
        let cleaned = try CleanupGuard.postprocess(text, source: transcript, mode: filter.mode, allowsNumberFormatting: filter.allowsNumberFormatting)
        return CleanupProviderResult(text: cleaned, inputTokens: 1, outputTokens: 1, modelID: "literal")
    }

    private static func matches(_ pattern: String, in text: String) -> [(String, String)] {
        let regex = try! NSRegularExpression(pattern: pattern)
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map {
            (String(text[Range($0.range(at: 1), in: text)!]), String(text[Range($0.range(at: 2), in: text)!]))
        }
    }
}

@MainActor
final class LearnedWordChangeTests: XCTestCase {
    func testWordSwapsAndNamesPassAsRespellingsButNeverAsLearnableSpellings() {
        let swaps: [(String, String)] = [
            ("lunch", "launch"), ("cost", "coast"), ("morning", "mourning"), ("patience", "patients"), ("Anna", "Anne"),
            ("Steven", "Stephen"), ("flower", "flour"), ("dual", "duel"), ("steal", "steel"), ("horse", "hoarse"),
            ("bring", "being"), ("farther", "further"), ("cereal", "serial")
        ]
        for (from, to) in swaps {
            XCTAssertTrue(CorrectionText.isWordChange(from: from, to: to), "\(from) → \(to)")
            XCTAssertFalse(CorrectionText.isOrthographicChange(from: from, to: to), "\(from) → \(to)")
        }
    }
}


@MainActor
final class BuiltInRuleDigitsTests: XCTestCase {
    /// P7: a learned digits rule relied on the model. In a built-in filter's
    /// list it uses the local formatter a saved filter's digits choice uses.
    func testADigitsRuleIsFinishedOnThisMacWithAPromptBlindModel() async throws {
        let suite = testSuiteName("BuiltInRuleDigitsTests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let blind = LiteralCleanup()
        blind.readsPrompt = false
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { true }, providerResolver: { blind }, vocabularyProvider: { [] },
            bedrockBudgetProvider: { nil }, filterProvider: { .builtIn(.everyday) },
            builtInRulesProvider: { FilterRules.rules(for: .mode($0), in: defaults) },
            failureRecorder: { _ in }
        )
        let spoken = "we ordered twenty five chairs and fifteen percent arrived late"
        try FilterRules.save(FilterRules.digitsRule, for: .mode(.everyday), in: defaults)
        let on = await pipeline.finalize(spoken)
        XCTAssertEqual(on.text, "We ordered 25 chairs and 15% arrived late.")
        XCTAssertEqual(on.source, .ollama)

        // Values, percents, and signs still hold under the guard.
        blind.inject = { $0.replacingOccurrences(of: "twenty five", with: "35") }
        let changed = await pipeline.finalize(spoken)
        XCTAssertEqual(changed.source, .rawFallback)
        blind.inject = nil

        try FilterRules.save("", for: .mode(.everyday), in: defaults)
        let off = await pipeline.finalize(spoken)
        XCTAssertEqual(off.text, "We ordered twenty five chairs and fifteen percent arrived late.")
    }
}
