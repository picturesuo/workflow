import XCTest
@testable import OpenSuperWhisper

// Auto's learner, scored on dictations it never trained on. The 150 rows in
// Fixtures/Auto/heldout-test.tsv were written apart from the starter
// examples bundled with the app (AutoStarterExamples.tsv), and the learner's
// settings were fixed before either was scored here. The math set is the
// held-out half of Fixtures/SubjectSignals/subject-sentences.tsv.

enum AutoFixtures {
    struct Row {
        let id: String
        let label: String
        let app: String
        let title: String
        let text: String
    }

    static func heldOut() throws -> [Row] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Auto/heldout-test.tsv")
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n").dropFirst().map { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            return Row(id: fields[0], label: fields[1], app: fields[2], title: fields[3], text: fields[4])
        }
    }

    /// Mac apps the rows name, as macOS reports them.
    private static let apps: [String: (bundleID: String, name: String)] = [
        "Notes": ("com.apple.Notes", "Notes"), "ChatGPT": ("com.openai.chat", "ChatGPT"),
        "Notion": ("notion.id", "Notion"), "Messages": ("com.apple.MobileSMS", "Messages"),
        "Word": ("com.microsoft.Word", "Microsoft Word"), "Terminal": ("com.apple.Terminal", "Terminal"),
        "Obsidian": ("md.obsidian", "Obsidian"), "Claude": ("com.anthropic.claudefordesktop", "Claude"),
        "Slack": ("com.tinyspeck.slackmacgap", "Slack"), "Pages": ("com.apple.iWork.Pages", "Pages"),
        "Cursor": ("com.todesktop.230313mzl4w4u92", "Cursor"), "VS Code": ("com.microsoft.VSCode", "Code"),
        "Reminders": ("com.apple.reminders", "Reminders"), "Mail": ("com.apple.mail", "Mail"),
        "Xcode": ("com.apple.dt.Xcode", "Xcode"), "WhatsApp": ("net.whatsapp.WhatsApp", "WhatsApp"),
        "Microsoft Teams": ("com.microsoft.teams2", "Microsoft Teams"),
        "Microsoft Outlook": ("com.microsoft.Outlook", "Microsoft Outlook"),
        "Discord": ("com.hnc.Discord", "Discord"), "Day One": ("com.bloombuilt.dayone-mac", "Day One"),
        "Bear": ("net.shinyfrog.bear", "Bear"),
    ]

    /// What the Mac reports for a row: a Mac app by its bundle ID, and a
    /// site such as "Google Docs in Chrome" as Chrome with the site's name
    /// ending the window title, as Chrome titles its windows.
    static func context(_ row: Row) -> DictationContext? {
        guard !row.app.isEmpty else { return nil }
        if let app = apps[row.app] {
            return DictationContext(bundleID: app.bundleID, appName: app.name, windowTitle: row.title.isEmpty ? nil : row.title)
        }
        let site = row.app.replacingOccurrences(of: " in Chrome", with: "")
        return DictationContext(
            bundleID: "com.google.Chrome", appName: "Google Chrome",
            windowTitle: row.title.isEmpty ? site : "\(row.title) - \(site)"
        )
    }

    /// About 160,000 characters of finished writing: this repository's
    /// Markdown documents as they were when the file limit was chosen, one
    /// file each, kept fixed so later wording changes cannot move the
    /// scores.
    static func longWriting() throws -> [String] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Auto/long-writing.txt")
        return try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\u{0C}")
    }

    /// The row's filter, by `CleanupFilterSelection.tag`.
    static func tag(_ label: String) -> String {
        label == "math" ? CleanupFilterSelection.custom(CustomCleanupFilterStore.mathStarter.id).tag : label
    }
}

/// Auto with only the bundled starter examples, as on a new install, through
/// the same selector a dictation uses.
final class AutoHeldOutTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var learner: AutoLearner!

    override func setUp() {
        super.setUp()
        suiteName = testSuiteName("AutoHeldOutTests")
        defaults = UserDefaults(suiteName: suiteName)
        FilterAutoSettings.setEnabled(true, in: defaults)
        learner = AutoLearner(bags: AutoStarterExamples.load())
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func pick(_ text: String, _ context: DictationContext?) throws -> FilterChoice {
        FilterAutoSelector.resolve(
            try XCTUnwrap(FilterAutoSettings.currentConfig(in: defaults)), text: text, context: context, learner: learner
        )
    }

    private func tag(_ choice: FilterChoice) -> String {
        choice.filter.customID.map { CleanupFilterSelection.custom($0).tag } ?? choice.filter.mode.rawValue
    }

    func testTheStarterHasFortyExamplesForEachBuiltInFilterAndMath() {
        let counts = Dictionary(grouping: AutoStarterExamples.examples(), by: \.label).mapValues(\.count)
        XCTAssertEqual(counts, [
            "everyday": 40, "writing": 40, "technical": 40, "homework": 40, AutoFixtures.tag("math"): 40,
        ])
    }

    /// The approved bar: at least 125 of the 150 right and at most 8 wrong;
    /// the rest go to When unsure.
    func testTheHeldOutSetMeetsTheBar() throws {
        let (right, wrong, unsure) = try bar()
        print("Auto held-out: \(right) right, \(wrong.count) wrong, \(unsure) unsure")
        wrong.forEach { print("Auto held-out wrong: \($0)") }
        XCTAssertGreaterThanOrEqual(right, 125)
        XCTAssertLessThanOrEqual(wrong.count, 8)
    }

    /// Review finding: a long file, or many files, taught to one filter
    /// could outweigh every other filter's examples. Taught the long
    /// writing fixture as Writing, once as one file and once as one file
    /// each, and then to a saved filter of the person's own, the held-out
    /// bar still holds.
    func testTheBarHoldsAfterLongFilesTeachOneFilter() throws {
        let documents = try AutoFixtures.longWriting()
        XCTAssertEqual(documents.count, 10)
        XCTAssertGreaterThan(documents.joined().count, 100_000, "Long enough to outweigh the starter's 40 examples")
        let writing = CleanupFilterSelection.builtIn(.writing).tag
        // A saved filter has no starter examples, so nothing it learns is
        // weighed against a starter of its own.
        let notes = CustomCleanupFilter(name: "Project notes", baseMode: .writing, instructions: "Keep my headings.")
        CustomCleanupFilterStore.save([CustomCleanupFilterStore.mathStarter, notes], to: defaults)
        let saved = CleanupFilterSelection.custom(notes.id).tag
        let shapes = [
            ("one long file", writing, [documents.joined(separator: "\n\n")]),
            ("many files", writing, documents),
            ("many files to a saved filter", saved, documents),
        ]
        for (shape, label, files) in shapes {
            let store = AutoLearnedStore(url: nil, starter: AutoStarterExamples.load())
            for (index, text) in files.enumerated() {
                store.add(AutoLearnedSource(label: label, kind: .file, name: "doc-\(index).md", date: Date(), bag: AutoCountBag(finishedText: text)))
            }
            XCTAssertGreaterThan(store.learner().bags[label]?.examples ?? 0, 1_000, shape)
            learner = store.learner()
            let (right, wrong, unsure) = try bar()
            print("Auto held-out after \(shape): \(right) right, \(wrong.count) wrong, \(unsure) unsure")
            wrong.forEach { print("Auto held-out wrong after \(shape): \($0)") }
            XCTAssertGreaterThanOrEqual(right, 125, shape)
            XCTAssertLessThanOrEqual(wrong.count, 8, shape)
        }
    }

    private func bar() throws -> (right: Int, wrong: [String], unsure: Int) {
        let rows = try AutoFixtures.heldOut()
        XCTAssertEqual(rows.count, 150)
        var right = 0, wrong: [String] = [], unsure = 0
        for row in rows {
            let choice = try pick(row.text, AutoFixtures.context(row))
            if choice.reason == .fallback {
                unsure += 1
            } else if tag(choice) == AutoFixtures.tag(row.label) {
                right += 1
            } else {
                wrong.append("\(row.id) \(row.label) -> \(tag(choice)) \(choice.reason.label ?? "")")
            }
        }
        return (right, wrong, unsure)
    }

    /// Everyday words sent to Math & science is the costly mistake: none of
    /// the math set's everyday sentences may go there.
    func testNoEverydaySentenceOfTheMathSetGoesToMath() throws {
        let math = AutoFixtures.tag("math")
        let sentences = try SubjectFixtures.sentences().filter { $0.set == "heldout" }
        XCTAssertEqual(sentences.count, 50)
        var right = 0, wrong = 0, unsure = 0
        for sentence in sentences {
            let choice = try pick(sentence.text, nil)
            let isMath = sentence.label.contains("math")
            if !isMath {
                XCTAssertNotEqual(tag(choice), math, "\(sentence.id) \(sentence.text)")
            }
            if choice.reason == .fallback { unsure += 1 } else if (tag(choice) == math) == isMath { right += 1 } else { wrong += 1 }
        }
        print("Auto math set: \(right) right, \(wrong) wrong, \(unsure) unsure")
    }
}

/// What Auto learns from, and the order it chooses in.
final class AutoLearningTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var store: AutoLearnedStore!

    override func setUp() {
        super.setUp()
        suiteName = testSuiteName("AutoLearningTests")
        defaults = UserDefaults(suiteName: suiteName)
        FilterAutoSettings.setEnabled(true, in: defaults)
        store = AutoLearnedStore(url: nil, starter: AutoStarterExamples.load())
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func pick(_ text: String, _ context: DictationContext?) throws -> FilterChoice {
        FilterAutoSelector.resolve(
            try XCTUnwrap(FilterAutoSettings.currentConfig(in: defaults)), text: text, context: context, learner: store.learner()
        )
    }

    /// A Regenerate With switch teaches Auto that these words in this app
    /// mean that filter, and Remove takes exactly that back.
    func testASwitchTeachesTheSameWordsAndAppAndRemoveUndoesIt() throws {
        let text = "Can you move the quarterly numbers into the shared deck before Thursday"
        let slack = DictationContext(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", windowTitle: "planning")
        let before = try pick(text, slack)
        XCTAssertNotEqual(before.filter.mode, .writing, "Pick a sentence Auto does not already send to Writing")

        let source = AutoLearnedSource.dictation(
            .switched, label: CleanupFilterSelection.builtIn(.writing).tag, text: text,
            context: AutoContext(slack), recordingID: UUID()
        )
        store.add(source)
        let after = try pick(text, slack)
        XCTAssertEqual(after.filter.mode, .writing)
        guard case .learned(let filter, _, _) = after.reason else { return XCTFail("\(after.reason)") }
        XCTAssertEqual(filter, "Writing")

        store.remove(source.id)
        XCTAssertEqual(try pick(text, slack), before)
    }

    /// Review finding: the limit on long files also shrank what a later
    /// switch taught, so after a long file one switch no longer made the
    /// same words and app pick that filter.
    func testAfterALongFileASwitchStillTeachesTheSameWordsAndApp() throws {
        let writing = CleanupFilterSelection.builtIn(.writing).tag
        for (index, text) in try AutoFixtures.longWriting().enumerated() {
            store.add(AutoLearnedSource(label: writing, kind: .file, name: "doc-\(index).md", date: Date(), bag: AutoCountBag(finishedText: text)))
        }
        let text = "Can you move the quarterly numbers into the shared deck before Thursday"
        let slack = DictationContext(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", windowTitle: "planning")
        let before = try pick(text, slack)
        XCTAssertNotEqual(before.filter.mode, .writing, "Pick a sentence Auto does not already send to Writing")

        let source = AutoLearnedSource.dictation(.switched, label: writing, text: text, context: AutoContext(slack), recordingID: UUID())
        store.add(source)
        XCTAssertEqual(try pick(text, slack).filter.mode, .writing)

        store.remove(source.id)
        XCTAssertEqual(try pick(text, slack), before)
    }

    /// A second switch of the same dictation replaces the first, so it
    /// teaches one filter only.
    func testASecondSwitchOfTheSameDictationReplacesTheFirst() {
        let id = UUID()
        let text = "Ship the hotfix after the tests pass"
        store.add(.dictation(.switched, label: "writing", text: text, context: nil, recordingID: id))
        store.add(.dictation(.switched, label: "technical", text: text, context: nil, recordingID: id))
        XCTAssertTrue(store.sources(for: "writing").isEmpty)
        XCTAssertEqual(store.sources(for: "technical").count, 1)
    }

    /// Finished writing teaches its filter one example per sentence, with
    /// no text kept.
    func testAFileTeachesOneExamplePerSentenceAndKeepsNoText() throws {
        let file = AutoCountBag(finishedText: "The reaction was run at room temperature. Yield was measured by mass. Ok.")
        XCTAssertEqual(file.examples, 2, "A sentence under four words is not an example")
        let data = try JSONEncoder().encode(AutoLearnedSource(label: "homework", kind: .file, name: "lab.txt", date: Date(), bag: file))
        let saved = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(saved.contains("run at room"), "No run of three words is kept")
        XCTAssertTrue(file.terms.keys.allSatisfy { $0.split(separator: " ").count <= 2 }, "Only single words and pairs as counts")
    }

    /// The approved default: Auto is on for a new install, turned on once
    /// for an existing one, and stays off once turned off after that.
    func testAutoIsOnByDefaultAndTurnedOnOnceForExistingInstalls() {
        let fresh = UserDefaults(suiteName: suiteName + ".fresh")!
        defer { fresh.removePersistentDomain(forName: suiteName + ".fresh") }
        XCTAssertTrue(FilterAutoSettings.isEnabled(in: fresh))

        fresh.set(false, forKey: FilterAutoSettings.enabledKey)
        FilterAutoSettings.turnOnOnce(in: fresh)
        XCTAssertTrue(FilterAutoSettings.isEnabled(in: fresh))
        XCTAssertTrue(CustomCleanupFilterStore.load(from: fresh).contains { $0.id == CustomCleanupFilterStore.mathStarter.id })

        FilterAutoSettings.setEnabled(false, in: fresh)
        FilterAutoSettings.turnOnOnce(in: fresh)
        XCTAssertFalse(FilterAutoSettings.isEnabled(in: fresh))
    }

    /// Review finding: turning Auto off and on again saved the Math &
    /// science starter again after it was deleted, so Auto picked it again.
    func testADeletedMathStarterIsNotSavedAgain() {
        let math = CustomCleanupFilterStore.mathStarter.id
        XCTAssertTrue(CustomCleanupFilterStore.load(from: defaults).contains { $0.id == math })
        _ = CustomCleanupFilterStore.delete(id: math, in: defaults)

        FilterAutoSettings.setEnabled(false, in: defaults)
        FilterAutoSettings.setEnabled(true, in: defaults)
        FilterAutoSettings.turnOnOnce(in: defaults)
        XCTAssertFalse(CustomCleanupFilterStore.load(from: defaults).contains { $0.id == math })
    }

    /// The approved answer: a filter picked by hand under Auto is used for
    /// this dictation only, then Auto chooses again.
    func testAHandPickLastsOneDictation() {
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { false },
            filterProvider: { CustomCleanupFilterStore.currentSnapshot(in: self.defaults) },
            autoConfigProvider: { FilterAutoSettings.currentConfig(in: self.defaults) },
            nextPickTaker: { FilterAutoSettings.takeNextPick(in: self.defaults) }
        )
        CustomCleanupFilterStore.select(.builtIn(.technical), in: defaults)
        XCTAssertTrue(FilterAutoSettings.isEnabled(in: defaults), "Picking by hand keeps Auto on")

        let first = pipeline.takePlan()
        XCTAssertEqual(first.pick, .builtIn(.technical))
        XCTAssertEqual(first.plan.resolve(text: "Thanks, see you at six").reason, .manual)
        XCTAssertEqual(first.plan.resolve(text: "Thanks, see you at six").filter.mode, .technical)

        let second = pipeline.takePlan()
        XCTAssertNil(second.pick)
        guard case .auto = second.plan else { return XCTFail("The next dictation is Auto's again") }
    }

    // MARK: Rules checked across cases

    /// Rule: a filter's Use in rule that fits, or two of one filter's Auto
    /// words, always decides before what Auto learned. Bounded check: every
    /// held-out row, each with a fitting rule, two Auto words, both, or
    /// neither, against a learner taught the row's own words for Writing.
    func testRulesAndAutoWordsAlwaysDecideBeforeTheLearner() throws {
        let rows = try AutoFixtures.heldOut()
        var cases = 0
        for row in rows {
            let context = AutoFixtures.context(row) ?? DictationContext(bundleID: "com.apple.TextEdit", appName: "TextEdit", windowTitle: nil)
            store.add(.dictation(.switched, label: "writing", text: row.text, context: AutoContext(context), recordingID: UUID()))
            let words = FilterTriggers.words(row.text).filter { $0.count > 3 && !FilterTriggers.commonWords.contains($0) }
            for (hasRule, hasWords) in [(true, false), (false, true), (true, true), (false, false)] {
                guard !hasWords || Set(words).count >= 2 else { continue }
                var lab = CustomCleanupFilter(name: "Lab \(row.id)", baseMode: .homework, instructions: "Keep units.")
                if hasRule { lab.useIn = [FilterUseRule(bundleID: context.bundleID!, appName: context.appName ?? "")] }
                if hasWords { lab.triggers = Array(Set(words)).sorted().prefix(2).map { $0 } }
                CustomCleanupFilterStore.save([CustomCleanupFilterStore.mathStarter, lab], to: defaults)
                let choice = try pick(row.text, context)
                cases += 1
                switch (hasRule, hasWords) {
                case (true, _):
                    guard case .useIn = choice.reason else { return XCTFail("\(row.id) rule: \(choice.reason)") }
                    XCTAssertEqual(choice.filter.customID, lab.id, row.id)
                case (false, true):
                    guard case .triggers = choice.reason else { return XCTFail("\(row.id) words: \(choice.reason)") }
                    XCTAssertEqual(choice.filter.customID, lab.id, row.id)
                case (false, false):
                    XCTAssertNotEqual(choice.filter.customID, lab.id, "\(row.id): a filter with no examples")
                }
            }
        }
        XCTAssertGreaterThan(cases, 450)
    }

    /// Rule: Auto never picks a saved filter it has no examples for. Bounded
    /// check: every held-out row and every math-set sentence, with a saved
    /// filter that has no examples, rules or Auto words.
    func testASavedFilterWithNoExamplesIsNeverGuessed() throws {
        let empty = CustomCleanupFilter(name: "Letters", baseMode: .writing, instructions: "Formal letters.")
        CustomCleanupFilterStore.save([CustomCleanupFilterStore.mathStarter, empty], to: defaults)
        let config = try XCTUnwrap(FilterAutoSettings.currentConfig(in: defaults))
        XCTAssertTrue(config.learnable.contains { $0.tag == CleanupFilterSelection.custom(empty.id).tag }, "It is offered to the learner")
        // Names and words no example has are where an empty filter would
        // look likeliest, since nothing it lacks counts against it.
        let unseen = [
            "Ask Wojciechowski whether Przybylski signed the Szczecin paperwork",
            "Grzegorz and Małgorzata land in Wrocław on Tuesday",
            "Zbigniew Brzezinski Kowalczyk Ostrowski Wiśniewski",
        ].map { ($0, nil as DictationContext?) }
        let texts = try AutoFixtures.heldOut().map { ($0.text, AutoFixtures.context($0)) }
            + SubjectFixtures.sentences().map { ($0.text, nil as DictationContext?) } + unseen
        for (text, context) in texts {
            let guess = FilterAutoSelector.learnerGuess(config, text: text, context: AutoContext(context), learner: store.learner())
            XCTAssertNotEqual(guess?.filter.tag, CleanupFilterSelection.custom(empty.id).tag, text)
            XCTAssertNotEqual(try pick(text, context).filter.customID, empty.id, text)
        }

        store.add(AutoLearnedSource(
            label: CleanupFilterSelection.custom(empty.id).tag, kind: .file, name: "letter.txt", date: Date(),
            bag: AutoCountBag(finishedText: "Dear Ms. Patel, thank you for your kind letter of reference.")
        ))
        XCTAssertNotNil(store.learner().bags[CleanupFilterSelection.custom(empty.id).tag], "One file is enough to be guessed")
    }

    /// Review finding: a saved filter that already has Use in apps or Auto
    /// words was asked for them again.
    func testASavedFilterWithRulesIsAskedOnlyForAFile() {
        let label = CleanupFilterSelection.custom(UUID()).tag
        XCTAssertEqual(AutoLearnedSummary.line(for: label, hasRules: true, store: store), "Nothing yet. Teach it one file.")
        XCTAssertEqual(AutoLearnedSummary.line(for: label, hasRules: false, store: store),
                       "Nothing yet. Teach it one file, or give it Use in apps or Auto words.")
    }

    /// Rule: no title word is saved unless the dictation was switched or
    /// picked. Bounded check: every held-out row, with Auto taught each
    /// row's title, so title words lead its choices. What History saves of
    /// each choice, its reason and where it went, holds no title word the
    /// words dictated, the app's name or the filter's name do not.
    func testWhatHistorySavesOfAnAutoChoiceHoldsNoTitleWord() throws {
        let rows = try AutoFixtures.heldOut()
        for row in rows {
            guard let context = AutoFixtures.context(row) else { continue }
            store.add(.dictation(.picked, label: AutoFixtures.tag(row.label), text: row.text, context: AutoContext(context), recordingID: UUID()))
        }
        var titled = 0, ledByTitle = 0
        for row in rows {
            guard let context = AutoFixtures.context(row) else { continue }
            let auto = AutoContext(context)
            let choice = try pick(row.text, context)
            let saved = String(decoding: try JSONEncoder().encode(choice.reason), as: UTF8.self)
                + String(decoding: try JSONEncoder().encode(auto), as: UTF8.self)
            let names = [row.text, context.bundleID ?? "", context.appName ?? "", choice.filter.customName ?? choice.filter.mode.displayName, "window title"]
            let allowed = Set(FilterTriggers.words(names.joined(separator: " ")))
            let leaked = Set(FilterTriggers.words(saved)).intersection(auto.titleWords).subtracting(allowed)
            XCTAssertEqual(leaked, [], "\(row.id): \(saved)")
            if !auto.titleWords.isEmpty { titled += 1 }
            if case .learned(_, _, let cues) = choice.reason, cues.contains("window title") { ledByTitle += 1 }
        }
        XCTAssertGreaterThan(titled, 100)
        XCTAssertGreaterThan(ledByTitle, 10, "Enough choices led by the title to see a leak")
        print("Auto title check: \(titled) rows with a title, \(ledByTitle) led by it")
    }

    /// Rule: removing something Auto learned from gives back exactly the
    /// counts it had before. Property test: 200 seeded runs, each adding
    /// 1 to 12 held-out rows as switches, picks or files to random filters
    /// and removing a random subset in a random order.
    func testRemovingWhatAutoLearnedGivesBackExactlyTheEarlierCounts() throws {
        let rows = try AutoFixtures.heldOut()
        let labels = ["everyday", "writing", "technical", "homework", AutoFixtures.tag("math")]
        var generator = SeededGenerator(state: 0x4155_544F)
        let starter = AutoStarterExamples.load()
        for run in 0..<200 {
            let store = AutoLearnedStore(url: nil, starter: starter)
            let start = store.learner().bags
            var added: [AutoLearnedSource] = []
            for _ in 0..<Int.random(in: 1...12, using: &generator) {
                let row = rows.randomElement(using: &generator)!
                let label = labels.randomElement(using: &generator)!
                let source: AutoLearnedSource
                switch Int.random(in: 0..<3, using: &generator) {
                case 0: source = .dictation(.switched, label: label, text: row.text, context: AutoContext(AutoFixtures.context(row)), recordingID: UUID())
                case 1: source = .dictation(.picked, label: label, text: row.text, context: AutoContext(AutoFixtures.context(row)), recordingID: UUID())
                default: source = AutoLearnedSource(label: label, kind: .file, name: "\(row.id).txt", date: Date(), bag: AutoCountBag(finishedText: row.text))
                }
                guard !source.bag.isEmpty else { continue }
                let before = store.learner().bags
                store.add(source)
                XCTAssertNotEqual(store.learner().bags, before, "run \(run): what was added counts at once")
                // Adding then removing the same source at once is exact too.
                if Int.random(in: 0..<4, using: &generator) == 0 {
                    store.remove(source.id)
                    XCTAssertEqual(store.learner().bags, before, "run \(run): add then remove")
                    continue
                }
                added.append(source)
            }
            for source in added.shuffled(using: &generator) {
                store.remove(source.id)
            }
            XCTAssertEqual(store.learner().bags, start, "run \(run): every source removed")
        }
    }

    /// The learner's label in History names the filter, how sure it was and
    /// what counted most; unsure says so.
    func testHistorySaysWhatAutoPickedHowSureAndWhy() {
        let learned = FilterChoiceReason.learned(filter: "Technical", percent: 82, cues: ["refactor", "file", "Cursor", "branch"])
        XCTAssertEqual(learned.label, "Auto: Technical, 82% sure: refactor, file, Cursor")
        XCTAssertEqual(FilterChoiceReason.fallback.label, "Auto: unsure")
    }
}
