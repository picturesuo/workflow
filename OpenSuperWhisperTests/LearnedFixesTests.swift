import XCTest
@testable import OpenSuperWhisper

/// A seeded generator, so each property test is the same check every run.
private struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Intent (the captain's goal for learning small fixes with plain logic):
/// "Never learn a changed number, day, time, month or yes/no, a typing slip,
/// a greeting or sign-off, added words, more than 3 words, or a sentence with
/// over 40% (and over 3) of its words changed", and "Two put-backs switch a
/// rule off; Undo removes it; neither is relearned by itself."
@MainActor
final class LearnedFixesTests: XCTestCase {
    /// What macOS's spelling dictionary says of each word, asked as WorkFlow
    /// asks it. The names below are made up, so it does not know them.
    private static var known: [String: Bool] = [:]

    private func learner(undone: Set<String> = []) -> PlainFixLearner {
        PlainFixLearner(known: { word in
            if let answer = Self.known[word] { return answer }
            let answer = LearnedFixes.knownWords(in: [word]).contains(word)
            Self.known[word] = answer
            return answer
        }, undone: undone)
    }

    private static let sentences = [
        "The apartment on the second floor needs a new lock before Monday.",
        "Can you send me the report by 3 PM so I can read it tonight?",
        "We will meet at the cafe on Monday and talk about the plan.",
        "I think the kitchen should be painted in March, not in the winter.",
        "Please bring five chairs and the long table to the hall.",
        "The doctor said the knee will heal if you rest it for a week.",
        "Our team can finish the draft and share it with the client.",
        "Dinner is at seven and everyone is welcome to bring a friend."
    ]

    // MARK: Never learned

    /// One edit of a kind that is never learned, made the same way in every
    /// dictation it appears in.
    private enum Forbidden: CaseIterable {
        case number, day, month, time, negation, addedWords, typingSlip, signOff, tooManyWords, rewritten
    }

    private func forbiddenEdit(_ kind: Forbidden, _ sentence: String, _ random: inout SeededRandom) -> (String, String) {
        switch kind {
        case .number:
            let (from, to) = [("five", "six"), ("3", "4"), ("seven", "eight"), ("a week", "two weeks")].randomElement(using: &random)!
            let base = sentence.contains(from) ? sentence : "Please bring \(from) chairs to the hall."
            return (base, base.replacingOccurrences(of: from, with: to))
        case .day:
            let to = ["Tuesday", "Thursday", "Friday"].randomElement(using: &random)!
            let base = sentence.contains("Monday") ? sentence : "We will meet at the cafe on Monday."
            return (base, base.replacingOccurrences(of: "Monday", with: to))
        case .month:
            let to = ["April", "May", "June"].randomElement(using: &random)!
            let base = "I think the kitchen should be painted in March."
            return (base, base.replacingOccurrences(of: "March", with: to))
        case .time:
            let base = "Can you send me the report by 3 PM so I can read it?"
            return (base, base.replacingOccurrences(of: "3 PM", with: ["tomorrow morning", "noon", "the afternoon"].randomElement(using: &random)!))
        case .negation:
            let (from, to) = [("will heal", "won't heal"), ("can finish", "cannot finish"), ("is at", "isn't at")].randomElement(using: &random)!
            let base = Self.sentences.first { $0.contains(from) } ?? sentence
            return (base, base.replacingOccurrences(of: from, with: to))
        case .addedWords:
            let added = ["really", "honestly", "quickly"].randomElement(using: &random)!
            let base = "Our team can finish the draft and share it with the client."
            return (base, base.replacingOccurrences(of: "can finish", with: "can \(added) finish"))
        case .typingSlip:
            let (from, to) = [("the", "teh"), ("receive", "recieve"), ("separate", "seperate")].randomElement(using: &random)!
            let base = "Please keep the \(from == "the" ? "" : from + " ")boxes for the movers."
                .replacingOccurrences(of: "  ", with: " ")
            let kept = from == "the" ? base.replacingOccurrences(of: "keep the", with: "keep teh") : base.replacingOccurrences(of: from, with: to)
            return (base, kept)
        case .signOff:
            let close = ["Thanks, Sam.", "Regards, Walter.", "Cheers, Jo."].randomElement(using: &random)!
            return (sentence + " " + close, sentence)
        case .tooManyWords:
            let base = "The doctor said the knee will heal if you rest it."
            return (base, base.replacingOccurrences(of: "said the knee will heal", with: "thinks your sore leg gets better"))
        case .rewritten:
            // 5 of its 8 words change: over 40%, and over 3.
            let base = "Dinner is at seven and everyone is welcome."
            return (base, "Supper begins around seven and all friends are welcome.")
        }
    }

    /// Formal verification, property test: no rule is ever learned from edits
    /// of the never-learned kinds, however often the same edit repeats, in any
    /// filter, among dictations left as they were. 300 cases, seed 414; each
    /// varies the kind, the words, how often it repeats (3 to 8), the filter
    /// and the unchanged dictations around it.
    func testEditsOfTheNeverLearnedKindsTeachNoRule() {
        var random = SeededRandom(seed: 414)
        for caseNumber in 0..<300 {
            let kind = Forbidden.allCases.randomElement(using: &random)!
            let learner = learner()
            let filter = ["messages", "email", "notes"].randomElement(using: &random)!
            var fed: [String] = []
            for step in 0..<Int.random(in: 3...8, using: &random) {
                if Bool.random(using: &random) {
                    let same = Self.sentences.randomElement(using: &random)!
                    learner.observe(PlainFixDictation(id: "\(step)u", filter: filter, pasted: same, kept: same))
                }
                let (pasted, kept) = forbiddenEdit(kind, Self.sentences.randomElement(using: &random)!, &random)
                fed.append("\(pasted) => \(kept)")
                learner.observe(PlainFixDictation(id: "\(step)", filter: filter, pasted: pasted, kept: kept))
            }
            XCTAssertEqual(learner.rules.map(\.rule), [], "case \(caseNumber), \(kind): \(fed)")
        }
    }

    /// Found by the property test above: number words were taken for
    /// ordinary words, so "five" → "six" made 3 times was learned.
    func testAChangedNumberWordIsNeverLearned() {
        let learner = learner()
        for index in 0..<4 {
            learner.observe(PlainFixDictation(
                id: "\(index)", filter: "notes", pasted: "Please bring five chairs to the hall.", kept: "Please bring six chairs to the hall."
            ))
        }
        XCTAssertEqual(learner.rules.map(\.rule), [])
    }

    func testAGreetingChangeIsLearnedOnlyForItsFilter() {
        let learner = learner()
        for name in ["Ms. Adeyemi", "Mr. Lindqvist", "Ms. Okafor"] {
            learner.observe(PlainFixDictation(
                id: name, filter: "email", pasted: "Hi \(name), the rent arrived this morning.", kept: "Dear \(name), the rent arrived this morning."
            ))
        }
        let greetings = learner.rules.map(\.rule).filter { $0.to?.lowercased().hasPrefix("dear") == true }
        XCTAssertFalse(greetings.isEmpty)
        XCTAssertEqual(Set(greetings.map(\.filter)), ["email"])
        XCTAssertEqual(learner.clean("Hi Sam, see you soon.", filter: "messages"), "Hi Sam, see you soon.")
    }

    // MARK: Put back and Undo

    private enum Step { case fix, putBack, unchanged, other }

    /// Formal verification, property test: once a rule is switched off by two
    /// put-backs, or was undone, it is never learned again by itself, nor its
    /// one-filter or neighbour-word version, whatever dictations follow. 300
    /// cases, seed 409; each varies the fix (a made-up name learned after 1,
    /// or an ordinary word learned after 3), the filter of each dictation and
    /// a sequence of 10 to 30 later steps of fixes, put-backs, unchanged
    /// dictations and other edits, checked after every step.
    func testARuleSwitchedOffOrUndoneIsNeverLearnedAgain() {
        var random = SeededRandom(seed: 409)
        let fixes = [
            (from: "Prya", to: "Priya", sentence: "Prya will call you about the lease."),
            (from: "apartment", to: "unit", sentence: "The apartment on the second floor needs a new lock.")
        ]
        for caseNumber in 0..<300 {
            let fix = fixes.randomElement(using: &random)!
            let undoes = Bool.random(using: &random)
            let filters = ["messages", "email"]
            var history: [PlainFixDictation] = []
            func dictation(_ step: Step, _ index: Int) -> PlainFixDictation {
                let filter = filters.randomElement(using: &random)!
                let fixed = fix.sentence.replacingOccurrences(of: fix.from, with: fix.to)
                return switch step {
                case .fix: PlainFixDictation(id: "\(index)", filter: filter, pasted: fix.sentence, kept: fixed)
                case .putBack, .unchanged: PlainFixDictation(id: "\(index)", filter: filter, pasted: fix.sentence, kept: fix.sentence)
                case .other:
                    PlainFixDictation(id: "\(index)", filter: filter, pasted: Self.sentences[index % Self.sentences.count],
                                      kept: Self.sentences[(index + 1) % Self.sentences.count])
                }
            }
            for index in 0..<3 { history.append(dictation(.fix, index)) }
            let first = learner()
            history.forEach(first.observe)
            guard let rule = first.rules.first(where: { $0.rule.from?.lowercased() == fix.from.lowercased() })?.rule else {
                return XCTFail("case \(caseNumber): \(fix.from) is learned from 3 fixes: \(first.rules.map(\.rule))")
            }
            // Undo: WorkFlow learns again from the same dictations with the
            // key undone. Put back: the person keeps the original twice.
            let replay = learner(undone: undoes ? [rule.key] : [])
            history.forEach(replay.observe)
            if !undoes {
                for index in 3..<5 { history.append(dictation(.putBack, index)); replay.observe(history.last!) }
            }
            XCTAssertFalse(replay.rules.contains { $0.rule.wideKey == rule.wideKey }, "case \(caseNumber): the rule is off")
            for index in history.count..<(history.count + Int.random(in: 10...30, using: &random)) {
                let step: Step = [.fix, .fix, .fix, .unchanged, .other].randomElement(using: &random)!
                replay.observe(dictation(step, index))
                let back = replay.rules.filter {
                    $0.rule.wideKey == rule.wideKey || $0.rule.from?.lowercased().contains(fix.from.lowercased()) == true
                }
                XCTAssertEqual(back.map(\.rule), [], "case \(caseNumber), step \(index), undone \(undoes)")
                if !back.isEmpty { return }
            }
        }
    }

    func testTwoPutBacksSwitchARuleOff() {
        let learner = learner()
        let sentence = "Prya will call you about the lease."
        learner.observe(PlainFixDictation(id: "1", filter: "messages", pasted: sentence, kept: "Priya will call you about the lease."))
        XCTAssertEqual(learner.rules.map { $0.rule.to }, ["Priya"], "A made-up name is learned after 1 fix")
        learner.observe(PlainFixDictation(id: "2", filter: "messages", pasted: sentence, kept: sentence))
        XCTAssertEqual(learner.rules.count, 1, "One put-back leaves it on")
        learner.observe(PlainFixDictation(id: "3", filter: "messages", pasted: sentence, kept: sentence))
        XCTAssertEqual(learner.rules.count, 0)
        XCTAssertEqual(learner.off.map { $0.rule.to }, ["Priya"], "Two put-backs switch it off")
    }

    // MARK: Applying

    func testFixesApplyOnlyWithTheSwitchOnAndKeepCurlyQuotes() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("learned-fixes-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        var on = false
        let fixes = LearnedFixes(fileURL: file, history: { [] }, isOn: { on })
        let filter = CleanupFilterSnapshot(mode: .everyday)
        try JSONEncoder().encode(LearnedFixesState(fixes: [
            LearnedFix(rule: PlainFixRule(kind: .swap, from: "Prya", to: "Priya"), times: 1, before: "", after: "")
        ])).write(to: file)
        let loaded = LearnedFixes(fileURL: file, history: { [] }, isOn: { on })
        let text = "Prya said it’s “fine” and Prya’s dog agreed."
        XCTAssertEqual(loaded.apply(text, filter: filter), text, "Off until turned on")
        on = true
        XCTAssertEqual(loaded.apply(text, filter: filter), "Priya said it’s “fine” and Priya’s dog agreed.")
        XCTAssertEqual(fixes.apply(text, filter: filter), text, "No fixes learned yet")
    }

    func testADictationThatWasOnlyADroppedWordIsPastedAsItWas() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("learned-fixes-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try JSONEncoder().encode(LearnedFixesState(fixes: [
            LearnedFix(rule: PlainFixRule(kind: .drop, from: "basically"), times: 3, before: "", after: "")
        ])).write(to: file)
        let fixes = LearnedFixes(fileURL: file, history: { [] }, isOn: { true })
        let filter = CleanupFilterSnapshot(mode: .everyday)
        XCTAssertEqual(fixes.apply("Basically.", filter: filter), "Basically.", "Not emptied, so not discarded")
        XCTAssertEqual(fixes.apply("It is basically done.", filter: filter), "It is done.")
    }

    func testUndoIsKeptInItsOwnFileAndLearningAgainLeavesItOut() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("learned-fixes-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let id = UUID()
        var source = DictationSource(recordingID: id, insertedText: "Prya will call you about the lease. ", disposition: .pasteSent,
                                     filter: CleanupFilterSnapshot(mode: .everyday))
        source.keptText = "Priya will call you about the lease."
        let fixes = LearnedFixes(fileURL: file, history: { [source] }, isOn: { true })
        await fixes.relearn()
        let fix = try XCTUnwrap(fixes.state.fixes.first)
        XCTAssertEqual(fix.summary, "“Prya” becomes “Priya”")
        XCTAssertEqual(fix.times, 1)
        XCTAssertEqual(fix.before, "Prya will call you…")
        XCTAssertEqual(fix.after, "Priya will call you…")
        fixes.undo(fix)
        let reopened = LearnedFixes(fileURL: file, history: { [source] }, isOn: { true })
        XCTAssertEqual(reopened.state.undone, [fix.id])
        await reopened.relearn()
        XCTAssertEqual(reopened.state.fixes, [], "An undone fix is not learned again")
    }
}
