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
    private var savedRules: [TargetAppRule] = []

    override func setUp() {
        super.setUp()
        suiteName = "FilterHomeTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        savedVocabulary = VocabularyStore.load()
        savedRules = TargetAppRuleStore.load()
        _ = MainWindowRequest.take()
        _ = SettingsRequest.take()
    }

    override func tearDown() {
        VocabularyStore.save(savedVocabulary)
        TargetAppRuleStore.save(savedRules)
        defaults.removePersistentDomain(forName: suiteName)
        _ = MainWindowRequest.take()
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
            Color.clear.modifier(OpenMainWindowPageRequests { opened.append($0) }),
            size: CGSize(width: 100, height: 100)
        )
        XCTAssertEqual(opened, [.learn])

        MainWindowRequest.open(.filters)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(opened, [.learn, .filters], "A window already open follows the next request")
        XCTAssertNil(MainWindowRequest.take(), "Each request is handed to one window")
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
                       ["Auto", "Everyday", "Technical", "Homework", "Writing", "Lab report", "Manage Filters…"])
        let manage = try XCTUnwrap(menu.items.firstIndex { $0.title == "Manage Filters…" })
        menu.performActionForItem(at: manage)
        XCTAssertEqual(target.managed, 1)
    }

    /// A large collection's filter menu sends Manage Filters to the main
    /// window's Filters overview, not to Settings.
    func testLargeFilterMenuManageFiltersRequestsTheFiltersPage() throws {
        let host = OffscreenHost(
            LargeFilterMenuButton(
                title: "Everyday", filters: [Self.lab], isAuto: false, selection: .builtIn(.everyday),
                fallbackName: "Everyday", onChoose: { _ in }
            ),
            size: CGSize(width: 200, height: 40)
        )
        let menu = try XCTUnwrap(host.popUps.first?.menu)
        let manage = try XCTUnwrap(menu.items.firstIndex { $0.title == "Manage Filters…" })
        menu.performActionForItem(at: manage)
        XCTAssertEqual(MainWindowRequest.take(), .filters)
        XCTAssertNil(SettingsRequest.take(), "Manage Filters no longer opens Settings")
    }

    // MARK: Uses

    /// Defect found in review: a filter's uses this week and its recent
    /// dictations followed its name, so renaming it emptied them and a new
    /// filter reusing a deleted one's name took them over. They follow the
    /// filter's id; a row saved before History kept the id counts by name.
    func testFilterUsesFollowTheFilterThroughARename() async throws {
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

        let counts = try await store.filterUseCounts(since: Date().addingTimeInterval(-3_600))
        XCTAssertEqual(counts.count(.custom(id: renamed.id, name: renamed.name)), 2, "The renamed filter keeps its uses")
        XCTAssertEqual(counts.count(.custom(id: sameName.id, name: sameName.name)), 1, "Only the row without an id counts by name")

        let recent = try await store.recentDictations(by: .custom(id: renamed.id, name: renamed.name), limit: 5)
        XCTAssertEqual(Set(recent.map(\.id)), [first.id, second.id])
        let other = try await store.recentDictations(by: .custom(id: sameName.id, name: sameName.name), limit: 5)
        XCTAssertEqual(other.map(\.id), [legacy.id])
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
        case settingsDictation, settingsAI, settingsStorage
        case overview, builtInPage, customPage, autoPage, newFilterPage, editor
        case words, apps, learn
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
            Moved(old: "AI cleanup", new: "AI cleanup", place: .settingsAI),
            Moved(old: "Open Provider & Cost", new: "Cleanup provider", place: .settingsAI),
            Moved(old: "Choose a filter automatically", new: "Choose a filter automatically", place: .autoPage),
            Moved(old: "Filter when Auto is unsure", new: "Filter when Auto is unsure", place: .autoPage),
            Moved(old: "Recognize math and science", new: "Recognize math and science", place: .autoPage),
            Moved(old: "How sure before switching", new: "How sure before switching", place: .autoPage),
            Moved(old: "Filter when a dictation sounds like math", new: "Filter when a dictation sounds like math", place: .autoPage),
            Moved(old: "Technical dictation mode", new: "Use Technical", place: .builtInPage),
            Moved(old: "New custom filter", new: "Create a filter with AI", place: .newFilterPage),
            Moved(old: "Blank filter", new: "Start a blank filter", place: .newFilterPage),
            Moved(old: "Everyday with digits", new: "Start from Everyday with digits", place: .newFilterPage),
            Moved(old: "Search custom filters", new: "Search custom filters", place: .overview),
            Moved(old: "Based on Homework, 1 filters", new: "Lab report filter", place: .overview),
            Moved(old: "Auto phrases: procedure, beaker", new: "Add an Auto word to Lab report", place: .customPage),
            Moved(old: "Use Lab report", new: "Use Lab report", place: .customPage),
            Moved(old: "Improve Lab report with AI", new: "Improve Lab report with AI", place: .customPage),
            Moved(old: "Edit Lab report", new: "Edit Lab report", place: .customPage),
            Moved(old: "Delete Lab report", new: "More for Lab report", place: .customPage),
            Moved(old: "Filter name", new: "Filter name", place: .editor),
            Moved(old: "Based on", new: "Based on", place: .editor),
            Moved(old: "Write quantities as digits", new: "Write quantities as digits", place: .editor),
            Moved(old: "What this filter should change", new: "What this filter should change", place: .editor),
            Moved(old: "Trigger phrases", new: "Trigger phrases", place: .editor),
            // Personalize pane.
            Moved(old: "Add a vocabulary replacement", new: "Add a vocabulary replacement", place: .words),
            Moved(old: "Use \(vocabularyName)", new: "Use \(vocabularyName)", place: .words),
            Moved(old: "Heard as, \(vocabularyName)", new: "Heard as, \(vocabularyName)", place: .words),
            Moved(old: "Write as, \(vocabularyName)", new: "Write as, \(vocabularyName)", place: .words),
            Moved(old: "Delete \(vocabularyName)", new: "Delete \(vocabularyName)", place: .words),
            Moved(old: "Export…", new: "Export…", place: .words),
            Moved(old: "Import…", new: "Import…", place: .words),
            Moved(old: "Running app", new: "Running app", place: .apps),
            Moved(old: "Add a rule for the chosen app", new: "Add a rule for the chosen app", place: .apps),
            Moved(old: "Refresh running apps", new: "Refresh running apps", place: .apps),
            Moved(old: "Delete the rule for Notes", new: "Delete the rule for Notes", place: .apps),
            Moved(old: "Cleanup style for Notes", new: "Cleanup style for Notes", place: .apps),
            Moved(old: "Finished document", new: "Finished document", place: .learn),
            Moved(old: "Learn from finished writing", new: "Learn from finished writing", place: .learn),
            Moved(old: "Add File…", new: "Add File…", place: .learn),
            Moved(old: "Mode older dictations teach", new: "Mode older dictations teach", place: .learn),
            Moved(old: "Suggest Auto words from finished work", new: "Suggest Auto words from finished work", place: .learn),
            Moved(old: "Learned preferences for", new: "Reset Lab report…", place: .customPage),
            Moved(old: "Use learned preference: \(preference)", new: "Use learned preference: \(preference)", place: .customPage),
            Moved(old: "Delete learned preference: \(preference)", new: "Delete learned preference: \(preference)", place: .customPage),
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
        TargetAppRuleStore.save([TargetAppRule(bundleID: "com.apple.Notes", appName: "Notes")])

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
        for place in [Place.settingsDictation, .settingsAI, .settingsStorage] {
            for gone in ["Learned preferences for", "Running app", "Search custom filters", "Add a vocabulary replacement"] {
                XCTAssertFalse(labels[place, default: []].contains(gone), "Settings no longer holds “\(gone)”")
            }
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
        let credentials = StoredCredentialStatus(bedrock: { true }, cleanup: { _ in false })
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
            return withExtendedLifetime(host) {
                AccessibilityTree.labels(in: host.host, roles: [
                    .button, .checkBox, .popUpButton, .menuButton, .radioGroup, .textField, .textArea, .link, .comboBox,
                ])
            }
        }
        func filterPage(_ selection: CleanupFilterSelection) -> [String] {
            guard let store else { return [] }
            return names(FilterPage(selection: selection, writingFilter: WritingFilterPreferences(), store: store,
                                    learningSession: learning, finishedFolder: finished,
                                    onOpen: { _ in }, onOpenDictation: { _ in }, defaults: defaults))
        }
        let sheet = CGSize(width: 720, height: 1_600)
        switch place {
        case .settingsDictation: return names(SettingsView(selection: .constant(.dictation), credentials: credentials, size: sheet), size: sheet)
        case .settingsAI: return names(SettingsView(selection: .constant(.ai), credentials: credentials, size: sheet), size: sheet)
        case .settingsStorage: return names(SettingsView(selection: .constant(.storage), credentials: credentials, size: sheet), size: sheet)
        case .overview:
            return names(FiltersOverviewPage(writingFilter: WritingFilterPreferences(), facts: FilterFacts(),
                                             onOpen: { _ in }, onCreate: { _, _ in }))
        case .builtInPage: return filterPage(.builtIn(.technical))
        case .customPage: return filterPage(.custom(Self.lab.id))
        case .autoPage: return names(AutoFilterPage(writingFilter: WritingFilterPreferences(), onOpen: { _ in }))
        case .newFilterPage: return names(NewFilterPage(writingFilter: WritingFilterPreferences(), defaults: defaults, onOpen: { _ in }))
        case .editor: return names(FilterEditor(draft: Self.lab, defaults: defaults) { _ in }.padding(), size: CGSize(width: 520, height: 600))
        case .words: return names(WordsPage())
        case .apps: return names(AppsPage())
        case .learn: return names(LearnPage(learningSession: learning, finishedFolder: finished, defaults: defaults))
        }
    }
}
