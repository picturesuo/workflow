import XCTest
@testable import OpenSuperWhisper

// Auto's Use in rules. The ask: Auto should pick a filter from "the app and
// window title you dictate into", such as Google Docs in Chrome with a title
// containing HW, checked right after a hand pick and before the math check.
// Titles are real window titles: Chrome reads "<page title> - Google Chrome"
// (its profile suffix left out here), Word and Pages read the file name.

private enum Apps {
    static let chrome = "com.google.Chrome"
    static let word = "com.microsoft.Word"
    static let pages = "com.apple.iWork.Pages"
}

private func chrome(_ title: String?) -> DictationContext {
    DictationContext(bundleID: Apps.chrome, appName: "Google Chrome", windowTitle: title)
}

final class FilterUseRuleTests: XCTestCase {
    private let homework = FilterUseRule(bundleID: Apps.chrome, appName: "Google Chrome", titleWords: "HW")

    func testTitleWordsMatchWholeWordsOfARealChromeTitle() {
        XCTAssertTrue(homework.matches(chrome("Bio HW 4 - Google Docs - Google Chrome")))
        XCTAssertTrue(homework.matches(chrome("bio hw 4 - Google Docs - Google Chrome")), "Case does not matter")
        XCTAssertFalse(homework.matches(chrome("Bio Notes - Google Docs - Google Chrome")))
        XCTAssertFalse(homework.matches(chrome("Schwartz lab notes - Google Docs - Google Chrome")), "HW inside a word is no match")
        XCTAssertFalse(homework.matches(chrome(nil)), "No title read means title words cannot match")
    }

    func testAPhraseMustAppearInOrder() {
        let rule = FilterUseRule(bundleID: Apps.word, appName: "Microsoft Word", titleWords: "lab report")
        let word = { (title: String) in DictationContext(bundleID: Apps.word, appName: "Microsoft Word", windowTitle: title) }
        XCTAssertTrue(rule.matches(word("Chem Lab Report 3.docx")))
        XCTAssertFalse(rule.matches(word("Report on the lab.docx")))
    }

    func testTheAppMustMatchAndAnAppOnlyRuleTakesAnyWindow() {
        XCTAssertFalse(homework.matches(DictationContext(bundleID: Apps.pages, appName: "Pages", windowTitle: "Bio HW 4.pages")))
        let anyWord = FilterUseRule(bundleID: Apps.word, appName: "Microsoft Word")
        XCTAssertTrue(anyWord.matches(DictationContext(bundleID: "com.microsoft.word", appName: "Microsoft Word", windowTitle: nil)))
        XCTAssertFalse(anyWord.matches(DictationContext(bundleID: nil, appName: nil, windowTitle: "Essay.docx")))
    }

    func testRepeatedRulesAndBlankAppsAreDroppedAndOldFiltersDecodeWithNone() throws {
        let rules = FilterUseIn.sanitized([
            homework,
            FilterUseRule(bundleID: Apps.chrome, appName: "Google Chrome", titleWords: "  hw "),
            FilterUseRule(bundleID: " ", appName: "Nothing"),
            FilterUseRule(bundleID: Apps.word, appName: "Microsoft Word"),
        ])
        XCTAssertEqual(rules.map(\.summary), ["Google Chrome, window title has “HW”", "Microsoft Word, any window"])
        let old = #"{"id":"6F1C7B1E-3D0C-4E58-9C55-2B7C1E9A0F10","name":"Bio","baseMode":"homework","instructions":"Show work."}"#
        XCTAssertEqual(try JSONDecoder().decode(CustomCleanupFilter.self, from: Data(old.utf8)).useIn, [])
    }
}

final class FilterUseInSelectorTests: XCTestCase {
    private let bio = CustomCleanupFilter(
        name: "Bio homework", baseMode: .homework, instructions: "Answer each question in full sentences.",
        useIn: [FilterUseRule(bundleID: Apps.chrome, appName: "Google Chrome", titleWords: "HW")]
    )
    private let browsing = CustomCleanupFilter(
        name: "Browser notes", baseMode: .everyday, instructions: "Keep it short.",
        useIn: [FilterUseRule(bundleID: Apps.chrome, appName: "Google Chrome")]
    )
    private let calculus = CustomCleanupFilter(
        name: "Calculus", baseMode: .homework, instructions: "Write math notation compactly.", writesDigits: true,
        triggers: ["derivative", "integral", "limit"]
    )
    private func config(_ filters: [CustomCleanupFilter]) -> FilterAutoConfig {
        FilterAutoConfig(
            candidates: filters, fallback: .builtIn(.everyday, learned: []),
            learnable: [.custom(CustomCleanupFilterStore.mathStarter)]
        )
    }

    /// Only Math & science has examples, so what Auto learned can pick it alone.
    private let learner = AutoLearner(bags: AutoStarterExamples.load().filter {
        $0.key == CleanupFilterSelection.custom(CustomCleanupFilterStore.mathStarter.id).tag
    })

    private let mathSentence = "the derivative of x squared equals two x"

    func testAUseInRuleWinsBeforeAutoWordsAndWhatAutoLearned() {
        let choice = FilterAutoSelector.resolve(
            config([bio, calculus]), text: mathSentence, context: chrome("Bio HW 4 - Google Docs - Google Chrome"), learner: learner
        )
        XCTAssertEqual(choice.filter.customName, "Bio homework")
        XCTAssertEqual(choice.reason, .useIn(app: "Google Chrome", titleWords: "HW"))
    }

    func testWithoutAFittingRuleTheEarlierOrderIsUnchanged() {
        let elsewhere = FilterAutoSelector.resolve(
            config([bio, calculus]), text: mathSentence, context: chrome("Bio Notes - Google Docs - Google Chrome"), learner: learner
        )
        guard case .learned = elsewhere.reason else { return XCTFail("What Auto learned decides when no rule fits, got \(elsewhere.reason)") }
        XCTAssertEqual(elsewhere.filter.customName, CustomCleanupFilterStore.mathStarter.name)
        let words = FilterAutoSelector.resolve(config([bio, calculus]), text: "the limit of the integral", context: chrome(nil), learner: learner)
        XCTAssertEqual(words.reason, .triggers(["integral", "limit"]))
    }

    func testTitleWordsBeatAnAppOnlyRuleAndAnEqualTiePicksNothing() {
        let docs = FilterAutoSelector.resolve(config([browsing, bio]), text: "hello", context: chrome("Bio HW 4 - Google Docs - Google Chrome"))
        XCTAssertEqual(docs.filter.customName, "Bio homework")
        let other = FilterAutoSelector.resolve(config([browsing, bio]), text: "hello", context: chrome("Inbox - Gmail - Google Chrome"))
        XCTAssertEqual(other.filter.customName, "Browser notes")
        XCTAssertEqual(other.reason, .useIn(app: "Google Chrome", titleWords: ""))
        var rival = bio
        rival.id = UUID()
        rival.name = "Chem homework"
        let tie = FilterAutoSelector.resolve(
            config([bio, rival]), text: "hello", context: chrome("Bio HW 4 - Google Docs - Google Chrome"), learner: AutoLearner(bags: [:])
        )
        XCTAssertEqual(tie.reason, .fallback, "Two rules fitting equally well pick neither; the next checks decide")
    }

    func testAHandPickIgnoresUseInAndAutoSettlesItIntoAFixedPlan() {
        let context = chrome("Bio HW 4 - Google Docs - Google Chrome")
        let hand = CleanupFilterPlan.manual(.builtIn(.writing)).applying(context)
        XCTAssertEqual(hand, .manual(.builtIn(.writing)))
        let settled = CleanupFilterPlan.auto(config([bio, calculus])).applying(context)
        XCTAssertNil(settled.autoConfig, "The plan kept with queued work holds the result, not the title")
        XCTAssertEqual(settled.fixedReason, .useIn(app: "Google Chrome", titleWords: "HW"))
        XCTAssertEqual(settled.resolve(text: mathSentence).filter.customName, "Bio homework")
        let open = CleanupFilterPlan.auto(config([bio, calculus])).applying(chrome("Bio Notes - Google Docs - Google Chrome"))
        XCTAssertNotNil(open.autoConfig, "Without a fitting rule Auto still reads the words")
    }

    func testTheRecordedReasonNamesTheRuleAndRoundTrips() throws {
        let reason = FilterChoiceReason.useIn(app: "Google Chrome", titleWords: "HW")
        XCTAssertEqual(reason.label, "Auto: used in Google Chrome, title has HW")
        let data = try JSONEncoder().encode(reason)
        XCTAssertEqual(try JSONDecoder().decode(FilterChoiceReason.self, from: data), reason)
        XCTAssertTrue(reason.isAutomatic)
    }

    /// Saved filters keep their Use in rules. Auto reads the title whenever
    /// it is on, since its learner weighs title words, and never when off.
    func testSavedFiltersKeepTheirRulesAndOnlyAutoNeedsTheTitle() throws {
        let suite = testSuiteName("FilterUseInSelectorTests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try CustomCleanupFilterStore.upsert(browsing, in: defaults)
        FilterAutoSettings.setEnabled(true, in: defaults)
        XCTAssertTrue(FilterAutoSettings.needsWindowTitle(in: defaults), "Auto's learner reads title words even with only app rules")
        try CustomCleanupFilterStore.upsert(bio, in: defaults)
        XCTAssertEqual(CustomCleanupFilterStore.load(from: defaults).first { $0.id == bio.id }?.useIn, bio.useIn)
        XCTAssertTrue(FilterAutoSettings.needsWindowTitle(in: defaults))
        XCTAssertTrue(FilterAutoSettings.config(in: defaults).candidates.contains { $0.id == bio.id },
                      "A filter with no Auto words is still a candidate through Use in")
        FilterAutoSettings.setEnabled(false, in: defaults)
        XCTAssertFalse(FilterAutoSettings.needsWindowTitle(in: defaults), "With Auto off no title is read")
    }
}
