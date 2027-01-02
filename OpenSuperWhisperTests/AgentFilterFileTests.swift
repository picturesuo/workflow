import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import OpenSuperWhisper

/// A person's agent proposes a filter in a `.workflowfilter` file, in the
/// format docs/AGENT_FILTERS.md gives; WorkFlow shows it on New filter and
/// saves nothing until Save filter.
@MainActor
final class AgentFilterFileTests: XCTestCase {
    private static let sourceRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var folder: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = testSuiteName("AgentFilterFileTests")
        defaults = UserDefaults(suiteName: suiteName)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: folder)
        try super.tearDownWithError()
    }

    /// The guide's own example, as an agent would copy it.
    private static func guideExample() throws -> String {
        let guide = try String(contentsOf: sourceRoot.appendingPathComponent("docs/AGENT_FILTERS.md"), encoding: .utf8)
        let start = try XCTUnwrap(guide.range(of: "```json\n"))
        let end = try XCTUnwrap(guide.range(of: "\n```", range: start.upperBound..<guide.endIndex))
        return String(guide[start.upperBound..<end.lowerBound])
    }

    private static func object(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    private static func data(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    // MARK: Format

    func testTheGuidesExampleOpensAsTheFilterItDescribes() throws {
        let file = try AgentFilterFile.parse(Data(try Self.guideExample().utf8))

        XCTAssertEqual(file.madeBy, "Claude Code")
        XCTAssertEqual(file.filter.name, "Bio HW answers")
        XCTAssertEqual(file.filter.baseMode, .homework)
        XCTAssertTrue(file.filter.writesDigits)
        XCTAssertEqual(file.filter.triggers, ["mitochondria", "ribosome", "cell wall"])
        XCTAssertEqual(file.filter.pasteStyle, PasteStyle(fontFamily: "Times New Roman", pointSize: 12, colorHex: "#8B0000", bold: true))
        XCTAssertEqual(file.trainFrom, [URL(fileURLWithPath: "/Users/you/Documents/Bio HW 4.pdf")])
        XCTAssertNoThrow(try CustomCleanupFilterStore.validate(file.filter, existing: []), "The example passes the page's own rules")
    }

    func testAFileOutsideTheFormatIsRefusedWhole() throws {
        let example = try Self.object(try Self.guideExample())
        func with(_ change: (inout [String: Any]) -> Void) throws -> Data {
            var object = example
            change(&object)
            return try Self.data(object)
        }
        let cases: [(String, Data, AgentFilterFile.ReadError)] = [
            ("an id", try with { $0["id"] = UUID().uuidString }, .unknownKey("id")),
            ("a key outside the format", try with { $0["selected"] = true }, .unknownKey("selected")),
            ("no made_by", try with { $0["made_by"] = nil }, .missingKey("made_by")),
            ("a number for a name", try with { $0["name"] = 5 }, .wrongType("name")),
            ("a string for digits", try with { $0["digits"] = "yes" }, .wrongType("digits")),
            ("true for the version", try with { $0["workflow_filter"] = true }, .wrongType("workflow_filter")),
            ("version 2", try with { $0["workflow_filter"] = 2 }, .unsupportedVersion),
            ("a base that isn't built in", try with { $0["base_mode"] = "math" }, .unknownBaseMode),
            ("one string for auto_words", try with { $0["auto_words"] = "mitochondria" }, .wrongType("auto_words")),
            ("a relative path", try with { $0["train_from"] = ["Bio HW 4.pdf"] }, .relativePath("Bio HW 4.pdf")),
            ("41 files", try with { $0["train_from"] = (1...41).map { "/Users/you/HW \($0).pdf" } }, .tooManyTrainingFiles),
            ("a made_by of 41 characters", try with { $0["made_by"] = String(repeating: "a", count: 41) }, .madeByLength),
            ("underline", try with { $0["paste_style"] = ["underline": true] }, .unknownKey("paste_style.underline")),
            ("a color name", try with { $0["paste_style"] = ["color": "dark red"] }, .invalidPasteStyle("color must be #RRGGBB")),
            ("200 points", try with { $0["paste_style"] = ["size": 200] }, .invalidPasteStyle("size must be 6 to 96 points")),
            ("a short color", try with { $0["paste_style"] = ["color": "#8B0"] }, .invalidPasteStyle("color must be #RRGGBB")),
            ("a color without #", try with { $0["paste_style"] = ["color": "8B0000"] }, .invalidPasteStyle("color must be #RRGGBB")),
            ("12.3 points", try with { $0["paste_style"] = ["size": 12.3] }, .invalidPasteStyle("size must be in whole or half points")),
            ("a string for bold", try with { $0["paste_style"] = ["bold": "yes"] }, .wrongType("paste_style.bold")),
            ("a list", Data("[1]".utf8), .notJSONObject),
            ("Latin-1 text", Data([0x7B, 0x22, 0xE9, 0x22, 0x3A, 0x31, 0x7D]), .notJSONObject),
            ("65 KB", try with { $0["instructions"] = String(repeating: "x", count: 65 * 1024) }, .tooLarge)
        ]
        for (name, data, expected) in cases {
            XCTAssertThrowsError(try AgentFilterFile.parse(data), name) { error in
                XCTAssertEqual(error as? AgentFilterFile.ReadError, expected, name)
            }
        }
    }

    /// Two opens of one file propose two different new filters, so the
    /// file can never stand for a saved one.
    func testEachOpenProposesANewID() throws {
        let data = Data(try Self.guideExample().utf8)
        XCTAssertNotEqual(try AgentFilterFile.parse(data).filter.id, try AgentFilterFile.parse(data).filter.id)
    }

    func testTheAppDeclaresTheFilterFileType() throws {
        let type = try XCTUnwrap(UTType(filenameExtension: AgentFilterFile.fileExtension))
        // Type identifiers compare without case; Launch Services gives this one back in lowercase.
        XCTAssertEqual(type, UTType(AgentFilterFile.typeIdentifier))
        XCTAssertTrue(type.conforms(to: .json))
    }

    // MARK: Review and Save filter

    /// The page shows who made the file and that nothing is saved; a name
    /// already taken shows the page's own message, and after the person
    /// renames it, Save filter adds one new filter without putting it in use
    /// and hands on the readable files to train from.
    func testReviewSavesOnlyAfterSaveFilterAndLeavesTheFilterInUse() throws {
        let existing = CustomCleanupFilter(name: "Bio HW answers", baseMode: .writing, instructions: "Keep it formal.")
        try CustomCleanupFilterStore.upsert(existing, in: defaults)
        CustomCleanupFilterStore.select(.custom(existing.id), in: defaults)
        FilterAutoSettings.setEnabled(false, in: defaults)
        let before = defaults.persistentDomain(forName: suiteName) as NSDictionary?

        let pdf = folder.appendingPathComponent("Bio HW 4.pdf")
        try Data("%PDF-1.4".utf8).write(to: pdf)
        var object = try Self.object(try Self.guideExample())
        object["train_from"] = [pdf.path, folder.appendingPathComponent("missing.pdf").path]
        let fileURL = folder.appendingPathComponent("Bio HW answers.workflowfilter")
        try Self.data(object).write(to: fileURL)

        guard case .review(let file) = AgentFilterOpening.open(fileURL) else { return XCTFail("The file opens for review") }
        let openAI = CleanupProviderDestination(providerID: .openAI, model: "gpt-5-mini", isOnThisMac: false)
        var saved: [(CustomCleanupFilter, [URL])] = []
        let host = OffscreenHost(AnyView(
            NewFilterPage(writingFilter: WritingFilterPreferences(), agentFile: .review(file),
                          trainingPrivacyLine: FilterPrivacyLine.teach(openAI, sendsWithoutAsking: true), defaults: defaults,
                          onSavedAgentFilter: { saved.append(($0, $1)) }) { _ in }
                .defaultAppStorage(defaults)
        ), size: CGSize(width: 900, height: 1_600))
        settle(host)

        let shown = AccessibilityTree.withSwiftUITree { AccessibilityTree.texts(in: host.host) }
        XCTAssertTrue(shown.contains("Made by Claude Code. Nothing is saved until you press Save filter."), shown.description)
        XCTAssertTrue(shown.contains("missing.pdf can’t be found or read, so it won’t be used."), shown.description)
        XCTAssertTrue(shown.contains("Sends excerpts and rules to \(openAI.summary) without asking."),
                      "Save filter may send the listed files, and the page says so: \(shown)")
        XCTAssertEqual(defaults.persistentDomain(forName: suiteName) as NSDictionary?, before, "Opening saves nothing")

        XCTAssertTrue(press("Save filter", in: host))
        let refused = AccessibilityTree.withSwiftUITree { AccessibilityTree.texts(in: host.host) }
        XCTAssertTrue(refused.contains("Another filter already uses this name."), refused.description)
        XCTAssertEqual(defaults.persistentDomain(forName: suiteName) as NSDictionary?, before, "A refused Save saves nothing")

        XCTAssertTrue(type("Bio HW answers 2", intoFieldWithPlaceholder: "Filter name", in: host))
        // Opening a file brings WorkFlow to the front, so a stray Return
        // meant for another app must not save the proposal, even one that
        // Save filter would accept.
        let returnKey = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: host.window.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        _ = host.window.performKeyEquivalent(with: returnKey)
        settle(host)
        XCTAssertTrue(saved.isEmpty, "Return doesn't press Save filter")
        XCTAssertEqual(defaults.persistentDomain(forName: suiteName) as NSDictionary?, before, "Return saves nothing")
        XCTAssertTrue(press("Save filter", in: host))

        let filters = CustomCleanupFilterStore.load(from: defaults)
        XCTAssertEqual(filters.count, 2)
        XCTAssertEqual(filters.first, existing, "The filter already saved is unchanged")
        let added = try XCTUnwrap(filters.last)
        XCTAssertNotEqual(added.id, existing.id)
        XCTAssertEqual(added.name, "Bio HW answers 2")
        XCTAssertEqual(added.pasteStyle, PasteStyle(fontFamily: "Times New Roman", pointSize: 12, colorHex: "#8B0000", bold: true))
        XCTAssertEqual(CustomCleanupFilterStore.currentSelection(in: defaults), .custom(existing.id), "Saving doesn't put it in use")
        XCTAssertFalse(defaults.bool(forKey: FilterAutoSettings.enabledKey), "Saving doesn't turn Auto on")
        XCTAssertEqual(saved.map(\.0.id), [added.id])
        XCTAssertEqual(saved.first?.1, [pdf.standardizedFileURL], "Only the readable file goes on to training")
    }

    /// Save filter sends nothing when no listed file can be used, so the
    /// page doesn't say it sends.
    func testNoSendingLineWhenNoListedFileCanBeUsed() throws {
        var object = try Self.object(try Self.guideExample())
        object["train_from"] = [folder.appendingPathComponent("Bio HW 4.pdf").path]
        let file = try AgentFilterFile.parse(try Self.data(object))
        let openAI = CleanupProviderDestination(providerID: .openAI, model: "gpt-5-mini", isOnThisMac: false)
        let host = OffscreenHost(AnyView(
            NewFilterPage(writingFilter: WritingFilterPreferences(), agentFile: .review(file),
                          trainingPrivacyLine: FilterPrivacyLine.teach(openAI, sendsWithoutAsking: false), defaults: defaults) { _ in }
                .defaultAppStorage(defaults)
        ), size: CGSize(width: 900, height: 1_600))
        settle(host)
        let shown = AccessibilityTree.withSwiftUITree { AccessibilityTree.texts(in: host.host) }
        XCTAssertTrue(shown.contains("Bio HW 4.pdf can’t be found or read, so it won’t be used."), shown.description)
        XCTAssertFalse(shown.contains("Asks before sending excerpts and rules to \(openAI.summary)."), shown.description)
    }

    func testARefusedFileSaysWhyOnNewFilter() throws {
        let host = OffscreenHost(AnyView(
            NewFilterPage(writingFilter: WritingFilterPreferences(),
                          agentFile: .refused(fileName: "Bio.workflowfilter", reason: "“id” is not part of the filter file format."),
                          defaults: defaults) { _ in }
                .defaultAppStorage(defaults)
        ), size: CGSize(width: 900, height: 1_200))
        settle(host)
        let shown = AccessibilityTree.withSwiftUITree { AccessibilityTree.texts(in: host.host) }
        XCTAssertTrue(
            shown.contains { $0.contains("WorkFlow didn’t open Bio.workflowfilter. “id” is not part of the filter file format. Nothing was saved.") },
            shown.description
        )
    }

    // MARK: Formal rule

    /// The rule: opening a filter file never changes,
    /// removes or exposes another saved filter and saves nothing before Save
    /// filter; Save filter then only adds. Property test, fixed seed: each
    /// case varies the saved filters, the filter in use, Auto, and a file
    /// mutated from the guide's example with ids and names of saved filters,
    /// keys outside the format and wrong types. Save filter is the page's
    /// `FilterEditor.save`, which upserts the reviewed draft.
    func testOpeningAFileNeverChangesAnotherFilterAndSavesNothingBeforeSave() throws {
        var random = SeededRandom(seed: 451)
        let example = try Self.object(try Self.guideExample())
        let names = ["Bio HW answers", "Lab report", "Essay", "bio hw answers", "Chem", "Math & science"]
        for index in 0..<300 {
            let suite = testSuiteName("AgentFilterRule")
            let store = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { store.removePersistentDomain(forName: suite) }

            let saved = (0..<random.next(below: 6)).map { position in
                CustomCleanupFilter(
                    name: names[position], baseMode: CleanupMode.allCases[random.next(below: 4)],
                    instructions: "Rule \(random.next(below: 1_000)).", triggers: position == 0 ? ["mitochondria"] : [],
                    pasteStyle: random.next(below: 2) == 0 ? nil : PasteStyle(colorHex: "#00FF00", bold: true)
                )
            }
            CustomCleanupFilterStore.save(saved, to: store)
            if let inUse = saved.randomElement(using: &random) { CustomCleanupFilterStore.select(.custom(inUse.id), in: store) }
            FilterAutoSettings.setEnabled(random.next(below: 2) == 0, in: store)
            let before = store.persistentDomain(forName: suite) as NSDictionary?
            let storedBefore = CustomCleanupFilterStore.load(from: store)
            let settingsBefore = Self.settingsBesidesFilters(store, suite)

            var object = example
            if random.next(below: 2) == 0 { object["name"] = names.randomElement(using: &random) }
            if random.next(below: 3) == 0, let target = saved.randomElement(using: &random) { object["id"] = target.id.uuidString }
            if random.next(below: 4) == 0 { object["selected"] = true }
            if random.next(below: 4) == 0 { object["digits"] = "true" }
            if random.next(below: 4) == 0 { object["auto_words"] = ["mitochondria", "chloroplast"] }
            if random.next(below: 5) == 0 { object["made_by"] = nil }
            let url = folder.appendingPathComponent("case \(index).workflowfilter")
            try Self.data(object).write(to: url)

            // The app's own preferences too: opening is given no store, so a write would land there.
            let appDomain = Bundle.main.bundleIdentifier!
            let appBefore = UserDefaults.standard.persistentDomain(forName: appDomain) as NSDictionary?
            let opening = AgentFilterOpening.open(url)
            XCTAssertEqual(store.persistentDomain(forName: suite) as NSDictionary?, before, "case \(index): opening saves nothing")
            XCTAssertEqual(
                UserDefaults.standard.persistentDomain(forName: appDomain) as NSDictionary?, appBefore,
                "case \(index): opening saves nothing to the app's preferences"
            )

            guard case .review(let file) = opening else { continue }
            XCTAssertFalse(storedBefore.contains { $0.id == file.filter.id }, "case \(index): the file names no saved filter")
            let added = try? CustomCleanupFilterStore.upsert(file.filter, in: store)
            let after = CustomCleanupFilterStore.load(from: store)
            XCTAssertEqual(Array(after.prefix(storedBefore.count)), storedBefore, "case \(index): every other filter is unchanged")
            XCTAssertEqual(after.count, storedBefore.count + (added == nil ? 0 : 1), "case \(index): Save filter only adds")
            XCTAssertEqual(
                Self.settingsBesidesFilters(store, suite), settingsBefore,
                "case \(index): the filter in use, Auto and its next pick stay"
            )
        }
    }

    // MARK: Helpers

    private static func settingsBesidesFilters(_ store: UserDefaults, _ suite: String) -> NSDictionary {
        (store.persistentDomain(forName: suite) ?? [:]).filter { $0.key != CustomCleanupFilterStore.dataKey } as NSDictionary
    }

    private func settle(_ host: OffscreenHost<AnyView>) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        host.host.layoutSubtreeIfNeeded()
    }

    /// Presses the control VoiceOver names `label`, as VoiceOver would.
    private func press(_ label: String, in host: OffscreenHost<AnyView>) -> Bool {
        let pressed = AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: host.host) { HostedAction.spokenText(of: $0) == label }?.press() ?? false
        }
        settle(host)
        return pressed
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
}

/// SplitMix64, so the property test's cases are the same on every run.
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

    mutating func next(below bound: Int) -> Int { Int(next() % UInt64(bound)) }
}
