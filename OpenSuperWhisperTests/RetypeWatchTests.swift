import AppKit
import ApplicationServices
import GRDB
import XCTest
@testable import OpenSuperWhisper

// Intent (task goal): after a paste WorkFlow rereads the box, finds the one
// dictation by its place so short messages count, keeps only the passage that
// matches the pasted text and nothing else from the box, skips password
// fields, stops after 10 minutes or when the next dictation starts, and saves
// the kept text with the dictation's History row so deleting one deletes all.
// The switch is off by default. All text here is made up.

final class PastedPlaceTests: XCTestCase {
    private let pasted = "Meeting about the Maple project moved to Thursday at three."

    private func place(in box: String) throws -> PastedPlace {
        let end = (box as NSString).range(of: pasted).upperBound
        return try XCTUnwrap(PastedPlace.locate(pasted, in: box, caret: end))
    }

    func testKeepsTheRetypedPassageAndNothingAroundIt() throws {
        let before = "Notes for the week, written on Sunday evening.\n"
        let after = "\nRemember the receipts for the trip to Denver."
        let place = try place(in: before + pasted + after)
        let edited = before + "Meeting about the Maple project moved to Friday at four." + after
        XCTAssertEqual(place.reading(of: edited), .kept("Meeting about the Maple project moved to Friday at four."))
    }

    func testAShortMessageSaidAgainInOtherWordsCounts() throws {
        let place = try XCTUnwrap(PastedPlace.locate("ok thanks", in: "ok thanks", caret: 9))
        XCTAssertEqual(place.reading(of: "Sounds good."), .kept("Sounds good."))
    }

    func testAReplyTypedAfterThePasteIsNotKept() throws {
        let place = try place(in: pasted)
        let typedOn = "Meeting about the Maple project moved to Friday at four. Also, bring snacks for everyone."
        XCTAssertEqual(place.reading(of: typedOn), .kept("Meeting about the Maple project moved to Friday at four."))
        let newLine = "Meeting about the Maple project moved to Friday.\nDinner is at seven tonight"
        XCTAssertEqual(place.reading(of: newLine), .kept("Meeting about the Maple project moved to Friday."))
    }

    func testAnEditFarAwayLeavesThePlace() throws {
        let opening = String(repeating: "An opening paragraph about the garden plans. ", count: 3) + "\n"
        let closing = "\n" + String(repeating: "A closing paragraph about the budget review. ", count: 3)
        let place = try place(in: opening + pasted + closing)
        let edited = "Title\n" + opening + "Meeting about the Maple project moved to Monday." + closing + " Signed, Robin"
        XCTAssertEqual(place.reading(of: edited), .kept("Meeting about the Maple project moved to Monday."))
    }

    func testChangedSurroundingsLoseThePlace() throws {
        let place = try place(in: "Dear Sam,\n" + pasted)
        XCTAssertEqual(place.reading(of: "Hi Sam,\n" + pasted), .lost)
        XCTAssertEqual(place.reading(of: ""), .lost)
    }

    func testTheCopyNearestTheCaretIsThePastedOne() throws {
        let box = pasted + "\n" + pasted
        let place = try XCTUnwrap(PastedPlace.locate(pasted, in: box, caret: (box as NSString).length))
        XCTAssertEqual(place.offset, (pasted as NSString).length + 1)
        XCTAssertNil(PastedPlace.locate(pasted, in: box, caret: nil), "With no caret, two copies cannot be told apart")
        XCTAssertNil(PastedPlace.locate(pasted, in: "Something else entirely", caret: 5))
    }

    /// Rule: whatever the person does to the box, the kept text never holds
    /// a word that was in the box outside the pasted passage when it was
    /// pasted. Seeded, so it is the same 2,000 cases on every run.
    func testKeptTextNeverHoldsWordsFromOutsideThePassage() {
        let outside = ["garden", "budget", "Denver", "receipts", "Robin", "invoice", "window", "harbor"]
        let inside = ["meeting", "Maple", "project", "moved", "Thursday", "three", "agenda", "notes"]
        let typed = ["Friday", "four", "maybe", "draft", "quick", "review"]
        let reply = ["snacks", "bring", "everyone", "later"]
        var generator = SeededGenerator(state: 411)
        func pick(_ bound: Int) -> Int { Int.random(in: 0..<bound, using: &generator) }
        func sentence(_ words: [String], _ count: Int) -> String {
            (0..<count).map { _ in words[pick(words.count)] }.joined(separator: " ") + "."
        }
        var checked = 0
        for _ in 0..<2_000 {
            let before = pick(3) == 0 ? "" : sentence(outside, 1 + pick(12)) + (pick(2) == 0 ? "\n" : " ")
            let after = pick(3) == 0 ? "" : (pick(2) == 0 ? "\n" : " ") + sentence(outside, 1 + pick(12))
            var passage = (0..<(1 + pick(3))).map { _ in sentence(inside, 1 + pick(8)) }.joined(separator: " ")
            let box = before + passage + after
            let caret = (before as NSString).length + (passage as NSString).length
            guard let place = PastedPlace.locate(passage, in: box, caret: caret) else { continue }
            // The person retypes words inside the passage and may type new
            // sentences, in words of their own, at the box's start or after it.
            var words = passage.split(separator: " ").map(String.init)
            for _ in 0..<pick(4) where !words.isEmpty {
                words[pick(words.count)] = typed[pick(typed.count)]
            }
            passage = words.joined(separator: " ")
            let extra = pick(3) == 0 ? " " + sentence(reply, 1 + pick(6)) : ""
            let prefix = pick(4) == 0 ? sentence(reply, 3) + "\n" : ""
            let edited = prefix + before + passage + extra + after
            if case .kept(let kept) = place.reading(of: edited) {
                checked += 1
                let found = Set(CorrectionText.words(kept)).intersection(outside.map { $0.lowercased() })
                XCTAssertEqual(found, [], "Kept \(kept.debugDescription) from \(edited.debugDescription)")
            }
        }
        XCTAssertGreaterThan(checked, 1_000, "Most cases reach a kept passage")
    }
}

final class RetypeSessionTests: XCTestCase {
    private func session(_ box: String, pasted: String) throws -> RetypeSession {
        let place = try XCTUnwrap(PastedPlace.locate(pasted, in: box, caret: (box as NSString).length))
        return RetypeSession(recordingID: UUID(), place: place, box: box)
    }

    func testAChatBoxSentAndUsedAgainKeepsTheMessageBeforeSending() throws {
        var session = try session("see you thursday", pasted: "see you thursday")
        session.read("see you friday")
        session.read("")
        session.read("one more thing")
        XCTAssertTrue(session.isOver)
        XCTAssertEqual(session.kept, "see you friday")
    }

    func testDeletingOneCharacterAtATimeToSayItAgainGoesOn() throws {
        var session = try session("ok thanks", pasted: "ok thanks")
        for count in stride(from: 8, through: 0, by: -1) {
            session.read(String("ok thanks".prefix(count)))
        }
        session.read("Sounds good.")
        XCTAssertFalse(session.isOver)
        XCTAssertEqual(session.kept, "Sounds good.")
    }

    func testAnUnreadableOrChangedBoxEndsWithTheLastReading() throws {
        var session = try session("Dear Sam,\nLunch is at noon.", pasted: "Lunch is at noon.")
        session.read("Dear Sam,\nLunch is at one.")
        session.read(nil)
        session.read("Dear Sam,\nLunch is at two.")
        XCTAssertEqual(session.kept, "Lunch is at one.")
        XCTAssertTrue(session.isOver)
    }

    func testNothingChangedKeepsThePastedText() throws {
        let session = try session("Lunch is at noon. ", pasted: "Lunch is at noon. ")
        XCTAssertEqual(session.kept, "Lunch is at noon.")
    }
}

final class RetypeWatchDecisionTests: XCTestCase {
    func testAPasswordFieldIsNeverRead() {
        var read = false
        let found = RetypeWatch.decide(
            subrole: kAXSecureTextFieldSubrole, box: { read = true; return "hunter2" }, caret: { 7 }, pasted: "hunter2"
        )
        XCTAssertEqual(found, .password)
        XCTAssertFalse(read)
    }

    func testAPasteNotYetInTheBoxIsLookedForAgain() {
        XCTAssertEqual(RetypeWatch.decide(subrole: nil, box: { "" }, caret: { 0 }, pasted: "Lunch at noon"), .notYet)
        XCTAssertEqual(RetypeWatch.decide(subrole: nil, box: { nil }, caret: { nil }, pasted: "Lunch at noon"), .none)
    }

    func testTheSwitchIsOffUntilTurnedOn() {
        UserDefaults.standard.removeObject(forKey: "keepsRetypedText")
        XCTAssertFalse(AppPreferences.shared.keepsRetypedText)
    }
}

@MainActor
final class KeptTextStorageTests: XCTestCase {
    func testKeptTextIsSavedWithTheRowAndDeletedWithIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-kept-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try DatabaseQueue(path: ":memory:")
        let store = try RecordingStore(
            database: database, recordingsDirectory: directory, cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        let id = UUID()
        let recording = Recording(
            id: id, timestamp: Date(), fileName: "\(id).wav", transcription: "Lunch is at noon.",
            duration: 1, status: .completed, progress: 1
        )
        let filterID = UUID()
        let source = DictationSource(
            recordingID: id, emittedText: "Lunch is at noon.", insertedText: "Lunch is at noon. ", disposition: .pasteSent,
            filter: CleanupFilterSnapshot(mode: .everyday, customName: "Team chat", customInstructions: "Short", customID: filterID)
        )
        try await store.addRecordingSync(recording, source: source)

        let saved = await store.saveKeptText("Lunch is at one.", for: id)
        XCTAssertTrue(saved)
        let read = try await store.dictationSource(for: id)
        XCTAssertEqual(read?.keptText, "Lunch is at one.")
        XCTAssertEqual(read?.insertedText, "Lunch is at noon. ")
        XCTAssertEqual(read?.filterID, filterID)

        try await store.deleteRecordingSync(recording)
        let left = try await database.read { try DictationSource.fetchCount($0) }
        XCTAssertEqual(left, 0)
        let late = await store.saveKeptText("Lunch is at two.", for: id)
        XCTAssertFalse(late, "A row deleted meanwhile takes nothing")
    }
}

/// Opens TextEdit and pastes into it, so it runs only in Build Check, where
/// this test app is allowed under Accessibility.
@MainActor
final class RetypeWatchTextEditTests: XCTestCase {
    private var textEdit: NSRunningApplication?
    private let pasted = "Meeting about the Maple project moved to Thursday at three."

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true", "Runs only in Build Check: it types into TextEdit")
        XCTAssertTrue(PrivacyAccess.hasAccessibility(), "Build Check has to allow this test app under Accessibility first")
        AppPreferences.shared.keepsRetypedText = true
        let page = FileManager.default.temporaryDirectory.appendingPathComponent("retype-\(UUID()).txt")
        try Data("Notes for the week.\n\nRemember the receipts.".utf8).write(to: page)
        let app = try XCTUnwrap(NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit"))
        textEdit = try await NSWorkspace.shared.open([page], withApplicationAt: app, configuration: .init())
        try await Task.sleep(for: .seconds(2))
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "keepsRetypedText")
        textEdit?.forceTerminate()
    }

    private var box: AXUIElement {
        get throws {
            let app = AXUIElementCreateApplication(try XCTUnwrap(textEdit).processIdentifier)
            var value: CFTypeRef?
            XCTAssertEqual(AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value), .success)
            return value as! AXUIElement
        }
    }

    private func select(_ location: Int, _ length: Int) throws {
        var range = CFRange(location: location, length: length)
        XCTAssertEqual(AXUIElementSetAttributeValue(try box, kAXSelectedTextRangeAttribute as CFString, AXValueCreate(.cfRange, &range)!), .success)
    }

    private func type(_ text: String) throws {
        XCTAssertEqual(AXUIElementSetAttributeValue(try box, kAXSelectedTextAttribute as CFString, text as CFString), .success)
    }

    /// Pastes between two lines as WorkFlow does, retypes the end, and
    /// starts the next dictation: the row keeps the new end and no other line.
    private func pasteAndWatch(limit: TimeInterval) async throws -> (RetypeWatch, () -> [String]) {
        let pid = try XCTUnwrap(textEdit).processIdentifier
        try select(("Notes for the week.\n" as NSString).length, 0)
        XCTAssertTrue(ClipboardUtil.insertText(pasted, targetPID: pid))
        let watch = RetypeWatch(limit: limit)
        let kept = Kept()
        watch.begin(recordingID: UUID(), pasted: pasted, pid: pid) { text, _ in await kept.add(text) }
        try await Task.sleep(for: .seconds(2))
        return (watch, { kept.all })
    }

    func testTheRetypedPassageIsKeptWhenTheNextDictationStarts() async throws {
        let (watch, kept) = try await pasteAndWatch(limit: 600)
        let start = ("Notes for the week.\n" as NSString).length + ("Meeting about the Maple project moved to " as NSString).length
        try select(start, ("Thursday at three" as NSString).length)
        try type("Friday at four")
        try await Task.sleep(for: .milliseconds(500))
        watch.finish()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(kept(), ["Meeting about the Maple project moved to Friday at four."])
    }

    func testNothingTypedAfterTheLimitIsKept() async throws {
        let (watch, kept) = try await pasteAndWatch(limit: 1)
        try await Task.sleep(for: .seconds(1))
        let start = ("Notes for the week.\n" as NSString).length + ("Meeting about the Maple project moved to " as NSString).length
        try select(start, ("Thursday" as NSString).length)
        try type("Friday")
        watch.finish()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(kept(), [pasted])
    }
}

@MainActor
private final class Kept {
    private(set) var all: [String] = []
    func add(_ text: String) { all.append(text) }
}
