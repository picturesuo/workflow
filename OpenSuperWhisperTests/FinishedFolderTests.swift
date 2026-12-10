import GRDB
import XCTest
@testable import OpenSuperWhisper

// The Finished folder (plan part "Learn from a finished folder"): a watched
// folder whose new or changed files are matched on this Mac against all of
// History with a badge, one Learn for every pending file with the newest
// file winning each dictation, Learn asking first or running on its own, and
// words over-represented in a filter's matched dictations offered as Auto
// words for approval.

/// Dictations as WorkFlow emitted them, and finished copies of each.
private enum Finished {
    static let notebookID = UUID()
    static let titrationID = UUID()
    static let labFilterID = UUID()

    static let notebookEmitted = "I tried a new note book for my classes, and it made planning the week much easier than before."
    /// An older finished copy: a semicolon instead of the comma.
    static let notebookOlder = "I tried a new note book for my classes; and it made planning the week much easier than before."
    /// A newer finished copy of the same dictation: the spelling fixed instead.
    static let notebookNewer = "I tried a new notebook for my classes, and it made planning the week much easier than before."

    static let titrationEmitted = "Basically the titration took about twenty minutes, and the solution turned pink right at the end point."
    static let titrationFinished = "The titration took about twenty minutes, and the solution turned pink right at the end point."

    static let labFilter = CustomCleanupFilter(
        id: labFilterID, name: "Lab report", baseMode: .writing,
        instructions: "Write in the past tense, like a lab notebook."
    )

    static func candidate(_ id: UUID, _ emitted: String, provenance: CorrectionProvenance, at seconds: TimeInterval) -> CorrectionCandidate {
        CorrectionCandidate(
            id: id, timestamp: Date(timeIntervalSince1970: seconds), emitted: emitted,
            cleanupInput: emitted, recognizer: emitted, provenance: provenance
        )
    }

    static var history: [CorrectionCandidate] {
        [
            candidate(notebookID, notebookEmitted, provenance: .mode(.everyday), at: 1_000),
            candidate(titrationID, titrationEmitted, provenance: .filter(labFilterID), at: 2_000),
        ]
    }
}

/// A scripted classifier that records each request and names a preference
/// kind for each edit line it recognizes.
private final class RecordingLearningChat: CleanupChatCompleting {
    let providerID: CleanupProviderID = .ollama
    private(set) var requests: [ProviderChatRequest] = []
    var failure: Error?
    /// Answers this many requests, then fails every later one with `failure`.
    var failAfter: Int?
    /// Keeps each request waiting until its task is cancelled.
    var holds = false
    /// False answers every request with no preference, so an edit is known
    /// afterwards only because it was marked reviewed.
    var classifies = true

    func complete(_ request: ProviderChatRequest) async throws -> CleanupProviderResult {
        requests.append(request)
        if let failure, requests.count > (failAfter ?? 0) { throw failure }
        while holds { try await Task.sleep(nanoseconds: 10_000_000) }
        let message = request.messages.last?.content ?? ""
        let line = try! NSRegularExpression(pattern: #"^(\d+) \[(\w+)\] ….*«(.*)» → «(.*)»"#, options: [.anchorsMatchLines])
        var preferences: [String] = []
        for match in line.matches(in: message, range: NSRange(message.startIndex..., in: message)) where classifies {
            let value = { (i: Int) in String(message[Range(match.range(at: i), in: message)!]) }
            let number = value(1)
            if value(4).contains(";") {
                preferences.append(#"{"kind": "semicolon_join", "edits": [\#(number)]}"#)
            } else if value(3).lowercased() == "note book" {
                preferences.append(#"{"kind": "spelling", "edits": [\#(number)], "from": "note book", "to": "notebook"}"#)
            } else if value(3).lowercased().hasPrefix("basically") {
                preferences.append(#"{"kind": "remove_filler", "edits": [\#(number)], "word": "basically"}"#)
            }
        }
        return CleanupProviderResult(
            text: #"{"preferences": [\#(preferences.joined(separator: ", "))]}"#,
            inputTokens: 40, outputTokens: 20, modelID: "scripted"
        )
    }

    var sentText: String { requests.map { $0.messages.map(\.content).joined(separator: "\n") }.joined(separator: "\n") }

    /// Every edit line sent, without its per-request number.
    var sentEdits: [String] {
        let line = try! NSRegularExpression(pattern: #"^\d+ (\[\w+\] ….*«.*» → «.*».*)$"#, options: [.anchorsMatchLines])
        return requests.flatMap { request -> [String] in
            let message = request.messages.last?.content ?? ""
            return line.matches(in: message, range: NSRange(message.startIndex..., in: message)).map {
                String(message[Range($0.range(at: 1), in: message)!])
            }
        }
    }
}

private func makeFolder(_ name: String = #function) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("FinishedFolderTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func write(_ text: String, to folder: URL, _ name: String, modified: Date? = nil) throws {
    let url = folder.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: url, atomically: true, encoding: .utf8)
    if let modified {
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }
}

final class FinishedFolderMatchTests: XCTestCase {
    func testNewestFileWinsWhenTwoFilesFinishTheSameDictation() {
        let older = FinishedFile(url: URL(fileURLWithPath: "/f/older.txt"), relativePath: "older.txt",
                                 modified: Date(timeIntervalSince1970: 10_000), size: 1)
        let newer = FinishedFile(url: URL(fileURLWithPath: "/f/newer.txt"), relativePath: "newer.txt",
                                 modified: Date(timeIntervalSince1970: 20_000), size: 1)
        let match = FinishedFolderMatch.match(
            [FinishedDocument(file: older, text: Finished.notebookOlder), FinishedDocument(file: newer, text: Finished.notebookNewer)],
            candidates: Finished.history
        )
        XCTAssertEqual(match.owners[Finished.notebookID], "newer.txt")
        XCTAssertEqual(match.files["newer.txt"]?.dictations, 1)
        XCTAssertEqual(match.files["older.txt"]?.dictations, 0)
        XCTAssertEqual(match.files["older.txt"]?.supersededDictations, 1)

        let plan = CorrectionLearningPlan.make(
            alignment: match.alignment, candidates: Finished.history, filters: [Finished.labFilter],
            fallbackMode: .everyday, knownEvidence: [:]
        )
        XCTAssertEqual(plan.batch.map(\.final), ["notebook"], "Only the newer copy's edit is learned")
    }

    func testEditsFromSeveralFilesKeepOneOrderAndTeachTheirOwnTargets() {
        // Both files' only edit removes the opening "Basically", so each sits
        // at the very start of its own file.
        let budgetID = UUID()
        let budgetEmitted = "Basically the field trip budget covers the bus and lunch, and parents only pay for the museum tickets."
        let budgetFinished = "The field trip budget covers the bus and lunch, and parents only pay for the museum tickets."
        let candidates = Finished.history + [Finished.candidate(budgetID, budgetEmitted, provenance: .mode(.everyday), at: 3_000)]
        let a = FinishedFile(url: URL(fileURLWithPath: "/f/a.txt"), relativePath: "a.txt", modified: Date(timeIntervalSince1970: 30_000), size: 1)
        let b = FinishedFile(url: URL(fileURLWithPath: "/f/b.txt"), relativePath: "b.txt", modified: Date(timeIntervalSince1970: 20_000), size: 1)
        let match = FinishedFolderMatch.match(
            [FinishedDocument(file: a, text: budgetFinished), FinishedDocument(file: b, text: Finished.titrationFinished)],
            candidates: candidates
        )
        XCTAssertEqual(match.matchedDictations, 2)
        let edits = match.alignment.edits
        XCTAssertEqual(edits.map(\.candidateID), [budgetID, Finished.titrationID], "The newer file's edits come first")
        // The older file is joined after the newer one and a separator.
        XCTAssertLessThan(edits[0].documentPosition, budgetFinished.count + 1)
        XCTAssertGreaterThanOrEqual(edits[1].documentPosition, budgetFinished.count + 1)
        let plan = CorrectionLearningPlan.make(
            alignment: match.alignment, candidates: candidates, filters: [Finished.labFilter],
            fallbackMode: .everyday, knownEvidence: [:]
        )
        XCTAssertEqual(plan.unreviewedEdits, 2, "Neither edit hides the other")
        XCTAssertEqual(Set(plan.dictations.compactMap(\.scope.target).map(\.storageKey)),
                       [LearningTarget.mode(.everyday).storageKey, LearningTarget.filter(Finished.labFilter).storageKey])
    }

    /// Regression: a file holding two dictations, the second without its
    /// opening "Basically", matches both, and each teaches its own mode or
    /// filter.
    func testAFileHoldingTwoDictationsMatchesBothWhenTheSecondLostItsOpeningWord() {
        let essay = FinishedFile(url: URL(fileURLWithPath: "/f/essay.txt"), relativePath: "essay.txt",
                                 modified: Date(timeIntervalSince1970: 10_000), size: 1)
        let match = FinishedFolderMatch.match(
            [FinishedDocument(file: essay, text: Finished.notebookNewer + "\n\n" + Finished.titrationFinished)],
            candidates: Finished.history
        )
        XCTAssertEqual(match.files["essay.txt"]?.dictations, 2)
        let plan = CorrectionLearningPlan.make(
            alignment: match.alignment, candidates: Finished.history, filters: [Finished.labFilter],
            fallbackMode: .everyday, knownEvidence: [:]
        )
        XCTAssertEqual(plan.unreviewedEdits, 2)
        XCTAssertEqual(plan.excludedEdits, 0)
        XCTAssertEqual(plan.ambiguousRegions, 0)
        XCTAssertEqual(Set(plan.dictations.compactMap(\.scope.target).map(\.storageKey)),
                       [LearningTarget.mode(.everyday).storageKey, LearningTarget.filter(Finished.labFilter).storageKey])
    }

    /// Watcher events for files a scan never reads, such as Finder's
    /// .DS_Store, do not start a check.
    func testOnlyChangesAScanCouldSeeStartACheck() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try write("Finished essay.", to: folder, "essay.txt")
        try write("x", to: folder, ".DS_Store")
        try write("x", to: folder, "photo.png")
        try write("x", to: folder, ".drafts/notes.txt")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Biology"), withIntermediateDirectories: true)
        let path = { (name: String) in folder.appendingPathComponent(name).path }

        XCTAssertTrue(FinishedFolderScanner.mayMatter(path("essay.txt"), below: folder))
        XCTAssertTrue(FinishedFolderScanner.mayMatter(path("Biology"), below: folder), "A folder may hold documents")
        XCTAssertTrue(FinishedFolderScanner.mayMatter(path("Gone"), below: folder), "A removed path may have been a folder of documents")
        XCTAssertFalse(FinishedFolderScanner.mayMatter(path(".DS_Store"), below: folder))
        XCTAssertFalse(FinishedFolderScanner.mayMatter(path("~$essay.docx"), below: folder))
        XCTAssertFalse(FinishedFolderScanner.mayMatter(path("photo.png"), below: folder))
        XCTAssertFalse(FinishedFolderScanner.mayMatter(path(".drafts/notes.txt"), below: folder))
    }

    func testScannerKeepsSupportedDocumentsAndSkipsHiddenLockAndDeepFiles() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try write("Finished essay.", to: folder, "essay.txt", modified: Date(timeIntervalSince1970: 3_000))
        try write("Notes in Markdown.", to: folder, "Biology/notes.md", modified: Date(timeIntervalSince1970: 4_000))
        try write("hidden", to: folder, ".draft.txt")
        try write("lock", to: folder, "~$essay.docx")
        try write("not a document", to: folder, "photo.png")
        try write("too deep", to: folder, "a/b/c/d/deep.txt")
        try write("", to: folder, "empty.txt")

        let files = try FinishedFolderScanner.scan(folder)
        XCTAssertEqual(files.map(\.relativePath), ["Biology/notes.md", "essay.txt"], "Newest first, hidden, lock, deep, empty and image files skipped")
    }
}

@MainActor
final class FinishedFolderSessionTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""
    private var folder: URL!
    private var chat: RecordingLearningChat!
    private var sessions: [FinishedFolderSession] = []

    override func setUp() async throws {
        suiteName = "FinishedFolderSessionTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        CustomCleanupFilterStore.save([Finished.labFilter], to: defaults)
        folder = try makeFolder()
        chat = RecordingLearningChat()
    }

    override func tearDown() async throws {
        for session in sessions { session.forgetFolder() }
        sessions = []
        try? FileManager.default.removeItem(at: folder)
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func session(history: [CorrectionCandidate] = Finished.history, quietPeriod: TimeInterval = 30) -> FinishedFolderSession {
        let chat = chat!
        let value = FinishedFolderSession(
            defaults: defaults,
            candidateProvider: { history },
            chatResolver: { chat },
            budgetProvider: { nil },
            quietPeriod: quietPeriod,
            settleDelay: 0.05,
            watcherLatency: 0.1
        )
        sessions.append(value)
        return value
    }

    private func wait(_ what: String, timeout: TimeInterval = 10, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting for \(what)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func settled(_ session: FinishedFolderSession) -> Bool {
        !session.isChecking && !session.isLearning && !session.pending.contains { $0.state == .reading }
    }

    func testNewFileIsMatchedOnThisMacWithABadgeAndNothingSent() async throws {
        let session = session()
        session.choose(folder)
        try await wait("the empty folder's first check") { settled(session) }
        XCTAssertEqual(session.badgeCount, 0)

        // Saved while WorkFlow runs: only the file system event finds it.
        try write(Finished.notebookNewer, to: folder, "Essay final.txt")
        try write("A grocery list that was never dictated: apples, bread, and oat milk for the week.", to: folder, "list.txt")
        // A Word document that is not a Word archive, as a half-copied file is.
        try write("PK? not really a document", to: folder, "report.docx")
        try await wait("the new files to be matched") { session.pending.count == 3 && settled(session) }

        let essay = try XCTUnwrap(session.pending.first { $0.file.name == "Essay final.txt" })
        XCTAssertEqual(essay.state, .matched(FinishedFolderMatch.FileResult(dictations: 1, supersededDictations: 0, edits: 1)))
        XCTAssertEqual(session.pending.first { $0.file.name == "list.txt" }?.state, .noMatch)
        XCTAssertEqual(session.pending.first { $0.file.name == "report.docx" }?.state, .unreadable("report.docx could not be read."))
        XCTAssertEqual(session.badgeCount, 1, "Only the file that matched a dictation is badged")
        XCTAssertTrue(chat.requests.isEmpty, "Checking sends nothing")
    }

    func testOneLearnTeachesEveryTargetFromAllPendingFilesWithTheNewestCopyWinning() async throws {
        try write(Finished.notebookOlder, to: folder, "draft.txt", modified: Date(timeIntervalSince1970: 1_700_000_000))
        try write(Finished.notebookNewer, to: folder, "final.txt", modified: Date(timeIntervalSince1970: 1_700_100_000))
        try write(Finished.titrationFinished, to: folder, "Lab/titration.txt", modified: Date(timeIntervalSince1970: 1_700_050_000))
        let session = session()
        session.choose(folder)
        try await wait("the folder's files to be matched") { session.pending.count == 3 && settled(session) }
        XCTAssertEqual(session.badgeCount, 2, "draft.txt's only dictation is taught by final.txt")
        XCTAssertTrue(chat.requests.isEmpty)

        session.learn()
        try await wait("Learn") { settled(session) && !session.isLearning }

        XCTAssertNil(session.errorMessage)
        XCTAssertEqual(chat.requests.count, 2, "One Learn sends one request for each mode or filter with new edits")
        XCTAssertTrue(chat.sentText.contains("«note book» → «notebook»"), chat.sentText)
        XCTAssertNil(chat.sentText.range(of: #"«[^»]*» → «[^»]*;[^»]*»"#, options: .regularExpression),
                     "The older copy's semicolon edit is never sent")
        XCTAssertTrue(chat.sentText.contains("Lab report"), "The titration dictation teaches the filter it was made with")
        XCTAssertEqual(LearnedPreferenceStore.preferences(for: .mode(.everyday), in: defaults).map(\.kind), [.spelling])
        XCTAssertEqual(LearnedPreferenceStore.preferences(for: .filter(Finished.labFilter), in: defaults).map(\.kind), [.removeFiller])
        XCTAssertTrue(session.pending.isEmpty, "Every pending file is handled by the one Learn")
        XCTAssertEqual(session.badgeCount, 0)
        XCTAssertEqual(session.summary, "Found 2 dictations in 3 files and sent 2 requests (Everyday, Lab report); learned 2 new preferences.")
    }

    /// A filter's page tags a learned rule with the files it was learned
    /// from, so each preference names only the file its own dictation was
    /// found in, without the folder path.
    func testEachLearnedPreferenceNamesOnlyTheFileItsDictationWasFoundIn() async throws {
        try write(Finished.notebookNewer, to: folder, "Essay final.txt")
        try write(Finished.titrationFinished, to: folder, "Lab/titration.txt")
        let session = session()
        session.choose(folder)
        try await wait("the folder's files to be matched") { session.pending.count == 2 && settled(session) }

        session.learn()
        try await wait("Learn") { settled(session) && !session.isLearning }

        XCTAssertNil(session.errorMessage)
        XCTAssertEqual(LearnedPreferenceStore.preferences(for: .mode(.everyday), in: defaults).map(\.sourceFileNames),
                       [["Essay final.txt"]])
        XCTAssertEqual(LearnedPreferenceStore.preferences(for: .filter(Finished.labFilter), in: defaults).map(\.sourceFileNames),
                       [["titration.txt"]])
    }

    func testAFailedLearnKeepsEveryFilePendingAndLearnsNothing() async throws {
        try write(Finished.notebookNewer, to: folder, "final.txt")
        let session = session()
        session.choose(folder)
        try await wait("the file to be matched") { session.badgeCount == 1 && settled(session) }
        chat.failure = URLError(.timedOut)

        session.learn()
        try await wait("Learn to fail") { settled(session) && session.errorMessage != nil }

        XCTAssertEqual(session.errorMessage, "The provider did not answer in time. The files stay listed, so Learn can try them again.")
        XCTAssertEqual(session.pending.map(\.file.name), ["final.txt"])
        XCTAssertEqual(session.badgeCount, 1)
        XCTAssertTrue(LearnedPreferenceStore.load(from: defaults).isEmpty)
        XCTAssertTrue(LearnedPreferenceStore.knownEvidence(for: .mode(.everyday), in: defaults).isEmpty,
                      "An edit the provider never classified is not marked reviewed")
    }

    /// The first request is answered and the second fails: every file stays
    /// listed, and the next Learn sends only what the failed request held.
    /// The answer teaches nothing, so only the first request's reviewed mark
    /// keeps its edit from being sent again.
    func testAProviderFailingMidwayKeepsEveryFilePendingAndTheNextLearnSendsOnlyTheRest() async throws {
        try write(Finished.notebookNewer, to: folder, "final.txt")
        try write(Finished.titrationFinished, to: folder, "Lab/titration.txt")
        let session = session()
        session.choose(folder)
        try await wait("the files to be matched") { session.badgeCount == 2 && settled(session) }
        chat.failure = URLError(.timedOut)
        chat.failAfter = 1
        chat.classifies = false

        session.learn()
        try await wait("Learn to fail on the second request") { settled(session) && session.errorMessage != nil }
        XCTAssertEqual(chat.requests.count, 2)
        XCTAssertEqual(Set(session.pending.map(\.file.name)), ["final.txt", "titration.txt"], "No file is marked learned by a Learn that failed")
        XCTAssertEqual(session.badgeCount, 2)

        chat.failure = nil
        session.learn()
        try await wait("the next Learn") { session.pending.isEmpty && settled(session) }
        XCTAssertNil(session.errorMessage)
        XCTAssertEqual(chat.requests.count, 3, "Only the request that failed is sent again")
    }

    func testCancellingLearnLeavesEveryFilePendingAndLearnsNothing() async throws {
        try write(Finished.notebookNewer, to: folder, "final.txt")
        let session = session()
        session.choose(folder)
        try await wait("the file to be matched") { session.badgeCount == 1 && settled(session) }
        chat.holds = true

        session.learn()
        try await wait("the request to reach the provider") { chat.requests.count == 1 }
        session.cancel()
        try await wait("Learn to stop") { settled(session) && !session.isLearning }

        XCTAssertEqual(session.errorMessage, "Cancelled. The files stay listed, so Learn can try them again.")
        XCTAssertEqual(session.pending.map(\.file.name), ["final.txt"])
        XCTAssertEqual(session.badgeCount, 1)
        XCTAssertTrue(LearnedPreferenceStore.load(from: defaults).isEmpty)
        XCTAssertTrue(LearnedPreferenceStore.knownEvidence(for: .mode(.everyday), in: defaults).isEmpty,
                      "A cancelled request is not marked reviewed")
    }

    func testAskWaitsForTheClickAndLearnOnItsOwnRunsOnceTheFolderIsQuiet() async throws {
        let session = session(quietPeriod: 0.3)
        session.choose(folder)
        try await wait("the empty folder's first check") { settled(session) }

        try write(Finished.notebookNewer, to: folder, "final.txt")
        try await wait("the file to be matched") { session.badgeCount == 1 && settled(session) }
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertTrue(chat.requests.isEmpty, "Show a badge, learn when I click Learn: nothing is sent without the click")

        defaults.set(true, forKey: FinishedFolderSettings.learnAutomaticallyKey)
        try write(Finished.titrationFinished, to: folder, "titration.txt")
        try await wait("Learn on its own") { session.pending.isEmpty && settled(session) }
        XCTAssertEqual(chat.requests.count, 2, "Both pending files were learned without a click")
        XCTAssertEqual(session.badgeCount, 0)
    }

    /// One atomic save can reach the watcher as two batches of events, the
    /// first naming Foundation's temporary file. The second batch cancels the
    /// quiet timer the first one's match started, and its check finds nothing
    /// new to match; Learn on its own must still run once the folder is quiet.
    func testLearnOnItsOwnRunsAfterACheckThatFindsNothingNew() async throws {
        try write(Finished.notebookNewer, to: folder, "final.txt")
        let session = session(quietPeriod: 0.3)
        session.choose(folder)
        try await wait("the file to be matched") { session.badgeCount == 1 && settled(session) }

        // Turned on only after the match, so no quiet timer is pending, as
        // after the second batch cancels it, and only the next check can
        // start Learn on its own.
        defaults.set(true, forKey: FinishedFolderSettings.learnAutomaticallyKey)
        session.folderDidChange()
        try await wait("Learn on its own") { chat.requests.count == 1 && session.pending.isEmpty && settled(session) }
    }

    /// Learn on its own waits for the folder to be quiet: a file saved again
    /// and again sooner than the quiet period sends nothing until it stops.
    func testLearnOnItsOwnWaitsWhileFilesAreStillChanging() async throws {
        defaults.set(true, forKey: FinishedFolderSettings.learnAutomaticallyKey)
        let session = session(quietPeriod: 0.8)
        session.choose(folder)
        try await wait("the empty folder's first check") { settled(session) }

        let started = Date()
        for save in 0..<8 {
            let text = save.isMultiple(of: 2) ? Finished.notebookNewer : Finished.notebookNewer + " Still editing."
            try write(text, to: folder, "final.txt")
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        XCTAssertGreaterThan(Date().timeIntervalSince(started), 1.6, "The saves outlast two quiet periods")
        XCTAssertTrue(chat.requests.isEmpty, "Nothing is sent while the file keeps changing")

        try await wait("Learn on its own once the folder is quiet") { chat.requests.count == 1 && session.pending.isEmpty && settled(session) }
    }

    func testLearnOnItsOwnNeverSendsWhileLearningIsOff() async throws {
        defaults.set(true, forKey: FinishedFolderSettings.learnAutomaticallyKey)
        LearnedPreferenceStore.setLearningEnabled(false, in: defaults)
        try write(Finished.notebookNewer, to: folder, "final.txt")
        let session = session(quietPeriod: 0.1)
        session.choose(folder)
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertTrue(session.pending.isEmpty, "With learning off the folder is not read")
        XCTAssertEqual(session.badgeCount, 0)
        XCTAssertTrue(chat.requests.isEmpty)
    }

    func testRelaunchRestoresTheFolderAndOnlyChangedWordsComeBack() async throws {
        try write(Finished.notebookNewer, to: folder, "final.txt")
        let first = session()
        first.choose(folder)
        try await wait("the file to be matched") { first.badgeCount == 1 && settled(first) }
        first.learn()
        try await wait("Learn") { first.pending.isEmpty && settled(first) }
        XCTAssertEqual(chat.requests.count, 1)
        first.stopWatching()

        // A new session reads only saved preferences, as at relaunch.
        let second = session()
        second.start()
        XCTAssertEqual(second.folderURL?.resolvingSymlinksInPath().path, folder.resolvingSymlinksInPath().path)
        try await wait("the relaunch check") { settled(second) }
        XCTAssertTrue(second.pending.isEmpty, "A learned file is not offered again")

        // Saved again without changing a word.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: folder.appendingPathComponent("final.txt").path)
        second.folderDidChange()
        try await Task.sleep(nanoseconds: 300_000_000)
        try await wait("the touched file's check") { settled(second) }
        XCTAssertTrue(second.pending.isEmpty, "A file saved with the same words is not pending")

        try write(Finished.notebookNewer.replacingOccurrences(of: "classes, and", with: "classes; and"), to: folder, "final.txt")
        try await wait("the changed file to be matched") { second.badgeCount == 1 && settled(second) }
        second.learn()
        try await wait("the second Learn") { second.pending.isEmpty && settled(second) }
        XCTAssertEqual(chat.requests.count, 2)
        let last = chat.requests.last?.messages.map(\.content).joined() ?? ""
        XCTAssertTrue(last.contains("«,» → «;»"), last)
        XCTAssertFalse(last.contains("«note book» → «notebook»"), "The already learned edit is not sent again")
    }

    /// More new edits than the saved reviewed list holds (500 per mode):
    /// the first Learn stops at its request limit, and the next one sends only
    /// what is left and finishes.
    func testABacklogLargerThanTheReviewedListFinishesInTheNextLearn() async throws {
        func word(_ number: Int) -> String {
            let letters = Array("bdfgklmnprstvz")
            var value = number, result = ""
            for _ in 0..<3 { result.append(letters[value % letters.count]); value /= letters.count }
            return "ka" + result + "o"
        }
        var history: [CorrectionCandidate] = []
        var finished: [String] = []
        for index in 0..<540 {
            let w = (0..<5).map { word(index * 5 + $0) }
            let emitted = "On \(w[0]) the \(w[1]) group kept a note book about \(w[2]) and \(w[3]) near \(w[4])."
            history.append(Finished.candidate(UUID(), emitted, provenance: .mode(.everyday), at: Double(index)))
            finished.append(emitted.replacingOccurrences(of: "note book", with: "notebook"))
        }
        for part in 0..<6 {
            try write(finished[(part * 90)..<((part + 1) * 90)].joined(separator: "\n"), to: folder, "past-\(part).txt",
                      modified: Date(timeIntervalSince1970: 1_700_000_000 + Double(part)))
        }
        let session = session(history: history)
        session.choose(folder)
        try await wait("the backlog to be matched", timeout: 60) { session.badgeCount == 6 && settled(session) }

        session.learn()
        try await wait("the first Learn", timeout: 60) { settled(session) && !session.isLearning }
        XCTAssertNil(session.errorMessage)
        XCTAssertEqual(chat.requests.count, FinishedFolderSession.maximumRequests)
        XCTAssertGreaterThan(session.badgeCount, 0, "Files with edits still to send stay listed")

        session.learn()
        try await wait("the second Learn", timeout: 60) { settled(session) && !session.isLearning }
        XCTAssertNil(session.errorMessage)
        XCTAssertEqual(chat.requests.count, 14, "540 edits at 40 a request take 14 requests, none sent twice")
        let edits = chat.sentEdits
        XCTAssertEqual(edits.count, 540, "Every waiting edit is sent")
        XCTAssertEqual(Set(edits).count, 540, "No edit is sent twice")
        XCTAssertTrue(session.pending.isEmpty, session.summary ?? "")
        XCTAssertEqual(session.badgeCount, 0)
    }

    func testAMissingFolderSaysSo() async throws {
        let session = session()
        session.choose(folder)
        try await wait("the first check") { settled(session) }
        try FileManager.default.removeItem(at: folder)
        session.folderDidChange()
        try await wait("the missing folder message") { session.folderProblem != nil }
        XCTAssertEqual(session.folderProblem, "The Finished folder \(folder.lastPathComponent) is missing. Choose it again.")
    }

    /// A folder that goes missing and comes back with the same files, such
    /// as a drive unplugged and plugged in again, is matched again.
    func testAFolderThatComesBackIsMatchedAgain() async throws {
        let saved = Date(timeIntervalSince1970: 1_700_000_000)
        try write(Finished.notebookNewer, to: folder, "final.txt", modified: saved)
        let session = session()
        session.choose(folder)
        try await wait("the file to be matched") { session.badgeCount == 1 && settled(session) }

        try FileManager.default.removeItem(at: folder)
        session.folderDidChange()
        try await wait("the missing folder message") { session.folderProblem != nil && settled(session) }
        XCTAssertEqual(session.badgeCount, 0)

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try write(Finished.notebookNewer, to: folder, "final.txt", modified: saved)
        session.folderDidChange()
        try await wait("the returned folder to be matched") { session.folderProblem == nil && session.badgeCount == 1 && settled(session) }
        XCTAssertTrue(session.canLearn)
    }

    /// A file that matched nothing is remembered by its stamp, so after a
    /// relaunch it is listed without being read again.
    func testAFileThatMatchedNothingIsNotReadAgainAfterRelaunch() async throws {
        try write("A grocery list that was never dictated: apples, bread, and oat milk for the week.", to: folder, "list.txt")
        let first = session()
        first.choose(folder)
        try await wait("the file to be checked") { first.pending.first?.state == .noMatch && settled(first) }
        first.stopWatching()

        // Unreadable now, with the same date and size: reading it would fail.
        let url = folder.appendingPathComponent("list.txt")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        let second = session()
        second.start()
        try await wait("the relaunch check") { !second.pending.isEmpty && settled(second) }
        XCTAssertEqual(second.pending.first?.state, .noMatch)
    }

    /// History that could not be read is tried again at the next change.
    /// Here a matched file stays listed while a second file arrives during a
    /// History failure and is then removed: the first file must come back
    /// matched, not stay at the failure.
    func testHistoryIsReadAgainAfterAFailedCheck() async throws {
        final class Switch { var failing = false }
        let history = Switch()
        try write(Finished.notebookNewer, to: folder, "final.txt", modified: Date(timeIntervalSince1970: 1_700_000_000))
        let session = FinishedFolderSession(
            defaults: defaults,
            candidateProvider: {
                if history.failing { throw CocoaError(.fileReadUnknown) }
                return Finished.history
            },
            chatResolver: { [chat] in chat! }, budgetProvider: { nil }, settleDelay: 0.05, watcherLatency: 0.1
        )
        sessions.append(session)
        session.choose(folder)
        try await wait("the file to be matched") { session.badgeCount == 1 && settled(session) }

        history.failing = true
        try write(Finished.titrationFinished, to: folder, "lab.txt")
        session.folderDidChange()
        try await wait("the failed check") {
            session.pending.count == 2 && session.pending.allSatisfy { $0.state == .unreadable("History could not be read.") } && settled(session)
        }

        history.failing = false
        try FileManager.default.removeItem(at: folder.appendingPathComponent("lab.txt"))
        session.folderDidChange()
        try await wait("the first file to be matched again") { session.badgeCount == 1 && session.pending.count == 1 && settled(session) }
    }

    func testMatchingCoversAllHistoryNotOnlyTheNewestFiveThousand() async throws {
        let store = try RecordingStore(
            database: DatabaseQueue(),
            recordingsDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("FinishedFolderTests"),
            cancelQueuedRecording: { _ in },
            stopPlayback: { _ in }
        )
        let oldestID = UUID()
        try await store.addRecordingSync(Recording(
            id: oldestID, timestamp: Date(timeIntervalSince1970: 1_000), fileName: "\(oldestID).wav",
            transcription: Finished.notebookEmitted, duration: 1, status: .completed, progress: 1, mode: .dictation
        ))
        let topics = ["budget", "garden", "recital", "invoice", "itinerary", "carpool", "lecture", "sprint"]
        for index in 0..<6_000 {
            let id = UUID()
            let topic = topics[index % topics.count]
            try await store.addRecordingSync(Recording(
                id: id, timestamp: Date(timeIntervalSince1970: 2_000 + Double(index)), fileName: "\(id).wav",
                transcription: "Reminder number \(index) about the \(topic): send the notes before the meeting on the next weekday.",
                duration: 1, status: .completed, progress: 1, mode: .dictation
            ))
        }
        try write(Finished.notebookNewer, to: folder, "final.txt")
        // Three more finished files that match nothing, so every one is
        // aligned against all of History.
        for (index, topic) in ["the school play", "a kitchen remodel", "the club newsletter"].enumerated() {
            let paragraph = (0..<12).map { "Week \($0 + 1) of \(topic) went to plan, and the next step is written up for everyone involved." }
            try write(paragraph.joined(separator: " "), to: folder, "other-\(index).txt")
        }
        let session = FinishedFolderSession(
            defaults: defaults, candidateProvider: { try await FinishedFolderSession.allHistory(in: store) },
            chatResolver: { [chat] in chat! }, budgetProvider: { nil }, settleDelay: 0.05, watcherLatency: 0.1
        )
        sessions.append(session)
        let started = Date()
        session.choose(folder)
        // The main thread keeps running while History is read and matched:
        // this loop runs on it, so a long pause between turns means the
        // match blocked it.
        var lastTurn = started
        var longestPause: TimeInterval = 0
        while !(session.pending.count == 4 && settled(session)) {
            guard Date().timeIntervalSince(started) < 60 else { return XCTFail("Timed out matching against 6,001 dictations") }
            try await Task.sleep(nanoseconds: 10_000_000)
            longestPause = max(longestPause, Date().timeIntervalSince(lastTurn))
            lastTurn = Date()
        }
        let elapsed = Date().timeIntervalSince(started)
        print("FinishedFolder all-history match: 6001 dictations, 4 files, \(String(format: "%.2f", elapsed)) s; longest main-thread pause \(String(format: "%.2f", longestPause)) s")
        XCTAssertEqual(session.pending.first { $0.file.name == "final.txt" }?.state,
                       .matched(FinishedFolderMatch.FileResult(dictations: 1, supersededDictations: 0, edits: 1)),
                       "The oldest dictation, past the newest 5,000, still matches")
        XCTAssertEqual(session.badgeCount, 1)
        XCTAssertLessThan(longestPause, 0.5, "Matching runs off the main thread")
    }
}

final class AutoWordSuggesterTests: XCTestCase {
    private let lab = Finished.labFilter
    private let memo = CustomCleanupFilter(name: "Team memo", baseMode: .everyday, instructions: "Short and friendly.", triggers: ["standup"])

    /// Lab dictations share "titration" and "burette"; everyday History
    /// mentions neither. Every dictation uses "really" and "today". Three lab
    /// dictations say "twelve" and two say "second", spoken numbers. Cleanup
    /// headed every lab dictation "Procedure:", which was never spoken.
    private func history() -> (history: [CorrectionCandidate], labIDs: [UUID]) {
        let lab = [
            "We started the titration today and the burette was really hard to read at first.",
            "The second titration went faster today because Professor Okafor showed us the burette trick, twelve minutes.",
            "Our titration today ended at twelve point four milliliters, really close to the expected value.",
            "Cleaning the burette today took longer than the titration itself, really, a second time.",
            "Today I wrote up the titration results for Okafor and really checked all twelve numbers.",
        ]
        let everyday = (0..<40).map { index in
            [
                "Today I really need to pick up the groceries and call the dentist about Thursday.",
                "The carpool is really late today, so tell the kids to wait inside.",
                "Today the standup ran long because the release really slipped again.",
                "Remind me today to really water the plants and pay the electric bill.",
            ][index % 4]
        }
        var candidates: [CorrectionCandidate] = []
        var labIDs: [UUID] = []
        for (index, text) in lab.enumerated() {
            let id = UUID()
            labIDs.append(id)
            candidates.append(CorrectionCandidate(
                id: id, timestamp: Date(timeIntervalSince1970: Double(index)), emitted: "Procedure: " + text,
                cleanupInput: text, recognizer: text, provenance: .filter(self.lab.id)
            ))
        }
        for (index, text) in everyday.enumerated() {
            candidates.append(Finished.candidate(UUID(), text, provenance: .mode(.everyday), at: 100 + Double(index)))
        }
        return (candidates, labIDs)
    }

    func testWordsTheFilterUsesFarMoreThanTheRestOfHistoryAreOffered() {
        let (history, labIDs) = history()
        let suggestions = AutoWordSuggester.suggestions(
            filters: [lab, memo], matched: [lab.id: labIDs], history: history, dismissed: [:]
        )
        XCTAssertEqual(suggestions.map(\.word), ["titration", "burette"])
        XCTAssertEqual(suggestions.first?.inFilter, 5)
        XCTAssertEqual(suggestions.first?.filterDictations, 5)
        XCTAssertEqual(suggestions.first?.elsewhereShare, 0)
        // "today" and "really" are everywhere; "okafor" is a name; "twelve" and
        // "second" are values; "procedure" was written by cleanup, never heard.
        XCTAssertFalse(suggestions.contains { ["today", "really", "okafor", "twelve", "second", "procedure"].contains($0.word) })
    }

    func testDismissedTakenAndFullFiltersGetNoOffer() {
        let (history, labIDs) = history()
        XCTAssertEqual(AutoWordSuggester.suggestions(
            filters: [lab, memo], matched: [lab.id: labIDs], history: history, dismissed: [lab.id: ["titration"]]
        ).map(\.word), ["burette"])

        var takenElsewhere = memo
        takenElsewhere.triggers = ["burette"]
        XCTAssertEqual(AutoWordSuggester.suggestions(
            filters: [lab, takenElsewhere], matched: [lab.id: labIDs], history: history, dismissed: [:]
        ).map(\.word), ["titration"], "A phrase another filter uses is never offered")

        var full = lab
        full.triggers = ["one a", "two b", "three c", "four d", "five e", "six f", "seven g", "eight h"]
        XCTAssertTrue(AutoWordSuggester.suggestions(
            filters: [full], matched: [lab.id: labIDs], history: history, dismissed: [:]
        ).isEmpty, "A filter with all eight phrases gets no offer")

        XCTAssertTrue(AutoWordSuggester.suggestions(
            filters: [lab], matched: [lab.id: Array(labIDs.prefix(2))], history: history, dismissed: [:]
        ).isEmpty, "Two matched dictations are too few to say anything")
    }

    @MainActor
    func testAddPutsTheWordInTheFiltersAutoPhrasesAndDismissNeverOffersItAgain() async throws {
        let suite = "AutoWordSuggesterTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        CustomCleanupFilterStore.save([lab, memo], to: defaults)
        let (history, labIDs) = history()
        FinishedFolderSettings.recordMatched([lab.id: labIDs], in: defaults)
        let session = FinishedFolderSession(defaults: defaults, candidateProvider: { history }, chatResolver: { throw URLError(.cancelled) })

        session.refreshSuggestions()
        for _ in 0..<200 where session.suggestions.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(session.suggestions.map(\.word), ["titration", "burette"])
        XCTAssertEqual(CustomCleanupFilterStore.load(from: defaults).first { $0.id == lab.id }?.triggers, [],
                       "Nothing is added without a press")

        session.add(try XCTUnwrap(session.suggestions.first { $0.word == "titration" }))
        session.dismiss(try XCTUnwrap(session.suggestions.first { $0.word == "burette" }))
        XCTAssertEqual(CustomCleanupFilterStore.load(from: defaults).first { $0.id == lab.id }?.triggers, ["titration"])
        XCTAssertTrue(session.suggestions.isEmpty)

        session.refreshSuggestions()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(session.suggestions.isEmpty, "The added word is taken and the dismissed one is never offered again")

        defaults.set(false, forKey: FinishedFolderSettings.suggestAutoWordsKey)
        FinishedFolderSettings.recordMatched([lab.id: labIDs], in: defaults)
        session.refreshSuggestions()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(session.suggestions.isEmpty, "Suggest Auto words off shows none")
    }
}
