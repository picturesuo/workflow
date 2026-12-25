import XCTest
@testable import OpenSuperWhisper

/// The cases the correction-evidence scout observed the guard accepting. Each
/// must fall back to the local transcript before Homework may write digits.
final class NumericPreservationGuardTests: XCTestCase {
    private func rejects(
        _ cleaned: String,
        source: String,
        mode: CleanupMode = .homework,
        formatting: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try CleanupGuard.postprocess(cleaned, source: source, mode: mode, allowsNumberFormatting: formatting),
            "Accepted \(cleaned)",
            file: file,
            line: line
        )
    }

    private func accepts(
        _ cleaned: String,
        source: String,
        mode: CleanupMode = .homework,
        formatting: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(
            try CleanupGuard.postprocess(cleaned, source: source, mode: mode, allowsNumberFormatting: formatting),
            cleaned,
            file: file,
            line: line
        )
    }

    func testDroppedSourceNumbersFallBackWhenNumbersMayBeFormatted() {
        rejects("Allow some minutes.", source: "allow twelve to fifteen minutes")
        rejects("Allow some minutes.", source: "allow 12 to 15 minutes")
        rejects("We need chairs by 1984.", source: "we need twenty five chairs by nineteen eighty four")
        rejects("Score was high.", source: "score was ninety five", mode: .writing)
    }

    func testChangedWordFormValuesFallBackInEveryMode() {
        rejects("I have six apples.", source: "I have five apples", mode: .everyday, formatting: false)
        rejects("I have six apples.", source: "I have five apples", mode: .technical, formatting: false)
        rejects("About twenty-six people.", source: "about 25 people", mode: .everyday)
        rejects("About twenty-six people.", source: "about 25 people", mode: .everyday, formatting: false)
    }

    /// Intent: "it costs twenty dollars, no, thirty dollars" may become "It
    /// costs thirty dollars.", because the app's own prompt asks for only the
    /// final correction. An amount the speaker did not take back may not go.
    func testAnAmountCorrectedBehindItsUnitMayBeDropped() {
        for (spoken, rewrite) in [
            ("it costs twenty dollars, no, thirty dollars", "It costs thirty dollars."),
            ("It costs $20. No, $30.", "It costs $30."),
            ("it costs $20, no, 30 dollars", "It costs $30."),
            ("it costs twenty dollars, no, it costs thirty dollars", "It costs $30."),
            ("we need two and a half hours, no, about three", "We need about three hours."),
            ("it takes five to ten minutes, no, ten to fifteen minutes", "It takes ten to fifteen minutes."),
            ("it takes two hours, sorry, ninety minutes", "It takes 90 minutes."),
            ("it takes forty-five minutes, no, one hour", "It takes one hour."),
            ("it takes two days, no, one day", "It takes a day."),
            ("I need three copies, no, one copy", "I need one copy."),
            ("it takes two hours, no, one and a half hours", "It takes an hour and a half."),
            ("it takes two hours, no, one", "It takes an hour."),
            ("it takes two hours, no, oh, three hours", "It takes three hours."),
            ("meet me at two o'clock, no, one o'clock", "Meet me at 1:00."),
            ("it's a ten minute walk, no, a fifteen minute walk", "It's a fifteen minute walk."),
            ("it's a two-day trip, no, a one-day trip", "It's a one-day trip."),
            ("send a thirty second clip, no, a forty second clip", "Send a forty second clip."),
            ("it rose five percent, I mean five percentage points", "It rose five percentage points."),
            ("take twenty percent of the total, no, thirty percent of the total", "Take 30% of the total."),
            ("we leave at seven p.m., sorry, eight p.m.", "We leave at 8 p.m."),
            ("it was four degrees, no, negative five degrees", "It was -5 degrees."),
            ("tickets are ten dollars a head, no, wait, twelve dollars a head", "Tickets are twelve dollars a head."),
            ("we need twenty chairs in the big room, no, thirty-five", "We need thirty-five chairs in the big room."),
            ("I paid twenty dollars, um, no, thirty dollars for lunch", "I paid thirty dollars for lunch."),
        ] {
            accepts(rewrite, source: spoken)
        }
        for (spoken, rewrite) in [
            ("it costs twenty dollars, no, thirty dollars", "It costs twenty dollars."),
            ("it costs twenty dollars, no, thirty dollars", "It costs forty dollars."),
            ("it costs twenty dollars and thirty dollars", "It costs thirty dollars."),
            ("take 20%, no, 30%", "Take 30."),
            ("we have twenty chairs. Actually, thirty people are coming", "Thirty people are coming."),
            ("she paid twenty dollars, no, he paid thirty dollars", "He paid thirty dollars."),
            ("ten people said yes, sorry, twelve people said no", "Twelve people said no."),
            ("ten people said no, two people said yes", "Two people said yes."),
            ("there were ten people at lunch and, actually, thirty people", "There were thirty people."),
            ("I was ten minutes late, sorry, two hours of traffic", "Two hours of traffic."),
            ("bring ten and twenty dollar bills, no, fifty dollar bills", "Bring fifty dollar bills."),
            ("it went from two to three dollars, no, four dollars", "It went to four dollars."),
            ("ten people said yes, sorry, thirty-five people said no", "Thirty-five people said no."),
            ("we need ten chairs in the big room. Actually, 3.5 hours is too long", "3.5 hours is too long."),
            ("we need ten chairs in the big room, actually, twenty-foot ladders are out", "Twenty-foot ladders are out."),
            ("we need ten chairs in the big room. Actually, thirty, forty people are coming", "Thirty, forty people are coming."),
            ("give me ten minutes, wait, one second", "Give me one second."),
            ("it rained for ten days, actually, one day it snowed", "One day it snowed."),
            ("send a thirty second clip, actually, forty second takes are fine", "Forty second takes are fine."),
            ("it takes two days, no, one day", "It takes ages."),
            ("it takes two hours, no, one hour", "It takes hours."),
            ("it takes two hours, no, one and a half hours", "It takes ages."),
            ("it's a two-hour call, no, a one-hour call", "It's a call."),
            ("it takes three hours, no, one to two hours", "It takes two hours."),
            ("wait ten minutes, wait five minutes, then flip it", "Wait five minutes, then flip it."),
            ("it rained for ten days, no two days were alike", "No two days were alike."),
        ] {
            rejects(rewrite, source: spoken)
        }
    }

    /// Intent: that holds for every correction word, pause and way to say the
    /// second amount, and a wrong or a lost number is refused in each.
    func testEveryCorrectedAmountMayGoAndEveryOtherNumberStays() {
        func keeps(_ reply: String, _ spoken: String) -> Bool {
            (try? CleanupGuard.postprocess(reply, source: spoken, mode: .homework, allowsNumberFormatting: true)) == reply
        }
        for correction in ["no", "wait", "no, wait", "sorry", "actually", "I mean", "rather", "or rather", "scratch that", "correction", "make that", "make it"] {
            let needsPause = ["no", "wait", "no, wait"].contains(correction)
            for (before, after) in [(", ", ", "), (". ", ", "), (" - ", " ")] where after != " " || !needsPause {
                for (first, second, digits) in [("twenty", "thirty-five", "35"), ("one hundred and five", "two thousand", "2,000"), ("20", "2,500", "2,500")] {
                    for unit in ["dollars", "percent", "copies"] {
                        let correcting = "\(before)\(correction)\(after)"
                        for again in ["\(second) \(unit)", second, "we need \(second) \(unit)"] {
                            let spoken = "we need \(first) \(unit)\(correcting)\(again) for seven of them"
                            XCTAssertTrue(keeps("We need \(digits) \(unit) for seven of them.", spoken), spoken)
                            XCTAssertFalse(keeps("We need 41 \(unit) for seven of them.", spoken), "wrong amount: \(spoken)")
                            XCTAssertFalse(keeps("We need \(digits) \(unit) for them.", spoken), "lost seven: \(spoken)")
                        }
                        for behind in ["", " in the big room"] {
                            let other = "we need \(first) \(unit)\(behind)\(correcting)\(second) people came"
                            XCTAssertFalse(keeps("We need \(digits) people.", other), other)
                        }
                    }
                }
                for (first, one, a, several) in [
                    ("two hours", "one hour", "an hour", "hours"), ("three copies", "one copy", "a copy", "copies"), ("fifty cents", "one dollar", "a dollar", "dollars"),
                ] {
                    let toOne = "it takes \(first)\(before)\(correction)\(after)\(one)"
                    for (reply, isKept) in [(one, true), (a, true), (several, false), ("half \(a)", false)] {
                        XCTAssertEqual(keeps("It takes \(reply) for seven of them.", "\(toOne) for seven of them"), isKept, "\(reply): \(toOne)")
                    }
                    let again = "\(toOne)\(before)\(correction)\(after)thirty \(several)"
                    XCTAssertTrue(keeps("It takes 30 \(several).", again), again)
                }
            }
        }
    }

    func testInventedPercentSignsAndOperatorsFallBack() {
        rejects("40% of the class.", source: "forty of the class")
        rejects("5 - 3", source: "five plus three")
        rejects("x² + 1", source: "x plus one")
        rejects("-4 degrees", source: "four degrees")
        rejects("2x + 5 = 9", source: "two x plus five is nine")
        rejects("5 + 3", source: "five and three")
        rejects("x = 3 ± 4", source: "x equals three plus four")
        rejects("x = 3 – 4", source: "x equals three plus four")
        // Invented signs are rejected even where digits are not formatted.
        rejects("10% off", source: "10 off", mode: .everyday, formatting: false)
        rejects("x = 5", source: "x is 5", mode: .technical, formatting: false)
        rejects("x = 3 ± 4", source: "x equals 3 plus 4", mode: .technical, formatting: false)
    }

    func testGroundedHomeworkFormattingIsAccepted() {
        accepts("About 10% of 105 students in 2026.", source: "about ten percent of one hundred five students in twenty twenty six")
        accepts("Raise it 15%.", source: "raise it fifteen percent")
        accepts("2x + 5 = 9", source: "two x plus five equals nine")
        accepts("5 - 3 = 2", source: "five minus three equals two")
        accepts("It was -4 degrees.", source: "it was negative four degrees")
        accepts("x² + 1", source: "x squared plus one")
        accepts("Allow 12-15 minutes.", source: "allow twelve to fifteen minutes")
        accepts("The third try took 2.5 hours.", source: "the third try took two point five hours")
    }

    func testDroppedOrMovedPercentsAndSignsFallBackInEveryMode() {
        let percent = "about fifteen percent of the one hundred five students finished by twenty twenty six"
        rejects("About 15 of the 105 students finished by 2026.", source: percent)
        rejects("About 15 of the 105% students finished by 2026.", source: percent)
        rejects("The low was 4 degrees at night.", source: "the low was negative four degrees at night")
        rejects("The low was 4 and -5 degrees.", source: "the low was negative four and five degrees")
        rejects("Growth was 15, then 1.5%.", source: "growth was fifteen percent then one point five")
        for mode in [CleanupMode.everyday, .technical, .writing] {
            let formatting = mode.formatsNumbers
            rejects("About fifteen of the students finished early.", source: "about fifteen percent of the students finished early",
                    mode: mode, formatting: formatting)
            rejects("The low was four degrees at night.", source: "the low was negative four degrees at night",
                    mode: mode, formatting: formatting)
            rejects("Set the offset to three pixels.", source: "set the offset to minus three pixels",
                    mode: mode, formatting: formatting)
        }
    }

    func testKeptPercentsAndSignsAreAccepted() {
        accepts("About 15% of the 105 students finished by 2026.",
                source: "about fifteen percent of the one hundred five students finished by twenty twenty six")
        accepts("Attendance hit 105%.", source: "attendance hit one hundred five percent")
        accepts("About 15 percent of the students finished early.", source: "about fifteen percent of the students finished early")
        accepts("About fifteen percent of the students finished early.", source: "about fifteen percent of the students finished early",
                mode: .everyday, formatting: false)
        accepts("The low was −4 degrees at night.", source: "the low was negative four degrees at night")
        accepts("The low was minus four degrees.", source: "the low was minus four degrees", mode: .technical, formatting: false)
        accepts("Aim for ±5%.", source: "aim for plus or minus five percent")
        accepts("It was -5 degrees.", source: "it was negative four, sorry, negative five degrees")
    }

    /// "Two hundred and second" may be 202nd or a number and the next item.
    func testAnOrdinalAfterAndAcceptsEitherReading() {
        accepts("First, we sold two hundred, and second, we lost ten.", source: "first we sold two hundred and second we lost ten",
                mode: .everyday, formatting: false)
        accepts("The 105th anniversary.", source: "the one hundred and fifth anniversary")
        rejects("The fifth anniversary.", source: "the one hundred and fifth anniversary")
    }

    func testLiteralIdentifiersAndSourceDigitsSurvive() {
        accepts("Read ES30 and CE11 by 5:30.", source: "read ES30 and CE11 by five thirty")
        rejects("Read ES and CE11 by 5:30.", source: "read ES30 and CE11 by five thirty")
        accepts("Version 2 of the 10% rule.", source: "version 2 of the 10% rule")
    }

    /// Bug: "between one thousand and two thousand" was read as 3000, so the
    /// correct reply was refused and the sum accepted.
    func testTwoSpokenNumbersAcceptOnlyTheirOwnDigits() {
        let essay = "the essay should be between one thousand and two thousand words"
        accepts("The essay should be between 1,000 and 2,000 words.", source: essay)
        rejects("The essay should be between 3,000 words.", source: essay)
        rejects("The essay should be 2,000 words.", source: essay)
        accepts("It costs between $5,000 and $10,000.", source: "it costs between five thousand and ten thousand dollars")
        accepts("Between 100 and 200 people came.", source: "between one hundred and two hundred people came")
        accepts("From 1,500 to 2,000 words.", source: "from fifteen hundred and two thousand words")
    }

    /// Bug: "between one hundred and fifty thousand" says 150,000 or 100 and
    /// 50,000, and the guard refused the reading it had not guessed.
    func testARangeWithTwoReadingsAcceptsEither() {
        let people = "between one hundred and fifty thousand people came"
        accepts("Between 100 and 50,000 people came.", source: people)
        accepts("Between 150,000 people came.", source: people)
        rejects("Between 100 people came.", source: people)
        rejects("Between 50,000 people came.", source: people)
        rejects("Between 100 and 60,000 people came.", source: people)

        let million = "between two hundred and fifty thousand and a million dollars"
        accepts("Between $250,000 and $1,000,000.", source: million)
        accepts("Between 500 and 1,000 words and three sources.", source: "between five hundred and one thousand words and three sources")
        accepts("The difference between 100 and 65.", source: "the difference between one hundred and sixty five")
        accepts("Between 100 and 5%.", source: "between one hundred and five percent")
        rejects("Between 100% and 5.", source: "between one hundred and five percent")

        for spoken in ["between um five hundred and one thousand words", "between you know five hundred and one thousand words",
                       "between, um, five hundred and one thousand words", "between um, five hundred and one thousand words"] {
            accepts("Between 500 and 1,000 words.", source: spoken)
            for mode in [CleanupMode.everyday, .writing] {
                accepts("Between five hundred and one thousand words.", source: spoken, mode: mode, formatting: false)
            }
        }
    }

    /// Bug: "the 1990s" was refused for "the nineteen nineties".
    func testSpokenDecadesAcceptOnlyThatDecade() {
        let music = "music in the nineteen nineties was better"
        accepts("Music in the 1990s was better.", source: music)
        accepts("Music in the 1990's was better.", source: music)
        accepts("Music in the nineteen nineties was better.", source: music)
        rejects("Music in 1990 was better.", source: music)
        rejects("Music in the 1980s was better.", source: music)
        rejects("Music in the 19 nineties was better.", source: music)
        accepts("The best film of the 1990's.", source: "the best film of the nineteen ninety's")
        accepts("Trade grew in the 1340s.", source: "trade grew in the thirteen forties")
        accepts("The 2010s and the 1910s.", source: "the twenty tens and the nineteen tens")
        accepts("Prices rose in the 1900s and 2000s.", source: "prices rose in the nineteen hundreds and two thousands")
    }

    func testSpokenCorrectionsMayDropTheReplacedNumber() {
        accepts("The answer is 6.", source: "the answer is five, sorry, six")
        accepts("Bring 12 plates.", source: "bring ten no wait twelve plates")
        rejects("Bring plates.", source: "bring ten no wait twelve plates")
    }

    func testAmbiguousNumberWordsAreNotTreatedAsQuantities() {
        accepts("Oh, this one is first-rate.", source: "oh this one is first rate", mode: .everyday, formatting: false)
        accepts("It's the one I want.", source: "um it's the one I want", mode: .homework)
        accepts("First, plates were not a plan; second, I missed it.", source: "first plates were not a plan and second I missed it", mode: .writing)
    }

    func testBuiltInEverydayAndTechnicalStillForbidNewDigitsAndDropsAreAllowed() {
        rejects("I have 5 apples.", source: "I have five apples", mode: .everyday, formatting: false)
        // Self-correction and repetition removal in built-in modes may still drop a number.
        accepts("Run it twice.", source: "run it two times, twice", mode: .technical, formatting: false)
    }
}

/// A model that ignores Homework's digit rule, as Nova Micro did on the
/// user's own Homework dictations: it only capitalizes and ends the sentence.
/// The real guard validates its reply, as the shipped providers do.
private final class WordKeepingCleanup: TranscriptCleanupProviding {
    let providerID: CleanupProviderID = .ollama
    var reply: ((String) -> String)?

    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        var text = reply?(transcript) ?? transcript.prefix(1).uppercased() + transcript.dropFirst()
        if let last = text.last, !".!?".contains(last) { text += "." }
        return CleanupProviderResult(
            text: try CleanupGuard.postprocess(text, source: transcript, mode: filter.mode, allowsNumberFormatting: filter.allowsNumberFormatting),
            inputTokens: nil, outputTokens: nil, modelID: "word-keeping"
        )
    }
}

/// Homework writes spoken quantities as digits even when the model keeps the
/// words; the guard still checks the result, and no other mode, filter, or
/// fallback changes number form.
final class HomeworkNumberFormattingTests: XCTestCase {
    private let spoken = "the price went up fifteen percent in twenty twenty six and one hundred five students passed"

    private func finalize(
        _ spoken: String,
        filter: CleanupFilterSnapshot,
        provider: (any TranscriptCleanupProviding)? = nil
    ) async -> TranscriptCleanupOutcome {
        let model = provider ?? WordKeepingCleanup()
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { true }, providerResolver: { model }, vocabularyProvider: { [] },
            appRuleProvider: { _ in nil }, bedrockBudgetProvider: { nil }, filterProvider: { filter },
            failureRecorder: { _ in }
        )
        return await pipeline.finalize(spoken)
    }

    func testHomeworkWritesQuantitiesAsDigitsWhenTheModelKeepsWords() async {
        let result = await finalize(spoken, filter: .builtIn(.homework))
        XCTAssertEqual(result.source, .ollama)
        XCTAssertEqual(result.cleanupMode, .homework)
        XCTAssertEqual(result.text, "The price went up 15% in 2026 and 105 students passed.")
    }

    /// The pasted text, whether the model keeps the words or writes digits.
    func testTwoNumbersArePastedAsTwoNumbers() async {
        let essay = "the essay should be between one thousand and two thousand words"
        let kept = await finalize(essay, filter: .builtIn(.homework))
        XCTAssertEqual(kept.text, "The essay should be between 1000 and 2000 words.")

        let model = WordKeepingCleanup()
        model.reply = { _ in "The essay should be between 1,000 and 2,000 words" }
        let written = await finalize(essay, filter: .builtIn(.homework), provider: model)
        XCTAssertEqual(written.source, .ollama)
        XCTAssertEqual(written.text, "The essay should be between 1,000 and 2,000 words.")
    }

    func testOtherModesCustomFiltersAndFallbacksKeepTheSpokenForm() async {
        let words = "The price went up fifteen percent in twenty twenty six and one hundred five students passed."
        for mode in [CleanupMode.writing, .technical, .everyday] {
            let result = await finalize(spoken, filter: .builtIn(mode))
            XCTAssertEqual(result.text, words, "\(mode) keeps the number form")
        }
        let wordsFilter = CleanupFilterSnapshot(mode: .homework, customName: "Words", customInstructions: "Spell numbers as words.")
        let custom = await finalize(spoken, filter: wordsFilter)
        XCTAssertEqual(custom.text, words, "A custom filter's own number style governs")

        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { true }, providerResolver: { throw CleanupProviderError.missingCredential("Bedrock") },
            vocabularyProvider: { [] }, appRuleProvider: { _ in nil }, bedrockBudgetProvider: { nil },
            filterProvider: { .builtIn(.homework) }, failureRecorder: { _ in }
        )
        let fallback = await pipeline.finalize(spoken)
        XCTAssertEqual(fallback.source, .rawFallback)
        XCTAssertEqual(fallback.text, spoken, "A fallback keeps the original transcript")
    }

    func testFormatterWritesSpokenQuantitiesAsDigits() {
        let written: [(String, String)] = [
            ("Fifteen percent, twenty twenty-six, one hundred five.", "15%, 2026, 105."),
            ("The price went up ten percent in twenty twenty six.", "The price went up 10% in 2026."),
            ("There were fifteen students.", "There were 15 students."),
            ("A hundred and five students came.", "105 students came."),
            ("We waited two point five hours.", "We waited 2.5 hours."),
            ("About twenty five thousand people.", "About 25,000 people."),
            ("Only one percent agreed.", "Only 1% agreed."),
            ("Growth was 15 percent.", "Growth was 15%."),
            ("It was negative twelve degrees.", "It was negative 12 degrees."),
            ("One thousand and five people came.", "1005 people came."),
            ("One hundred and five thousand dollars.", "105,000 dollars."),
            ("We finish in twenty thirty.", "We finish in 2030."),
            ("The twenty thirty deadline is January twenty thirty.", "The 2030 deadline is January 2030."),
            ("There were fifty twenties.", "There were 50 twenties."),
            ("From zero to one hundred percent.", "From zero to 100%."),
            ("The angle between the lines is one hundred and twenty degrees.", "The angle between the lines is 120 degrees."),
            ("That's between us. One hundred and five people came.", "That's between us. 105 people came."),
            ("Between us we raised two hundred and fifty dollars.", "Between us we raised 250 dollars."),
            ("Between them they scored one hundred and twenty points.", "Between them they scored 120 points."),
            ("Between classes, one hundred and five students came.", "Between classes, 105 students came."),
            ("There is a gap in between. One hundred and five people came.", "There is a gap in between. 105 people came."),
        ]
        for (text, expected) in written {
            XCTAssertEqual(HomeworkNumberFormatter.format(text), expected)
        }
    }

    /// Bug: two numbers joined by "and" were added into one.
    func testFormatterNeverJoinsTwoSpokenNumbers() {
        let written: [(String, String)] = [
            ("It costs between five thousand and ten thousand dollars.", "It costs between 5000 and 10,000 dollars."),
            ("Between one hundred and two hundred people came.", "Between 100 and 200 people came."),
            ("Write one thousand and fifteen hundred words.", "Write 1000 and 1500 words."),
            ("Between fifteen hundred and two thousand words.", "Between 1500 and 2000 words."),
            // After "between", one number or two: words, since either digits could be wrong.
            ("Between one hundred and one thousand people came.", "Between one hundred and one thousand people came."),
            ("Between two hundred and fifty thousand and a million dollars.", "Between two hundred and fifty thousand and a million dollars."),
            ("Between one hundred and fifty thousand and two hundred thousand people.",
             "Between one hundred and fifty thousand and two hundred thousand people."),
            ("The difference between one hundred and sixty five.", "The difference between one hundred and sixty five."),
            ("Between five hundred and one thousand words and three sources.", "Between five hundred and one thousand words and three sources."),
            ("Between one hundred and two point five.", "Between one hundred and two point five."),
            ("Between, say, five hundred and one thousand words.", "Between, say, five hundred and one thousand words."),
            ("Between, roughly speaking, five hundred and one thousand words.", "Between, roughly speaking, five hundred and one thousand words."),
            ("Between you know, five hundred and one thousand words.", "Between you know, five hundred and one thousand words."),
            ("Between... five hundred and one thousand words.", "Between... five hundred and one thousand words."),
            // "Between" ends at its own "and".
            ("Between you and me, one hundred and five came.", "Between you and me, 105 came."),
            // Back to back, they stay words, so no digits run together.
            ("One thousand two thousand at most.", "One thousand two thousand at most."),
            // Said before something counted, two tens are an estimate, not a year.
            ("There were twenty thirty people there.", "There were twenty thirty people there."),
            ("Back in twenty thirty minutes.", "Back in twenty thirty minutes."),
            ("About twenty twenty five people.", "About twenty twenty five people."),
            ("A twenty thirty minute drive.", "A twenty thirty minute drive."),
            ("A twenty thirty second clip.", "A twenty thirty second clip."),
            ("Up by twenty thirty percent.", "Up by twenty thirty percent."),
            // One "thousand" may belong to both numbers.
            ("It costs one hundred to two hundred thousand dollars.", "It costs one hundred to two hundred thousand dollars."),
            ("Between one hundred and two hundred thousand dollars.", "Between one hundred and two hundred thousand dollars."),
            ("Between ten and twenty thousand people.", "Between ten and twenty thousand people."),
            ("Ten, twenty or thirty thousand people.", "Ten, twenty or thirty thousand people."),
            ("Two or three hundred people.", "Two or three hundred people."),
            ("Between ten and twenty million people.", "Between ten and twenty million people."),
            ("Between ten and one thousand people.", "Between 10 and 1000 people."),
        ]
        for (text, expected) in written {
            XCTAssertEqual(HomeworkNumberFormatter.format(text), expected)
        }
    }

    func testFormatterKeepsWordsThatAreNotPlainQuantities() {
        let kept = [
            "It's the one I want.",
            "We have two cats and zero dogs.",
            "Meet at eleven o'clock.",
            "The third try worked.",
            "Meet at five thirty.",
            "Call four seven two one.",
            "Three quarters of the class agreed.",
            "She read “Twenty Thousand Leagues” twice.",
            "We watched Ocean's Eleven again.",
            "The Ten Commandments came up.",
            "A three-bedroom house.",
            "Three million people.",
            "I spent a few hundred dollars.",
            "A couple hundred people came.",
            "A few hundred thousand dollars.",
            "Music in the nineteen nineties was better.",
            "The nineteen hundreds changed that.",
            "Trade grew in the thirteen forties.",
            "The twenty tens and the nineteen tens.",
            "The one hundred and fifth anniversary.",
        ]
        for text in kept {
            XCTAssertEqual(HomeworkNumberFormatter.format(text), text)
        }
    }

    func testSignsAndPercentsStayWithTheirNumbersAndDigitsAreNeverJoined() async {
        let signed = await finalize("the low was negative twelve degrees and growth was fifteen percent", filter: .builtIn(.homework))
        XCTAssertEqual(signed.text, "The low was negative 12 degrees and growth was 15%.")
        // A year beside another number becomes digits; the other number stays
        // words, so "2026 105" never reads as one joined value.
        let backToBack = await finalize("in twenty twenty six one hundred five students passed", filter: .builtIn(.homework))
        XCTAssertEqual(backToBack.text, "In 2026 one hundred five students passed.")
    }

    func testDigitsTheGuardRefusesKeepTheModelText() async {
        // Two separate twenties, not the year 2020: the model drops the comma,
        // and the digit form it would suggest is not what the speaker said.
        let model = WordKeepingCleanup()
        model.reply = { _ in "The scores were twenty twenty and thirty" }
        let result = await finalize("the scores were twenty, twenty and thirty", filter: .builtIn(.homework), provider: model)
        XCTAssertEqual(result.source, .ollama)
        XCTAssertEqual(result.text, "The scores were twenty twenty and thirty.")
    }
}
