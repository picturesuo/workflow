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

/// A box read after every keystroke or edit, as the watch reads it.
private struct Box {
    var text: String
    var place: PastedPlace

    init(_ text: String, pasted: String) throws {
        let caret = (text as NSString).range(of: pasted, options: .backwards).upperBound
        self.text = text
        place = try XCTUnwrap(PastedPlace.locate(pasted, in: text, caret: caret))
    }

    /// Replaces `length` characters at `location` with `typed`, one change.
    @discardableResult
    mutating func edit(_ location: Int, _ length: Int, _ typed: String) -> Bool {
        text = (text as NSString).replacingCharacters(in: NSRange(location: location, length: length), with: typed)
        return place.update(to: text, caret: location + (typed as NSString).length)
    }

    mutating func edit(replacing old: String, with typed: String) -> Bool {
        let range = (text as NSString).range(of: old)
        return edit(range.location, range.length, typed)
    }

    /// Presses Backspace `count` times at `location`.
    mutating func backspace(_ count: Int, at location: Int) {
        for offset in 0..<count { edit(location - offset - 1, 1, "") }
    }

    /// Types `typed` one character at a time at `location`.
    mutating func type(_ typed: String, at location: Int) {
        var at = location
        for character in typed {
            let unit = String(character)
            edit(at, 0, unit)
            at += (unit as NSString).length
        }
    }

    var end: Int { (text as NSString).length }
}

final class PastedPlaceTests: XCTestCase {
    private let pasted = "Meeting about the Maple project moved to Thursday at three. "

    func testKeepsTheRetypedPassageAndNothingAroundIt() throws {
        let before = "Notes for the week, written on Sunday evening.\n"
        let after = "\nRemember the receipts for the trip to Denver."
        var box = try Box(before + pasted + after, pasted: pasted)
        XCTAssertTrue(box.edit(replacing: "Thursday at three", with: "Friday at four"))
        XCTAssertEqual(box.place.passage, "Meeting about the Maple project moved to Friday at four.")
    }

    /// Review finding: WorkFlow pastes a space after closing punctuation, and
    /// the first Backspace removed it and ended the watch.
    func testBackspacingFromTheEndOfADictationKeepsTheNewEnd() throws {
        var box = try Box("Lunch is at noon. ", pasted: "Lunch is at noon. ")
        box.backspace(6, at: box.end)
        box.type("one.", at: box.end)
        XCTAssertEqual(box.text, "Lunch is at one.")
        XCTAssertEqual(box.place.passage, "Lunch is at one.")

        var between = try Box("Dear Sam,\nLunch is at noon. \nRobin", pasted: "Lunch is at noon. ")
        let end = ("Dear Sam,\nLunch is at noon. " as NSString).length
        between.backspace(6, at: end)
        between.type("one.", at: end - 6)
        XCTAssertEqual(between.place.passage, "Lunch is at one.")
    }

    /// Selecting the whole message and typing over it, letter by letter.
    func testAShortMessageSaidAgainInOtherWordsCounts() throws {
        var box = try Box("ok thanks", pasted: "ok thanks")
        XCTAssertTrue(box.edit(0, box.end, "S"))
        box.type("ounds good.", at: 1)
        XCTAssertEqual(box.place.passage, "Sounds good.")
    }

    /// Review finding: after the end was changed, typing on kept every later
    /// sentence. Only the first sentence or line typed on from there joins
    /// the passage.
    func testTypingOnFromAChangedEndKeepsOnlyTheFirstSentence() throws {
        var box = try Box("Lunch is at noon. ", pasted: "Lunch is at noon. ")
        box.backspace(1, at: box.end)
        box.type(" What about dinner tonight?", at: box.end)
        XCTAssertEqual(box.place.passage, "Lunch is at noon.")

        var retyped = try Box("Thanks for the update. Talk soon. ", pasted: "Thanks for the update. Talk soon. ")
        retyped.backspace(("Talk soon. " as NSString).length, at: retyped.end)
        retyped.type("See you Monday. Bring the slides.", at: retyped.end)
        XCTAssertEqual(retyped.place.passage, "Thanks for the update. See you Monday.")

        var line = try Box("Lunch is at noon. ", pasted: "Lunch is at noon. ")
        line.backspace(6, at: line.end)
        line.type("one\nsee you there", at: line.end)
        XCTAssertEqual(line.place.passage, "Lunch is at one")

        var atOnce = try Box("Lunch is at noon. ", pasted: "Lunch is at noon. ")
        atOnce.backspace(6, at: atOnce.end)
        XCTAssertTrue(atOnce.edit(atOnce.end, 0, "one. See you there."))
        XCTAssertEqual(atOnce.place.passage, "Lunch is at one.")

        // Review finding: NSString's splitting cut after "Dr.".
        var title = try Box("Lunch is at noon. ", pasted: "Lunch is at noon. ")
        title.backspace(6, at: title.end)
        title.type("one with Dr. Lee. See you there.", at: title.end)
        XCTAssertEqual(title.place.passage, "Lunch is at one with Dr. Lee.")
    }

    /// Review finding: one shared word ("about") made a new sentence count as
    /// the dictation's.
    func testASentenceTypedAfterThePasteIsNotKept() throws {
        var box = try Box(pasted, pasted: pasted)
        box.type("What about dinner tonight?", at: box.end)
        XCTAssertEqual(box.place.passage, "Meeting about the Maple project moved to Thursday at three.")

        let unpunctuated = "Meeting about the Maple project moved to Thursday at three"
        var plain = try Box(unpunctuated, pasted: unpunctuated)
        plain.type(". What about dinner tonight?", at: plain.end)
        XCTAssertEqual(plain.place.passage, unpunctuated)
    }

    /// Review finding: a fully retyped last sentence shared no word with the
    /// dictation and was dropped.
    func testAFullyRetypedLastSentenceIsKept() throws {
        var box = try Box("Thanks for the update. Talk soon. ", pasted: "Thanks for the update. Talk soon. ")
        XCTAssertTrue(box.edit(replacing: "Talk soon.", with: "See you Monday."))
        XCTAssertEqual(box.place.passage, "Thanks for the update. See you Monday.")
    }

    func testTextTypedBeforeThePasteIsNotKept() throws {
        var box = try Box("Notes.\n" + pasted, pasted: pasted)
        box.type("Hi Sam, ", at: ("Notes.\n" as NSString).length)
        XCTAssertEqual(box.place.passage, "Meeting about the Maple project moved to Thursday at three.")
    }

    func testAnEditFarAwayLeavesThePlace() throws {
        let opening = "An opening paragraph about the garden plans.\n"
        let closing = "\nA closing paragraph about the budget review."
        var box = try Box(opening + pasted + closing, pasted: pasted)
        box.type("Title\n", at: 0)
        box.type(" Signed, Robin", at: box.end)
        XCTAssertTrue(box.edit(replacing: "Thursday at three", with: "Monday"))
        XCTAssertEqual(box.place.passage, "Meeting about the Maple project moved to Monday.")
    }

    func testAChangeAcrossAnEndThatAddsTextLosesThePlace() throws {
        var box = try Box("Dear Sam,\n" + pasted, pasted: pasted)
        XCTAssertFalse(box.edit(replacing: "Sam,\nMeeting", with: "Robin, the meeting"))
    }

    func testTheCopyNearestTheCaretIsThePastedOne() throws {
        let box = pasted + "\n" + pasted
        let place = try XCTUnwrap(PastedPlace.locate(pasted, in: box, caret: (box as NSString).length))
        XCTAssertEqual(place.range.location, (pasted as NSString).length + 1)
        XCTAssertNil(PastedPlace.locate(pasted, in: box, caret: nil), "With no caret, two copies cannot be told apart")
        XCTAssertNil(PastedPlace.locate(pasted, in: "Something else entirely", caret: 5))
    }

    func testABoxThatDropsTheTrailingSpaceStillFindsThePaste() throws {
        let place = try XCTUnwrap(PastedPlace.locate("Lunch is at noon. ", in: "Lunch is at noon.", caret: 17))
        XCTAssertEqual(place.passage, "Lunch is at noon.")
    }

    /// Rule: the kept text holds only what was in the pasted passage or typed
    /// inside it, and of what is typed on from an end the person changed,
    /// only the first sentence or line - never text that was around it when
    /// it was pasted, and never other text typed outside it afterwards. Each
    /// case pastes made-up sentences between others, then makes up to 8
    /// changes: retyping words inside, backspacing from its end and typing
    /// on one to three sentences or a new line, typing new sentences before
    /// or after it, deleting text around it, and deleting across its ends.
    /// Seeded, so it is the same 2,000 cases on every run.
    func testKeptTextHoldsOnlyThePassageAndWhatWasTypedInIt() {
        // First letters differ between lists, so a diff cannot slide text
        // from one into another at a word's start.
        let outside = ["garden", "budget", "Denver", "receipts", "Robin", "invoice", "window", "harbor"]
        let inside = ["meeting", "Maple", "project", "moved", "Thursday", "three", "agenda", "notes"]
        let typed = ["Friday", "four", "draft", "quick", "yes", "veto"]
        let reply = ["snacks", "everyone", "later", "kettle"]
        var generator = SeededGenerator(state: 411)
        func pick(_ bound: Int) -> Int { Int.random(in: 0..<bound, using: &generator) }
        func sentence(_ words: [String], _ count: Int) -> String {
            (0..<count).map { _ in words[pick(words.count)] }.joined(separator: " ") + "."
        }
        func wordStarts(_ text: NSString, in range: ClosedRange<Int>) -> [Int] {
            range.filter { $0 == 0 || ($0 < text.length && $0 > 0 && [" ", "\n"].contains(text.substring(with: NSRange(location: $0 - 1, length: 1)))) }
        }
        var lostCases = 0
        for _ in 0..<2_000 {
            let before = pick(3) == 0 ? "" : sentence(outside, 1 + pick(12)) + (pick(2) == 0 ? "\n" : " ")
            // WorkFlow's space after a sentence, then a new line or a space
            // that was there already, but not both.
            let space = pick(2) == 0 ? " " : ""
            let pasted = (0..<(1 + pick(3))).map { _ in sentence(inside, 1 + pick(8)) }.joined(separator: " ") + space
            let after = pick(3) == 0 ? "" : (pick(2) == 0 || !space.isEmpty ? "\n" : " ") + sentence(outside, 1 + pick(12))
            var text = before + pasted + after
            guard var place = PastedPlace.locate(pasted, in: text, caret: (before + pasted as NSString).length) else {
                XCTFail("Found no paste in \(text.debugDescription)")
                continue
            }
            // The passage as the person made it, kept here apart from the code.
            var low = (before as NSString).length
            var high = low + (pasted as NSString).length
            var lastEdit: Int?
            var lost = false
            for _ in 0..<(1 + pick(8)) {
                let box = text as NSString
                var change: (location: Int, length: Int, typed: String)?
                switch pick(5) {
                case 0:
                    // Retypes or deletes words inside.
                    let starts = wordStarts(box, in: low...max(low, high - 1)).filter { $0 < high }
                    // Text put in place of spaces alone, ending in the
                    // same space, reads as typed before them.
                    guard let first = starts.randomElement(using: &generator),
                          !box.substring(with: NSRange(location: first, length: 1)).allSatisfy(\.isWhitespace) else { break }
                    let last = min(high, first + 1 + pick(high - first))
                    let words = pick(3) == 0 ? "" : sentence(typed, 1 + pick(3)) + " "
                    change = (first, last - first, words)
                    high += (words as NSString).length - (last - first)
                    lastEdit = first + (words as NSString).length
                case 1:
                    // Backspaces from the passage's end and types on.
                    let count = min(high - low, 1 + pick(10))
                    if count == 0, lastEdit != high { break }
                    for _ in 0..<count {
                        text = (text as NSString).replacingCharacters(in: NSRange(location: high - 1, length: 1), with: "")
                        high -= 1
                        if !place.update(to: text, caret: high) { lost = true }
                    }
                    // Glued to what is left, so the first typed sentence
                    // continues the one being fixed; later ones start with
                    // a capital after a space, or on a new line.
                    let first = pick(2) == 0 ? "" : sentence(typed, 1 + pick(2))
                    let more = first.isEmpty ? 0 : pick(3)
                    let rest = (0..<more).map { _ in
                        (pick(3) == 0 ? "\n" : " ") + sentence(typed, 1 + pick(2)).capitalized
                    }.joined()
                    change = (high, 0, first + rest)
                    high += (first as NSString).length
                    lastEdit = rest.isEmpty ? high : nil
                    if first.isEmpty { change = nil }
                case 2:
                    // Types a new sentence at a word's start outside the passage.
                    let places = wordStarts(box, in: 0...box.length).filter {
                        $0 < low || $0 > high || ($0 == low && lastEdit != low) || ($0 == high && lastEdit != high)
                    }
                    guard let at = places.randomElement(using: &generator) else { break }
                    let words = sentence(reply, 1 + pick(4)) + " "
                    change = (at, 0, words)
                    lastEdit = nil
                    if at <= low {
                        low += (words as NSString).length
                        high += (words as NSString).length
                    }
                case 3:
                    // Deletes text around the passage.
                    // From a word's start, so the deletion cannot slide into it.
                    let starts = wordStarts(box, in: 0...box.length)
                    if pick(2) == 0, let start = starts.filter({ $0 < low }).randomElement(using: &generator) {
                        let ends = starts.filter { $0 > start && $0 < low } + [low]
                        let end = ends[pick(ends.count)]
                        change = (start, end - start, "")
                        low -= end - start
                        high -= end - start
                        lastEdit = nil
                    } else if let start = starts.filter({ $0 > high && $0 < box.length }).randomElement(using: &generator) {
                        change = (start, 1 + pick(box.length - start), "")
                        lastEdit = nil
                    }
                default:
                    // Deletes across one of the passage's ends, from one word's
                    // start to another's, or to the box's end.
                    let starts = wordStarts(box, in: 0...box.length) + [box.length]
                    let ahead = starts.filter { $0 < low }, inPassage = starts.filter { $0 > low && $0 < high }
                    let after = starts.filter { $0 > high }
                    if high == low { break }
                    if pick(2) == 0, let start = ahead.randomElement(using: &generator),
                       let end = (inPassage + [high]).randomElement(using: &generator) {
                        change = (start, end - start, "")
                        high -= end - start
                        low = start
                        lastEdit = start
                    } else if let start = ([low] + inPassage).randomElement(using: &generator),
                              let end = after.randomElement(using: &generator) {
                        change = (start, end - start, "")
                        high = start
                        lastEdit = start
                    }
                }
                if let change {
                    text = (text as NSString).replacingCharacters(
                        in: NSRange(location: change.location, length: change.length), with: change.typed
                    )
                    let caret = change.location + (change.typed as NSString).length
                    if !place.update(to: text, caret: caret) { lost = true }
                }
                if lost { break }
            }
            if lost {
                lostCases += 1
                continue
            }
            let truth = (text as NSString).substring(with: NSRange(location: low, length: high - low))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let kept = place.passage
            let foreign = Set(CorrectionText.words(kept)).intersection((outside + reply).map { $0.lowercased() })
            XCTAssertEqual(foreign, [], "Kept \(kept.debugDescription) from \(text.debugDescription)")
            XCTAssertEqual(kept, truth, "In \(text.debugDescription)")
        }
        XCTAssertEqual(lostCases, 0, "No change in these cases both crosses an end and adds text")
    }
}

final class RetypeSessionTests: XCTestCase {
    private func session(_ box: String, pasted: String) throws -> RetypeSession {
        let place = try XCTUnwrap(PastedPlace.locate(pasted, in: box, caret: (box as NSString).length))
        return RetypeSession(recordingID: UUID(), place: place)
    }

    func testAChatBoxSentAndUsedAgainKeepsTheMessageBeforeSending() throws {
        var session = try session("see you thursday", pasted: "see you thursday")
        session.read("see you friday")
        session.read("")
        session.read("one more thing")
        XCTAssertTrue(session.isOver)
        XCTAssertEqual(session.kept, "see you friday")
    }

    /// Review finding: Option-Delete twice on "ok thanks" was taken for
    /// sending it, and "ok" was saved.
    func testDeletingWordByWordToSayItAgainGoesOn() throws {
        var session = try session("ok thanks", pasted: "ok thanks")
        session.read("ok ")
        session.read("")
        XCTAssertFalse(session.isOver)
        XCTAssertNil(session.kept, "An empty box keeps nothing")
        session.read("Sounds good.")
        XCTAssertEqual(session.kept, "Sounds good.")
    }

    /// Review finding: deleting letter by letter and leaving saved "o".
    func testABoxLeftEmptyKeepsNothing() throws {
        var session = try session("ok thanks", pasted: "ok thanks")
        for count in stride(from: 8, through: 0, by: -1) {
            session.read(String("ok thanks".prefix(count)))
        }
        XCTAssertFalse(session.isOver)
        XCTAssertNil(session.kept)
    }

    /// Review finding: a lost place or an unread change saved the pasted text
    /// as the person's version.
    func testALostPlaceKeepsNothing() throws {
        var session = try session("Dear Sam,\nLunch is at noon. ", pasted: "Lunch is at noon. ")
        session.read("Dear Sam,\nLunch is at one. ")
        session.read("Hi Robin, lunch is at one. ")
        XCTAssertTrue(session.isOver)
        XCTAssertNil(session.kept)
    }

    func testAnUnreadChangeKeepsNothingUntilTheNextReading() throws {
        var session = try session("Dear Sam,\nLunch is at noon. ", pasted: "Lunch is at noon. ")
        session.read(nil)
        XCTAssertFalse(session.isOver, "A missed reading is made good by the next change")
        XCTAssertNil(session.kept)
        session.read("Dear Sam,\nLunch is at two. ")
        XCTAssertEqual(session.kept, "Lunch is at two.")
    }

    /// Review finding: backspacing the last letters of a one-word reply and
    /// then sending it was taken for clearing it, so the next message was kept.
    func testAOneWordReplyFixedAndSentIsKept() throws {
        var session = try session("Thanks. ", pasted: "Thanks. ")
        session.read("Thanks.")
        session.read("Thanks")
        session.read("")
        XCTAssertTrue(session.isOver)
        session.read("Next message about the agenda")
        XCTAssertEqual(session.kept, "Thanks")
    }

    /// Review finding: text an app put in place of the message, as an
    /// address bar does when it fills in a page, was kept as the person's.
    func testAnAppReplacingTheMessageEndsTheWatchWithTheMessageBefore() throws {
        var session = try session("see you thursday", pasted: "see you thursday")
        session.read("see you friday")
        session.read("https://example.com/calendar/friday")
        XCTAssertTrue(session.isOver)
        XCTAssertEqual(session.kept, "see you friday")
    }

    func testSelectingTheMessageAndTypingOverItIsFollowed() throws {
        var session = try session("ok thanks", pasted: "ok thanks")
        var typed = ""
        for letter in "Sounds good." {
            typed.append(letter)
            session.read(typed)
        }
        XCTAssertFalse(session.isOver)
        XCTAssertEqual(session.kept, "Sounds good.")
    }

    /// Review finding: after a missed reading, a message changed and then
    /// sent or replaced was saved as the pasted text, as if unchanged.
    func testAChangeMissedBeforeSendingKeepsNothing() throws {
        var sent = try session("see you thursday", pasted: "see you thursday")
        sent.read(nil)
        sent.read("")
        XCTAssertTrue(sent.isOver)
        XCTAssertNil(sent.kept)

        var unannounced = try session("see you thursday", pasted: "see you thursday")
        unannounced.read("Lunch on Friday works for me", announced: false)
        XCTAssertTrue(unannounced.isOver)
        XCTAssertNil(unannounced.kept)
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
            focus: .element(subrole: kAXSecureTextFieldSubrole), box: { read = true; return "hunter2" }, caret: { 7 }, pasted: "hunter2"
        )
        XCTAssertEqual(found, .password)
        XCTAssertFalse(read)
    }

    /// Review finding: a browser that had not yet described its page, or a
    /// box not yet readable, ended the watch at its first look.
    func testABoxNotYetReadableIsLookedForAgain() {
        XCTAssertEqual(RetypeWatch.decide(focus: .element(subrole: nil), box: { "" }, caret: { 0 }, pasted: "Lunch at noon"), .notYet)
        XCTAssertEqual(RetypeWatch.decide(focus: .element(subrole: nil), box: { nil }, caret: { nil }, pasted: "Lunch at noon"), .notYet)
    }

    /// Review finding: a field that did not answer whether it is a password
    /// field was read as an ordinary one.
    func testAFieldThatDoesNotSayWhatItIsIsNotRead() {
        for focus in [PasswordField.Focus.noAnswer, .nothing] {
            var read = false
            let found = RetypeWatch.decide(focus: focus, box: { read = true; return "hunter2" }, caret: { 7 }, pasted: "hunter2")
            XCTAssertEqual(found, .notYet)
            XCTAssertFalse(read)
        }
    }

    func testTheSwitchIsOffUntilTurnedOn() {
        UserDefaults.standard.removeObject(forKey: "keepsRetypedText")
        XCTAssertFalse(AppPreferences.shared.keepsRetypedText)
    }

    @MainActor
    func testTheWatchLastsAsLongAsTheSwitchSays() {
        let minutes = Int(RetypeWatch().limit / 60)
        XCTAssertTrue(RetypeWatch.settingHint.contains("up to \(minutes) minutes"), RetypeWatch.settingHint)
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

/// Stands in for the watch at the capsule, recording what the capsule asks.
@MainActor
private final class WatchCalls: PasteWatching {
    var begun: [(id: UUID, pasted: String, pid: pid_t, save: RetypeWatch.Save)] = []
    var finished = 0

    func begin(recordingID: UUID, pasted: String, pid: pid_t, save: @escaping RetypeWatch.Save) {
        begun.append((recordingID, pasted, pid, save))
    }

    func finish() { finished += 1 }
}

private final class SaysEngine: TranscriptionEngine {
    let isModelLoaded = true
    let engineName = "Says fixture"
    let words: String
    init(_ words: String) { self.words = words }
    func initialize() async throws {}
    func getSupportedLanguages() -> [String] { ["en"] }
    func cancelTranscription() {}
    func transcribeAudio(url: URL, settings: OpenSuperWhisper.Settings) async throws -> String { words }
}

/// Review finding: no test failed if the capsule stopped starting or ending
/// the watch, and the last reading held up the next dictation's start.
@MainActor
final class RetypeWatchWiringTests: XCTestCase {
    private var scratch: URL!

    override func setUp() async throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-retype-wiring-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    func testAPastedDictationIsWatchedAndItsKeptTextSavedWithItsRow() async throws {
        let store = try BesideQueueFixtures.store(recordingsDirectory: scratch)
        let calls = WatchCalls()
        let gate = LatestDictationGate()
        let capsule = IndicatorViewModel(
            pasteTarget: PasteTarget(pid: 4242, bundleID: "com.apple.TextEdit", appName: "TextEdit"),
            latestDictationGate: gate,
            transcriptionService: TranscriptionService(engine: SaysEngine("Lunch is at noon.")),
            recordingStore: store,
            cleanupPipeline: BesideQueueFixtures.localPipeline(),
            delivery: { _ in .pasteSent },
            passwordFieldHasFocus: { _ in false },
            pasteWatch: calls
        )
        defer { capsule.cleanup() }
        let audio = scratch.appendingPathComponent("dictation.wav")
        try writeSilentWAV(to: audio, seconds: 1)
        await capsule.finishDictation(audioAt: audio, generation: gate.begin(), recordingStartedAt: Date())

        let call = try XCTUnwrap(calls.begun.first, "The paste is watched")
        let source = try await store.dictationSource(for: call.id)
        XCTAssertEqual(call.pasted, try XCTUnwrap(source).insertedText, "The watch looks for exactly what was pasted")
        XCTAssertEqual(call.pid, 4242)
        await call.save("Lunch is at one.", call.id)
        let saved = try await store.dictationSource(for: call.id)
        XCTAssertEqual(saved?.keptText, "Lunch is at one.")
        if let row = try await store.fetchRecordings(limit: 1, offset: 0).first {
            try? FileManager.default.removeItem(at: row.url)
        }
    }

    /// Intent: a fix learned from kept text is made "by plain replacement to
    /// the final text after cleanup", with the one switch on; with it off
    /// nothing is made or learned. Deleting the dictation that taught a fix
    /// empties its example words and keeps the fix.
    func testAFixLearnedFromKeptTextIsMadeInTheNextDictationOnlyWithTheSwitchOn() async throws {
        let store = try BesideQueueFixtures.store(recordingsDirectory: scratch)
        var on = true
        let fixes = LearnedFixes(
            fileURL: scratch.appendingPathComponent("learned-fixes.json"),
            history: { await store.keptDictations(limit: LearnedFixes.dictationLimit) }, isOn: { on }
        )
        let calls = WatchCalls()
        let gate = LatestDictationGate()
        func dictate(_ words: String) async throws -> (id: UUID, save: RetypeWatch.Save, source: DictationSource) {
            let capsule = IndicatorViewModel(
                pasteTarget: PasteTarget(pid: 4242, bundleID: "com.apple.TextEdit", appName: "TextEdit"),
                latestDictationGate: gate,
                transcriptionService: TranscriptionService(engine: SaysEngine(words)),
                recordingStore: store,
                cleanupPipeline: BesideQueueFixtures.localPipeline(),
                delivery: { _ in .pasteSent },
                passwordFieldHasFocus: { _ in false },
                pasteWatch: calls,
                learnedFixes: fixes
            )
            defer { capsule.cleanup() }
            let audio = scratch.appendingPathComponent("dictation-\(UUID()).wav")
            try writeSilentWAV(to: audio, seconds: 1)
            await capsule.finishDictation(audioAt: audio, generation: gate.begin(), recordingStartedAt: Date())
            let call = try XCTUnwrap(calls.begun.last)
            let source = try await store.dictationSource(for: call.id)
            return (call.id, call.save, try XCTUnwrap(source))
        }

        let first = try await dictate("Prya will call you about the lease.")
        await first.save("Priya will call you about the lease.", first.id)
        XCTAssertEqual(fixes.state.fixes.map(\.summary), ["“Prya” becomes “Priya”"], "A name fixed once is learned")

        let second = try await dictate("Prya signed it.")
        XCTAssertEqual(second.source.insertedText?.trimmingCharacters(in: .whitespaces), "Priya signed it.", "The fix is made before the paste")
        XCTAssertEqual(second.source.emittedText, "Priya signed it.")
        XCTAssertEqual(second.source.textBeforeLearnedFixes, "Prya signed it.", "History keeps what it would have pasted")

        on = false
        let third = try await dictate("Prya signed it.")
        XCTAssertEqual(third.source.insertedText?.trimmingCharacters(in: .whitespaces), "Prya signed it.", "Off makes no fix")
        XCTAssertNil(third.source.textBeforeLearnedFixes)
        let fourth = try await dictate("Sammi will bring the keys.")
        await fourth.save("Sammy will bring the keys.", fourth.id)
        XCTAssertEqual(fixes.state.fixes.map(\.summary), ["“Prya” becomes “Priya”"], "Off learns nothing")

        store.forgetLearnedExamples = { fixes.forgetExamples(from: $0) }
        let found = try await store.recording(first.id)
        let taught = try XCTUnwrap(found)
        try await store.deleteRecordingSync(taught)
        XCTAssertEqual(fixes.state.fixes.map(\.summary), ["“Prya” becomes “Priya”"], "The fix stays")
        XCTAssertEqual(fixes.state.fixes.map(\.before), [""], "Its example words go with the dictation")
    }

    func testADictationHistoryRefusesIsNotWatched() async throws {
        let database = try DatabaseQueue()
        let store = try RecordingStore(
            database: database, recordingsDirectory: scratch,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }, speechDetector: FixedSpeechDetector(),
            pasteboard: NSPasteboard(name: NSPasteboard.Name("workflow-retype-refused-\(UUID())"))
        )
        // As a full disk refuses it.
        try await database.write {
            try $0.execute(sql: """
                CREATE TRIGGER refuse_insert BEFORE INSERT ON \(Recording.databaseTableName)
                BEGIN SELECT RAISE(ABORT, 'database or disk is full'); END
                """)
        }
        let calls = WatchCalls()
        let gate = LatestDictationGate()
        let capsule = IndicatorViewModel(
            pasteTarget: PasteTarget(pid: 4242, bundleID: "com.apple.TextEdit", appName: "TextEdit"),
            latestDictationGate: gate,
            transcriptionService: TranscriptionService(engine: SaysEngine("Lunch is at noon.")),
            recordingStore: store,
            cleanupPipeline: BesideQueueFixtures.localPipeline(),
            delivery: { _ in .pasteSent },
            passwordFieldHasFocus: { _ in false },
            pasteWatch: calls
        )
        defer { capsule.cleanup() }
        let audio = scratch.appendingPathComponent("dictation.wav")
        try writeSilentWAV(to: audio, seconds: 1)
        await capsule.finishDictation(audioAt: audio, generation: gate.begin(), recordingStartedAt: Date())

        XCTAssertNotNil(store.saveFailure, "History refused the dictation")
        XCTAssertTrue(calls.begun.isEmpty, "With no row to keep it in, the box is not watched")
    }

    func testTheNextDictationEndsTheWatchOnlyOnceItsRecordingStarts() async throws {
        let microphones = MicrophoneService.shared
        let savedMicrophone = microphones.currentMicrophone
        microphones.currentMicrophone = MainWindowFixtures.microphone
        defer { microphones.currentMicrophone = savedMicrophone }

        let refused = WatchCalls()
        let inPasswordField = IndicatorViewModel(passwordFieldHasFocus: { _ in true }, pasteWatch: refused)
        defer { inPasswordField.cleanup() }
        inPasswordField.startRecording()
        XCTAssertEqual(refused.finished, 0, "A dictation that never starts leaves the watch going")

        let calls = WatchCalls()
        let capsule = IndicatorViewModel(passwordFieldHasFocus: { _ in false }, pasteWatch: calls)
        defer { capsule.cleanup() }
        let recorder = AudioRecorder(hardware: ScriptedRecordingHardware(), temporaryDirectory: scratch, stopTail: 0.05)
        capsule.recorder = recorder
        capsule.startRecording()
        XCTAssertEqual(capsule.state, .recording)
        XCTAssertEqual(calls.finished, 1, "Starting the next dictation ends the watch")
        capsule.cancelRecording()
    }
}

/// Opens TextEdit and pastes into it, so it runs only in Build Check, where
/// this test app is allowed under Accessibility.
@MainActor
final class RetypeWatchTextEditTests: XCTestCase {
    private var textEdit: NSRunningApplication?
    /// Pasted as WorkFlow pastes a sentence: with a space after it.
    private let pasted = "Meeting about the Maple project moved to Thursday at three. "
    private let firstLine = "Notes for the week.\n"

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
        guard let textEdit else { return }
        // The next test's launch fails while this TextEdit is still quitting.
        let quit = XCTKVOExpectation(keyPath: "isTerminated", object: textEdit, expectedValue: true)
        textEdit.forceTerminate()
        await fulfillment(of: [quit], timeout: 10)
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

    private func type(_ text: String) async throws {
        XCTAssertEqual(AXUIElementSetAttributeValue(try box, kAXSelectedTextAttribute as CFString, text as CFString), .success)
        try await Task.sleep(for: .milliseconds(300))
    }

    /// Types `typed` one character at a time where the caret is, as keys do.
    private func typeLetters(_ typed: String) async throws {
        for character in typed {
            XCTAssertEqual(AXUIElementSetAttributeValue(try box, kAXSelectedTextAttribute as CFString, String(character) as CFString), .success)
            try await Task.sleep(for: .milliseconds(100))
        }
        try await Task.sleep(for: .milliseconds(300))
    }

    /// Pastes between two lines as WorkFlow does and starts watching.
    private func pasteAndWatch(_ pasted: String? = nil, limit: TimeInterval) async throws -> (RetypeWatch, () -> [String]) {
        let pasted = pasted ?? self.pasted
        let pid = try XCTUnwrap(textEdit).processIdentifier
        try select((firstLine as NSString).length, 0)
        XCTAssertTrue(ClipboardUtil.insertText(pasted, targetPID: pid))
        let watch = RetypeWatch(limit: limit)
        let kept = Kept()
        watch.begin(recordingID: UUID(), pasted: pasted, pid: pid) { text, _ in await kept.add(text) }
        try await Task.sleep(for: .seconds(2))
        return (watch, { kept.all })
    }

    /// Deletes "three. " from the end, as Backspace does, and types on: the
    /// row keeps the new end and no other line.
    func testTheRetypedEndIsKeptWhenTheNextDictationStarts() async throws {
        let (watch, kept) = try await pasteAndWatch(limit: 600)
        let end = (firstLine + pasted as NSString).length
        try select(end - ("three. " as NSString).length, ("three. " as NSString).length)
        try await type("")
        try await type("four.")
        watch.finish()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(kept(), ["Meeting about the Maple project moved to Thursday at four."])
    }

    /// Review finding: no test read the box as it changed or ended the watch
    /// when another app came forward. The second edit moves the passage, so
    /// only readings taken after each change find it again.
    func testEachChangeIsReadAndAnotherAppInFrontEndsTheWatch() async throws {
        let (watch, kept) = try await pasteAndWatch(limit: 600)
        let start = (firstLine as NSString).length + ("Meeting about the Maple project moved to " as NSString).length
        try select(start, ("Thursday" as NSString).length)
        try await type("Friday")
        try select(("Notes for the " as NSString).length, ("week" as NSString).length)
        try await type("month")
        let finder = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first)
        XCTAssertTrue(finder.activate())
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(kept(), ["Meeting about the Maple project moved to Friday at three."])
        withExtendedLifetime(watch) {}
    }

    func testNothingTypedAfterTheLimitIsKept() async throws {
        let (watch, kept) = try await pasteAndWatch(limit: 1)
        try await Task.sleep(for: .seconds(1))
        let start = (firstLine as NSString).length + ("Meeting about the Maple project moved to " as NSString).length
        try select(start, ("Thursday" as NSString).length)
        try await type("Friday")
        watch.finish()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(kept(), ["Meeting about the Maple project moved to Thursday at three."])
    }

    /// A short message counts, because it is found by its place in the box.
    func testAShortMessageTypedOverLetterByLetterIsKept() async throws {
        let (watch, kept) = try await pasteAndWatch("ok thanks ", limit: 600)
        try select((firstLine as NSString).length, ("ok thanks" as NSString).length)
        try await typeLetters("Sounds good.")
        watch.finish()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(kept(), ["Sounds good."])
    }

    /// Only the pasted passage is kept, never other text from the box.
    func testOnlyThePassageIsKeptWhateverIsTypedAroundIt() async throws {
        let (watch, kept) = try await pasteAndWatch(limit: 600)
        try select(("Notes for the " as NSString).length, ("week" as NSString).length)
        try await type("month")
        try select(("Notes for the month.\n" as NSString).length, 0)
        try await typeLetters("Hi Sam, ")
        let start = ("Notes for the month.\nHi Sam, Meeting about the Maple project moved to " as NSString).length
        try select(start, ("Thursday" as NSString).length)
        try await type("Friday")
        let text = "Notes for the month.\nHi Sam, Meeting about the Maple project moved to Friday at three. \nRemember the receipts."
        try select((text as NSString).length, 0)
        try await typeLetters(" Bring snacks.")
        watch.finish()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(kept(), ["Meeting about the Maple project moved to Friday at three."])
    }

    /// Review finding: only the first sentence typed on from a changed end
    /// joins the passage.
    func testTypingOnInTextEditKeepsOnlyTheFirstSentence() async throws {
        let (watch, kept) = try await pasteAndWatch(limit: 600)
        let end = (firstLine + pasted as NSString).length
        try select(end - ("three. " as NSString).length, ("three. " as NSString).length)
        try await type("")
        try await typeLetters("four. Then lunch at noon.")
        watch.finish()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(kept(), ["Meeting about the Maple project moved to Thursday at four."])
    }

    /// Review finding: text an app puts in place of the message ends the
    /// watch with the message as it was before. The watch ends by itself.
    func testTextPutInPlaceOfThePassageEndsTheWatchWithThePassageBefore() async throws {
        let (watch, kept) = try await pasteAndWatch(limit: 600)
        let start = (firstLine as NSString).length + ("Meeting about the Maple project moved to " as NSString).length
        try select(start, ("Thursday" as NSString).length)
        try await type("Friday")
        try select((firstLine as NSString).length, ("Meeting about the Maple project moved to Friday at three." as NSString).length)
        try await type("https://example.com/calendar/friday")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(kept(), ["Meeting about the Maple project moved to Friday at three."])
        withExtendedLifetime(watch) {}
    }

    /// Review finding: a chat box empties when its message is sent, and the
    /// next message typed there is not the dictation.
    func testABoxEmptiedAtOnceKeepsTheMessageBeforeIt() async throws {
        let (watch, kept) = try await pasteAndWatch(limit: 600)
        let start = (firstLine as NSString).length + ("Meeting about the Maple project moved to " as NSString).length
        try select(start, ("Thursday" as NSString).length)
        try await type("Friday")
        let text = firstLine + "Meeting about the Maple project moved to Friday at three. \nRemember the receipts."
        try select(0, (text as NSString).length)
        try await type("")
        try await typeLetters("One more thing.")
        XCTAssertEqual(kept(), ["Meeting about the Maple project moved to Friday at three."])
        withExtendedLifetime(watch) {}
    }

    /// A password field is never read. The dialog's hidden answer is a real
    /// secure text field in another app.
    func testADialogsHiddenAnswerIsNeverRead() async throws {
        let dialog = Process()
        dialog.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        dialog.arguments = ["-e", "display dialog \"Made-up password\" default answer \"\" with hidden answer giving up after 30"]
        try dialog.run()
        defer { dialog.terminate() }
        try await Task.sleep(for: .seconds(3))
        let (focus, element) = PasswordField.focused(in: dialog.processIdentifier)
        guard case .element(let subrole) = focus else { return XCTFail("The dialog's field did not answer: \(focus)") }
        XCTAssertEqual(subrole, kAXSecureTextFieldSubrole)
        XCTAssertNotNil(element)
        var read = false
        let found = RetypeWatch.decide(focus: focus, box: { read = true; return "hunter two" }, caret: { nil }, pasted: "hunter two")
        XCTAssertEqual(found, .password)
        XCTAssertFalse(read)
    }

    /// Review finding: a field that does not say whether it is a password
    /// field is not read, and is looked at again once it answers.
    func testAFrozenAppIsNotReadAndIsLookedAtAgain() async throws {
        let pid = try XCTUnwrap(textEdit).processIdentifier
        try select((firstLine as NSString).length, 0)
        XCTAssertTrue(ClipboardUtil.insertText(pasted, targetPID: pid))
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(kill(pid, SIGSTOP), 0)
        defer { kill(pid, SIGCONT) }
        let (focus, _) = PasswordField.focused(in: pid)
        guard case .noAnswer = focus else { return XCTFail("A stopped app answered: \(focus)") }
        var read = false
        let found = RetypeWatch.decide(focus: focus, box: { read = true; return self.pasted }, caret: { nil }, pasted: pasted)
        XCTAssertEqual(found, .notYet)
        XCTAssertFalse(read)
        let watch = RetypeWatch(limit: 600)
        let kept = Kept()
        watch.begin(recordingID: UUID(), pasted: pasted, pid: pid) { text, _ in await kept.add(text) }
        // begin's wake and its first look, 250 ms later, each wait 250 ms
        // for the stopped app, so it answers only from the second look on.
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(kill(pid, SIGCONT), 0)
        try await Task.sleep(for: .seconds(2))
        let start = (firstLine as NSString).length + ("Meeting about the Maple project moved to " as NSString).length
        try select(start, ("Thursday" as NSString).length)
        try await type("Friday")
        watch.finish()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(kept.all, ["Meeting about the Maple project moved to Friday at three."])
    }

    func testWithTheSwitchOffNothingIsKept() async throws {
        AppPreferences.shared.keepsRetypedText = false
        let (watch, kept) = try await pasteAndWatch(limit: 600)
        let start = (firstLine as NSString).length + ("Meeting about the Maple project moved to " as NSString).length
        try select(start, ("Thursday" as NSString).length)
        try await type("Friday")
        watch.finish()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(kept(), [])
    }
}

@MainActor
private final class Kept {
    private(set) var all: [String] = []
    func add(_ text: String) { all.append(text) }
}
