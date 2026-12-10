import GRDB
import XCTest
@testable import OpenSuperWhisper

/// A filter's page shows what the filter demands and how heavy it is: the
/// What it asks for card lists every instruction cleanup sends for it, each
/// with its source, and How much it changes measures the share of words
/// that differ between Heard and Written over its newest 20 dictations,
/// which the Filters overview's cards repeat.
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
        suiteName = "FilterInsightTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        savedVocabulary = VocabularyStore.load()
    }

    override func tearDown() {
        VocabularyStore.save(savedVocabulary)
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func learned(_ kind: LearnedPreference.Kind, from: String? = nil, to: String? = nil,
                         files: [String] = [], evidence: String) -> LearnedPreference {
        LearnedPreference(mode: Self.calculus.baseMode, kind: kind, from: from, to: to, origin: .finalEdit, evidence: [evidence],
                          fromLegacyOnly: false, learnedAt: Date(), updatedAt: Date(),
                          filterID: Self.calculus.id, sourceFileNames: files)
    }

    // MARK: What it asks for

    /// The card's list and the request cleanup sends come from one builder:
    /// every card line is in the system prompt the provider receives, and
    /// every sentence of that prompt is on the card, each with its source,
    /// apart from section labels and the <<< >>> delimiters.
    func testTheCardListsEveryRuleTheCleanupRequestSendsWithItsSource() async throws {
        try CustomCleanupFilterStore.upsert(Self.calculus, in: defaults)
        CustomCleanupFilterStore.select(.custom(Self.calculus.id), in: defaults)
        LearnedPreferenceStore.merge([
            learned(.contractions, evidence: "pasted-edit"),
            learned(.semicolonJoin, files: ["Problem set 4.docx"], evidence: "file-edit"),
        ], into: .filter(Self.calculus), in: defaults)
        VocabularyStore.save([VocabularyEntry(spoken: "lopital", replacement: "L'Hôpital")])

        let provider = PromptCapturingProvider()
        let defaults = defaults!
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { true }, providerResolver: { provider },
            appRuleProvider: { _ in nil }, bedrockBudgetProvider: { nil },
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
        XCTAssertEqual(ruleLines.count, 17, "9 safety, 5 Homework, 2 learned and 1 Vocabulary lines are bullets")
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
            "Learned preferences for the \"Calculus\" filter, each validated against the user's own edits of earlier dictations:",
            "The user's vocabulary: names and terms they use, spelled as they want them written.",
        ], "Only section labels are sent without being listed")

        func sources(_ text: String) -> [CleanupInstruction.Source] { card.filter { $0.text.contains(text) }.map(\.source) }
        XCTAssertEqual(sources(Self.calculus.instructions), [.written])
        XCTAssertEqual(sources("writes numerical quantities as digits"), [.digitsSetting])
        XCTAssertEqual(sources("Use contractions"), [.learned(files: [])])
        XCTAssertEqual(sources("semicolon rather than"), [.learned(files: ["Problem set 4.docx"])])
        XCTAssertEqual(sources("L'Hôpital"), [.vocabulary])
        XCTAssertEqual(card.filter { $0.source == .builtIn(.homework) }.count, 5)
        // 9 safety rules, the opening, and the guards after the filter's
        // words, the learned rules and Vocabulary.
        XCTAssertEqual(card.filter { $0.source == .safety }.count, 13)
        XCTAssertTrue(sources("Return only the final rewritten text.").allSatisfy { $0 == .safety })

        XCTAssertEqual(CleanupInstruction.Source.written.tag, "You wrote it")
        XCTAssertEqual(CleanupInstruction.Source.digitsSetting.tag, "Filter setting: digits")
        XCTAssertEqual(CleanupInstruction.Source.learned(files: []).tag, "Learned from your edits")
        XCTAssertEqual(CleanupInstruction.Source.learned(files: ["Problem set 4.docx"]).tag, "Learned from Problem set 4.docx")
        XCTAssertEqual(FilterRequestCard.summary(card), "2 yours · 2 learned · 5 built in · 13 safety")
    }

    /// A built-in filter has nothing the person wrote: its own lines, what
    /// it learned and the safety rules.
    func testABuiltInFilterAsksForItsOwnLinesAndWhatItLearned() throws {
        VocabularyStore.save([])
        LearnedPreferenceStore.merge([
            LearnedPreference(mode: .everyday, kind: .removeFiller, from: "um", to: nil, origin: .cleanup, evidence: ["e"],
                              fromLegacyOnly: false, learnedAt: Date(), updatedAt: Date()),
        ], into: .everyday, in: defaults)

        let card = try XCTUnwrap(FilterPage.requestInstructions(for: .builtIn(.everyday), in: defaults))
        // The opening and 9 safety rules, Everyday's 3 lines, the learned
        // rule and the guard after it.
        XCTAssertEqual(card.map(\.source), Array(repeating: .safety, count: 10) + Array(repeating: .builtIn(.everyday), count: 3)
            + [.learned(files: []), .safety])
        XCTAssertEqual(card.dropLast().last?.text, "Remove the filler word “um”.")
        XCTAssertNil(FilterPage.requestInstructions(for: .custom(UUID()), in: defaults), "A deleted filter asks for nothing")
    }

    /// Preferences saved before WorkFlow kept file names still load, with
    /// none; a name is kept without its folder, and reinforcing adds names.
    func testLearnedFileNamesLoadFromOlderPreferencesAndGrowWhenReinforced() throws {
        let id = UUID()
        let older = """
        [{"id":"\(id.uuidString)","mode":"everyday","kind":"semicolon_join","isEnabled":true,"origin":"cleanup",\
        "evidence":["a"],"fromLegacyOnly":false,"learnedAt":0,"updatedAt":0}]
        """
        defaults.set(Data(older.utf8), forKey: LearnedPreferenceStore.dataKey)
        XCTAssertEqual(LearnedPreferenceStore.load(from: defaults).map(\.sourceFileNames), [[]])

        var again = LearnedPreferenceStore.load(from: defaults)[0]
        again.evidence = ["b"]
        again.sourceFileNames = ["/Users/someone/Documents/Essay draft.pages"]
        LearnedPreferenceStore.merge([again], into: .everyday, in: defaults)
        XCTAssertEqual(LearnedPreferenceStore.load(from: defaults).map(\.sourceFileNames), [["Essay draft.pages"]])
    }

    // MARK: How much it changes

    /// "um the limit is zero" → "The limit is zero.": 5 words, 1 changed.
    private static let limit = FilterChangeShare.Sample(heard: "um the limit is zero", written: "The limit is zero.")
    /// "the integral of one over x is ln x" → "The integral of 1/x is ln x.":
    /// 9 words heard, 8 written, 7 in common, so 2 changed.
    private static let integral = FilterChangeShare.Sample(heard: "the integral of one over x is ln x", written: "The integral of 1/x is ln x.")

    private func makeStore() throws -> RecordingStore {
        try RecordingStore(
            database: DatabaseQueue(),
            recordingsDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("FilterInsightTests"),
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
    }

    private func dictate(_ sample: FilterChangeShare.Sample, by filter: CleanupFilterSnapshot, at seconds: Double,
                         source: TranscriptCleanupOutcome.Source = .ollama, keepsHeard: Bool = true,
                         disposition: CleanupDisposition? = nil, into store: RecordingStore) async throws {
        let id = UUID()
        var row = Recording(
            id: id, timestamp: Date(timeIntervalSince1970: 1_800_000_000 + seconds), fileName: "\(id).m4a",
            transcription: sample.written, duration: 4, status: .completed, progress: 1, sourceFileURL: nil,
            cleanupSource: source, cleanupMode: filter.mode, cleanupFilterName: filter.customName
        )
        row.cleanupDisposition = disposition
        try await store.addRecordingSync(row, source: DictationSource(
            recordingID: id, recognizerText: keepsHeard ? sample.heard : nil, emittedText: sample.written,
            disposition: .pasteSent, filter: filter, cleanupSource: source
        ))
    }

    func testTheShareCountsTheNewestTwentyRewrittenDictationsAndTheOverviewRepeatsIt() async throws {
        let store = try makeStore()
        let calculus = CleanupFilterSnapshot(filter: Self.calculus)
        // Five old dictations that change every word: outside the newest 20.
        for index in 0..<5 {
            try await dictate(.init(heard: "like um yeah", written: "Totally different words here."), by: calculus,
                              at: Double(index), into: store)
        }
        for index in 0..<20 {
            // Dictations saved before cleanup recorded how it ended have no
            // disposition; the newest records a whole clean.
            let disposition = index == 19 ? CleanupDisposition(chunks: 1, failedChunks: 0, retries: 0, reason: nil) : nil
            try await dictate(index.isMultiple(of: 2) ? Self.limit : Self.integral, by: calculus, at: 100 + Double(index),
                              disposition: disposition, into: store)
        }
        // Newer, but none of these shows what the filter did.
        let unchanged = FilterChangeShare.Sample(heard: "uh the limit is zero", written: "uh the limit is zero")
        try await dictate(unchanged, by: calculus, at: 200, source: .rawFallback, into: store)
        try await dictate(unchanged, by: calculus, at: 201, source: .disabled, into: store)
        try await dictate(unchanged, by: calculus, at: 202, keepsHeard: false, into: store)
        try await dictate(unchanged, by: .builtIn(.homework), at: 203, into: store)
        // One of two parts failed and kept the words as spoken, though a
        // provider cleaned the other.
        try await dictate(unchanged, by: calculus, at: 204,
                          disposition: CleanupDisposition(chunks: 2, failedChunks: 1, retries: 1, reason: .timedOut), into: store)

        let use = FilterListing(filter: Self.calculus).use
        let share = try await store.changeShare(by: use)
        // 10 × 1 + 10 × 2 changed of 10 × 5 + 10 × 9 words: 30 / 140.
        XCTAssertEqual(share, FilterChangeShare(dictations: 20, changedWords: 30, words: 140))
        XCTAssertEqual(share.percentText, "21%")

        let facts = await FilterFacts.load(store: store, filters: [Self.calculus], defaults: defaults)
        XCTAssertEqual(facts.change(use), share, "The overview's card reads the page's share")
        XCTAssertEqual(FilterChangeCard.chip(facts.change(use)), "Changes 21%")
        XCTAssertEqual(FilterChangeCard.chip(facts.change(.builtIn(.homework))), "Changes: not enough yet",
                       "Homework's one dictation is its own, not Calculus's")
    }

    func testFewerThanFiveDictationsShowNoShare() async throws {
        let store = try makeStore()
        for index in 0..<4 {
            try await dictate(Self.limit, by: .builtIn(.everyday), at: Double(index), into: store)
        }
        let four = try await store.changeShare(by: .builtIn(.everyday))
        XCTAssertEqual(four.dictations, 4)
        XCTAssertNil(four.share)
        XCTAssertNil(FilterChangeCard.detail(name: "Everyday", change: four))
        XCTAssertEqual(FilterChangeCard.chip(four), "Changes: not enough yet")

        try await dictate(Self.integral, by: .builtIn(.everyday), at: 10, into: store)
        let five = try await store.changeShare(by: .builtIn(.everyday))
        // 4 × 1 + 2 changed of 4 × 5 + 9 words: 6 / 29.
        XCTAssertEqual(five.percentText, "21%")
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
