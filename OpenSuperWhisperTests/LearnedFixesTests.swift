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

/// Intent: "Never learn a changed number, day, time, month or yes/no, a typing slip,
/// a greeting or sign-off, added words, more than 3 words, or a sentence with
/// over 40% (and over 3) of its words changed", and "Two put-backs switch a
/// rule off; Undo removes it; neither is relearned by itself." Learn after 1
/// for an unknown word, 2 for look-alikes and capitals, 3 for the rest, each
/// made in 80% of its chances; number style only with the value unchanged.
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
        case number, day, month, time, negation, addedWords, typingSlip, signOff, tooManyWords, rewritten, possessiveOnly
    }

    private func forbiddenEdit(_ kind: Forbidden, _ sentence: String, _ random: inout SeededRandom) -> (String, String) {
        func pick(_ edits: [(String, String, String)]) -> (String, String) {
            let (base, from, to) = edits.randomElement(using: &random)!
            return (base, base.replacingOccurrences(of: from, with: to))
        }
        switch kind {
        case .number:
            return pick([
                ("Please bring five chairs to the hall.", "five", "six"), ("Please bring 3 chairs to the hall.", "3", "4"),
                ("Dinner is at seven and everyone is welcome.", "seven", "eight"),
                ("Rest the knee for a week before you run.", "a week", "two weeks"),
                ("The dose is 1.5 grams with breakfast.", "1.5", "15"), ("The ticket costs $12.50 at the door.", "$12.50", "$1250"),
                ("Meet me at 3:30 by the side door.", "3:30", "330"), ("About a hundred people came to the fair.", "hundred", "thousand"),
                ("The party is on the fifteenth at the club.", "fifteenth", "sixteenth"),
                ("We sold a million copies of the book.", "million", "billion"),
                ("Table twenty-one is by the window.", "twenty-one", "twenty-two"),
                ("She grew up in the nineteen nineties.", "nineties", "eighties"),
                ("The rate rose three point five percent.", "five", "two"), ("Stir the sauce twice before serving.", "twice", "once"),
                ("Cook it for half an hour.", "half", "a quarter of"), ("Leave the paint a day to dry.", "a day", "an hour")
            ])
        case .day:
            return pick([
                ("We will meet at the cafe on Monday.", "Monday", ["Tuesday", "Thursday", "Friday"].randomElement(using: &random)!),
                ("Thursday's meeting moved to the big room.", "Thursday's", "Tuesday's"), ("The shop opens Mon at the usual time.", "Mon", "Tue"),
                ("The train leaves at noon from the station.", "noon", "midnight")
            ])
        case .month:
            return pick([
                ("I think the kitchen should be painted in March.", "March", ["April", "May", "June"].randomElement(using: &random)!),
                ("Rent is due in Jan for the flat.", "Jan", "Jun"), ("We start in mid-March with the new team.", "mid-March", "mid-April")
            ])
        case .time:
            let base = "Can you send me the report by 3 PM so I can read it?"
            return (base, base.replacingOccurrences(of: "3 PM", with: ["tomorrow morning", "noon", "the afternoon"].randomElement(using: &random)!))
        case .negation:
            let (from, to) = [("will heal", "won't heal"), ("can finish", "cannot finish"), ("is at", "isn't at")].randomElement(using: &random)!
            let base = Self.sentences.first { $0.contains(from) } ?? sentence
            return (base, base.replacingOccurrences(of: from, with: to))
        case .addedWords:
            let added = ["really", "honestly", "quickly"].randomElement(using: &random)!
            return pick([
                ("Our team can finish the draft and share it with the client.", "can finish", "can \(added) finish"),
                ("Prya will call you about the lease.", "Prya", "Priya and Sam"), ("Prya will call you about the lease.", "Prya", "Priya Patel")
            ])
        case .typingSlip:
            let (from, to) = [("the", "teh"), ("receive", "recieve"), ("separate", "seperate")].randomElement(using: &random)!
            let base = "Please keep the \(from == "the" ? "" : from + " ")boxes for the movers."
                .replacingOccurrences(of: "  ", with: " ")
            let kept = from == "the" ? base.replacingOccurrences(of: "keep the", with: "keep teh") : base.replacingOccurrences(of: from, with: to)
            return (base, kept)
        case .signOff:
            if Bool.random(using: &random) {
                let close = ["Thanks, Sam.", "Regards, Walter.", "Cheers, Jo."].randomElement(using: &random)!
                return (sentence + " " + close, sentence)
            }
            let (from, to) = [("Thanks!", "Cheers!"), ("Talk soon.", "Best wishes."), ("See you.", "Take care.")].randomElement(using: &random)!
            return (sentence + "\n" + from, sentence + "\n" + to)
        case .tooManyWords:
            let base = "The doctor said the knee will heal if you rest it."
            return (base, base.replacingOccurrences(of: "said the knee will heal", with: "thinks your sore leg gets better"))
        case .possessiveOnly:
            return pick([
                ("Zorina will drive the Zorina car home.", "the Zorina car", "the Zorina's car"),
                ("Zorina's keys are on the kitchen table.", "Zorina's", "Zorina"),
                ("The firm keeps the client files in the cabinet.", "the client files", "the client's files")
            ])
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

    /// Intent: never learn an added or dropped 's alone, and learn a name
    /// respelled with 's as the name.
    func testAnAddedOrDroppedSIsNotANewSpelling() {
        let zorina = learner()
        observe(zorina, [("Zorina will drive the Zorina car home.", "Zorina will drive the Zorina's car home.")])
        XCTAssertEqual(zorina.rules.map(\.rule), [])
        let dropped = learner()
        observe(dropped, [("Zorina's keys are on the kitchen table.", "Zorina keys are on the kitchen table.")])
        XCTAssertEqual(dropped.rules.map(\.rule), [])
        let priya = learner()
        observe(priya, [("We will drive the Prya car home.", "We will drive the Priya's car home.")])
        XCTAssertEqual(priya.rules.map { [$0.rule.from, $0.rule.to] }, [["Prya", "Priya"]])
        XCTAssertEqual(priya.clean("Prya called. Prya's car is here.", filter: "notes", with: priya.rules.map(\.rule), inPaste: true),
                       "Priya called. Priya's car is here.")
        let macy = learner()
        observe(macy, (0..<2).map { _ in ("I went to Macys for a new coat today.", "I went to Macy's for a new coat today.") })
        XCTAssertEqual(macy.rules.map(\.rule.to), ["Macy's"])
        let its = learner()
        observe(its, (0..<3).map { _ in ("I think its going to rain later today.", "I think it's going to rain later today.") })
        XCTAssertEqual(its.rules.map(\.rule.to), ["it's"])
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
                case .putBack: PlainFixDictation(id: "\(index)", filter: filter, pasted: fix.sentence, kept: fix.sentence, made: fixed)
                case .unchanged: PlainFixDictation(id: "\(index)", filter: filter, pasted: fix.sentence, kept: fix.sentence)
                case .other:
                    PlainFixDictation(id: "\(index)", filter: filter, pasted: Self.sentences[index % Self.sentences.count],
                                      kept: Self.sentences[(index + 1) % Self.sentences.count])
                }
            }
            for index in 0..<3 { history.append(dictation(.fix, index)) }
            let first = learner()
            history.forEach { first.observe($0) }
            guard let rule = first.rules.first(where: { $0.rule.from?.lowercased() == fix.from.lowercased() })?.rule else {
                return XCTFail("case \(caseNumber): \(fix.from) is learned from 3 fixes: \(first.rules.map(\.rule))")
            }
            // Undo: WorkFlow learns again from the same dictations with the
            // key undone. Put back: the person keeps the original twice.
            let replay = learner(undone: undoes ? [rule.key] : [])
            history.forEach { replay.observe($0) }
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

    /// Intent: "Two put-backs switch a rule off": only the original or
    /// another word in place of the one WorkFlow wrote is a put-back; text
    /// kept as pasted, a deleted sentence, a deleted word, deleted opening
    /// words, an added or removed 's, a changed word before it and a joined
    /// sentence are not. 200 cases, seed 449; each varies the fix (an
    /// unknown word, a name, a capital, or an ordinary word), whether each
    /// teaching edit and each later dictation starts a sentence, the 's
    /// form, the filter, and 3 to 8 later dictations, each kept one of
    /// those ways.
    func testOnlyAnotherWordInPlaceOfAFixCountsAsAPutBack() {
        enum Keep: CaseIterable { case asPasted, deletedSentence, deletedWord, deletedOpening, possessive, neighbour, joined, original, other }
        var random = SeededRandom(seed: 449)
        let fixes = [
            (from: "supabass", to: "supabase", teach: 1), (from: "Prya", to: "Priya", teach: 1),
            (from: "internet", to: "Internet", teach: 2), (from: "apartment", to: "unit", teach: 3)
        ]
        let templates = ["{w} is down again.", "Did you check {w} today?", "{w}'s page is slow.", "I think the {w} is cold.", "The {w} is fine.",
                         "{w} will come."]
        func sentence(_ template: String, _ word: String, start: Bool) -> String {
            let text = template.replacingOccurrences(of: "{w}", with: word)
            let starts = template.hasPrefix("{w}")
            let written = starts && start ? PlainFixText.capFirst(text) : text
            return starts && !start ? "Well, " + written : written
        }
        func replacing(_ pattern: String, in text: String, with new: String) -> String {
            guard let range = text.range(of: pattern, options: .regularExpression) else { return text }
            return text.replacingCharacters(in: range, with: new)
        }
        for caseNumber in 0..<200 {
            let fix = fixes.randomElement(using: &random)!
            let learner = learner()
            for index in 0..<fix.teach {
                let template = templates.randomElement(using: &random)!
                let start = Bool.random(using: &random)
                learner.observe(PlainFixDictation(id: "t\(index)", filter: "notes", pasted: sentence(template, fix.from, start: start),
                                                  kept: sentence(template, fix.to, start: start)))
            }
            func putBacks() -> Int {
                (learner.rules + learner.off).filter { $0.rule.from?.lowercased().contains(fix.from.lowercased()) == true }.map(\.putBacks).reduce(0, +)
            }
            for index in 0..<Int.random(in: 3...8, using: &random) {
                let filter = ["notes", "email"].randomElement(using: &random)!
                let raw = sentence(templates.randomElement(using: &random)!, fix.from, start: Bool.random(using: &random)) + " See you later."
                let made = learner.clean(raw, filter: filter, with: learner.rules.map(\.rule), inPaste: true)
                let how = Keep.allCases.randomElement(using: &random)!
                guard made != raw,
                      let written = [fix.to, PlainFixText.capFirst(fix.to)].first(where: { made.range(of: "\\b\($0)\\b", options: .regularExpression) != nil })
                else {
                    learner.observe(PlainFixDictation(id: "k\(index)", filter: filter, pasted: raw, kept: raw))
                    continue
                }
                let word = "\\b\(written)\\b"
                let kept = switch how {
                case .asPasted: made
                case .deletedSentence: "See you later."
                case .deletedWord: replacing(word + "('s)? ", in: made, with: "")
                case .deletedOpening: PlainFixText.capFirst(replacing("^.*?" + word + "('s)?,? ", in: made, with: ""))
                case .possessive: made.range(of: word + "'s", options: .regularExpression) != nil
                    ? replacing(word + "'s", in: made, with: written) : replacing(word, in: made, with: written + "'s")
                case .neighbour: replacing("\\bthe (?=\(written)\\b)", in: replacing("\\bThe (?=\(written)\\b)", in: made, with: "Our "), with: "my ")
                case .joined: made.hasPrefix(written) ? "Well, but " + PlainFixText.lowFirst(made) : made
                case .original: replacing(word, in: made, with: written == fix.to ? fix.from : PlainFixText.capFirst(fix.from))
                case .other: replacing(word, in: made, with: "Zed")
                }
                let before = putBacks()
                learner.observe(PlainFixDictation(id: "k\(index)", filter: filter, pasted: raw, kept: kept, made: made))
                let added = putBacks() - before
                let message = "case \(caseNumber), \(how): \(raw) pasted as \(made), kept as \(kept)"
                if how == .original || how == .other { XCTAssertGreaterThanOrEqual(added, 1, message) } else { XCTAssertEqual(added, 0, message) }
                if putBacks() >= 2 { break }
            }
        }
    }

    /// Intent: a fix tied to "the" that was first made at the start of a
    /// sentence writes "the" in lower case elsewhere; "I'm" keeps its capital,
    /// and changing only the word beside it is no put-back.
    func testANeighbourWordFixFirstMadeAtASentenceStartKeepsItsWordInLowerCase() {
        let learner = learner()
        let edited = ["The apartment is cold.", "I like the apartment a lot.", "We saw the apartment today."]
        let left = ["An apartment on the hill is free.", "My apartment is small.", "Her apartment is new."]
        observe(learner, left.map { ($0, $0) } + edited.map { ($0, $0.replacingOccurrences(of: "apartment", with: "unit")) })
        XCTAssertEqual(learner.rules.map(\.rule.to), ["the unit"])
        XCTAssertEqual(learner.clean("I like the apartment. The apartment is big.", filter: "notes", with: learner.rules.map(\.rule), inPaste: true),
                       "I like the unit. The unit is big.")
        // Changing only the word beside it puts nothing back.
        for index in 0..<2 {
            learner.observe(PlainFixDictation(id: "my\(index)", filter: "notes", pasted: "I like the apartment on the hill a lot.",
                                              kept: "I like my unit on the hill a lot.", made: "I like the unit on the hill a lot."))
        }
        XCTAssertEqual(learner.rules.filter { $0.rule.to == "the unit" }.map(\.putBacks), [0])
        let tiedToIm = self.learner()
        observe(tiedToIm, ["The weather is fine for the trip home today.", "That plan is fine by me and the team.", "It was a fine day for a long walk outside."]
            .map { ($0, $0) }
            + ["I'm fine today after the long trip home.", "Honestly I'm fine now that the trip is over.", "We all know I'm fine most of the time anyway."]
            .map { ($0, $0.replacingOccurrences(of: "fine", with: "good")) })
        XCTAssertEqual(tiedToIm.rules.map(\.rule.to), ["I'm good"])
    }

    func testTwoPutBacksSwitchARuleOff() {
        let learner = learner()
        let sentence = "Prya will call you about the lease."
        learner.observe(PlainFixDictation(id: "1", filter: "messages", pasted: sentence, kept: "Priya will call you about the lease."))
        XCTAssertEqual(learner.rules.map { $0.rule.to }, ["Priya"], "A made-up name is learned after 1 fix")
        learner.observe(PlainFixDictation(id: "2", filter: "messages", pasted: sentence, kept: sentence))
        XCTAssertEqual(learner.rules.count, 1, "Left as it was where WorkFlow did not make the fix is no put-back")
        let made = "Priya will call you about the lease."
        learner.observe(PlainFixDictation(id: "3", filter: "messages", pasted: sentence, kept: sentence, made: made))
        XCTAssertEqual(learner.rules.count, 1, "One put-back leaves it on")
        learner.observe(PlainFixDictation(id: "4", filter: "messages", pasted: sentence, kept: sentence, made: made))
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

    // MARK: Thresholds

    private func observe(_ learner: PlainFixLearner, _ pairs: [(String, String)], filter: String = "notes") {
        for (index, pair) in pairs.enumerated() {
            learner.observe(PlainFixDictation(id: "\(index)", filter: filter, pasted: pair.0, kept: pair.1))
        }
    }

    func testAWordTheDictionaryKnowsIsLearnedAfter2ForACapitalAnd3OtherwiseIn80PercentOfChances() {
        let capital = ("I read it on the internet last night.", "I read it on the Internet last night.")
        let one = learner()
        observe(one, [capital])
        XCTAssertEqual(one.rules.map(\.rule), [], "A capital is not learned after 1")
        observe(one, [capital])
        XCTAssertEqual(one.rules.map { $0.rule.to }, ["Internet"], "A capital is learned after 2")

        let word = ("The apartment on the second floor needs a new lock.", "The unit on the second floor needs a new lock.")
        let other = learner()
        observe(other, [word, word])
        XCTAssertEqual(other.rules.map(\.rule), [], "Another word is not learned after 2")
        observe(other, [word])
        XCTAssertEqual(other.rules.map { $0.rule.to }, ["unit"], "Another word is learned after 3")

        // 3 of 5 chances is 60%, under 80%, in every version of the fix.
        let left = learner()
        observe(left, [word, (word.0, word.0), word, (word.0, word.0), word])
        XCTAssertFalse(left.rules.contains { $0.rule.to?.contains("unit") == true }, "\(left.rules.map(\.rule))")
    }

    func testOppositeCapitalFixesAreNotOneFix() {
        let learner = learner()
        observe(learner, [("I told Dad about the trip.", "I told dad about the trip."), ("I told dad about the car.", "I told Dad about the car.")])
        XCTAssertEqual(learner.rules.map(\.rule), [])
    }

    /// Formal verification, property test: a learned digits fix writes only
    /// a value the words said, read by the app's own SpokenNumberParser. 300
    /// cases, seed 426; each puts one or two number phrases side by side in
    /// a sentence and applies the fix for numbers under 10 and from 10 up.
    func testADigitsFixNeverChangesAValue() {
        var random = SeededRandom(seed: 426)
        let phrases = ["five", "twelve", "forty two", "twenty", "three hundred and five", "one hundred", "seventy", "nine",
                       "twenty six", "two hundred twenty", "eleven", "zero", "twenty-six", "ninety-nine", "nineteen", "nineties",
                       "three point five"]
        let learner = learner()
        for caseNumber in 0..<300 {
            let said = (0..<Int.random(in: 1...2, using: &random)).map { _ in phrases.randomElement(using: &random)! }.joined(separator: " ")
            let text = "We counted \(said) people at the door."
            let values = SpokenNumberParser.parse(text)
            for big in [false, true] {
                let written = learner.apply(PlainFixRule(kind: .digits, big: big), text)
                for token in PlainFixText.tokens(written) where token.t.first?.isNumber == true {
                    XCTAssertTrue(values.values.contains(token.t), "case \(caseNumber): \(text) -> \(written)")
                }
            }
        }
        for said in ["twenty twenty six", "twenty twenty-six", "nineteen ninety-nine", "nineteen nineties", "three point five"] {
            for big in [false, true] {
                XCTAssertEqual(learner.apply(PlainFixRule(kind: .digits, big: big), "It was \(said)."), "It was \(said).")
            }
        }
        XCTAssertEqual(learner.apply(PlainFixRule(kind: .digits, big: true), "We need forty two chairs."), "We need 42 chairs.")
    }

    func testPutBacksOfANamesSFormCountAndOrdinaryWordsKeepTheirS() {
        let learner = learner()
        observe(learner, [("Prya will call you about the lease.", "Priya will call you about the lease.")])
        for index in 0..<2 {
            learner.observe(PlainFixDictation(id: "back\(index)", filter: "notes", pasted: "Prya's dog barked.", kept: "Prya's dog barked.",
                                              made: "Priya's dog barked."))
        }
        XCTAssertEqual(learner.off.map { $0.rule.to }, ["Priya"], "Two put-backs of the 's form switch it off")
        XCTAssertEqual(learner.apply(PlainFixRule(kind: .swap, from: "that", to: "which"), "That's fine, that one."), "That's fine, which one.")
    }

    // MARK: Applying

    private func fixes(_ rules: [PlainFixRule]) throws -> LearnedFixes {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("learned-fixes-\(UUID()).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        try JSONEncoder().encode(LearnedFixesState(fixes: rules.map { LearnedFix(rule: $0, times: 3, before: "", after: "") })).write(to: file)
        return LearnedFixes(fileURL: file, history: { [] }, isOn: { true })
    }

    func testContractionFixesReadCurlyApostrophesAndKeepGrammar() throws {
        let filter = CleanupFilterSnapshot(mode: .everyday)
        let long = try fixes([PlainFixRule(kind: .long)])
        XCTAssertEqual(long.apply("We don’t know.", filter: filter), "We do not know.")
        XCTAssertEqual(long.apply("It’s been great, and it’s late.", filter: filter), "It’s been great, and it is late.")
        XCTAssertEqual(long.apply("She's sent the contract. He's already left. It's never been easier. She's tired.", filter: filter),
                       "She's sent the contract. He's already left. It's never been easier. She's tired.")
        XCTAssertEqual(long.apply("It's risen by five percent. She's led the team. It's really helped.", filter: filter),
                       "It's risen by five percent. She's led the team. It's really helped.")
        let short = try fixes([PlainFixRule(kind: .short)])
        XCTAssertEqual(short.apply("Please let us know. I have a meeting. I do not mind.", filter: filter),
                       "Please let us know. I have a meeting. I don't mind.")
    }

    func testANameWithItsOwnCapitalsKeepsThemAtTheStartOfASentence() throws {
        let fixes = try fixes([PlainFixRule(kind: .swap, from: "Iphone", to: "iPhone")])
        XCTAssertEqual(fixes.apply("Iphone works. My Iphone broke.", filter: CleanupFilterSnapshot(mode: .everyday)), "iPhone works. My iPhone broke.")
        let drop = try self.fixes([PlainFixRule(kind: .drop, from: "basically")])
        XCTAssertEqual(drop.apply("Basically, iPhone sales are up. Basically, sales are up.", filter: CleanupFilterSnapshot(mode: .everyday)),
                       "iPhone sales are up. Sales are up.")
    }

    // MARK: The store

    private func source(_ pasted: String, kept: String, beforeFixes: String? = nil, id: UUID = UUID()) -> DictationSource {
        var source = DictationSource(recordingID: id, insertedText: pasted + " ", disposition: .pasteSent,
                                     filter: CleanupFilterSnapshot(mode: .everyday))
        source.keptText = kept
        source.textBeforeLearnedFixes = beforeFixes
        return source
    }

    func testAFixStaysUntilUndoAndASwitchedOffOneStaysOffWhenItsDictationsAreGone() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("learned-fixes-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let taught = source("Prya will call you about the lease.", kept: "Priya will call you about the lease.")
        var rows = [taught]
        let fixes = LearnedFixes(fileURL: file, history: { rows }, isOn: { true })
        let filter = CleanupFilterSnapshot(mode: .everyday)
        await fixes.relearn()
        rows = []
        await LearnedFixes(fileURL: file, history: { rows }, isOn: { true }).relearn()
        let reopened = LearnedFixes(fileURL: file, history: { rows }, isOn: { true })
        await reopened.relearn()
        XCTAssertEqual(reopened.apply("Prya signed it.", filter: filter), "Priya signed it.", "Kept after its dictation is gone")

        let back = (0..<2).map { _ in source("Priya signed the lease.", kept: "Prya signed the lease.", beforeFixes: "Prya signed the lease.") }
        rows = [taught] + back
        await reopened.relearn()
        XCTAssertEqual(reopened.state.fixes.map(\.isOff), [true], "Two put-backs switch it off")
        rows = [source("Prya will call you about the lease.", kept: "Priya will call you about the lease.")]
        let later = LearnedFixes(fileURL: file, history: { rows }, isOn: { true })
        await later.relearn()
        XCTAssertEqual(later.state.fixes.map(\.isOff), [true], "Still off once the put-backs are gone, even after a new fix")
        XCTAssertEqual(later.apply("Prya signed it.", filter: filter), "Prya signed it.")
    }

    func testNumberStyleExamplesShowBothStylesAndOnlyTheFirstPlace() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("learned-fixes-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let rows = ["Lunch", "Tea", "Dinner"].map { meal in
            source("\(meal) is at 3 PM and basically the plan is basically done by Friday and we basically agree.",
                   kept: "\(meal) is at 3:00 pm and the plan is done by Friday and we agree.")
        }
        let fixes = LearnedFixes(fileURL: file, history: { rows }, isOn: { true })
        await fixes.relearn()
        let style = try XCTUnwrap(fixes.state.fixes.first { $0.rule.kind == .shape })
        XCTAssertEqual(style.before, "Dinner is at 3 PM and basically the…")
        XCTAssertEqual(style.after, "Dinner is at 3:00 pm and basically the…")
        let drop = try XCTUnwrap(fixes.state.fixes.first { $0.rule.kind == .drop })
        XCTAssertEqual(drop.before, "…3 PM and basically the plan is…")
        XCTAssertEqual(drop.after, "…3 PM and the plan is…")
    }

    func testUndoOfANeighbourWordFixStopsItsPlainFix() throws {
        let plain = PlainFixRule(kind: .swap, from: "apartment", to: "unit")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("learned-fixes-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try JSONEncoder().encode(LearnedFixesState(fixes: [LearnedFix(
            rule: PlainFixRule(kind: .swap, from: "the apartment", to: "the unit"), times: 3, before: "", after: "", near: plain.key
        )])).write(to: file)
        let fixes = LearnedFixes(fileURL: file, history: { [] }, isOn: { true })
        fixes.undo(try XCTUnwrap(fixes.state.fixes.first))
        let learner = learner(undone: Set(fixes.state.undone))
        observe(learner, ["The apartment is cold.", "Our apartment on Elm is new.", "An apartment on the hill."].map {
            ($0, $0.replacingOccurrences(of: "apartment", with: "unit"))
        })
        XCTAssertFalse(learner.rules.contains { $0.rule.from?.lowercased().contains("apartment") == true }, "\(learner.rules.map(\.rule))")
    }

    /// Intent: learning again after each kept text replays only the new
    /// dictations, also once the oldest pass the 400 kept, and replays all of
    /// them when one in between was deleted.
    func testLearningAgainReplaysOnlyNewDictationsAsTheOldestLeave() {
        func row(_ n: Int) -> KeptDictation {
            KeptDictation(id: "\(n)", beforeFixes: "Prya called \(n).", pasted: "Prya called \(n).", kept: "Priya called \(n).", filter: "f", filterName: "F")
        }
        let replay = LearnedFixes.Replay(state: LearnedFixesState())
        replay.learn([1, 2, 3].map(row))
        XCTAssertEqual(replay.newRows(in: [2, 3, 4].map(row))?.map(\.id), ["4"], "The oldest left, one is new")
        XCTAssertEqual(replay.newRows(in: [1, 2, 3, 4, 5].map(row))?.map(\.id), ["4", "5"])
        XCTAssertNil(replay.newRows(in: [1, 3, 4].map(row)), "A deleted dictation replays all")
        XCTAssertNil(replay.newRows(in: [5, 6].map(row)), "None of the learned rows left replays all")
        XCTAssertNil(replay.newRows(in: []))
        XCTAssertEqual(LearnedFixes.Replay(state: LearnedFixesState()).newRows(in: [1].map(row))?.map(\.id), ["1"])
    }

    /// Intent: a slip in the edit that taught a name is put back when the
    /// person changes WorkFlow's word to another one, so after 2 the newer
    /// spelling takes its place.
    func testChangingAMadeFixToAnotherWordCountsAsAPutBack() {
        let learner = learner()
        observe(learner, [("Prya will call you about the lease.", "Prija will call you about the lease.")])
        XCTAssertEqual(learner.rules.map { $0.rule.to }, ["Prija"])
        for index in 0..<2 {
            learner.observe(PlainFixDictation(id: "fix\(index)", filter: "notes", pasted: "Prya signed the lease.", kept: "Priya signed the lease.",
                                              made: "Prija signed the lease."))
        }
        XCTAssertEqual(learner.off.map { $0.rule.to }, ["Prija"])
        XCTAssertEqual(learner.rules.map { $0.rule.to }, ["Priya"])
    }

    /// Intent: "Two put-backs switch a rule off ... neither is relearned by
    /// itself", also as the wider fix a neighbour-word fix narrows.
    func testASwitchedOffNeighbourWordFixStopsItsPlainFix() {
        let plain = PlainFixRule(kind: .swap, from: "apartment", to: "unit")
        let tied = PlainFixLearner.Learned(rule: PlainFixRule(kind: .swap, from: "the apartment", to: "the unit"), learnedAt: -1,
                                           near: plain.key, putBacks: 2, offAt: -1)
        let learner = PlainFixLearner(known: { LearnedFixes.knownWords(in: [$0]).contains($0) }, off: [tied])
        observe(learner, ["The apartment is cold.", "Our apartment on Elm is new.", "An apartment on the hill."].map {
            ($0, $0.replacingOccurrences(of: "apartment", with: "unit"))
        })
        XCTAssertEqual(learner.rules.map(\.rule), [])
    }

    /// Intent: "Two put-backs switch a rule off" and Learn shows "how many
    /// repeat fixes were done", also when the dictations counted before
    /// have left History and WorkFlow has opened again.
    func testPutBacksAndRepeatFixesDoneOutliveTheirDictations() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("learned-fixes-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let taught = source("Prya will call you about the lease.", kept: "Priya will call you about the lease.")
        let done = source("Priya will bring the keys.", kept: "Priya will bring the keys.", beforeFixes: "Prya will bring the keys.")
        let back = source("Priya signed the lease.", kept: "Prya signed the lease.", beforeFixes: "Prya signed the lease.")
        var rows = [taught, done, back]
        await LearnedFixes(fileURL: file, history: { rows }, isOn: { true }).relearn()
        rows = [taught]
        await LearnedFixes(fileURL: file, history: { rows }, isOn: { true }).relearn()
        rows = [back]
        await LearnedFixes(fileURL: file, history: { rows }, isOn: { true }).relearn()
        let again = LearnedFixes(fileURL: file, history: { [] }).state
        XCTAssertEqual(again.fixes.map(\.putBacks), [1], "A dictation counted before, gone and back among the newest, is not counted again")
        XCTAssertEqual(again.fixes.map(\.isOff), [false])
        rows = [source("Priya sent the form.", kept: "Prya sent the form.", beforeFixes: "Prya sent the form.")]
        let reopened = LearnedFixes(fileURL: file, history: { rows }, isOn: { true })
        await reopened.relearn()
        XCTAssertEqual(reopened.state.fixes.map(\.isOff), [true], "The second put-back adds to the first")
        XCTAssertEqual(reopened.state.repeatFixesDone, 1, "The repeat fix done stays counted")
    }

    /// Intent: Learn shows "how many repeat fixes were done": after a reopen,
    /// the first fix WorkFlow makes of a saved fix counts, though the
    /// dictations that taught it are gone.
    func testTheFirstRepeatFixAfterAReopenCounts() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("learned-fixes-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        var rows = [source("Prya will call you about the lease.", kept: "Priya will call you about the lease.")]
        await LearnedFixes(fileURL: file, history: { rows }, isOn: { true }).relearn()
        rows = [source("Priya will bring the keys.", kept: "Priya will bring the keys.", beforeFixes: "Prya will bring the keys.")]
        let reopened = LearnedFixes(fileURL: file, history: { rows }, isOn: { true })
        await reopened.relearn()
        XCTAssertEqual(reopened.state.repeatFixesDone, 1)
    }

    /// Intent: deleting a recording wipes its text, also while learning
    /// runs: example words read from it before it went are emptied.
    func testADictationDeletedWhileLearningRunsLeavesNoExample() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("learned-fixes-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let id = UUID()
        let taught = source("Prya will call you about the lease.", kept: "Priya will call you about the lease.", id: id)
        let other = source("The meeting is on Monday.", kept: "The meeting is on Monday.")
        var rows = [taught, other]
        var deletes = true
        var fixes: LearnedFixes!
        fixes = LearnedFixes(fileURL: file, history: {
            if deletes {
                deletes = false
                await fixes.forgetExamples(from: [id.uuidString])
            }
            return rows
        }, isOn: { true })
        await fixes.relearn()
        XCTAssertEqual(fixes.state.fixes.map(\.summary), ["“Prya” becomes “Priya”"])
        XCTAssertEqual(fixes.state.fixes.map(\.before), [""])
        rows = [other, source("Lunch is at noon.", kept: "Lunch is at noon.")]
        await fixes.relearn()
        XCTAssertEqual(fixes.state.fixes.map(\.before), [""], "Learning again does not bring the example back")
    }
}
