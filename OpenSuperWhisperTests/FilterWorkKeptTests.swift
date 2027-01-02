import AppKit
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// Work typed on the filter pages stays until it is saved or the person
/// gives it up. The intent is the pressure test's fault 6 and the two faults
/// filed beside it: a failed or stopped Draft emptied the box, leaving a page
/// dropped its work with no question, saving a draft turned Auto off, and
/// Make a New Filter from It copied only the base filter.
///
/// These drive the whole main window, in a window that is never shown and
/// that keeps its question to itself. Preferences are the test host's own
/// and are put back afterwards.
@MainActor
final class FilterWorkKeptTests: XCTestCase {
    private static let words = "Lab notebook entries in past tense."
    private static let lab = CustomCleanupFilter(
        name: "Lab report", baseMode: .homework, instructions: "Past tense, like a lab notebook.\nSI units.",
        writesDigits: true, triggers: ["procedure", "beaker"], symbol: "flask",
        pasteStyle: PasteStyle(colorHex: "#8B0000", bold: true)
    )

    private var domain: [String: Any]?
    private var ollama = ""
    private var host: MainWindowHost!

    override func setUp() {
        super.setUp()
        domain = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier!)
        ollama = AppPreferences.shared.ollamaBaseURL
        _ = MainWindowRequest.takeRequest()
        _ = SettingsRequest.take()
        CustomCleanupFilterStore.save([Self.lab])
        CustomCleanupFilterStore.select(.builtIn(.everyday))
        // Nothing listens on port 9, so a draft fails as it does when the
        // provider is down: this Mac refuses the connection.
        AppPreferences.shared.cleanupProviderID = CleanupProviderID.ollama.rawValue
        AppPreferences.shared.ollamaBaseURL = "http://127.0.0.1:9"
    }

    override func tearDown() {
        host?.close()
        host = nil
        UserDefaults.standard.setPersistentDomain(domain ?? [:], forName: Bundle.main.bundleIdentifier!)
        AppPreferences.shared.ollamaBaseURL = ollama
        _ = MainWindowRequest.takeRequest()
        _ = SettingsRequest.take()
        super.tearDown()
    }

    // MARK: Draft

    func testADraftThatFailsKeepsTheWordsInTheBox() throws {
        try open()
        press("New filter")
        try type(Self.words)
        press("Draft")
        host.settle(timeout: 10) { self.shows("Start over") }

        try capture("draft-failed")
        XCTAssertTrue(shows("Start over"), "The failure is on the page")
        XCTAssertEqual(try box().string, Self.words)
    }

    // MARK: Leaving

    /// Each way off a filter page: the sidebar, the toolbar's filter chip,
    /// the menu bar, the Settings shortcut and opening another filter file.
    func testLeavingUnsavedFilterWorkAsksFirst() throws {
        let work: [(name: String, start: () throws -> Void, kept: () throws -> Bool)] = [
            ("a typed description", {
                self.press("New filter")
                try self.type(Self.words)
            }, { try self.box().string == Self.words }),
            ("an edited filter", {
                self.press("Lab report")
                self.choose("Edit…")
                try self.type("Lab report 2", over: "Lab report")
            }, { self.field("Lab report 2") != nil }),
            ("a typed rule", {
                self.press("Lab report")
                try self.type("Never use em dashes", inBoxNamed: "Rules for Lab report, one per line")
            }, { try self.box(named: "Rules for Lab report, one per line").string == "Never use em dashes" }),
            // An opened filter file is unsaved until Save filter.
            ("an opened filter file", {
                MainWindowRequest.review(.review(try Self.agentFile(madeBy: "Claude Code")))
            }, { self.shows(AgentFilterReview.madeByLine("Claude Code")) }),
        ]
        let ways: [(name: String, leave: () throws -> Void, arrived: () -> Bool)] = [
            ("the sidebar", { self.press("Words") }, { self.shows("Add the word") }),
            ("the filter chip", {
                let chip = try XCTUnwrap(self.host.filterChip)
                chip.fillSwiftUIItems()
                chip.menu?.performActionForItem(at: chip.indexOfItem(withTitle: "Manage Filters…"))
            }, { self.shows("Choose a filter automatically") }),
            ("the menu bar", { MainWindowRequest.open(.learn) }, { self.shows("Choose files of finished writing") }),
            ("the Settings shortcut", { SettingsRequest.open() }, { self.shows("AI cleanup") }),
            ("another filter file", {
                MainWindowRequest.review(.review(try Self.agentFile(madeBy: "Codex")))
            }, { self.shows(AgentFilterReview.madeByLine("Codex")) }),
        ]
        try open()
        for work in work {
            for way in ways {
                try work.start()
                host.settle()
                XCTAssertNil(host.window.attachedSheet, "\(work.name): nothing asked yet")

                try way.leave()
                host.settle()
                let label = "\(work.name), left by \(way.name)"
                if work.name == "a typed description", way.name == "the sidebar" { try capture("leave", sheet: true) }
                XCTAssertNotNil(host.window.attachedSheet, "\(label): asks")
                XCTAssertFalse(way.arrived(), "\(label): the page stays")
                answer("Keep Editing")
                XCTAssertNil(host.window.attachedSheet, label)
                XCTAssertTrue(try work.kept(), "\(label): Keep Editing keeps the work")

                try way.leave()
                host.settle()
                answer("Discard Changes")
                XCTAssertTrue(way.arrived(), "\(label): Discard Changes goes there")

                press("Words")
                // Another filter file's review is unsaved work of its own.
                if way.name == "another filter file" { answer("Discard Changes") }
                XCTAssertNil(host.window.attachedSheet, "\(label): nothing is left to lose")
            }
        }
    }

    /// A page with nothing to lose never asks, nor does its own Save.
    func testPagesWithNothingToLoseDoNotAsk() throws {
        try open()
        press("New filter")
        press("Lab report")
        choose("Edit…")
        press("New filter")
        XCTAssertNil(host.window.attachedSheet, "An editor nobody typed in")
        press("Start a blank filter")
        try type("Lab notes", over: "Filter name, e.g. Everyday with digits")
        try type("Past tense.", inBoxNamed: "What this filter should change")
        press("Save")
        XCTAssertNil(host.window.attachedSheet, "Saved work")
        XCTAssertTrue(shows("Use Lab notes"), "Save opens the filter's page")
        press("Words")
        XCTAssertNil(host.window.attachedSheet, "Nothing is left to lose")
    }

    // MARK: Copy

    func testMakeANewFilterFromASavedOneCopiesAllOfIt() throws {
        try FilterRules.save(Self.lab.instructions + "\nNever use em dashes", for: .filter(Self.lab))
        let original = requestInstructions(Self.lab.id)
        var lab = try XCTUnwrap(CustomCleanupFilterStore.load().first)
        try open()
        press("Lab report")
        // No Return: the page saves a typed font only as it closes.
        try type("Georgia", over: "App’s choice")
        choose("Make a New Filter from It")
        try capture("copy")
        press("Save filter")

        let saved = CustomCleanupFilterStore.load()
        XCTAssertEqual(saved.map(\.name), ["Lab report", "Lab report copy"])
        lab.pasteStyle?.fontFamily = "Georgia"
        XCTAssertEqual(saved.first, lab, "The original only gains the font typed on its page")
        let copy = try XCTUnwrap(saved.last)
        XCTAssertEqual(requestInstructions(copy.id), original, "Cleanup is asked for the same writing")
        XCTAssertEqual(copy.symbol, Self.lab.symbol)
        XCTAssertEqual(copy.pasteStyle, lab.pasteStyle)
    }

    // MARK: Driving the window

    private static func agentFile(madeBy: String) throws -> AgentFilterFile {
        try AgentFilterFile.parse(Data("""
        {"workflow_filter": 1, "name": "Bio HW answers", "base_mode": "homework",
         "instructions": "Write each answer as complete sentences.", "made_by": "\(madeBy)"}
        """.utf8))
    }

    private func open() throws {
        host = try MainWindowHost(recordings: [], size: MainWindowPanes.opening, scheme: .light, appStorage: .standard)
    }

    /// What cleanup is asked for with this filter, apart from the copy's name.
    private func requestInstructions(_ id: UUID) -> [String]? {
        FilterPage.requestInstructions(for: .custom(id), in: .standard)?
            .map { $0.text.replacingOccurrences(of: "Lab report copy", with: "Lab report") }
    }

    private func button(_ label: String) -> HostedAction? {
        let roles = [NSAccessibility.Role.button.rawValue, NSAccessibility.Role.link.rawValue]
        return HostedAction.first(in: host.host) {
            HostedAction.spokenText(of: $0) == label
                && (HostedAction.read("accessibilityRole", of: $0) as? String).map(roles.contains) == true
        }
    }

    private func shows(_ label: String) -> Bool {
        AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: host.host) { HostedAction.spokenText(of: $0) == label } != nil
        }
    }

    private func press(_ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let pressed = AccessibilityTree.withSwiftUITree { button(label)?.press() ?? false }
        XCTAssertTrue(pressed, "\(label) can be pressed", file: file, line: line)
        host.settle()
    }

    /// Picks an item of the filter page's More menu.
    private func choose(_ title: String, file: StaticString = #filePath, line: UInt = #line) {
        host.popUps.forEach { $0.fillSwiftUIItems() }
        guard let more = host.popUps.first(where: { $0.itemTitles.contains(title) }) else {
            return XCTFail("No menu holds \(title): \(host.popUps.map(\.itemTitles))", file: file, line: line)
        }
        more.menu?.performActionForItem(at: more.indexOfItem(withTitle: title))
        host.settle()
    }

    private func box() throws -> NSTextView {
        try XCTUnwrap(host.allViews().compactMap { $0 as? NSTextView }.first { $0.isEditable }, "The describe box")
    }

    private func type(_ text: String) throws {
        let box = try box()
        box.string = text
        box.didChangeText()
        host.settle()
    }

    private func box(named label: String) throws -> NSTextView {
        try XCTUnwrap(host.allViews().compactMap { $0 as? NSTextView }.first { $0.accessibilityLabel() == label }, label)
    }

    private func type(_ text: String, inBoxNamed label: String) throws {
        let box = try box(named: label)
        box.string = text
        box.didChangeText()
        host.settle()
    }

    /// The page's first field that shows `text`, typed or as its placeholder.
    private func field(_ text: String) -> NSTextField? {
        host.allViews().compactMap { $0 as? NSTextField }
            .first { $0.isEditable && ($0.stringValue.isEmpty ? $0.placeholderString : $0.stringValue) == text }
    }

    private func type(_ text: String, over current: String) throws {
        let field = try XCTUnwrap(field(current), "A field showing “\(current)”")
        field.stringValue = text
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        host.settle()
    }

    /// Gives the window's question the answer one of its buttons stands for.
    /// An alert that was never shown has no parent to report a click to, so
    /// its end is reported here, with the button's own code.
    private func answer(_ title: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let sheet = host.window.attachedSheet, let content = sheet.contentView,
              let button = host.allViews(content).compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) else {
            return XCTFail("The question offers \(title)", file: file, line: line)
        }
        host.window.endSheet(sheet, returnCode: NSApplication.ModalResponse(button.tag))
        host.settle()
    }

    private func capture(_ name: String, sheet: Bool = false) throws {
        guard ProcessInfo.processInfo.environment["WF_RENDER_DIR"] != nil else { return }
        ShareReadyRenders.save(try host.render(), name: "filter-work-\(name)", in: self)
        guard sheet, let view = host.window.attachedSheet?.contentView else { return }
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        ShareReadyRenders.save(bitmap, name: "filter-work-\(name)-question", in: self)
    }
}
