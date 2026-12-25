import XCTest
@testable import OpenSuperWhisper

/// The bug these tests pin: one entry a version cannot read, such as one a
/// newer version wrote, made its whole saved list load empty, and the next
/// change saved over every other entry. The intent is that a list keeps
/// what it can read, its unreadable data is copied before a change, and it
/// is never replaced with an empty one.
final class UnreadableListTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var savedWords: Any?
    private var savedWordCopies: Any?

    private static let wordsKey = "personalVocabularyData"
    private static let copiesSuffix = ".unreadableCopies"
    /// A list cut off partway, of which nothing can be read.
    private static let cutOff = Data(#"[{"id":"4B1F6B0E-6A0B-4A57-9D55-0C1C8B0F3A11","name":"Lab rep"#.utf8)

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "UnreadableListTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        savedWords = UserDefaults.standard.object(forKey: Self.wordsKey)
        savedWordCopies = UserDefaults.standard.object(forKey: Self.wordsKey + Self.copiesSuffix)
        UserDefaults.standard.removeObject(forKey: Self.wordsKey + Self.copiesSuffix)
    }

    override func tearDown() {
        UserDefaults.standard.set(savedWords, forKey: Self.wordsKey)
        UserDefaults.standard.set(savedWordCopies, forKey: Self.wordsKey + Self.copiesSuffix)
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // MARK: One unreadable entry

    func testOneUnreadableFilterCostsNoOtherFilter() throws {
        let stored = try json([Self.lab, Self.email, Self.notes]) { $0[1]["baseMode"] = "podcast" }
        defaults.set(stored, forKey: CustomCleanupFilterStore.dataKey)
        XCTAssertEqual(CustomCleanupFilterStore.load(from: defaults), [Self.lab, Self.notes])

        try CustomCleanupFilterStore.upsert(Self.essay, in: defaults)

        XCTAssertEqual(CustomCleanupFilterStore.load(from: defaults), [Self.lab, Self.notes, Self.essay])
        XCTAssertEqual(copies(CustomCleanupFilterStore.dataKey), [stored])
    }

    /// A paste style that cannot be read leaves its filter readable, so only
    /// the copy still holds the style once the filter is saved again.
    func testAnUnreadablePasteStyleIsCopiedBeforeTheFilterIsSavedWithoutIt() throws {
        let stored = try json([Self.lab, Self.notes]) { $0[0]["pasteStyle"] = ["pointSize": "large", "bold": true] }
        defaults.set(stored, forKey: CustomCleanupFilterStore.dataKey)

        try CustomCleanupFilterStore.upsert(Self.essay, in: defaults)

        XCTAssertEqual(CustomCleanupFilterStore.load(from: defaults), [Self.lab, Self.notes, Self.essay])
        XCTAssertEqual(copies(CustomCleanupFilterStore.dataKey), [stored])
    }

    func testOneUnreadableWordCostsNoOtherWord() throws {
        let words = [
            VocabularyEntry(spoken: "work flow", replacement: "WorkFlow"),
            VocabularyEntry(spoken: "jason file", replacement: "JSON file", isEnabled: false),
            VocabularyEntry(spoken: "cube control", replacement: "kubectl"),
        ]
        let stored = try json(words) { $0[1]["replacement"] = NSNull() }
        UserDefaults.standard.set(stored, forKey: Self.wordsKey)
        XCTAssertEqual(VocabularyStore.load(), [words[0], words[2]])

        // What a name lookup calls, with no press by the person.
        let found = VocabularyEntry(spoken: "Siobhan", replacement: "Siobhán")
        XCTAssertTrue(VocabularyStore.add(found))

        XCTAssertEqual(VocabularyStore.load(), [words[0], words[2], found])
        XCTAssertEqual(copies(Self.wordsKey, in: .standard), [stored])
    }

    func testOneUnreadableLearnedRuleCostsNoOtherRule() throws {
        let rules = [learned(.semicolonJoin), learned(.digits), learned(.contractions)]
        let stored = try json(rules) { $0[1]["kind"] = "title_case" }
        defaults.set(stored, forKey: LearnedPreferenceStore.dataKey)
        XCTAssertEqual(LearnedPreferenceStore.load(from: defaults).map(\.kind), [.semicolonJoin, .contractions])

        LearnedPreferenceStore.merge([learned(.percentSign)], into: .everyday, in: defaults)

        XCTAssertEqual(LearnedPreferenceStore.load(from: defaults).map(\.kind), [.semicolonJoin, .contractions, .percentSign])
        XCTAssertEqual(copies(LearnedPreferenceStore.dataKey), [stored])
    }

    func testOneUnreadableTypedRuleCostsNoOtherRule() throws {
        let stored = Data(#"{"everyday":["Never use em dashes",{"text":"Newer"},"Keep my slang"],"writing":"Newer","homework":["Show units"]}"#.utf8)
        defaults.set(stored, forKey: TypedRuleStore.dataKey)
        XCTAssertEqual(TypedRuleStore.load(from: defaults), [
            "everyday": ["Never use em dashes", "Keep my slang"], "homework": ["Show units"],
        ])

        try TypedRuleStore.add("Use short sentences", to: .mode(.technical), in: defaults)

        XCTAssertEqual(TypedRuleStore.load(from: defaults), [
            "everyday": ["Never use em dashes", "Keep my slang"], "homework": ["Show units"],
            "technical": ["Use short sentences"],
        ])
        XCTAssertEqual(copies(TypedRuleStore.dataKey), [stored])
    }

    func testOneUnreadableTrainedFileCostsNoOtherFile() throws {
        let files = [trained("Lab 1.docx"), trained("Lab 2.docx"), trained("Lab 3.docx")]
        let stored = try json(files) { $0[1]["rules"] = [["id": UUID().uuidString, "text": "Use past tense throughout.", "status": "paused"]] }
        defaults.set(stored, forKey: FilterTrainingStore.dataKey)
        XCTAssertEqual(FilterTrainingStore.load(from: defaults).map(\.name), ["Lab 1.docx", "Lab 3.docx"])

        try FilterTrainingStore.add(trained("Lab 4.docx"), in: defaults)

        XCTAssertEqual(FilterTrainingStore.load(from: defaults).map(\.name), ["Lab 1.docx", "Lab 3.docx", "Lab 4.docx"])
        XCTAssertEqual(copies(FilterTrainingStore.dataKey), [stored])
    }

    // MARK: A list of which nothing can be read

    func testAChangeThatAddsNothingLeavesAnUnreadableListAsItWas() {
        for key in [CustomCleanupFilterStore.dataKey, LearnedPreferenceStore.dataKey, TypedRuleStore.dataKey, FilterTrainingStore.dataKey] {
            defaults.set(Self.cutOff, forKey: key)
        }
        defaults.set(Self.lab.id.uuidString, forKey: CustomCleanupFilterStore.selectedIDKey)
        UserDefaults.standard.set(Self.cutOff, forKey: Self.wordsKey)

        CustomCleanupFilterStore.delete(id: Self.notes.id, in: defaults)
        LearnedPreferenceStore.reset(.everyday, in: defaults)
        TypedRuleStore.removeTarget("everyday", in: defaults)
        FilterTrainingStore.save([], to: defaults)
        VocabularyStore.save([])

        for key in [CustomCleanupFilterStore.dataKey, LearnedPreferenceStore.dataKey, TypedRuleStore.dataKey, FilterTrainingStore.dataKey] {
            XCTAssertEqual(defaults.data(forKey: key), Self.cutOff, key)
        }
        XCTAssertEqual(UserDefaults.standard.data(forKey: Self.wordsKey), Self.cutOff)
        XCTAssertEqual(defaults.string(forKey: CustomCleanupFilterStore.selectedIDKey), Self.lab.id.uuidString,
                       "The selected filter is still in the data that was left alone")
    }

    /// A value that is not even data, such as text a script wrote.
    func testTextSavedInPlaceOfAListIsCopiedBeforeAChange() throws {
        defaults.set("Lab report", forKey: CustomCleanupFilterStore.dataKey)

        try CustomCleanupFilterStore.upsert(Self.notes, in: defaults)

        XCTAssertEqual(CustomCleanupFilterStore.load(from: defaults), [Self.notes])
        XCTAssertEqual(defaults.array(forKey: CustomCleanupFilterStore.dataKey + Self.copiesSuffix) as? [String], ["Lab report"])
    }

    // MARK: Copies

    func testALaterCopyNeverReplacesAnEarlierOne() throws {
        defaults.set(Self.cutOff, forKey: CustomCleanupFilterStore.dataKey)
        try CustomCleanupFilterStore.upsert(Self.lab, in: defaults)
        let second = try json([Self.lab, Self.email]) { $0[1]["baseMode"] = "podcast" }
        defaults.set(second, forKey: CustomCleanupFilterStore.dataKey)
        try CustomCleanupFilterStore.upsert(Self.notes, in: defaults)

        XCTAssertEqual(copies(CustomCleanupFilterStore.dataKey), [Self.cutOff, second])
    }

    func testAListThatReadsWholeIsNotCopiedAndCanBeEmptied() throws {
        try CustomCleanupFilterStore.upsert(Self.lab, in: defaults)
        try CustomCleanupFilterStore.upsert(Self.notes, in: defaults)
        CustomCleanupFilterStore.delete(id: Self.lab.id, in: defaults)
        CustomCleanupFilterStore.delete(id: Self.notes.id, in: defaults)

        XCTAssertEqual(defaults.data(forKey: CustomCleanupFilterStore.dataKey), Data("[]".utf8))
        XCTAssertNil(copies(CustomCleanupFilterStore.dataKey))
    }

    /// The ask: a copy can be saved to a file and deleted. The file holds the
    /// entry that could not be read and text that is no list at all.
    func testTheCopiesAreSavedWholeAndOnlyTheOnesShownAreDeleted() throws {
        let key = CustomCleanupFilterStore.dataKey
        XCTAssertNil(SetAsideCopies(of: [key], in: defaults), "Nothing is shown while there is no copy")
        defaults.set(try json([Self.lab, Self.email]) { $0[1]["baseMode"] = "podcast" }, forKey: key)
        try CustomCleanupFilterStore.upsert(Self.notes, in: defaults)
        defaults.set(Self.cutOff, forKey: key)
        try CustomCleanupFilterStore.upsert(Self.notes, in: defaults)
        defaults.set("Lab report", forKey: key)
        try CustomCleanupFilterStore.upsert(Self.notes, in: defaults)

        let shown = try XCTUnwrap(SetAsideCopies(of: [LearnedPreferenceStore.dataKey, key], in: defaults))
        let file = try XCTUnwrap(JSONSerialization.jsonObject(with: shown.file()) as? [String: [Any]])
        XCTAssertEqual(Array(file.keys), [key])
        let copies = try XCTUnwrap(file[key])
        XCTAssertEqual(copies.count, 3)
        let filters = try XCTUnwrap(copies[0] as? [[String: Any]])
        XCTAssertEqual(filters.map { $0["name"] as? String }, ["Lab report", "Email"])
        XCTAssertEqual(filters[1]["baseMode"] as? String, "podcast")
        XCTAssertEqual(copies[1] as? String, String(decoding: Self.cutOff, as: UTF8.self))
        XCTAssertEqual(copies[2] as? String, "Lab report")

        // Set aside while the person was reading the question.
        defaults.set(Self.cutOff, forKey: key)
        try CustomCleanupFilterStore.upsert(Self.lab, in: defaults)
        shown.delete()
        XCTAssertEqual(self.copies(key), [Self.cutOff])
        SetAsideCopies(of: [key], in: defaults)?.delete()
        XCTAssertNil(SetAsideCopies(of: [key], in: defaults))
        XCTAssertEqual(CustomCleanupFilterStore.load(from: defaults), [Self.lab], "The list itself stays")
    }

    // MARK: Fixtures

    private static let lab = CustomCleanupFilter(
        name: "Lab report", baseMode: .homework, instructions: "Past tense, like a lab notebook.", writesDigits: true,
        triggers: ["titration", "burette"]
    )
    private static let email = CustomCleanupFilter(name: "Email", baseMode: .everyday, instructions: "Friendly and short.")
    private static let notes = CustomCleanupFilter(name: "Meeting notes", baseMode: .technical, instructions: "Lead with the decision.")
    private static let essay = CustomCleanupFilter(name: "Essay", baseMode: .writing, instructions: "Keep long sentences.")

    private func learned(_ kind: LearnedPreference.Kind) -> LearnedPreference {
        LearnedPreference(mode: .everyday, kind: kind, from: nil, to: nil, origin: .finalEdit, evidence: ["\(kind.rawValue) edit"],
                          fromLegacyOnly: false, learnedAt: Date(), updatedAt: Date())
    }

    private func trained(_ name: String) -> TrainedFile {
        TrainedFile(targetKey: "homework", name: name, importedAt: Date(), characters: 4_200, partsSent: 1, matchedDictations: 2,
                    contributions: [], reviewed: [], rules: [TrainedRule(text: "Give every measurement its unit.", status: .approved)])
    }

    /// A list as the app encodes it, with one entry then changed by hand.
    private func json<Entry: Encodable>(_ entries: [Entry], change: (inout [[String: Any]]) -> Void) throws -> Data {
        let data = try JSONEncoder().encode(entries)
        var objects = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        change(&objects)
        return try JSONSerialization.data(withJSONObject: objects)
    }

    private func copies(_ key: String, in store: UserDefaults? = nil) -> [Data]? {
        (store ?? defaults).array(forKey: key + Self.copiesSuffix) as? [Data]
    }
}
