import AppKit
import GRDB
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// Filters get one home in the main window: the sidebar lists them, the
/// overview shows them as cards, and each filter has a page. These tests
/// follow the plan for that move: every control the old Cleanup and
/// Personalize Settings panes had lands in exactly one new place, every
/// route opens the new place, and filters saved before icons existed still
/// load.
@MainActor
final class FilterHomeTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var savedVocabulary: [VocabularyEntry] = []

    override func setUp() {
        super.setUp()
        suiteName = testSuiteName("FilterHomeTests")
        defaults = UserDefaults(suiteName: suiteName)
        savedVocabulary = VocabularyStore.load()
        _ = MainWindowRequest.takeRequest()
        _ = SettingsRequest.take()
    }

    override func tearDown() {
        VocabularyStore.save(savedVocabulary)
        defaults.removePersistentDomain(forName: suiteName)
        _ = MainWindowRequest.takeRequest()
        _ = SettingsRequest.take()
        super.tearDown()
    }

    // MARK: Icons

    /// The one saved field the plan adds: a filter saved before icons
    /// existed decodes with none and shows its base filter's icon.
    func testFilterSavedBeforeIconsLoadsWithItsBaseIcon() throws {
        let id = UUID()
        // A filter as an earlier version stored it, with no symbol key.
        let stored = """
        [{"id":"\(id.uuidString)","name":"Lab report","baseMode":"homework",\
        "instructions":"Past tense, like a lab notebook.","writesDigits":true,"triggers":["titration","burette"]}]
        """
        defaults.set(Data(stored.utf8), forKey: CustomCleanupFilterStore.dataKey)

        let loaded = try XCTUnwrap(CustomCleanupFilterStore.load(from: defaults).first)
        XCTAssertEqual(loaded.id, id)
        XCTAssertEqual(loaded.triggers, ["titration", "burette"])
        XCTAssertNil(loaded.symbol)
        XCTAssertEqual(FilterSymbol.symbol(for: loaded), "graduationcap", "Homework's icon, its base")

        var picked = loaded
        picked.symbol = "flask"
        try CustomCleanupFilterStore.upsert(picked, in: defaults)
        XCTAssertEqual(CustomCleanupFilterStore.load(from: defaults).first?.symbol, "flask", "A picked icon is saved")
        XCTAssertEqual(FilterSymbol.symbol(for: try XCTUnwrap(CustomCleanupFilterStore.load(from: defaults).first)), "flask")

        // A name outside the picker's set, such as one typed into the
        // preferences by hand, is dropped rather than drawn.
        let unknown = stored.replacingOccurrences(of: "\"triggers\"", with: "\"symbol\":\"not.a.symbol\",\"triggers\"")
        defaults.set(Data(unknown.utf8), forKey: CustomCleanupFilterStore.dataKey)
        XCTAssertNil(try XCTUnwrap(CustomCleanupFilterStore.load(from: defaults).first).symbol)
    }

    /// The plan: every filter has its own icon in History rows, the
    /// inspector and the toolbar chip, not only in the sidebar. Review
    /// found rows and the inspector still drew the base filter's icon.
    func testAPickedIconShowsInHistoryAndTheToolbarChip() {
        var picked = Self.lab
        picked.symbol = "flask"
        let row = Recording(
            id: UUID(), timestamp: Date(), fileName: "row.m4a", transcription: "The beaker held 50 mL.", duration: 2,
            status: .completed, progress: 1, sourceFileURL: nil, cleanupSource: .ollama,
            cleanupMode: picked.baseMode, cleanupFilterName: picked.name
        )
        XCTAssertEqual(DictationFacts(recording: row, savedFilters: [picked]).filterSymbol, "flask",
                       "History rows and the inspector both read this")
        XCTAssertEqual(DictationFacts(recording: row, savedFilters: [Self.lab]).filterSymbol, "graduationcap",
                       "A filter with no picked icon shows its base's")
        XCTAssertEqual(DictationFacts(recording: row, savedFilters: []).filterSymbol, "graduationcap",
                       "A deleted filter's rows show their base's icon")
        XCTAssertEqual(FilterSymbol.symbol(for: .custom(picked.id), filters: [picked]), "flask", "The toolbar chip's icon")
    }

    // MARK: Routing

    /// The menu bar's Manage Filters and Learn ask before any window shows;
    /// the window that appears opens the page, once.
    func testAPageRequestedBeforeTheWindowOpensWhenItAppears() {
        MainWindowRequest.open(.learn)
        var opened: [MainWindowPage] = []
        let host = OffscreenHost(
            Color.clear.modifier(OpenMainWindowPageRequests(request: { opened.append($0.page) })),
            size: CGSize(width: 100, height: 100)
        )
        XCTAssertEqual(opened, [.learn])

        MainWindowRequest.open(.filters)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(opened, [.learn, .filters], "A window already open follows the next request")
        XCTAssertNil(MainWindowRequest.takeRequest(), "Each request is handed to one window")
        withExtendedLifetime(host) {}
    }

    /// The menu bar's Filter menu names filters and wires Manage Filters
    /// to the target it is given. The menu bar's own action opens the main
    /// window first, so its request is covered by the test above.
    func testMenuBarFilterMenuWiresManageFiltersToItsTarget() throws {
        let menu = NSMenu()
        let target = MenuTarget()
        DictationModeMenu.populate(
            menu, filters: [Self.lab], isAuto: false, selection: .builtIn(.everyday), fallback: .builtIn(.everyday),
            target: target, select: #selector(MenuTarget.select(_:)), selectAuto: #selector(MenuTarget.selectAuto),
            manage: #selector(MenuTarget.manage)
        )
        XCTAssertEqual(menu.items.map(\.title).filter { !$0.isEmpty },
                       ["Auto"] + CleanupMode.allCases.map(\.displayName) + ["Lab report", "Manage Filters…"])
        let manage = try XCTUnwrap(menu.items.firstIndex { $0.title == "Manage Filters…" })
        menu.performActionForItem(at: manage)
        XCTAssertEqual(target.managed, 1)
    }

    // MARK: Uses

    /// Defect found in review: a filter's recent dictations followed its
    /// name, so renaming it emptied them and a new filter reusing a deleted
    /// one's name took them over. They follow the filter's id; a row saved
    /// before History kept the id matches by name.
    func testRecentDictationsFollowTheFilterThroughARename() async throws {
        let store = try RecordingStore(
            database: DatabaseQueue(),
            recordingsDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("FilterHomeTests"),
            cancelQueuedRecording: { _ in },
            stopPlayback: { _ in }
        )
        let lab = Self.lab
        var renamed = lab
        renamed.name = "Lab notebook"
        let sameName = CustomCleanupFilter(name: lab.name, baseMode: .writing, instructions: "Plain sentences.")

        func dictation(_ text: String) -> Recording {
            Recording(
                id: UUID(), timestamp: Date(), fileName: "\(UUID()).m4a", transcription: text, duration: 3,
                status: .completed, progress: 1, sourceFileURL: nil, cleanupSource: .ollama,
                cleanupMode: lab.baseMode, cleanupFilterName: lab.name
            )
        }
        let first = dictation("The titration took four minutes.")
        let second = dictation("Then the burette read 12.5 mL.")
        for row in [first, second] {
            try await store.addRecordingSync(row, source: DictationSource(
                recordingID: row.id, disposition: .pasteSent, filter: CleanupFilterSnapshot(filter: lab)
            ))
        }
        let legacy = dictation("Written before History kept the filter's id.")
        try await store.addRecordingSync(legacy)

        let recent = try await store.recentDictations(by: .custom(id: renamed.id, name: renamed.name), limit: 5)
        XCTAssertEqual(Set(recent.map(\.id)), [first.id, second.id])
        let other = try await store.recentDictations(by: .custom(id: sameName.id, name: sameName.name), limit: 5)
        XCTAssertEqual(other.map(\.id), [legacy.id])
    }

    /// Defect found in review: a row another filter wrote last, or none did,
    /// still showed the first filter's learned preferences and stayed on its
    /// page. These rows never kept which filter Regenerate With was given.
    func testOnlyTheFilterThatWroteARowLastClaimsIt() async throws {
        let store = try RecordingStore(
            database: DatabaseQueue(),
            recordingsDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("FilterHomeTests"),
            cancelQueuedRecording: { _ in },
            stopPlayback: { _ in }
        )
        let lab = Self.lab
        let notebook = CustomCleanupFilter(name: "Notebook", baseMode: .writing, instructions: "Plain sentences.")
        let contractions = LearnedPreference(
            mode: lab.baseMode, kind: .contractions, from: nil, to: nil, origin: .finalEdit, evidence: ["a1"],
            fromLegacyOnly: false, learnedAt: Date(), updatedAt: Date(), filterID: lab.id
        )
        func add(_ writer: CustomCleanupFilter?, status: RecordingStatus = .completed) async throws -> (id: UUID, learned: [String]?) {
            let row = Recording(
                id: UUID(), timestamp: Date(), fileName: "\(UUID()).m4a", transcription: "The beaker held 50 mL.", duration: 3,
                status: status, progress: 1, sourceFileURL: nil, cleanupSource: writer == nil ? .disabled : .ollama,
                cleanupMode: writer?.baseMode, cleanupFilterName: writer?.name
            )
            let source = DictationSource(
                recordingID: row.id, disposition: .pasteSent, filter: CleanupFilterSnapshot(filter: lab, learned: [contractions])
            )
            try await store.addRecordingSync(row, source: source)
            return (row.id, HistoryInspector.learned(for: row, source: source))
        }

        let written = try await add(lab)
        XCTAssertEqual(written.learned, [contractions.instruction])
        let regenerated = try await add(notebook)
        XCTAssertNil(regenerated.learned, "What Notebook had learned was never kept")
        let uncleaned = try await add(nil)
        XCTAssertEqual(uncleaned.learned, [], "Cleanup was off, so nothing learned was used")
        _ = try await add(lab, status: .failed)

        let onLab = try await store.recentDictations(by: .custom(id: lab.id, name: lab.name), limit: 5)
        XCTAssertEqual(onLab.map(\.id), [written.id])
        let onNotebook = try await store.recentDictations(by: .custom(id: notebook.id, name: notebook.name), limit: 5)
        XCTAssertEqual(onNotebook.map(\.id), [regenerated.id])
    }

    // MARK: Pages with a stand-in provider

    /// New filter's sample: a file is named and its text, cut to the
    /// example limit rather than refused however long it is, becomes the
    /// style example; dropped plain text is used directly, under the same limit.
    func testDroppedWritingIsNamedAndCutToTheExampleLimit() async throws {
        let folder = try scratchFolder()
        let entry = "Day 4: the titration of 25.0 mL of HCl with 0.100 M NaOH reached the end point at 24.6 mL, read at eye level.\n"
        let long = String(repeating: entry, count: 60)
        XCTAssertGreaterThan(long.count, FilterAssistantPrompt.maximumExampleLength)
        let longURL = folder.appendingPathComponent("lab-notebook.txt")
        try long.write(to: longURL, atomically: true, encoding: .utf8)
        let shortURL = folder.appendingPathComponent("one-entry.txt")
        try entry.write(to: shortURL, atomically: true, encoding: .utf8)

        let dropped = await FilterComposer.read([NSItemProvider(object: longURL as NSURL)])
        guard case .example(let example) = dropped else { return XCTFail("The long file was refused: \(String(describing: dropped))") }
        XCTAssertEqual(example.name, "lab-notebook.txt")
        XCTAssertEqual(example.text.count, FilterAssistantPrompt.maximumExampleLength)
        XCTAssertTrue(long.hasPrefix(example.text), "The example is the file's opening")

        // A file past the Learn page's read bound is cut too, not refused.
        let huge = String(repeating: entry, count: 5_200)
        XCTAssertGreaterThan(huge.count, CorrectionLearningSession.maximumLoadedCharacters)
        let hugeURL = folder.appendingPathComponent("whole-semester.txt")
        try huge.write(to: hugeURL, atomically: true, encoding: .utf8)
        let cut = await FilterComposer.read(hugeURL)
        guard case .example(let semester) = cut else { return XCTFail("The huge file was refused: \(cut)") }
        XCTAssertEqual(semester.text.count, FilterAssistantPrompt.maximumExampleLength)
        XCTAssertTrue(huge.hasPrefix(semester.text))

        let short = await FilterComposer.read([NSItemProvider(object: shortURL as NSURL)])
        XCTAssertEqual(short, .example(DroppedWriting(name: "one-entry.txt", text: entry.trimmingCharacters(in: .whitespacesAndNewlines))))

        let text = await FilterComposer.read([NSItemProvider(object: "Past tense, SI units." as NSString)])
        XCTAssertEqual(text, .example(DroppedWriting(name: "Dropped text", text: "Past tense, SI units.")))
    }

    /// The Train card replaces the page's teach area (the plan's filter
    /// training part): files dropped on it at once each train this filter,
    /// listed by name in the order dropped.
    func testFilesDroppedOnTheTrainCardEachTrainTheFilter() async throws {
        CustomCleanupFilterStore.save([Self.lab], to: defaults)
        let folder = try scratchFolder()
        let first = "The titration took four minutes."
        let second = "Then the burette read 12.5 mL."
        let urls = [folder.appendingPathComponent("monday.txt"), folder.appendingPathComponent("tuesday.txt")]
        try first.write(to: urls[0], atomically: true, encoding: .utf8)
        try second.write(to: urls[1], atomically: true, encoding: .utf8)
        let session = trainingSession(chat: Drafter(reply: #"{"rules": []}"#))
        let target = FilterTrainingTarget(learning: .filter(Self.lab), name: Self.lab.name, written: Self.lab.instructions)

        await FilterTrainingCard.receive(urls.map { NSItemProvider(object: $0 as NSURL) }, into: target, session: session)
        for _ in 0..<300 where session.isBusy { try await Task.sleep(nanoseconds: 10_000_000) }

        let files = FilterTrainingStore.files(for: .filter(Self.lab), in: defaults)
        XCTAssertEqual(files.map(\.name), ["monday.txt", "tuesday.txt"], "Both files, in the order dropped")
        XCTAssertEqual(files.map(\.characters), [first.count, second.count])
    }

    /// Finished files teach existing filters; a file on New filter is only a style sample.
    func testEachFilterPageTakesFinishedWorkOnlyInItsTrainCard() async throws {
        CustomCleanupFilterStore.save([Self.lab], to: defaults)
        let finished = try await suggestingSession()
        let builtIn = AccessibilityTree.withSwiftUITree { controlNames(in: .builtInPage, finished: finished) }
        let custom = AccessibilityTree.withSwiftUITree { controlNames(in: .customPage, finished: finished) }
        let newFilter = AccessibilityTree.withSwiftUITree { controlNames(in: .newFilterPage, finished: finished) }

        XCTAssertEqual(builtIn.filter { $0 == "Choose finished writing to teach Technical" }.count, 1, builtIn.description)
        XCTAssertEqual(custom.filter { $0 == "Choose finished writing to teach Lab report" }.count, 1, custom.description)
        for names in [builtIn, custom] {
            XCTAssertFalse(names.contains("Add a sample file of writing in this style"), "A filter's page takes no sample file")
        }
        XCTAssertTrue(newFilter.contains("Add a sample file of writing in this style"), "New filter's box takes a sample")
        XCTAssertFalse(newFilter.contains { $0.hasPrefix("Choose finished writing") }, "New filter has nothing to teach yet")
    }

    /// A custom filter's page: a suggested Auto word is added, a word is
    /// removed and typed words are saved, each onto the stored filter.
    func testAutoWordsChangedOnAFilterPageAreSaved() async throws {
        CustomCleanupFilterStore.save([Self.lab], to: defaults)
        let finished = try await suggestingSession()
        let host = filterPageHost(.custom(Self.lab.id), finished: finished, drafter: Drafter(reply: ""))

        XCTAssertTrue(press("Add titration to Lab report", in: host), "Pending suggestions stay visible with conditions closed")
        XCTAssertEqual(storedLab()?.triggers, ["procedure", "beaker", "titration"])
        XCTAssertTrue(press("Auto conditions", in: host))
        XCTAssertTrue(press("Remove Auto word beaker", in: host))
        XCTAssertEqual(storedLab()?.triggers, ["procedure", "titration"])

        let current = try XCTUnwrap(storedLab())
        XCTAssertTrue(try FilterPage.addWords("burette, pipette", to: current, in: defaults))
        XCTAssertEqual(storedLab()?.triggers, ["procedure", "titration", "burette", "pipette"])
        XCTAssertFalse(try FilterPage.addWords("  ", to: try XCTUnwrap(storedLab()), in: defaults), "Nothing typed, nothing saved")
        withExtendedLifetime(host) {}
    }

    /// Use in rules on a filter's page. The ask: Auto picks a filter from
    /// "the app and window title you dictate into", shown on each filter's page.
    func testUseInRulesAddedAndRemovedOnAFilterPageAreSaved() async throws {
        CustomCleanupFilterStore.save([Self.lab], to: defaults)
        let chromeHomework = FilterUseRule(bundleID: "com.google.Chrome", appName: "Google Chrome", titleWords: "HW")
        let anyWord = FilterUseRule(bundleID: "com.microsoft.Word", appName: "Microsoft Word")
        XCTAssertTrue(try FilterPage.addUseIn(chromeHomework, to: try XCTUnwrap(storedLab()), in: defaults))
        XCTAssertTrue(try FilterPage.addUseIn(anyWord, to: try XCTUnwrap(storedLab()), in: defaults))
        let again = FilterUseRule(bundleID: "com.google.Chrome", appName: "Google Chrome", titleWords: " hw ")
        XCTAssertFalse(try FilterPage.addUseIn(again, to: try XCTUnwrap(storedLab()), in: defaults), "The same app and words is the same rule")
        XCTAssertEqual(storedLab()?.useIn, [chromeHomework, anyWord])

        let finished = try await suggestingSession()
        let host = filterPageHost(.custom(Self.lab.id), finished: finished, drafter: Drafter(reply: ""))
        XCTAssertTrue(press("Auto conditions", in: host))
        XCTAssertTrue(press("Remove Google Chrome, window title has “HW”", in: host))
        XCTAssertEqual(storedLab()?.useIn, [anyWord])
        withExtendedLifetime(host) {}
    }

    /// The plan's question 4 answer: a rule such as "Never use em dashes",
    /// typed on a built-in filter's page, is saved, listed under You added,
    /// sent with that filter's cleanup only, and removable.
    func testARuleTypedOnABuiltInPageIsSavedAndSentOnlyWithThatFilter() throws {
        let notes = CustomCleanupFilter(name: "Meeting notes", baseMode: .everyday, instructions: "Short sentences.")
        CustomCleanupFilterStore.save([notes], to: defaults)
        let finished = FinishedFolderSession(defaults: defaults, candidateProvider: { [] },
                                             chatResolver: { throw URLError(.cancelled) })
        let host = filterPageHost(.builtIn(.everyday), finished: finished, drafter: Drafter(reply: ""))

        XCTAssertTrue(type("Never use em dashes", intoFieldWithPlaceholder: "Add a rule", in: host))
        XCTAssertTrue(press("Add the rule", in: host))

        XCTAssertEqual(TypedRuleStore.rules(for: .mode(.everyday), in: defaults), ["Never use em dashes"])
        XCTAssertEqual(CustomCleanupFilterStore.load(from: defaults), [notes], "No new filter is made")
        XCTAssertTrue(typedRules(.builtIn(.everyday)).contains("Never use em dashes"))
        XCTAssertEqual(typedRules(.builtIn(.writing)), [], "Another built-in never gets it")
        XCTAssertEqual(typedRules(.custom(notes.id)), [], "A saved filter built on Everyday never gets it")
        let headings = AccessibilityTree.withSwiftUITree {
            AccessibilityTree.labels(in: host.host, roles: [NSAccessibility.Role(rawValue: "AXHeading")])
        }
        XCTAssertTrue(headings.contains("You added"), headings.description)

        XCTAssertTrue(press("Remove rule: Never use em dashes", in: host))
        XCTAssertEqual(TypedRuleStore.rules(for: .mode(.everyday), in: defaults), [])
        XCTAssertEqual(typedRules(.builtIn(.everyday)), [])
        withExtendedLifetime(host) {}
    }

    /// Regression: with 500 words saved, Move to Vocabulary on a filter's
    /// page kept the preference and showed nothing. The ask: it tells the
    /// person nothing was moved and why.
    func testMoveToVocabularyOnAFilterPageSaysWhenVocabularyIsFull() throws {
        let lunch = LearnedPreference(
            mode: .everyday, kind: .spelling, from: "lunch", to: "launch", origin: .recognition, evidence: ["a"],
            fromLegacyOnly: true, learnedAt: Date(), updatedAt: Date()
        )
        LearnedPreferenceStore.save([lunch], to: defaults)
        let full = (1...500).map { VocabularyEntry(spoken: "heard name \($0)", replacement: "Name \($0)") }
        VocabularyStore.save(full)
        let finished = FinishedFolderSession(defaults: defaults, candidateProvider: { [] },
                                             chatResolver: { throw URLError(.cancelled) })
        let host = filterPageHost(.builtIn(.everyday), finished: finished, drafter: Drafter(reply: ""))
        func notice() -> String? {
            AccessibilityTree.withSwiftUITree { AccessibilityTree.texts(in: host.host) }
                .first { $0.contains("nothing was moved") }
        }

        XCTAssertTrue(press("Rules", in: host))
        XCTAssertTrue(press("Learned from your writing (1)", in: host))
        XCTAssertNil(notice(), "Nothing to say before the press")
        XCTAssertTrue(press("Move to Vocabulary: \(lunch.instruction)", in: host))
        XCTAssertEqual(VocabularyStore.load(), full)
        XCTAssertEqual(LearnedPreferenceStore.load(from: defaults).map(\.id), [lunch.id], "The preference is kept")
        XCTAssertTrue(try XCTUnwrap(notice(), "The page says nothing was moved").contains("Vocabulary is full"))

        VocabularyStore.save(Array(full.dropLast()))
        XCTAssertTrue(press("Move to Vocabulary: \(lunch.instruction)", in: host))
        XCTAssertEqual(VocabularyStore.load().last?.replacement, "launch")
        XCTAssertEqual(LearnedPreferenceStore.load(from: defaults), [])
        XCTAssertNil(notice(), "A move that worked leaves no notice")
        withExtendedLifetime(host) {}
    }

    /// The same on a saved filter's page: the typed rule is kept beside its
    /// own instructions, which stay as written, and goes when the filter is deleted.
    func testARuleTypedOnASavedFilterPageIsSavedAndRemovable() async throws {
        CustomCleanupFilterStore.save([Self.lab], to: defaults)
        let finished = try await suggestingSession()
        let host = filterPageHost(.custom(Self.lab.id), finished: finished, drafter: Drafter(reply: ""))

        XCTAssertTrue(type("Never use em dashes.", intoFieldWithPlaceholder: "Add a rule", in: host))
        XCTAssertTrue(press("Add the rule", in: host))
        XCTAssertEqual(storedLab()?.instructions, Self.lab.instructions, "The filter's own instructions stay as written")
        XCTAssertEqual(typedRules(.custom(Self.lab.id)), ["Never use em dashes."])
        XCTAssertEqual(typedRules(.builtIn(.homework)), [], "Its base never gets it")

        XCTAssertTrue(type("never use em dashes.", intoFieldWithPlaceholder: "Add a rule", in: host))
        XCTAssertTrue(press("Add the rule", in: host))
        XCTAssertEqual(typedRules(.custom(Self.lab.id)), ["Never use em dashes."], "The same rule is kept once")

        XCTAssertTrue(press("Remove rule: Never use em dashes.", in: host))
        XCTAssertEqual(typedRules(.custom(Self.lab.id)), [])

        // Review finding: the page lists a rule as the prompt sends it, with
        // its double quotes as apostrophes, and its remove still finds it.
        XCTAssertTrue(type(#"Never write "basically""#, intoFieldWithPlaceholder: "Add a rule", in: host))
        XCTAssertTrue(press("Add the rule", in: host))
        XCTAssertTrue(press("Remove rule: Never write 'basically'", in: host))
        XCTAssertEqual(TypedRuleStore.rules(for: .filter(Self.lab), in: defaults), [])

        XCTAssertTrue(try TypedRuleStore.add("Write SI units with symbols.", to: .filter(Self.lab), in: defaults))
        CustomCleanupFilterStore.delete(id: Self.lab.id, in: defaults)
        XCTAssertEqual(TypedRuleStore.rules(for: .filter(Self.lab), in: defaults), [], "Deleting the filter takes its typed rules")
        withExtendedLifetime(host) {}
    }

    /// The simplified filter page leads with the written example, not the spoken text or instructions.
    func testFilterStartsWithOnlyTheWrittenExampleAndExpandsToShowTheOriginalAndInstructions() throws {
        CustomCleanupFilterStore.save([Self.lab], to: defaults)
        let finished = FinishedFolderSession(defaults: defaults, candidateProvider: { [] },
                                             chatResolver: { throw URLError(.cancelled) })
        let host = filterPageHost(.custom(Self.lab.id), finished: finished, drafter: Drafter(reply: ""))
        let example = Self.lab.baseMode.example
        func text() -> [String] { AccessibilityTree.withSwiftUITree { AccessibilityTree.texts(in: host.host) } }
        let initial = text()
        XCTAssertTrue(initial.contains("Written: \(example.written)"))
        XCTAssertFalse(initial.contains("You said: \(example.spoken)"))
        XCTAssertFalse(initial.contains(Self.lab.instructions))
        XCTAssertTrue(press("Example", in: host))
        XCTAssertTrue(text().contains("You said: \(example.spoken)"))
        XCTAssertTrue(press("Rules", in: host))
        XCTAssertTrue(text().contains(Self.lab.instructions))
        XCTAssertTrue(press("Rules", in: host))
        XCTAssertFalse(text().contains(Self.lab.instructions))
    }

    // MARK: Learn and Words

    /// An essay as someone finishes one, saved as a Word document: Learn's
    /// drop zone takes the file the captain asked to upload more easily.
    private func essayDocument() throws -> URL {
        let essay = """
        My first semester taught me that a schedule is only useful if you keep it. I planned every week on Sunday, \
        and by Wednesday the plan had usually changed: a lab ran long, a friend needed help, or a reading took twice \
        as long as I expected.

        What worked was smaller. I kept three tasks for each day, wrote them on a card, and crossed them off. \
        When a day went badly, I moved one task, not five, and I stopped treating a missed plan as a failure.
        """
        let url = try scratchFolder().appendingPathComponent("Essay final.docx")
        let data = try NSAttributedString(string: essay).data(
            from: NSRange(location: 0, length: essay.utf16.count),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML]
        )
        try data.write(to: url)
        return url
    }

    /// A provider on another computer, so Learn asks before sending.
    private static let remote = CleanupProviderDestination(
        providerID: .ollama, model: "llama3.2", isOnThisMac: false, server: "http://10.0.0.5:11434"
    )

    private func learnHost(training: FilterTrainingSession, teaches: CleanupFilterSelection,
                           pasted: String = "", file: DroppedWriting? = nil) -> OffscreenHost<AnyView> {
        let finished = FinishedFolderSession(defaults: defaults, candidateProvider: { [] },
                                             chatResolver: { throw URLError(.cancelled) })
        let page = LearnPage(finishedFolder: finished, training: training, teaches: teaches,
                             pasted: pasted, file: file, defaults: defaults)
        let host = OffscreenHost(AnyView(page.defaultAppStorage(defaults)), size: CGSize(width: 780, height: 1_400))
        settle(host)
        return host
    }

    private func waitWhileBusy(_ session: FilterTrainingSession, in host: OffscreenHost<AnyView>) async throws {
        for _ in 0..<300 where session.isBusy { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(session.isBusy, "Learn finished")
        settle(host)
    }

    /// The goal: a file on Learn, a filter picked, Learn pressed. It asks
    /// before any of the file goes to a provider off this Mac, then the
    /// rules it suggests come back for Keep or Skip, and a kept rule is
    /// sent with that filter.
    func testAFileOnLearnAsksFirstThenSuggestsRulesToKeepOrSkip() async throws {
        let read = await LearnPage.read(try essayDocument())
        guard case .example(let essay) = read else { return XCTFail("The Word file was not read: \(read)") }
        XCTAssertEqual(essay.name, "Essay final.docx")
        XCTAssertTrue(essay.text.hasPrefix("My first semester taught me"))
        XCTAssertEqual(LearnPage.wordCount(essay.text), "\(essay.text.split(whereSeparator: \.isWhitespace).count) words")

        let drafter = Drafter(reply: #"{"rules": ["Use the Oxford comma in lists of three or more.", "Write numbers under ten as words."]}"#)
        let training = FilterTrainingSession(destinationProvider: { Self.remote }, chatResolver: { drafter }, budgetProvider: { nil },
                                             candidateProvider: { [] }, defaults: defaults)
        let host = learnHost(training: training, teaches: .builtIn(.writing), file: essay)

        XCTAssertTrue(press("Suggest rules for Writing", in: host))
        XCTAssertNotNil(training.ask, "Learn asks before sending")
        XCTAssertEqual(drafter.requests.count, 0, "Nothing is sent before the yes")

        XCTAssertTrue(press("Send this writing to \(Self.remote.summary) and suggest rules", in: host))
        try await waitWhileBusy(training, in: host)
        XCTAssertTrue(drafter.sent.contains("What worked was smaller."), "The file's text went to the provider after the yes")
        XCTAssertEqual(FilterTrainingStore.files(for: .mode(.writing), in: defaults).map(\.name), ["Essay final.docx"])

        XCTAssertTrue(press("Keep rule: Use the Oxford comma in lists of three or more.", in: host))
        XCTAssertTrue(press("Skip rule: Write numbers under ten as words.", in: host))
        let sent = (FilterPage.requestInstructions(for: .builtIn(.writing), in: defaults) ?? []).map(\.text)
        XCTAssertTrue(sent.contains("Use the Oxford comma in lists of three or more."), "A kept rule is sent with Writing")
        XCTAssertFalse(sent.contains("Write numbers under ten as words."), "A skipped rule is not")
        XCTAssertFalse((FilterPage.requestInstructions(for: .builtIn(.everyday), in: defaults) ?? []).map(\.text)
            .contains("Use the Oxford comma in lists of three or more."), "Only the picked filter learns it")
        withExtendedLifetime(host) {}
    }

    /// Cancel on Learn's question sends none of the writing and keeps nothing.
    func testCancelOnLearnsQuestionSendsNothing() async throws {
        let drafter = Drafter(reply: #"{"rules": ["Use the Oxford comma in lists of three or more."]}"#)
        let training = FilterTrainingSession(destinationProvider: { Self.remote }, chatResolver: { drafter }, budgetProvider: { nil },
                                             candidateProvider: { [] }, defaults: defaults)
        let host = learnHost(training: training, teaches: .builtIn(.writing),
                             pasted: "I kept three tasks for each day, wrote them on a card, and crossed them off.")

        XCTAssertTrue(press("Suggest rules for Writing", in: host))
        XCTAssertTrue(press("Cancel", in: host))
        try await waitWhileBusy(training, in: host)
        XCTAssertNil(training.ask)
        XCTAssertEqual(drafter.requests.count, 0)
        XCTAssertEqual(FilterTrainingStore.load(from: defaults), [])

        XCTAssertTrue(press("Suggest rules for Writing", in: host), "The pasted text stays to try again")
        XCTAssertNotNil(training.ask)
        training.answer(.cancel)
        withExtendedLifetime(host) {}
    }

    /// Pasted text teaches the picked filter the same way, listed by when
    /// it was pasted.
    func testPastedTextOnLearnSuggestsRulesForThePickedFilter() async throws {
        let notes = CustomCleanupFilter(name: "Meeting notes", baseMode: .everyday, instructions: "Short sentences.")
        CustomCleanupFilterStore.save([notes], to: defaults)
        let drafter = Drafter(reply: #"{"rules": ["Start each action item with a verb."]}"#)
        let training = trainingSession(chat: drafter)
        let host = learnHost(training: training, teaches: .custom(notes.id),
                             pasted: "Decisions: ship the beta Friday. Actions: Sam drafts the notes, Priya books the room.")

        XCTAssertTrue(press("Suggest rules for Meeting notes", in: host))
        try await waitWhileBusy(training, in: host)
        XCTAssertTrue(drafter.sent.contains("Priya books the room."), "The pasted text is what was read")
        let files = FilterTrainingStore.files(for: .filter(notes), in: defaults)
        XCTAssertEqual(files.count, 1)
        XCTAssertTrue(files[0].name.hasPrefix("Pasted text, "), files[0].name)
        XCTAssertEqual(FilterTrainingStore.files(for: .mode(.everyday), in: defaults), [], "Its base learns nothing")
        XCTAssertTrue(press("Keep rule: Start each action item with a verb.", in: host))
        XCTAssertTrue((FilterPage.requestInstructions(for: .custom(notes.id), in: defaults) ?? []).map(\.text)
            .contains("Start each action item with a verb."))
        withExtendedLifetime(host) {}
    }

    /// Learn redesign: the question must describe the writing that will actually
    /// leave the Mac. Matching alone must not grant permission for excerpts.
    func testLearnPasteLocksWhileAskingAndMatchOnlyReportsNoMatches() async throws {
        let chat = Drafter(reply: #"{"rules": []}"#)
        let training = FilterTrainingSession(destinationProvider: { Self.remote }, chatResolver: { chat }, budgetProvider: { nil },
                                             candidateProvider: { [] }, defaults: defaults)
        let host = learnHost(training: training, teaches: .builtIn(.writing))
        let editor = try XCTUnwrap(host.allViews().compactMap { $0 as? FileDropTextView }.first)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let paragraph = "When a day went badly, I moved one task, not five, and I stopped treating a missed plan as a failure."
        board.setString(paragraph, forType: .string)
        XCTAssertTrue(editor.readSelection(from: board, type: .string))
        settle(host)
        XCTAssertTrue(learnText(host).contains(Self.remote.summary))
        XCTAssertNil(training.ask)
        let shortcut = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: host.window.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        XCTAssertTrue(host.window.performKeyEquivalent(with: shortcut))
        settle(host)
        XCTAssertEqual(training.ask?.works.first?.content, .text(paragraph))
        XCTAssertFalse(editor.isEditable)
        XCTAssertNil(editor.onFileDrop)
        XCTAssertTrue(learnText(host).contains("matched edits"))
        try captureLearn(host, "paste-consent")
        XCTAssertTrue(press("Match only", in: host))
        try await waitWhileBusy(training, in: host)
        XCTAssertEqual(FilterTrainingStore.files(for: .mode(.writing), in: defaults).map(\.partsSent), [0])
        let stored = try XCTUnwrap(defaults.data(forKey: FilterTrainingStore.dataKey))
        XCTAssertNil(stored.range(of: Data(paragraph.utf8)))
        XCTAssertTrue(chat.requests.isEmpty)
        XCTAssertFalse(training.sendsWithoutAsking(to: Self.remote))
        XCTAssertTrue(learnText(host).contains("No matching dictations."))
        XCTAssertTrue(editor.isEditable)
        try captureLearn(host, "match-only")
    }

    /// Learn redesign: returning a selection from Choose file and dropping a
    /// file both stage it locally. The reset and global switch must still work.
    func testLearnChooseDropResetAndTurnOff() async throws {
        let url = try essayDocument()
        let blank = url.deletingLastPathComponent().appendingPathComponent("Empty draft.txt")
        try "\n".write(to: blank, atomically: true, encoding: .utf8)
        let rule = "Use the Oxford comma in lists of three or more."
        let chat = Drafter(reply: #"{"rules": ["Use the Oxford comma in lists of three or more."]}"#)
        let training = FilterTrainingSession(destinationProvider: { Self.remote }, chatResolver: { chat }, budgetProvider: { nil },
                                             candidateProvider: { [] }, defaults: defaults)
        let folder = FinishedFolderSession(defaults: defaults, candidateProvider: { [] }, chatResolver: { chat })
        var selection: URL?
        var page = LearnPage(finishedFolder: folder, training: training, teaches: .builtIn(.writing), defaults: defaults)
        page.chooseDocument = { $0(selection) }
        let host = OffscreenHost(AnyView(page.defaultAppStorage(defaults)), size: CGSize(width: 440, height: 660))
        settle(host)
        let choose = "Choose a file of finished writing"
        let suggest = "Suggest rules for Writing"
        XCTAssertTrue(press(choose, in: host))
        let editor = try XCTUnwrap(host.allViews().compactMap { $0 as? FileDropTextView }.first)
        try XCTUnwrap(editor.onFileDrop)([blank])
        try await waitForLearnText("has no text", in: host)
        try captureLearn(host, "empty-file")
        selection = url
        XCTAssertTrue(press(choose, in: host))
        try await waitForLearnText(url.lastPathComponent, in: host)
        XCTAssertFalse(learnText(host).contains("has no text"))
        XCTAssertTrue(chat.requests.isEmpty)
        XCTAssertNil(training.ask)
        XCTAssertTrue(press(suggest, in: host))
        XCTAssertEqual(training.ask?.works.first?.name, url.lastPathComponent)
        XCTAssertTrue(press("Send this writing to \(Self.remote.summary) and suggest rules", in: host))
        try await waitWhileBusy(training, in: host)
        XCTAssertTrue(press("Keep rule: \(rule)", in: host))
        try captureLearn(host, "remembered")
        XCTAssertTrue(press("Ask before sending finished writing to \(Self.remote.summary)", in: host))
        let cleared = try XCTUnwrap(host.allViews().compactMap { $0 as? FileDropTextView }.first)
        try XCTUnwrap(cleared.onFileDrop)([url])
        try await waitForLearnText(url.lastPathComponent, in: host)
        XCTAssertTrue(press(suggest, in: host))
        XCTAssertNotNil(training.ask)
        // The native switch can report false from AXPress even when it toggles.
        XCTAssertTrue(training.isLearningEnabled)
        _ = press("Learn from finished writing", in: host)
        XCTAssertFalse(training.isLearningEnabled)
        let send = AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: host.host) { HostedAction.spokenText(of: $0) == "Send this writing to \(Self.remote.summary) and suggest rules" }
        }
        XCTAssertFalse(try XCTUnwrap(send).isEnabled)
        XCTAssertTrue(press("Cancel", in: host))
        XCTAssertTrue(learnText(host).contains("aren’t used"))
        XCTAssertEqual(FilterTrainingStore.files(for: .mode(.writing), in: defaults).flatMap(\.approvedRules).map(\.text), [rule])
        XCTAssertEqual(chat.requests.count, 1)
        try captureLearn(host, "off-with-file")
    }

    /// A settings sheet can change the destination without redrawing Learn.
    /// Neither answer may send matched edits under the old question.
    func testLearnRefusesBothAnswersIfTheDestinationChangedSinceDrawing() async throws {
        let original = "Basically the walk to the station takes fifteen minutes, so we should leave before eight."
        let candidate = CorrectionCandidate(id: UUID(), timestamp: Date(), emitted: original, cleanupInput: original,
                                            recognizer: original, provenance: .mode(.writing))
        let writing = "The walk to the station takes fifteen minutes, so we should leave before eight."
        for label in ["Match only", "Send this writing to \(Self.remote.summary) and suggest rules"] {
            var destination = Self.remote
            let chat = Drafter(reply: #"{"preferences": []}"#)
            let training = FilterTrainingSession(destinationProvider: { destination }, chatResolver: { chat }, budgetProvider: { nil },
                                                 candidateProvider: { [candidate] }, defaults: defaults)
            let host = learnHost(training: training, teaches: .builtIn(.writing), pasted: writing)
            XCTAssertTrue(press("Suggest rules for Writing", in: host))
            let question = try XCTUnwrap(training.ask)
            try AccessibilityTree.withSwiftUITree {
                let button = try XCTUnwrap(HostedAction.first(in: host.host) { HostedAction.spokenText(of: $0) == label })
                XCTAssertTrue(button.isEnabled)
                destination = CleanupProviderDestination(providerID: .openAI, model: "gpt-5-mini", isOnThisMac: false)
                XCTAssertTrue(button.press())
            }
            try await waitWhileBusy(training, in: host)
            XCTAssertEqual(training.ask, question, label)
            XCTAssertTrue(learnText(host).contains("Cancel and try again"), label)
            XCTAssertTrue(chat.requests.isEmpty, label)
            XCTAssertFalse(training.sendsWithoutAsking(to: Self.remote), label)
            XCTAssertTrue(press("Cancel", in: host))
        }
    }

    /// The Learn off state stops submission, not browsing other filters’ suggestions.
    func testLearnOffKeepsTheReviewTargetAvailable() throws {
        defaults.set(false, forKey: LearnedPreferenceStore.enabledKey)
        let host = learnHost(training: trainingSession(chat: Drafter(reply: "")), teaches: .builtIn(.writing),
                             pasted: "We should leave before eight.")
        try AccessibilityTree.withSwiftUITree {
            let target = try XCTUnwrap(HostedAction.first(in: host.host) { HostedAction.spokenText(of: $0) == "Filter to teach" })
            let suggest = try XCTUnwrap(HostedAction.first(in: host.host) { HostedAction.spokenText(of: $0) == "Suggest rules for Writing" })
            XCTAssertTrue(target.isEnabled)
            XCTAssertFalse(suggest.isEnabled)
        }
    }

    /// Learn redesign: a file arriving after Learn opened must be visible
    /// without expanding the watched folder, even in the smallest column.
    func testLearnOpensForANewFolderMatch() async throws {
        let original = "I kept three tasks for each day, wrote them on a card, and crossed them off when I finished them."
        let candidate = CorrectionCandidate(id: UUID(), timestamp: Date(), emitted: original, cleanupInput: original,
                                            recognizer: original, provenance: .mode(.writing))
        let chat = Drafter(reply: #"{"preferences": []}"#)
        let folder = FinishedFolderSession(defaults: defaults, candidateProvider: { [candidate] }, chatResolver: { chat })
        defer { folder.stopWatching() }
        let target = CustomCleanupFilter(name: "Weekly planning and meeting notes", baseMode: .writing, instructions: "Use short paragraphs.")
        CustomCleanupFilterStore.save([target], to: defaults)
        let training = FilterTrainingSession(destinationProvider: { Self.remote }, chatResolver: { chat }, budgetProvider: { nil },
                                             candidateProvider: { [] }, defaults: defaults)
        let page = LearnPage(finishedFolder: folder, training: training, teaches: .custom(target.id), defaults: defaults)
        let host = OffscreenHost(AnyView(page.defaultAppStorage(defaults)), size: CGSize(width: MainWindowPanes.minimum.width, height: 960))
        // The page shows this folder's path.
        let directory = URL(fileURLWithPath: "/tmp/WorkFlow learn page", isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let name = "Planning.txt"
        try original.replacingOccurrences(of: "day,", with: "day;").write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        folder.choose(directory)
        try await waitForLearnText(name, in: host)
        XCTAssertEqual(folder.badgeCount, 1)
        XCTAssertTrue(learnText(host).contains(Self.remote.summary))
        XCTAssertTrue(chat.requests.isEmpty)
        settle(host)
        try captureLearn(host, "waiting")
    }

    private func learnText(_ host: OffscreenHost<AnyView>) -> String {
        AccessibilityTree.withSwiftUITree { AccessibilityTree.texts(in: host.host).joined(separator: "\n") }
    }

    private func waitForLearnText(_ text: String, in host: OffscreenHost<AnyView>) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !learnText(host).contains(text), Date() < deadline {
            await Task.yield()
            host.host.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(learnText(host).contains(text), learnText(host))
    }

    private func captureLearn(_ host: OffscreenHost<AnyView>, _ state: String) throws {
        try capture(host, "learn-\(state)")
    }

    private func capture(_ host: OffscreenHost<AnyView>, _ name: String) throws {
        guard ProcessInfo.processInfo.environment["WF_RENDER_DIR"] != nil else { return }
        let view = host.host
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        ShareReadyRenders.save(bitmap, name: name, in: self)
    }

    /// Two pastes in one minute keep separate names, so the second is not
    /// refused as already learned.
    func testPastesInTheSameMinuteGetTheirOwnNames() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let first = LearnPage.pastedName(at: date, taken: [])
        XCTAssertTrue(first.hasPrefix("Pasted text, "))
        XCTAssertEqual(LearnPage.pastedName(at: date, taken: [first]), first + " (2)")
        XCTAssertEqual(LearnPage.pastedName(at: date, taken: [first, first + " (2)"]), first + " (3)")
    }

    /// The ask: a list's page says in one line that a copy was set aside,
    /// with one way to save it and one to delete it, only while one exists.
    func testEachListsPageSaysACopyWasSetAside() throws {
        let finished = FinishedFolderSession(defaults: defaults, candidateProvider: { [] },
                                             chatResolver: { throw URLError(.cancelled) })
        let savedCopies = [VocabularyStore.dataKey, CustomCleanupFilterStore.dataKey].map {
            ($0 + ".unreadableCopies", UserDefaults.standard.object(forKey: $0 + ".unreadableCopies"))
        }
        defer { for (key, value) in savedCopies { UserDefaults.standard.set(value, forKey: key) } }
        let pages: [(entries: String, key: String, defaults: UserDefaults, host: () -> OffscreenHost<AnyView>)] = [
            ("words", VocabularyStore.dataKey, .standard, {
                OffscreenHost(AnyView(WordsPage(findLookupKey: { true })), size: CGSize(width: 780, height: 700))
            }),
            ("filters", CustomCleanupFilterStore.dataKey, .standard, {
                OffscreenHost(AnyView(FiltersOverviewPage(writingFilter: WritingFilterPreferences(), onOpen: { _ in })), size: CGSize(width: 780, height: 700))
            }),
            ("filter rules", TypedRuleStore.dataKey, defaults, {
                self.filterPageHost(.builtIn(.everyday), finished: finished, drafter: Drafter(reply: ""))
            }),
        ]
        for page in pages {
            let line = "Some \(page.entries) could not be read. A copy of the list was set aside."
            let picture = "copy-" + page.entries.replacingOccurrences(of: " ", with: "-")
            func shown(_ host: OffscreenHost<AnyView>) -> (line: Bool, buttons: [String]) {
                settle(host)
                return AccessibilityTree.withSwiftUITree {
                    (AccessibilityTree.texts(in: host.host).contains(line),
                     AccessibilityTree.labels(in: host.host, roles: [.button]).filter { $0.hasSuffix("the copy of your \(page.entries)") })
                }
            }
            page.defaults.removeObject(forKey: page.key + ".unreadableCopies")
            let host = page.host()
            XCTAssertFalse(shown(host).line)
            XCTAssertEqual(shown(host).buttons, [])
            try capture(host, "\(picture)-none")

            // While the page is open, as a change to the list sets it aside.
            page.defaults.set([Data("[{]".utf8)], forKey: page.key + ".unreadableCopies")
            XCTAssertTrue(shown(host).line, page.entries)
            XCTAssertEqual(shown(host).buttons, ["Save the copy of your \(page.entries)", "Delete the copy of your \(page.entries)"])
            try capture(host, "\(picture)-shown")

            SetAsideCopies(of: [page.key], in: page.defaults)?.delete()
            XCTAssertFalse(shown(host).line, page.entries)
            withExtendedLifetime(host) {}
        }
    }

    /// Words has one add row: a heard-as and write-as phrase typed there
    /// and added become the newest word, and the row clears.
    func testWordsAddRowAddsTheTypedWord() {
        VocabularyStore.save([VocabularyEntry(spoken: "note book", replacement: "notebook")])
        let host = OffscreenHost(AnyView(WordsPage()), size: CGSize(width: 780, height: 900))
        settle(host)
        XCTAssertEqual(host.allViews().compactMap { $0 as? NSTextField }.filter { ($0.placeholderString ?? "").hasPrefix("Heard as, e.g.") }.count, 1,
                       "One add row")

        XCTAssertTrue(type("work flow", intoFieldWithPlaceholder: "Heard as, e.g.", in: host))
        XCTAssertTrue(type("WorkFlow", intoFieldWithPlaceholder: "Write as, e.g.", in: host))
        XCTAssertTrue(press("Add the word", in: host))

        let saved = VocabularyStore.load()
        XCTAssertEqual(saved.map(\.spoken), ["note book", "work flow"])
        XCTAssertEqual(saved.map(\.replacement), ["notebook", "WorkFlow"])
        let fields = host.allViews().compactMap { $0 as? NSTextField }
        XCTAssertEqual(fields.first { ($0.placeholderString ?? "").hasPrefix("Write as, e.g.") }?.stringValue, "", "The add row clears")
        XCTAssertNil(WordsPage.adding(heard: "jason", written: "  ", to: saved), "Nothing to write as, nothing added")
        withExtendedLifetime(host) {}
    }

    /// Ask: Words opens without freezing with 500 words saved. Building a
    /// switch, two fields and a button for each of them at once froze the
    /// app for seconds, with or without VoiceOver.
    func testWordsBuildsOnlyTheRowsNearTheVisibleOnes() {
        let host = wordsPage(count: 500)
        let built = host.allViews().compactMap { ($0 as? NSTextField)?.stringValue }.filter { $0.hasPrefix("heard ") }
        XCTAssertTrue(built.contains("heard 500"), "The newest word is on the first screen")
        XCTAssertLessThan(built.count, 100, "A 700-point page shows about 20 of the 500 words")
        withExtendedLifetime(host) {}
    }

    /// Tab moves only between rows that are built, so without help it goes
    /// back to the top from the last of them and never reaches the older
    /// words. In the app's main window, and not in one with only this page,
    /// AppKit's order also leaves out some of the rows that are built. The
    /// presses are queued all at once, as a held key does when the Mac is busy.
    func testTabReachesEveryWordHoweverFastItIsPressed() throws {
        let fields = (1...60).reversed().flatMap { ["heard \($0)", "Name \($0)"] }
        for (key, order) in [("\t", fields), ("\u{19}", fields.reversed())] {
            saveWords(count: 60)
            let main = try MainWindowHost(recordings: [], size: MainWindowPanes.opening, scheme: .light, appStorage: defaults)
            defer { main.close() }
            AccessibilityTree.withSwiftUITree {
                XCTAssertEqual(HostedAction.first(in: main.host) { HostedAction.spokenText(of: $0) == "Words" }?.press(), true, "The sidebar opens Words")
            }
            main.settle { (try? field("heard 60", in: main)) != nil }
            let page = try page(in: main)
            page.scroll(NSPoint(x: 0, y: key == "\t" ? 0 : page.frame.height))
            main.settle()
            main.window.makeFirstResponder(try field(order[0], in: main))
            let editor = try XCTUnwrap(main.window.firstResponder as? NSTextView)
            XCTAssertEqual(pressTogether(key, times: order.count - 1, in: main.window) { editor.string }, Array(order.dropFirst()))
        }
    }

    /// VoiceOver goes from one element to the next and scrolls to it, so the
    /// word after the last one in view has to be there for it, to the end.
    func testVoiceOverFindsANextWordDownToTheOldest() throws {
        let host = wordsPage(count: 100)
        try AccessibilityTree.withSwiftUITree {
            var oldest = 101, last = 0
            repeat {
                last = oldest
                let names = AccessibilityTree.labels(in: host.host, roles: [.button])
                oldest = (1...100).first { names.contains("Delete replacement from heard \($0) to Name \($0)") } ?? last
                settle(host)
                let row = try field("heard \(oldest)", in: host)
                try page(in: host).scrollToVisible(row.convert(row.bounds, to: page(in: host)))
                settle(host)
            } while oldest < last
            XCTAssertEqual(oldest, 1)
        }
    }

    private func page(in host: some HostedControls) throws -> NSView {
        try XCTUnwrap(host.allViews().compactMap { ($0 as? NSScrollView)?.documentView }.max { $0.frame.height < $1.frame.height })
    }

    private func field(_ text: String, in host: some HostedControls) throws -> NSTextField {
        try XCTUnwrap(host.allViews().compactMap { $0 as? NSTextField }.first { $0.stringValue == text })
    }

    /// What `read` says after each press, with nothing run between them. They
    /// pass through the app's queue because the page reads its current event;
    /// the window is never key, so it is handed them directly.
    private func pressTogether(_ key: String, times: Int, in window: NSWindow, read: () -> String) -> [String] {
        for press in 0..<times {
            NSApp.postEvent(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: key == "\t" ? [] : .shift, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: press > 0, keyCode: 48
            )!, atStart: false)
        }
        var presses: [NSEvent] = []
        while let press = NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true) { presses.append(press) }
        return presses.map { press in
            window.sendEvent(press)
            return read()
        }
    }

    /// Made-up words, the newest numbered highest.
    private func saveWords(count: Int) {
        VocabularyStore.save((1...count).map { VocabularyEntry(spoken: "heard \($0)", replacement: "Name \($0)") })
    }

    /// The Words page alone, 700 points tall, with `count` words.
    private func wordsPage(count: Int) -> OffscreenHost<AnyView> {
        saveWords(count: count)
        let host = OffscreenHost(AnyView(WordsPage()), size: CGSize(width: 780, height: 700))
        settle(host)
        return host
    }

    /// The typed rules the filter's cleanup request carries.
    private func typedRules(_ selection: CleanupFilterSelection) -> [String] {
        (FilterPage.requestInstructions(for: selection, in: defaults) ?? []).filter { $0.source == .typed }.map(\.text)
    }

    /// Defect reproduced on the Filters screen: Create with AI was greyed
    /// out until something was typed, so pressing it did nothing. Draft
    /// stays pressable on an empty box and says what it needs, sending
    /// nothing; once a description is typed it drafts.
    func testCreateOnAnEmptyBoxSaysWhatItNeedsThenDrafts() async throws {
        let drafter = Drafter(reply: Self.reply(name: "Lab notebook"))
        let host = OffscreenHost(AnyView(
            NewFilterPage(writingFilter: WritingFilterPreferences(), defaults: defaults,
                          chatResolver: { drafter }) { _ in }
                .defaultAppStorage(defaults)
        ), size: CGSize(width: 900, height: 2_000))
        settle(host)

        XCTAssertTrue(press("Draft", in: host), "Draft can be pressed on an empty box")
        let shown = AccessibilityTree.withSwiftUITree { AccessibilityTree.texts(in: host.host) }
        XCTAssertTrue(shown.contains("Describe the filter or add a sample file first."), shown.description)
        XCTAssertTrue(drafter.requests.isEmpty, "Nothing is sent")

        let editor = try XCTUnwrap(host.allViews().compactMap { $0 as? NSTextView }.first { $0.isEditable }, "The describe box")
        editor.string = "Lab notebook entries in past tense."
        editor.didChangeText()
        settle(host)
        XCTAssertTrue(press("Draft", in: host))
        for _ in 0..<300 where drafter.requests.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(drafter.sent.contains("Lab notebook entries in past tense."))
    }

    /// New filter: a description and a sample file go to the provider,
    /// Try runs a sentence through the draft without saving it, and Save
    /// keeps the draft and opens its page.
    func testNewFilterDraftsTriesAndSaves() async throws {
        let drafter = Drafter(reply: Self.reply(name: "Lab notebook"))
        var tried: [(String, CleanupFilterSnapshot)] = []
        let tryOut = FilterTryOut(defaults: defaults) { text, filter in
            tried.append((text, filter))
            return TranscriptCleanupOutcome(text: "The burette read 12.5 mL.", source: .ollama, inputTokens: 40, outputTokens: 9, modelID: "local")
        }
        let notes = DroppedWriting(name: "notes.txt", text: "Day 3: titrated 25.0 mL of HCl; end point at 24.6 mL.")
        var opened: [MainWindowPage] = []
        let host = OffscreenHost(AnyView(
            NewFilterPage(writingFilter: WritingFilterPreferences(), request: "Lab notebook entries in past tense.",
                          example: notes, tryOut: tryOut, defaults: defaults,
                          chatResolver: { drafter }) { opened.append($0) }
                .defaultAppStorage(defaults)
        ), size: CGSize(width: 900, height: 2_000))
        settle(host)
        XCTAssertTrue(press("Draft", in: host))
        await waitForControl("Try the draft", in: host)

        XCTAssertTrue(drafter.sent.contains("Lab notebook entries in past tense."))
        XCTAssertTrue(drafter.sent.contains(notes.text), "The sample file goes as the style example")
        XCTAssertEqual(CustomCleanupFilterStore.load(from: defaults), [], "A draft is not saved")

        tryOut.sentence = "the burette read twelve point five milliliters"
        settle(host)
        XCTAssertTrue(press("Try the draft", in: host))
        for _ in 0..<300 where tryOut.result == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(tryOut.result, "The burette read 12.5 mL.")
        XCTAssertEqual(tried.map { $0.0 }, ["the burette read twelve point five milliliters"])
        XCTAssertEqual(tried.first?.1.customName, "Lab notebook", "Try runs the draft")
        XCTAssertEqual(CustomCleanupFilterStore.load(from: defaults), [], "Trying saves nothing")

        XCTAssertTrue(press("Save filter", in: host))
        let saved = try XCTUnwrap(CustomCleanupFilterStore.load(from: defaults).first)
        XCTAssertEqual(saved.name, "Lab notebook")
        XCTAssertEqual(saved.instructions, "Past tense, SI units, one line per step.")
        XCTAssertEqual(opened.last, .filter(.custom(saved.id)))
    }

    /// Defect found in the file-by-file review: a provider that answered
    /// Draft with a question instead of a filter left the draft box empty.
    func testAReplyWithoutAFilterShowsAnErrorInsteadOfAnEmptyBox() async throws {
        let drafter = Drafter(reply: #"{"message":"Which class is this for?","filter":null}"#)
        let host = OffscreenHost(AnyView(
            NewFilterPage(writingFilter: WritingFilterPreferences(), request: "Make it fit my class.", defaults: defaults,
                          chatResolver: { drafter }) { _ in }
                .defaultAppStorage(defaults)
                .background(Color(.windowBackgroundColor))
        ), size: CGSize(width: 780, height: 460))
        settle(host)
        XCTAssertTrue(press("Draft", in: host))
        await waitForControl("Start over", in: host)
        try capture(host, "new-filter-question-reply")

        let shown = AccessibilityTree.withSwiftUITree { AccessibilityTree.texts(in: host.host) }
        XCTAssertTrue(shown.contains { $0.contains("not a usable filter") }, shown.description)
        XCTAssertEqual(CustomCleanupFilterStore.load(from: defaults), [], "Nothing is saved")
        XCTAssertTrue(press("Start over", in: host), "The box can be cleared")
    }

    /// Fault 6 of the pressure test, on Revise: Stop emptied the box. The
    /// words stay for the next press, and go once the revised draft arrives.
    func testAStoppedReviseKeepsTheWordsAndSendsThemOnTheNextPress() async throws {
        let drafter = Drafter(reply: Self.reply(name: "Lab notebook"))
        let host = OffscreenHost(AnyView(
            NewFilterPage(writingFilter: WritingFilterPreferences(), request: "Past tense.", defaults: defaults,
                          chatResolver: { drafter }) { _ in }
                .defaultAppStorage(defaults)
                .background(Color(.windowBackgroundColor))
        ), size: CGSize(width: 780, height: 700))
        settle(host)
        func box() throws -> NSTextView {
            try XCTUnwrap(host.allViews().compactMap { $0 as? NSTextView }.first { $0.isEditable }, "The describe box")
        }
        XCTAssertTrue(press("Draft", in: host))
        await waitForControl("Try the draft", in: host)
        XCTAssertEqual(try box().string, "", "The words are in the draft now")

        let editor = try box()
        editor.string = "Use × for times."
        editor.didChangeText()
        settle(host)
        drafter.isHeld = true
        XCTAssertTrue(press("Revise", in: host))
        await waitForControl("Stop", in: host)
        XCTAssertTrue(press("Stop", in: host))
        try capture(host, "new-filter-stopped-revise")
        XCTAssertEqual(try box().string, "Use × for times.")
        XCTAssertFalse(isEnabled("Start a blank filter", in: host), "Writing by hand would drop the draft")

        drafter.isHeld = false
        XCTAssertTrue(press("Revise", in: host))
        for _ in 0..<300 where try !box().string.isEmpty { try await Task.sleep(nanoseconds: 10_000_000); settle(host) }
        XCTAssertEqual(try box().string, "")
        XCTAssertTrue(try XCTUnwrap(drafter.requests.last?.messages.last).content.contains("Use × for times."))
    }

    /// New filter's Write manually: the typed description goes into
    /// the editor, built on the filter New filter was opened from, and
    /// Save keeps it without the provider.
    func testAFilterWrittenByHandSavesWithoutTheProvider() throws {
        var opened: [MainWindowPage] = []
        let host = OffscreenHost(AnyView(
            NewFilterPage(writingFilter: WritingFilterPreferences(), request: "Past tense, like a lab notebook.",
                          basedOn: .homework, defaults: defaults,
                          chatResolver: { throw URLError(.cancelled) }) { opened.append($0) }
                .defaultAppStorage(defaults)
        ), size: CGSize(width: 900, height: 2_000))
        settle(host)

        XCTAssertTrue(press("Start a blank filter", in: host))
        XCTAssertFalse(isEnabled("Draft", in: host), "A draft would drop the filter being written")
        let field = try XCTUnwrap(host.allViews().compactMap { $0 as? NSTextField }.first { $0.isEditable }, "Filter name field")
        field.stringValue = "Lab report"
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        settle(host)
        XCTAssertTrue(press("Save", in: host))

        let saved = try XCTUnwrap(CustomCleanupFilterStore.load(from: defaults).first)
        XCTAssertEqual(saved.name, "Lab report")
        XCTAssertEqual(saved.baseMode, .homework)
        XCTAssertEqual(saved.instructions, "Past tense, like a lab notebook.")
        XCTAssertEqual(opened.last, .filter(.custom(saved.id)))
    }

    /// Stands in for the provider Draft sends to.
    private final class Drafter: CleanupChatCompleting {
        let providerID = CleanupProviderID.ollama
        let reply: String
        private(set) var requests: [ProviderChatRequest] = []
        /// Answers nothing until the request is cancelled.
        var isHeld = false
        init(reply: String) { self.reply = reply }
        var sent: String { requests.flatMap(\.messages).map(\.content).joined(separator: "\n") }
        func complete(_ request: ProviderChatRequest) async throws -> CleanupProviderResult {
            requests.append(request)
            if isHeld { try await Task.sleep(nanoseconds: 60_000_000_000) }
            return CleanupProviderResult(text: reply, inputTokens: 10, outputTokens: 10, modelID: "local")
        }
    }

    private static func reply(name: String) -> String {
        let object: [String: Any] = [
            "message": "Here is a draft.",
            "filter": ["name": name, "base_mode": "homework", "instructions": "Past tense, SI units, one line per step.", "digits": true],
        ]
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func storedLab() -> CustomCleanupFilter? {
        CustomCleanupFilterStore.load(from: defaults).first { $0.id == Self.lab.id }
    }

    private func scratchFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FilterHomeTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func trainingSession(chat: Drafter) -> FilterTrainingSession {
        FilterTrainingSession(
            destinationProvider: { CleanupProviderDestination(providerID: .ollama, model: "llama3.2", isOnThisMac: true) },
            chatResolver: { chat }, budgetProvider: { nil }, candidateProvider: { [] }, defaults: defaults
        )
    }

    private func learningSession() -> CorrectionLearningSession {
        CorrectionLearningSession(
            mode: .everyday,
            destination: CleanupProviderDestination(providerID: .ollama, model: "llama3.2", isOnThisMac: true),
            chatResolver: { throw URLError(.cancelled) }, budgetProvider: { nil }, candidateProvider: { [] }, defaults: defaults
        )
    }

    private func filterPageHost(_ selection: CleanupFilterSelection, finished: FinishedFolderSession, drafter: Drafter) -> OffscreenHost<AnyView> {
        let store = try! RecordingStore(
            database: try! DatabaseQueue(), recordingsDirectory: Recording.recordingsDirectory,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        let page = FilterPage(selection: selection, writingFilter: WritingFilterPreferences(), store: store,
                              learningSession: learningSession(), finishedFolder: finished,
                              training: trainingSession(chat: drafter),
                              onOpen: { _ in }, defaults: defaults)
        let host = OffscreenHost(AnyView(page.defaultAppStorage(defaults)), size: CGSize(width: 900, height: 2_400))
        settle(host)
        return host
    }

    private func settle(_ host: OffscreenHost<AnyView>) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        host.host.layoutSubtreeIfNeeded()
    }

    /// Types into the AppKit field behind a SwiftUI text field, the way
    /// AppKit reports typing.
    private func type(_ text: String, intoFieldWithPlaceholder prefix: String, in host: OffscreenHost<AnyView>) -> Bool {
        guard let field = host.allViews().compactMap({ $0 as? NSTextField })
            .first(where: { $0.isEditable && ($0.placeholderString ?? "").hasPrefix(prefix) }) else { return false }
        field.stringValue = text
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        settle(host)
        return true
    }

    /// Waits until the page shows the control VoiceOver names `label`. The
    /// stand-in provider records a request before its reply reaches the page,
    /// so a recorded request does not mean the reply is on screen.
    private func waitForControl(_ label: String, in host: OffscreenHost<AnyView>) async {
        func isShown() -> Bool {
            AccessibilityTree.withSwiftUITree {
                HostedAction.first(in: host.host) { HostedAction.spokenText(of: $0) == label } != nil
            }
        }
        let deadline = Date().addingTimeInterval(5)
        while !isShown(), Date() < deadline {
            await Task.yield()
            host.host.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(isShown(), "\(label) is on the page")
    }

    /// Presses the control VoiceOver names `label`, as VoiceOver would.
    private func press(_ label: String, in host: OffscreenHost<AnyView>) -> Bool {
        let pressed = AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: host.host) { HostedAction.spokenText(of: $0) == label }?.press() ?? false
        }
        settle(host)
        return pressed
    }

    private func isEnabled(_ label: String, in host: OffscreenHost<AnyView>) -> Bool {
        AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: host.host) { HostedAction.spokenText(of: $0) == label }?.isEnabled ?? false
        }
    }

    @MainActor
    private final class MenuTarget: NSObject {
        var managed = 0
        @objc func select(_ sender: NSMenuItem) {}
        @objc func selectAuto() {}
        @objc func manage() { managed += 1 }
    }

    // MARK: Inventory

    /// Where a control can live after the move.
    private enum Place: String, CaseIterable {
        case settings
        case overview, builtInPage, customPage, autoPage, newFilterPage, editor
        case words, learn
    }

    /// One control of the old Cleanup or Personalize pane, by the name
    /// VoiceOver read for it, and the name and place it has now.
    private struct Moved {
        let old: String
        let new: String
        let place: Place
        /// The name ends with text the fixture decides, such as a suggested word.
        var prefix = false
    }

    private static let lab = CustomCleanupFilter(
        name: "Lab report", baseMode: .homework, instructions: "Past tense, like a lab notebook.",
        triggers: ["procedure", "beaker"]
    )
    private static let vocabularyName = "replacement from note book to notebook"
    private static let semicolons = LearnedPreference(
        mode: lab.baseMode, kind: .semicolonJoin, from: nil, to: nil, origin: .cleanup, evidence: ["a", "b"],
        fromLegacyOnly: false, learnedAt: Date(), updatedAt: Date(), filterID: lab.id
    )

    /// Every control the old panes showed for this fixture, read from the
    /// panes before the move, and where it is now. A renamed control names
    /// what replaced it.
    private static var inventory: [Moved] {
        let preference = semicolons.instruction
        return [
            // Cleanup pane.
            Moved(old: "AI cleanup", new: "AI cleanup", place: .settings),
            Moved(old: "Open AI settings", new: "Provider", place: .settings),
            Moved(old: "Choose a filter automatically", new: "Choose a filter automatically", place: .autoPage),
            Moved(old: "Filter when Auto is unsure", new: "Filter when Auto is unsure", place: .autoPage),
            Moved(old: "Recognize math and science", new: "Recognize math and science", place: .autoPage),
            Moved(old: "How sure before switching", new: "How sure before switching", place: .autoPage),
            Moved(old: "Filter when a dictation sounds like math", new: "Filter when a dictation sounds like math", place: .autoPage),
            Moved(old: "Technical dictation mode", new: "Use Technical", place: .builtInPage),
            Moved(old: "New custom filter", new: "Draft", place: .newFilterPage),
            Moved(old: "Blank filter", new: "Start a blank filter", place: .newFilterPage),
            Moved(old: "Everyday with digits", new: "Describe the filter", place: .newFilterPage),
            Moved(old: "Search custom filters", new: "Search custom filters", place: .overview),
            Moved(old: "Based on Homework, 1 filters", new: "Lab report filter", place: .overview),
            Moved(old: "Auto phrases: procedure, beaker", new: "Add when Auto picks Lab report", place: .customPage),
            Moved(old: "Use Lab report", new: "Use Lab report", place: .customPage),
            Moved(old: "Improve Lab report with AI", new: "Add a rule to Lab report", place: .customPage),
            Moved(old: "Edit Lab report", new: "More for Lab report", place: .customPage),
            Moved(old: "Delete Lab report", new: "More for Lab report", place: .customPage),
            Moved(old: "Filter name", new: "Filter name", place: .editor),
            Moved(old: "Based on", new: "Based on", place: .editor),
            Moved(old: "Write quantities as digits", new: "Write quantities as digits", place: .editor),
            Moved(old: "What this filter should change", new: "What this filter should change", place: .editor),
            Moved(old: "Trigger phrases", new: "Trigger phrases", place: .editor),
            // Personalize pane.
            Moved(old: "Add a vocabulary replacement", new: "Add the word", place: .words),
            Moved(old: "Use \(vocabularyName)", new: "Use \(vocabularyName)", place: .words),
            Moved(old: "Heard as, \(vocabularyName)", new: "Heard as, \(vocabularyName)", place: .words),
            Moved(old: "Write as, \(vocabularyName)", new: "Write as, \(vocabularyName)", place: .words),
            Moved(old: "Delete \(vocabularyName)", new: "Delete \(vocabularyName)", place: .words),
            Moved(old: "Help Parakeet hear vocabulary words", new: "Help Parakeet hear vocabulary words", place: .words),
            Moved(old: "Finished document", new: "Finished writing", place: .learn),
            Moved(old: "Learn from finished writing", new: "Learn from finished writing", place: .learn),
            Moved(old: "Add File…", new: "Choose a file of finished writing", place: .learn),
            Moved(old: "Mode older dictations teach", new: "Filter to teach", place: .learn),
            Moved(old: "Suggest Auto words from finished work", new: "Watched folder", place: .learn, prefix: true),
            Moved(old: "Learned preferences for", new: "More for Lab report", place: .customPage),
            Moved(old: "Use learned preference: \(preference)", new: "Learned from your writing (1)", place: .customPage),
            Moved(old: "Delete learned preference: \(preference)", new: "Learned from your writing (1)", place: .customPage),
            Moved(old: "Don’t suggest ", new: "Don’t suggest ", place: .customPage, prefix: true),
            Moved(old: "Add titration to Lab report", new: "Add titration to Lab report", place: .customPage),
        ]
    }

    func testEveryOldCleanupAndPersonalizeControlHasExactlyOneNewPlace() async throws {
        CustomCleanupFilterStore.save(Self.largeCollection, to: defaults)
        CustomCleanupFilterStore.select(.builtIn(.everyday), in: defaults)
        defaults.set(true, forKey: FilterAutoSettings.recognizesMathKey)
        LearnedPreferenceStore.save([Self.semicolons], to: defaults)
        VocabularyStore.save([VocabularyEntry(spoken: "note book", replacement: "notebook")])

        let finished = try await suggestingSession()
        var labels: [Place: [String]] = [:]
        for place in Place.allCases {
            labels[place] = AccessibilityTree.withSwiftUITree { controlNames(in: place, finished: finished) }
        }

        for moved in Self.inventory {
            let matches: (String) -> Bool = { moved.prefix ? $0.hasPrefix(moved.new) : $0 == moved.new }
            let places = Place.allCases.filter { labels[$0, default: []].contains(where: matches) }
            XCTAssertEqual(places, [moved.place],
                           "“\(moved.old)” is now “\(moved.new)” on \(moved.place.rawValue) only; found on \(places.map(\.rawValue))")
        }
        for gone in ["Learned preferences for", "Search custom filters", "Add a vocabulary replacement"] {
            XCTAssertFalse(labels[.settings, default: []].contains(gone), "Settings no longer holds “\(gone)”")
        }
    }

    /// Lab report and eight other filters, so the overview offers search.
    private static var largeCollection: [CustomCleanupFilter] {
        [lab] + (1...8).map { index in
            CustomCleanupFilter(name: "Notes \(index)", baseMode: .everyday, instructions: "Short sentences for set \(index).")
        }
    }

    /// A Finished folder session holding the suggestions a filter's page
    /// shows: Lab report dictations share words the rest of History doesn't.
    private func suggestingSession() async throws -> FinishedFolderSession {
        let lab = [
            "We started the titration today and the burette was really hard to read at first.",
            "The second titration went faster today because the burette trick saved twelve minutes.",
            "Our titration today ended at twelve point four milliliters, really close to the expected value.",
            "Cleaning the burette today took longer than the titration itself, really, a second time.",
            "Today I wrote up the titration results and really checked all twelve numbers.",
        ]
        var history: [CorrectionCandidate] = []
        var labIDs: [UUID] = []
        for (index, text) in lab.enumerated() {
            let id = UUID()
            labIDs.append(id)
            history.append(CorrectionCandidate(id: id, timestamp: Date(timeIntervalSince1970: Double(index)), emitted: text,
                                               cleanupInput: text, recognizer: text, provenance: .filter(Self.lab.id)))
        }
        for index in 0..<40 {
            let text = ["Today I really need to pick up the groceries and call the dentist about Thursday.",
                        "The carpool is really late today, so tell the kids to wait inside."][index % 2]
            history.append(CorrectionCandidate(id: UUID(), timestamp: Date(timeIntervalSince1970: 100 + Double(index)), emitted: text,
                                               cleanupInput: text, recognizer: text, provenance: .mode(.everyday)))
        }
        FinishedFolderSettings.recordMatched([Self.lab.id: labIDs], in: defaults)
        let candidates = history
        let session = FinishedFolderSession(defaults: defaults, candidateProvider: { candidates },
                                            chatResolver: { throw URLError(.cancelled) })
        session.refreshSuggestions()
        for _ in 0..<300 where session.suggestions.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(session.suggestions.isEmpty, "The fixture offers suggestions")
        return session
    }

    private func controlNames(in place: Place, finished: FinishedFolderSession) -> [String] {
        let page = CGSize(width: 780, height: 2_400)
        let credentials = StoredCredentialStatus(bedrock: { true }, cleanup: { _ in false }, chatGPTPlan: ChatGPTPlanStandIn.account())
        let learning = CorrectionLearningSession(
            mode: .everyday,
            destination: CleanupProviderDestination(providerID: .ollama, model: "llama3.2", isOnThisMac: true),
            chatResolver: { throw URLError(.cancelled) }, budgetProvider: { nil }, candidateProvider: { [] }, defaults: defaults
        )
        let store = try? RecordingStore(
            database: try DatabaseQueue(), recordingsDirectory: Recording.recordingsDirectory,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        func names(_ view: some View, size: CGSize = page) -> [String] {
            let host = OffscreenHost(view.defaultAppStorage(defaults), size: size)
            host.host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            // The inventory includes controls one disclosure away, not just the first screen.
            let sections: [String]
            switch place {
            case .autoPage: sections = ["Math settings"]
            case .builtInPage: sections = ["Rules", "Teach from file"]
            case .customPage: sections = ["Rules", "Teach from file", "Auto conditions"]
            default: sections = []
            }
            for section in sections {
                let action = HostedAction.first(in: host.host) { HostedAction.spokenText(of: $0) == section }
                XCTAssertTrue(action?.press() == true, "Open \(section) on \(place)")
                RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                host.host.layoutSubtreeIfNeeded()
            }
            return withExtendedLifetime(host) {
                AccessibilityTree.labels(in: host.host, roles: [
                    .button, .checkBox, .popUpButton, .menuButton, .radioGroup, .textField, .textArea, .link, .comboBox, .disclosureTriangle,
                ])
            }
        }
        func filterPage(_ selection: CleanupFilterSelection) -> [String] {
            guard let store else { return [] }
            return names(FilterPage(selection: selection, writingFilter: WritingFilterPreferences(), store: store,
                                    learningSession: learning, finishedFolder: finished,
                                    training: trainingSession(chat: Drafter(reply: "")),
                                    onOpen: { _ in }, defaults: defaults))
        }
        switch place {
        case .settings:
            return names(SettingsView(
                credentials: credentials, unsavedKeys: UnsavedKeys()
            ))
        case .overview:
            return names(FiltersOverviewPage(writingFilter: WritingFilterPreferences(), onOpen: { _ in }))
        case .builtInPage: return filterPage(.builtIn(.technical))
        case .customPage: return filterPage(.custom(Self.lab.id))
        case .autoPage: return names(AutoFilterPage(writingFilter: WritingFilterPreferences(), defaults: defaults, onOpen: { _ in }))
        case .newFilterPage: return names(NewFilterPage(writingFilter: WritingFilterPreferences(), defaults: defaults, onOpen: { _ in }))
        case .editor: return names(FilterEditor(draft: Self.lab, defaults: defaults) { _ in }.padding(), size: CGSize(width: 520, height: 600))
        case .words: return names(WordsPage())
        case .learn: return names(LearnPage(finishedFolder: finished, training: trainingSession(chat: Drafter(reply: "")), defaults: defaults))
        }
    }
}
