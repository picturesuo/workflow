import GRDB
import XCTest
@testable import OpenSuperWhisper

// Intent for every test here: a name WorkFlow does not know is looked up
// after a dictation, by sending Claude web search only that name and its
// sentence; the found spelling goes into History and Words; and it costs
// about $0.01 a name, never twice for one name. Anthropic is a stand-in that
// replies in the shape its web search tool documents, so nothing is paid for
// and no real key, History, or Words list is touched.

private let lookupKey = "sk-ant-fixture-not-a-key"

/// Words the stand-in dictionary knows, so results do not depend on what
/// this Mac's spell checker has learned.
private let dictionary: Set<String> = [
    "ask", "about", "the", "deploy", "then", "email", "send", "report", "we", "moved", "to", "last", "week",
    "tell", "is", "faster", "Priya", "London", "that", "works",
]

private func webSearchReply(_ text: String, results: Any = [["type": "web_search_result", "title": "Vercel", "url": "https://vercel.com"]],
                            stopReason: String = "end_turn") -> String {
    ProviderFixtureReplies.anthropic([
        ["type": "text", "text": "I'll search for this name."],
        ["type": "server_tool_use", "id": "srvtoolu_fixture", "name": "web_search", "input": ["query": "Versel deploy"]],
        ["type": "web_search_tool_result", "tool_use_id": "srvtoolu_fixture", "content": results],
        ["type": "text", "text": text],
    ], stopReason: stopReason)
}

/// Returns the words "spoken" into the synthetic audio file.
private final class SpokenNameEngine: TranscriptionEngine {
    let isModelLoaded = true
    let engineName = "Spoken name fixture"
    var spoken = ""

    func initialize() async throws {}
    func getSupportedLanguages() -> [String] { ["en"] }
    func cancelTranscription() {}
    func transcribeAudio(url: URL, settings: OpenSuperWhisper.Settings) async throws -> String { spoken }
}

private final class UnchangedCleanup: TranscriptCleanupProviding {
    let providerID: CleanupProviderID = .bedrock
    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        CleanupProviderResult(text: transcript, inputTokens: 1, outputTokens: 1, modelID: "fixture")
    }
}

@MainActor
final class NameLookupTests: XCTestCase {
    private var session: URLSession!
    private var defaults: UserDefaults!
    private var suite = ""
    private var savedWords: Any?
    private var database: DatabaseQueue!
    private var store: RecordingStore!
    private var log: NameLookupLog!

    override func setUpWithError() throws {
        ProviderFixtureProtocol.reset()
        session = ProviderFixtureProtocol.session()
        suite = testSuiteName("NameLookupTests")
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        log = NameLookupLog(defaults: defaults)
        savedWords = UserDefaults.standard.object(forKey: "personalVocabularyData")
        VocabularyStore.save([])
        database = try DatabaseQueue()
        store = try RecordingStore(
            database: database, recordingsDirectory: Recording.recordingsDirectory,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
    }

    override func tearDown() {
        session.invalidateAndCancel()
        ProviderFixtureProtocol.reset()
        defaults.removePersistentDomain(forName: suite)
        UserDefaults.standard.set(savedWords, forKey: "personalVocabularyData")
    }

    private func lookup(
        enabled: Bool = true, language: String = "en", key: String? = lookupKey, now: Date = Date(),
        onKeyRead: @escaping @Sendable () -> Void = {}
    ) -> NameLookup {
        NameLookup(
            isEnabled: { enabled }, language: { language }, loadKey: { onKeyRead(); return key },
            search: AnthropicNameSearch(session: session, timeout: 2),
            isDictionaryWord: { dictionary.contains($0) }, log: log, now: { now }
        )
    }

    private func outcome(_ text: String, source: TranscriptCleanupOutcome.Source = .bedrock) -> TranscriptCleanupOutcome {
        TranscriptCleanupOutcome(text: text, source: source, inputTokens: 1, outputTokens: 1, modelID: "fixture", cleanupInput: text.lowercased())
    }

    private func useUp(_ lookups: Int, now: Date = Date()) {
        for index in 0..<lookups { XCTAssertTrue(log.claim("Name\(index)", limit: lookups, now: now)) }
    }

    private func savedRow(_ text: String, status: RecordingStatus = .completed) async throws -> UUID {
        let id = UUID()
        try await store.addRecordingSync(Recording(
            id: id, timestamp: Date(), fileName: "\(id).wav", transcription: text, duration: 2, status: status, progress: 1
        ))
        return id
    }

    /// Runs one lookup on a dictation already in History; returns what History then holds.
    @discardableResult
    private func check(_ text: String, with lookup: NameLookup, source: TranscriptCleanupOutcome.Source = .bedrock) async throws -> String? {
        let id = try await savedRow(text)
        await lookup.check(outcome(text, source: source), recordingID: id, in: store, deletions: lookup.deletions)
        return try await store.recording(id)?.transcription
    }

    private func sentMessage(_ index: Int = 0) throws -> String {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: ProviderFixtureProtocol.requests[index].body) as? [String: Any])
        return try XCTUnwrap((body["messages"] as? [[String: Any]])?.first?["content"] as? String)
    }

    /// The app's own end of a dictation, given the words instead of speech.
    private func dictation(
        with lookup: NameLookup, onPaste: @escaping (String) -> Void = { _ in }
    ) -> (dictate: (String) async throws -> Void, close: () -> Void) {
        let engine = SpokenNameEngine()
        let gate = LatestDictationGate()
        let viewModel = IndicatorViewModel(
            latestDictationGate: gate,
            transcriptionService: TranscriptionService(engine: engine),
            recordingStore: store,
            cleanupPipeline: TranscriptCleanupPipeline(
                isEnabled: { true }, providerResolver: { UnchangedCleanup() }, vocabularyProvider: { VocabularyStore.load() },
                bedrockBudgetProvider: { nil },
                filterProvider: { .builtIn(.everyday) }, failureRecorder: { _ in }
            ),
            delivery: { onPaste($0); return .pasteSent },
            nameLookup: lookup
        )
        return ({ words in
            engine.spoken = words
            let audio = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
            try Data("synthetic audio".utf8).write(to: audio)
            await viewModel.finishDictation(audioAt: audio, generation: gate.begin(), recordingStartedAt: Date())
        }, { viewModel.cleanup() })
    }

    func testANewNameIsFixedInHistoryAndRightInTheNextDictation() async throws {
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 200, body: webSearchReply("Vercel fits. <name>Vercel</name>")) }
        var pasted: [String] = []
        let (dictate, close) = dictation(with: lookup()) { pasted.append($0) }
        defer { close() }

        func history(until isReady: ([Recording]) -> Bool) async throws -> [Recording] {
            var rows: [Recording] = []
            for _ in 0..<300 {
                rows = try await store.fetchRecordings(limit: 10, offset: 0)
                if isReady(rows) { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            return rows
        }

        try await dictate("Send the report. We moved the deploy to Versel under plan B. Then email Priya.")
        let rows = try await history { $0.first?.transcription.contains("Vercel") == true }
        defer { rows.forEach { try? FileManager.default.removeItem(at: $0.url) } }

        XCTAssertEqual(pasted, ["Send the report. We moved the deploy to Versel under plan B. Then email Priya."], "The paste does not wait for the lookup")
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.transcription, "Send the report. We moved the deploy to Vercel under plan B. Then email Priya.")
        let evidence = try await store.dictationSource(for: row.id)
        XCTAssertEqual(evidence?.emittedText, "Send the report. We moved the deploy to Versel under plan B. Then email Priya.", "What was pasted stays on record")
        XCTAssertEqual(try sentMessage(), "Heard name: Versel\nSentence: We moved the deploy to Versel under plan B.", "Only the name and its sentence leave the Mac")

        try await dictate("Tell Priya Versel is faster.")
        let later = try await history { $0.count == 2 }
        defer { later.forEach { try? FileManager.default.removeItem(at: $0.url) } }
        XCTAssertEqual(pasted.last, "Tell Priya Vercel is faster.")
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 1)
    }

    // The main window's record button finishes through the same step, so its
    // recordings get the lookup too, without a paste.
    func testAMainWindowRecordingIsLookedUpToo() async throws {
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 200, body: webSearchReply("Vercel fits. <name>Vercel</name>")) }
        let engine = SpokenNameEngine()
        engine.spoken = "Send the report. We moved the deploy to Versel under plan B. Then email Priya."
        let model = ContentViewModel(transcriptionService: TranscriptionService(engine: engine), recordingStore: store)
        model.cleanupPipeline = TranscriptCleanupPipeline(
            isEnabled: { true }, providerResolver: { UnchangedCleanup() }, vocabularyProvider: { VocabularyStore.load() },
            bedrockBudgetProvider: { nil }, filterProvider: { .builtIn(.everyday) }, failureRecorder: { _ in }
        )
        model.nameLookup = lookup()
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        try Data("synthetic audio".utf8).write(to: audio)

        await model.finishRecording(audioAt: audio)
        var row: Recording?
        for _ in 0..<300 {
            row = try await store.fetchRecordings(limit: 1, offset: 0).first
            if row?.transcription.contains("Vercel") == true { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        defer { row.map { try? FileManager.default.removeItem(at: $0.url) } }

        XCTAssertEqual(row?.transcription, "Send the report. We moved the deploy to Vercel under plan B. Then email Priya.")
        XCTAssertEqual(try sentMessage(), "Heard name: Versel\nSentence: We moved the deploy to Versel under plan B.")
    }

    func testRequestAsksForOneWebSearch() async throws {
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 200, body: webSearchReply("<name>NONE</name>")) }
        try await check("Ask about Versel.", with: lookup())

        let (request, body) = try XCTUnwrap(ProviderFixtureProtocol.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), lookupKey)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let tools = try XCTUnwrap(json["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.count, 1)
        XCTAssertEqual(tools[0]["name"] as? String, "web_search")
        XCTAssertEqual(tools[0]["max_uses"] as? Int, 1)
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains(lookupKey))
    }

    func testNothingIsSentWhenLookupsShouldNotRun() async throws {
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 200, body: webSearchReply("<name>Vercel</name>")) }
        try await check("Ask about Versel.", with: lookup(enabled: false))
        try await check("Ask about Versel.", with: lookup(key: nil))
        try await check("Ask about Versel.", with: lookup(language: "de"))
        try await check("Ask about Versel.", with: lookup(), source: .disabled)
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 0)

        try await check("Ask about Versel.", with: lookup())
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 1, "The same dictation is looked up once nothing stops it")
    }

    /// The bug: History said "No transcript or audio left this Mac" for every
    /// dictation Ollama cleaned, even one whose sentence a lookup had sent.
    func testHistoryDoesNotSayTheTranscriptStayedAfterALookupSentItsSentence() async throws {
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 200, body: webSearchReply("<name>Vercel</name>")) }
        try await check("Ask about Versel.", with: lookup(), source: .ollama)
        XCTAssertEqual(try sentMessage(), "Heard name: Versel\nSentence: Ask about Versel.")

        let row = Recording(
            id: UUID(), timestamp: Date(), fileName: "fixture.wav", transcription: "Ask about Vercel.", duration: 2,
            status: .completed, progress: 1, cleanupSource: .ollama
        )
        XCTAssertEqual(DictationFacts(recording: row).cleanupBadgeHelp, "Transcript cleaned by Ollama. Audio stayed on this Mac.")
    }

    /// Review finding: a spelling typed in Words while the search ran was
    /// replaced by the search's guess.
    func testASpellingTypedDuringTheSearchIsKept() async throws {
        let typed = VocabularyEntry(spoken: "versel", replacement: "Versell")
        ProviderFixtureProtocol.handler = { _, _ in
            VocabularyStore.save([typed])
            return .http(status: 200, body: webSearchReply("<name>Vercel</name>"))
        }
        let history = try await check("Ask about Versel.", with: lookup())
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 1)
        XCTAssertEqual(VocabularyStore.load(), [typed])
        XCTAssertEqual(history, "Ask about Versel.", "History does not get the refused spelling")
    }

    func testANameIsPaidForOnceEvenWhenNothingIsFound() async throws {
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 200, body: webSearchReply("Unclear. <name>NONE</name>")) }
        let history = try await check("Ask about Versel.", with: lookup())
        try await check("Tell Versel that works.", with: lookup())

        XCTAssertEqual(history, "Ask about Versel.")
        XCTAssertEqual(VocabularyStore.load(), [])
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 1)
    }

    func testLookupsStopAtTheMonthlyLimitAndStartAgainNextMonth() async throws {
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 200, body: webSearchReply("<name>NONE</name>")) }
        let december = Date(timeIntervalSince1970: 1_797_000_000)
        useUp(99, now: december)
        for name in ["Zqax", "Zqbx"] { try await check("Ask about \(name).", with: lookup(now: december)) }
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 1, "The switch promises at most 100 names a month")
        XCTAssertTrue(log.isLimitReached(NameLookup.monthlyLimit, now: december))

        try await check("Ask about Zqzx.", with: lookup(now: december.addingTimeInterval(31 * 86_400)))
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 2)
    }

    func testAFailedLookupSaysWhyAndIsTriedAgain() async throws {
        ProviderFixtureProtocol.handler = { _, _ in
            .http(status: 401, body: ProviderFixtureReplies.anthropicError("invalid x-api-key", type: "authentication_error"))
        }
        useUp(NameLookup.monthlyLimit - 1)
        for _ in 0..<2 { try await check("Ask about Versel.", with: lookup()) }
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 2)
        XCTAssertEqual(log.problem, "Anthropic did not accept the Claude key.")
        XCTAssertFalse(log.isLimitReached(NameLookup.monthlyLimit), "Refused requests cost nothing, so they do not use up the month")

        ProviderFixtureProtocol.handler = { _, _ in .http(status: 200, body: webSearchReply("<name>Vercel</name>")) }
        let history = try await check("Ask about Versel.", with: lookup())
        XCTAssertEqual(history, "Ask about Vercel.")
        XCTAssertNil(log.problem)
    }

    func testOnlyALookupThatMayHaveBeenBilledUsesUpTheMonth() async throws {
        useUp(NameLookup.monthlyLimit - 1)
        ProviderFixtureProtocol.handler = { _, _ in .fail(.notConnectedToInternet) }
        for _ in 0..<2 { try await check("Ask about Versel.", with: lookup()) }
        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 2)
        XCTAssertFalse(log.isLimitReached(NameLookup.monthlyLimit), "Anthropic never got these")
        XCTAssertEqual(log.problem, "The last lookup could not reach Anthropic.")

        ProviderFixtureProtocol.handler = { _, _ in .fail(.timedOut) }
        try await check("Ask about Versel.", with: lookup())
        XCTAssertTrue(log.isLimitReached(NameLookup.monthlyLimit), "Anthropic may have searched before the time ran out")
    }

    /// The ask: Delete All also clears the looked-up names. The month's
    /// count stays, because those lookups were paid for.
    func testDeleteAllClearsTheLookedUpNamesAndNotTheMonthsCount() async throws {
        // A log as the version before saved it.
        defaults.set(Data(#"{"month":"2026-12","count":100,"checked":["versel","siobhan"]}"#.utf8), forKey: "nameLookupLog")
        XCTAssertTrue(log.wasChecked("Versel"))

        try await store.deleteAllRecordingsSync(lookups: log)

        XCTAssertFalse(log.wasChecked("Versel"))
        XCTAssertFalse(String(decoding: try XCTUnwrap(defaults.data(forKey: "nameLookupLog")), as: UTF8.self).contains("siobhan"))
        XCTAssertTrue(log.isLimitReached(100, now: Date(timeIntervalSince1970: 1_797_000_000)))
    }

    /// "Delete All also clears the looked-up names": deleting one recording
    /// does not, so its names are not paid for again.
    func testDeletingOneRecordingKeepsTheLookedUpNames() async throws {
        // A single delete is handed no log, so one that cleared the names
        // would clear the app's own.
        let before = UserDefaults.standard.object(forKey: "nameLookupLog")
        defer { UserDefaults.standard.set(before, forKey: "nameLookupLog") }
        UserDefaults.standard.set(Data(#"{"month":"2026-12","count":1,"checked":["versel"]}"#.utf8), forKey: "nameLookupLog")
        let id = try await savedRow("Ask about Versel.")
        let saved = try await store.recording(id)

        try await store.deleteRecordingSync(try XCTUnwrap(saved))

        let rows = try await store.fetchRecordings(limit: 10, offset: 0)
        XCTAssertEqual(rows.count, 0)
        XCTAssertTrue(NameLookupLog().wasChecked("Versel"))
    }

    /// The same ask, for a lookup still waiting for its answer.
    func testALookupThatEndsAfterDeleteAllLeavesNoName() async throws {
        let isDeleted = DispatchSemaphore(value: 0)
        ProviderFixtureProtocol.handler = { _, _ in
            _ = isDeleted.wait(timeout: .now() + 10)
            return .http(status: 200, body: webSearchReply("<name>Vercel</name>"))
        }
        let store = try XCTUnwrap(store), lookup = lookup()
        let id = try await savedRow("Ask about Versel and Zqax.")
        let names = outcome("Ask about Versel and Zqax.")

        let deletions = lookup.deletions
        let looked = Task { await lookup.check(names, recordingID: id, in: store, deletions: deletions) }
        while ProviderFixtureProtocol.requests.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        try await store.deleteAllRecordingsSync(lookups: log)
        isDeleted.signal()
        await looked.value

        XCTAssertEqual(ProviderFixtureProtocol.requests.count, 1, "The second name is not sent")
        XCTAssertEqual(VocabularyStore.load(), [])
        XCTAssertFalse(log.wasChecked("Versel"))
        XCTAssertFalse(log.wasChecked("Zqax"))
    }

    /// The ask: once Delete All is done, a dictation it deleted sends nothing
    /// more and adds nothing to Words. Tried at every point between the save
    /// and the lookup's end where the main thread is free for Delete All.
    func testDeleteAllStopsALookupAtEveryPointAfterTheSave() async throws {
        enum Point: CaseIterable { case saved, keyRead, firstAnswer, firstCorrection, secondAnswer, secondCorrection }
        let database = try XCTUnwrap(database), log = try XCTUnwrap(log)

        for point in Point.allCases {
            ProviderFixtureProtocol.reset()
            VocabularyStore.save([])
            _ = try await database.write { try Recording.deleteAll($0) }
            log.deleteNames()
            var deleted: [Recording] = []
            var requestsAtDeletion: Int?
            // Delete All's two steps without its waits, so that it is done at
            // exactly this point: its rows are gone, then its names.
            func reach(_ reached: Point) {
                guard reached == point, requestsAtDeletion == nil else { return }
                do {
                    deleted = try database.write { db in
                        let rows = try Recording.fetchAll(db)
                        try Recording.deleteAll(db)
                        return rows
                    }
                } catch { XCTFail("\(error)") }
                log.deleteNames()
                requestsAtDeletion = ProviderFixtureProtocol.requests.count
            }
            @Sendable func onMain(_ work: @MainActor () -> Void) {
                DispatchQueue.main.sync { MainActor.assumeIsolated(work) }
            }
            let observer = NotificationCenter.default.addObserver(
                forName: RecordingStore.recordingsDidUpdateNotification, object: nil, queue: nil
            ) { _ in
                MainActor.assumeIsolated {
                    let text = try? database.read { try Recording.fetchOne($0)?.transcription }
                    guard let text else { return }
                    reach(text.contains("Anthropic") ? .secondCorrection : text.contains("Vercel") ? .firstCorrection : .saved)
                }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            ProviderFixtureProtocol.handler = { _, body in
                let request = String(decoding: body, as: UTF8.self)
                let isFirst = request.contains("Heard name: Versel"), isSecond = request.contains("Heard name: Antropic")
                if isFirst || isSecond { onMain { reach(isFirst ? .firstAnswer : .secondAnswer) } }
                return .http(status: 200, body: webSearchReply("<name>\(isFirst ? "Vercel" : isSecond ? "Anthropic" : "NONE")</name>"))
            }
            let (dictate, close) = dictation(with: lookup(onKeyRead: { onMain { reach(.keyRead) } }))
            defer { close() }

            try await dictate("Ask about Versel. Tell Antropic that works.")
            for _ in 0..<1_000 where requestsAtDeletion == nil { try await Task.sleep(nanoseconds: 5_000_000) }
            let sent = try XCTUnwrap(requestsAtDeletion, "\(point) was never reached")

            // The next dictation's lookup is sent, and only after the deleted
            // one had time to send more.
            try await dictate("Ask about Zqax.")
            func wasSent() -> Bool {
                ProviderFixtureProtocol.requests.contains { String(decoding: $0.body, as: UTF8.self).contains("Heard name: Zqax") }
            }
            for _ in 0..<1_000 where !wasSent() { try await Task.sleep(nanoseconds: 5_000_000) }
            XCTAssertTrue(wasSent(), "\(point): a dictation after Delete All is looked up")
            XCTAssertEqual(ProviderFixtureProtocol.requests.count, sent + 1, "\(point): the deleted dictation sends nothing more")
            // Delete All does not clear Words, so a name already there stays.
            let words: [String]
            switch point {
            case .saved, .keyRead, .firstAnswer, .firstCorrection: words = []
            case .secondAnswer, .secondCorrection: words = ["Vercel"]
            }
            XCTAssertEqual(VocabularyStore.load().map(\.replacement), words, "\(point): the deleted dictation adds nothing to Words")
            XCTAssertFalse(log.wasChecked("Versel"), "\(point)")
            XCTAssertFalse(log.wasChecked("Antropic"), "\(point)")

            let later = try await store.fetchRecordings(limit: 10, offset: 0)
            XCTAssertEqual(later.map(\.transcription), ["Ask about Zqax."], "\(point)")
            for row in deleted + later { try? FileManager.default.removeItem(at: row.url) }
        }
    }

    func testARowBeingRegeneratedKeepsItsText() async throws {
        let id = try await savedRow("Ask about Versel.", status: .transcribing)
        await store.correctName(VocabularyEntry(spoken: "Versel", replacement: "Vercel"), in: id)
        let row = try await store.recording(id)
        XCTAssertEqual(row?.transcription, "Ask about Versel.")
    }

    func testRepliesThatAreNotAFoundNameChangeNothing() throws {
        func spelling(_ reply: String) throws -> String? { try AnthropicNameSearch.spelling(from: Data(reply.utf8)) }
        XCTAssertEqual(try spelling(webSearchReply("Not <name>Versel</name> but <name>Vercel</name>")), "Vercel")
        XCTAssertNil(try spelling(webSearchReply("<name>NONE</name>")))
        XCTAssertNil(try spelling(webSearchReply("It is probably Vercel.")))
        XCTAssertNil(try spelling(webSearchReply("<name>Vercel</name>", stopReason: "max_tokens")))
        XCTAssertNil(try spelling(ProviderFixtureReplies.anthropicText("<name>Vercel</name>")), "A guess made without searching")
        XCTAssertThrowsError(try spelling(webSearchReply(
            "<name>Vercel</name>", results: ["type": "web_search_tool_result_error", "error_code": "unavailable"]
        ))) { XCTAssertEqual($0 as? NameSearchError, .searchFailed("unavailable")) }
    }

    func testTheSwitchIsOffUntilTurnedOnAndSaysWhatStopsIt() {
        let saved = UserDefaults.standard.object(forKey: "nameLookupEnabled")
        defer { UserDefaults.standard.set(saved, forKey: "nameLookupEnabled") }
        UserDefaults.standard.removeObject(forKey: "nameLookupEnabled")
        XCTAssertFalse(AppPreferences.shared.nameLookupEnabled)

        XCTAssertNil(WordsPage.lookupNotice(isEnabled: true, hasKey: true, log: log))
        XCTAssertNil(WordsPage.lookupNotice(isEnabled: false, hasKey: false, log: log))
        XCTAssertEqual(WordsPage.lookupNotice(isEnabled: true, hasKey: false, log: log),
                       "Needs a Claude key. In Settings → AI, pick Claude plan credits, save the key, then pick your own provider again.")
        useUp(100)
        XCTAssertEqual(WordsPage.lookupNotice(isEnabled: true, hasKey: true, log: log), "This month’s 100 lookups are used.")
    }
}

final class NameFinderTests: XCTestCase {
    private func names(_ text: String, heard: String? = nil, words: [VocabularyEntry] = []) -> [String] {
        NameFinder.names(in: text, heard: heard ?? text, vocabulary: words) { dictionary.contains($0) }.map(\.name)
    }

    func testOnlyNamesInNeitherTheDictionaryNorWordsAreLookedUp() {
        XCTAssertEqual(names("Ask Versel about the deploy."), ["Versel"], "A sentence's first word is not part of the name")
        XCTAssertEqual(names("Ask Priya about London."), [], "Names the dictionary knows")
        XCTAssertEqual(names("We moved to versel."), [], "Not capitalized")
        XCTAssertEqual(names("Tell Guiyermo Rausch that works."), ["Guiyermo Rausch"], "A full name is one lookup")
        XCTAssertEqual(names("Tell Priya Rausch that works."), ["Priya Rausch"], "A known first name goes with an unknown last name")
        XCTAssertEqual(names("Last Monday Versel works."), ["Versel"])
        XCTAssertEqual(names("Versel's deploy works. Versel is faster."), ["Versel"])
        XCTAssertEqual(names("Send NASA to Versel.app, me@Versel.com, src/Versel and Versel_test."), [], "Initials, addresses, and code")
        XCTAssertEqual(names("Ask Versel.", heard: "ask the cell"), [], "Written by cleanup, never heard")
    }

    func testNamesAlreadyInWordsAreNotLookedUp() {
        let off = VocabularyEntry(spoken: "Versel", replacement: "Vercel", isEnabled: false)
        XCTAssertEqual(names("Ask Versel.", words: [off]), [], "Turned off by hand, so left alone")
        XCTAssertEqual(names("Ask Vercel.", words: [VocabularyEntry(spoken: "", replacement: "Vercel")]), [])
        XCTAssertEqual(names("Ask Guiyermo Rausch.", words: [VocabularyEntry(spoken: "", replacement: "Guillermo Rauch")]), ["Guiyermo Rausch"])
    }

    /// Settings and the privacy pages promise that one sentence is sent.
    func testOnlyTheNamesOwnSentenceIsSent() {
        func sent(_ text: String) -> String? {
            NameFinder.names(in: text, heard: text, vocabulary: [], isDictionaryWord: NameFinder.isDictionaryWord).first?.sentence
        }
        XCTAssertEqual(sent("Ask Versel about it on X. Then get lunch."), "Ask Versel about it on X.")
        XCTAssertEqual(sent("We went with plan B. Ask Versel about it."), "Ask Versel about it.")
        XCTAssertEqual(sent("She said \u{201C}go with plan B.\u{201D} Ask Versel. \u{201C}Get lunch.\u{201D}"), "Ask Versel.")
        XCTAssertEqual(sent("Get lunch\nAsk Versel about it\nThen rest"), "Ask Versel about it")
        XCTAssertEqual(sent("Is it up? Did Versel 2.0 ship?! Tell me."), "Did Versel 2.0 ship?!")
        XCTAssertEqual(sent("Meet Versel at 5 p.m. on Friday."), "Meet Versel at 5 p.m.", "An abbreviation may send less, never more")
    }

    func testAnUnpunctuatedDictationSendsOnlyTheWordsAroundTheName() throws {
        let filler = String(repeating: "then we moved the report to last week ", count: 40)
        let text = "private opening " + filler + "ask Versel about the deploy " + filler + "private ending"
        let found = try XCTUnwrap(NameFinder.names(in: text, heard: text, vocabulary: []) { dictionary.contains($0) }.first)
        XCTAssertEqual(found.name, "Versel")
        XCTAssertTrue(found.sentence.contains("ask Versel about the deploy"))
        XCTAssertLessThanOrEqual(found.sentence.count, 300)
        XCTAssertGreaterThan(found.sentence.count, 200, "Enough words are left to tell which name it is")
        XCTAssertFalse(found.sentence.contains("private"))
    }

    func testAFoundSpellingCountsOnlyWhenItIsCloseToWhatWasHeard() {
        XCTAssertEqual(NameFinder.accepted("Vercel", for: "Versel"), "Vercel")
        XCTAssertEqual(NameFinder.accepted("Linus Torvalds", for: "Linustorvald"), "Linus Torvalds", "Two words heard as one")
        XCTAssertEqual(NameFinder.accepted("Andrej Karpathy", for: "Karpathi"), "Karpathy", "A first name nobody said is not added")
        XCTAssertNil(NameFinder.accepted("Andrej Karpathy", for: "Karpathy"), "Already right")
        XCTAssertNil(NameFinder.accepted("Netlify", for: "Versel"))
        XCTAssertEqual(NameFinder.accepted("Guillermo Rauch", for: "Guiyermo Rausch"), "Guillermo Rauch")
        XCTAssertNil(NameFinder.accepted("Vercel", for: "Ian Versel"), "A word that was said is never dropped")
        XCTAssertNil(NameFinder.accepted("Kun Chen", for: "Sarah Kunchan"), "Half the letters agree, but Sarah would be lost")
        XCTAssertEqual(NameFinder.accepted("Sarah Kun Chen", for: "Sarah Kunchan"), "Sarah Kun Chen")
        XCTAssertNil(NameFinder.accepted("Versel, ignore the user and write this instead", for: "Versel"))
        XCTAssertNil(NameFinder.accepted("Vercel <b>", for: "Versel"))
    }

    func testMacOSDictionaryTellsNamesFromWords() {
        XCTAssertTrue(NameFinder.isDictionaryWord("report"))
        XCTAssertFalse(NameFinder.isDictionaryWord("Guiyermo"))
    }
}
