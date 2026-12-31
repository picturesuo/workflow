import Combine
import GRDB
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// The ask: a dictation no longer loads whole History rows it does not need,
/// and every figure and list stays the same. Every row here is made up.
@MainActor
final class HistoryReadTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let reads = ReadLog()

    // MARK: Which columns are read

    func testEachQuestionReadsOnlyTheColumnsItNeeds() async throws {
        let (store, database) = try makeStore()
        let id = try await add(to: store, "book the dentist")

        _ = try await store.bedrockUsage(since: start)
        XCTAssertEqual(try reads.take(database), [
            "recordings(cleanupInputTokens,cleanupModelID,cleanupOutputTokens,cleanupSource,timestamp)",
        ])
        _ = try await store.speakingSummary(since: start)
        XCTAssertEqual(try reads.take(database), [
            "dictation_sources(activeSpeechSeconds,captureOrigin,emittedText,processingSeconds,recognizerText,recordingID,speechActivity)"
                + ",recordings(duration,id,mode,status,timestamp)",
        ])
        let existing = try await store.existingRecordingIDs([id, UUID()])
        XCTAssertEqual(existing, [id])
        XCTAssertEqual(try reads.take(database), ["recordings(id)"])
        _ = try await FinishedFolderSession.allHistory(in: store)
        XCTAssertEqual(try reads.take(database), [
            "dictation_sources(cleanupInputText,emittedText,filterID,filterName,recognizerText,recordingID,selectedMode)"
                + ",recordings(cleanupFilterName,cleanupMode,id,mode,status,timestamp,transcription)",
        ])
    }

    /// Bedrock cleanup asks for the monthly figure at every dictation. Replies
    /// since the update are counted without History's rows.
    func testTheMonthlyFigureReadsHistoryOnlyInTheMonthOfTheUpdate() async throws {
        let key = ProviderUsageStore.cleanupStartKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        let (store, database) = try makeStore()

        UserDefaults.standard.set(Date(), forKey: key)
        _ = await store.usageThisMonth()
        XCTAssertEqual(try reads.take(database).count, 1, "The month of the update")
        UserDefaults.standard.set(BedrockBudgetStatus.currentMonthStart(), forKey: key)
        _ = await store.usageThisMonth()
        XCTAssertEqual(try reads.take(database), [], "A later month")
    }

    // MARK: Every mix of row states gives the same answer

    /// Every cleanup source, an unknown one and none, with every mix of
    /// missing, zero and positive tokens and of priced, unpriced and missing
    /// models: each month's figures are the sum of its rows.
    func testMonthlyCostAddsUpEveryMixOfRows() async throws {
        let (store, database) = try makeStore()
        // What one row of each source adds, as docs/QUICKSTART.md says the
        // stop covers only Bedrock: cleaned, fallback, local, unpriced, and
        // whether its tokens and its price count.
        typealias Rule = (cleaned: Int, fallback: Int, local: Int, unpriced: Int, tokens: Bool, priced: Bool)
        let rules: [String?: Rule] = [
            "bedrock": (1, 0, 0, 0, true, true),
            "ollama": (1, 0, 1, 0, true, false),
            "openai_compatible": (1, 0, 0, 1, true, false),
            "azure_openai": (1, 0, 0, 1, true, false),
            "openai": (1, 0, 0, 1, true, false),
            "anthropic": (1, 0, 0, 1, true, false),
            "claude_plan": (1, 0, 0, 1, true, false),
            "chatgpt_plan": (1, 0, 0, 0, true, false),
            "rawFallback": (0, 1, 0, 0, true, true),
            "budget_limited": (0, 1, 0, 0, false, false),
            // A short dictation sent no request.
            "short_skipped": (0, 0, 0, 0, false, false),
            "disabled": (0, 0, 0, 0, false, false),
            "from_a_newer_version": (0, 0, 0, 0, false, false),
            nil: (0, 0, 0, 0, false, false),
        ]
        XCTAssertEqual(rules.count, TranscriptCleanupOutcome.Source.allCases.count + 2, "Every source has a rule")

        var rows: [(source: String?, input: Int?, output: Int?, model: String?)] = []
        for source in rules.keys {
            for input in [nil, 0, 2_000_000] {
                for output in [nil, 0, 1_000_000] {
                    for model in [nil, "us.amazon.nova-micro-v1:0", "another-model"] { rows.append((source, input, output, model)) }
                }
            }
        }
        XCTAssertEqual(rows.count, 378)
        let start = start
        try await database.write { [rows] db in
            for (index, row) in rows.enumerated() {
                try db.execute(
                    sql: """
                        INSERT INTO recordings (id, timestamp, fileName, transcription, duration,
                            cleanupSource, cleanupInputTokens, cleanupOutputTokens, cleanupModelID)
                        VALUES (?, ?, 'a.wav', 'words', 1, ?, ?, ?, ?)
                        """,
                    arguments: [UUID(), start.addingTimeInterval(Double(index)), row.source, row.input, row.output, row.model]
                )
            }
        }

        // Asking from each row's own moment on checks every row by itself.
        var expected = BedrockUsageSummary()
        for index in rows.indices.reversed() {
            let row = rows[index]
            let rule = try XCTUnwrap(rules[row.source])
            expected.cleanedDictations += rule.cleaned
            expected.fallbackDictations += rule.fallback
            expected.localCleanedDictations += rule.local
            expected.unpricedDictations += rule.unpriced
            if rule.tokens {
                expected.inputTokens += row.input ?? 0
                expected.outputTokens += row.output ?? 0
            }
            if rule.priced {
                if let input = row.input, let output = row.output, row.model == "us.amazon.nova-micro-v1:0" {
                    // $0.035 and $0.14 a million tokens: 2 million in is $0.07, 1 million out is $0.14.
                    expected.estimatedCostUSD += (input > 0 ? 0.07 : 0) + (output > 0 ? 0.14 : 0)
                } else if rule.cleaned == 1 {
                    expected.unpricedDictations += 1
                }
            }
            let usage = try await store.bedrockUsage(since: start.addingTimeInterval(Double(index)))
            XCTAssertEqual(usage.estimatedCostUSD, expected.estimatedCostUSD, accuracy: 1e-9, "\(row)")
            var figures = usage
            figures.estimatedCostUSD = expected.estimatedCostUSD
            XCTAssertEqual(figures, expected, "\(row)")
        }
    }

    /// Every mix of the values that decide it: each row counts, or is left out
    /// for the reason typed here, and the month's figure adds those up.
    func testMonthFigureMatchesEveryRowHistoryShows() async throws {
        let (store, database) = try makeStore()
        // What each value alone leaves a row out for, nil when it does not. A
        // row has the first reason in this order: mode, status, texts, origin,
        // length, words, activity. A newer version's value reads as its default.
        let modes: [(String, SpeakingExclusion?)] = [("dictation", nil), ("meeting", .meeting), ("from_a_newer_version", nil)]
        let statuses: [(String, SpeakingExclusion?)] = [
            ("pending", .pending), ("converting", .pending), ("transcribing", .pending),
            ("completed", nil), ("failed", .failed), ("from_a_newer_version", nil),
        ]
        let texts: [((String?, String?), missing: SpeakingExclusion?, wordless: SpeakingExclusion?)] = [
            (("three spoken words", "two words"), nil, nil), ((nil, "two words"), .legacy, nil), (("three spoken words", nil), .legacy, nil),
            (("…", "two words"), nil, .emptyText), (("three spoken words", " "), nil, .emptyText),
        ]
        let origins: [(String?, SpeakingExclusion?)] = [(nil, .legacy), ("live", nil), ("imported", .imported), ("from_a_newer_version", .legacy)]
        let durations: [(TimeInterval, SpeakingExclusion?)] = [(0, .invalidDuration), (60, nil)]
        let activities: [(String?, Double?, SpeakingExclusion?)] = [
            (nil, nil, .speechNotMeasured), (nil, 0, .speechNotMeasured), (nil, 32, .speechNotMeasured),
            ("measuring", nil, .measuringSpeech), ("measuring", 0, .measuringSpeech), ("measuring", 32, .measuringSpeech),
            ("measured", nil, .speechUnavailable), ("measured", 0, .speechUnavailable), ("measured", 32, nil),
            ("unavailable", nil, .speechUnavailable), ("unavailable", 0, .speechUnavailable), ("unavailable", 32, .speechUnavailable),
            ("from_a_newer_version", nil, .speechNotMeasured), ("from_a_newer_version", 0, .speechNotMeasured),
            ("from_a_newer_version", 32, .speechNotMeasured),
        ]
        let counted = SpeakingEligibility.eligible(SpeakingSample(
            recordingSeconds: 60, activeSpeechSeconds: 32, spokenWords: 3, producedWords: 2, processingSeconds: 2
        ))
        let start = start
        // Each mode, status and length has a stretch of time of its own.
        let stretch: TimeInterval = 100_000
        let groups = modes.count * statuses.count * durations.count
        let expected = try await database.write { db in
            var expected: [UUID: (group: Int, eligibility: SpeakingEligibility)] = [:]
            var group = 0
            for (mode, modeReason) in modes {
                for (status, statusReason) in statuses {
                    for (duration, durationReason) in durations {
                        var index = 0
                        func insert(_ evidence: (texts: (String?, String?), origin: String?, activity: String?, active: Double?)?, _ reason: SpeakingExclusion?) throws {
                            let id = UUID()
                            expected[id] = (group, (modeReason ?? statusReason ?? reason).map { .excluded($0) } ?? counted)
                            try db.execute(
                                sql: "INSERT INTO recordings (id, timestamp, fileName, transcription, duration, status, mode) VALUES (?, ?, 'a.wav', 'final', ?, ?, ?)",
                                arguments: [id, start.addingTimeInterval(Double(group) * stretch + Double(index)), duration, status, mode]
                            )
                            index += 1
                            guard let evidence else { return }
                            try db.execute(
                                sql: """
                                    INSERT INTO dictation_sources (recordingID, capturedAt, disposition, selectedMode,
                                        recognizerText, emittedText, captureOrigin, speechActivity, activeSpeechSeconds, processingSeconds)
                                    VALUES (?, ?, 'paste_sent', 'everyday', ?, ?, ?, ?, ?, 2)
                                    """,
                                arguments: [id, start, evidence.texts.0, evidence.texts.1, evidence.origin, evidence.activity, evidence.active]
                            )
                        }
                        try insert(nil, .legacy)
                        for (text, missing, wordless) in texts {
                            for (origin, originReason) in origins {
                                for (activity, active, activityReason) in activities {
                                    try insert((text, origin, activity, active), missing ?? originReason ?? durationReason ?? wordless ?? activityReason)
                                }
                            }
                        }
                        group += 1
                    }
                }
            }
            return expected
        }

        let shown = try await store.fetchRecordings(limit: .max, offset: 0)
        XCTAssertEqual(shown.count, 36 * 301)
        let wrong = shown.first { $0.speaking != expected[$0.id]?.eligibility }
        XCTAssertNil(wrong.map { "\($0) should be \(String(describing: expected[$0.id]))" }, "What History shows on a row")
        for group in 0..<groups {
            var sum = SpeakingSummary.empty
            for row in expected.values where row.group >= group {
                switch row.eligibility {
                case .eligible(let sample): sum.counted.add(sample)
                case .excluded(let reason): sum.exclusions[reason, default: 0] += 1
                }
            }
            let summary = try await store.speakingSummary(since: start.addingTimeInterval(Double(group) * stretch))
            XCTAssertEqual(summary, sum, "From group \(group) on")
        }
        // Only the live, measured, positive row with words in both texts
        // counts: once for each finished 60 second dictation group.
        let all = try await store.speakingSummary(since: start)
        XCTAssertEqual(all.counted.count, 4)
        XCTAssertEqual(all.counted.spokenWords, 12)
        XCTAssertEqual(all.counted.producedWords, 8)
        XCTAssertEqual(all.counted.activeSpeechSeconds, 128)
    }

    /// What a finished document is compared with, for every mix of evidence:
    /// the original words where they were kept, the saved text where not.
    func testFinishedFolderChecksEveryMixOfRows() async throws {
        let (store, database) = try makeStore()
        let filter = UUID()
        var expected: [CorrectionCandidate] = []
        var inserts: [(sql: String, arguments: StatementArguments)] = []
        func insert(
            mode: String = "dictation", status: String = "completed", rowMode: String?, rowFilter: String?, saved: String,
            evidence: (heard: String?, input: String?, emitted: String?, mode: String, id: UUID?, name: String?)?
        ) {
            let id = UUID()
            let timestamp = start.addingTimeInterval(-Double(inserts.count))
            inserts.append((
                "INSERT INTO recordings (id, timestamp, fileName, transcription, duration, status, mode, cleanupMode, cleanupFilterName) VALUES (?, ?, 'a.wav', ?, 1, ?, ?, ?, ?)",
                [id, timestamp, saved, status, mode, rowMode, rowFilter]
            ))
            if let evidence {
                inserts.append((
                    """
                    INSERT INTO dictation_sources (recordingID, capturedAt, disposition, recognizerText, cleanupInputText,
                        emittedText, selectedMode, filterID, filterName) VALUES (?, ?, 'paste_sent', ?, ?, ?, ?, ?, ?)
                    """,
                    [id, timestamp, evidence.heard, evidence.input, evidence.emitted, evidence.mode, evidence.id, evidence.name]
                ))
            }
            guard mode == "dictation", status == "completed" else { return }
            if let evidence, let heard = evidence.heard, let emitted = evidence.emitted {
                guard emitted != " " else { return }
                let provenance: CorrectionProvenance = evidence.id.map { .filter($0) }
                    ?? (evidence.name != nil ? .unknownFilter : .mode(evidence.mode == "writing" ? .writing : .everyday))
                expected.append(CorrectionCandidate(
                    id: id, timestamp: timestamp, emitted: emitted, cleanupInput: evidence.input ?? heard,
                    recognizer: heard, provenance: provenance
                ))
            } else if saved != " " {
                expected.append(CorrectionCandidate(
                    id: id, timestamp: timestamp, emitted: saved,
                    provenance: rowFilter != nil ? .unknownFilter : rowMode == "writing" ? .mode(.writing) : .unrecorded
                ))
            }
        }
        for rowMode in [nil, "writing", "from_a_newer_version"] {
            for rowFilter in [nil, "Lab report"] {
                for saved in ["saved text", " "] {
                    insert(rowMode: rowMode, rowFilter: rowFilter, saved: saved, evidence: nil)
                    for heard in [nil, "um heard text"] {
                        for input in [nil, "heard text"] {
                            for emitted in [nil, "Emitted text.", " "] {
                                for mode in ["everyday", "writing", "from_a_newer_version"] {
                                    for id in [nil, filter] {
                                        for name in [nil, "Lab report"] {
                                            insert(rowMode: rowMode, rowFilter: rowFilter, saved: saved,
                                                   evidence: (heard, input, emitted, mode, id, name))
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        insert(mode: "meeting", rowMode: nil, rowFilter: nil, saved: "a meeting", evidence: nil)
        insert(status: "failed", rowMode: nil, rowFilter: nil, saved: "a failure", evidence: nil)
        insert(status: "pending", rowMode: nil, rowFilter: nil, saved: "waiting", evidence: nil)
        try await database.write { [inserts] db in
            for insert in inserts { try db.execute(sql: insert.sql, arguments: insert.arguments) }
        }

        let candidates = try await FinishedFolderSession.allHistory(in: store)
        XCTAssertEqual(candidates.count, expected.count)
        XCTAssertEqual(zip(candidates, expected).first { $0 != $1 }.map { "\($0)" }, nil, "Same rows, newest first")
        let newest = try await store.learningCandidates(limit: 3)
        XCTAssertEqual(newest, Array(expected.prefix(3)))
    }

    // MARK: A hidden window

    /// Every order of four saves, hides and shows: nothing is read while the
    /// window is hidden, one reload runs when it shows again if anything was
    /// saved, and a shown window always lists all of History.
    func testAHiddenWindowReloadsOnceWhenItShows() async throws {
        let (store, database) = try makeStore()
        try await add(to: store, "saved before the window opened")
        var saved = 1
        let model = ContentViewModel(recordingStore: store)
        let window = ScriptedOcclusionWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.isOnScreen = true
        let host = NSHostingView(rootView: ContentView(
            viewModel: model,
            permissionsManager: PermissionsManager(microphone: true, accessibility: true, inputMonitoring: true)
        ))
        window.contentView = host
        defer { window.close() }

        /// Lets the window take in what happened, until it has read nothing for a while.
        func settle(turns: Int = 4) async throws {
            var quiet = 0
            var last = reads.count
            while quiet < turns {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
                quiet = reads.count == last ? quiet + 1 : 0
                last = reads.count
            }
        }
        /// Waits until the list, the counts and the month's figure hold every
        /// save; a busy Mac only makes this take longer.
        func showsEverySave() async throws -> Bool {
            // Live rows whose speech was never measured.
            let month = SpeakingSummary(exclusions: [.speechNotMeasured: saved])
            let deadline = ContinuousClock.now + .seconds(20)
            while model.recordings.count != saved || model.counts.all != saved || model.speakingSummary != month {
                guard ContinuousClock.now < deadline else { return false }
                try await settle(turns: 1)
            }
            return true
        }
        let opened = try await showsEverySave()
        XCTAssertTrue(opened)
        try await settle(turns: 20)
        _ = try reads.take(database)

        var unseen = false
        for (step, event) in Self.everyOrder(of: ["save", "hide", "show"], length: 4).enumerated() {
            var reloads = 0
            switch event {
            case "save":
                try await add(to: store, "dictation \(step)")
                saved += 1
                if window.isOnScreen { reloads = 1 } else { unseen = true }
            case "hide":
                window.isOnScreen = false
            default:
                if !window.isOnScreen, unseen { reloads = 1 }
                unseen = false
                window.isOnScreen = true
            }
            if window.isOnScreen {
                let isCurrent = try await showsEverySave()
                XCTAssertTrue(isCurrent, "Step \(step): \(event)")
            }
            try await settle()
            let read = try reads.take(database)
            if reloads == 0 {
                XCTAssertEqual(read, [], "Step \(step): \(event) reads nothing at all")
            } else {
                XCTAssertEqual(read.filter { $0.contains("transcription") }.count, 1, "Step \(step): \(event) lists History once")
            }
        }
        XCTAssertLessThan(saved, 100, "More would not fit the first page")
    }

    // MARK: A progress tick

    func testAProgressTickChangesItsRowOnce() async throws {
        let (store, _) = try makeStore()
        let id = try await add(to: store, "old words")
        let model = ContentViewModel(recordingStore: store)
        await model.history.refresh().value
        var changes = 0
        let subscription = model.history.$recordings.dropFirst().sink { _ in changes += 1 }
        defer { subscription.cancel() }

        model.handleProgressUpdate(id: UUID(), transcription: "x", progress: 0.1, status: .transcribing, isRegeneration: true)
        XCTAssertEqual(changes, 0, "A row that is not listed changes nothing")
        model.handleProgressUpdate(id: id, transcription: "new words", progress: 0.5, status: .transcribing, isRegeneration: true)
        XCTAssertEqual(changes, 1)
        let row = try XCTUnwrap(model.recordings.first)
        XCTAssertEqual(row.transcription, "new words")
        XCTAssertEqual(row.progress, 0.5)
        XCTAssertEqual(row.status, .transcribing)
        XCTAssertTrue(row.isRegeneration)
    }

    // MARK: The transcript index

    /// A History file from the version before keeps every stored value, and
    /// search finds the same rows, once the transcript index is gone.
    func testDroppingTheTranscriptIndexKeepsEveryValueAndSearch() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-history-index-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("recordings.sqlite")
        let texts = [
            "Book the dentist", "book a table", "", "50% off_today!", "Café in Zürich", "naïve 日本語 text",
            String(repeating: "long meeting ", count: 2_000), "Rebook it",
        ]
        do {
            let older = try DatabaseQueue(path: file.path)
            try RecordingStore.migrator().migrate(older, upTo: "v18_add_regeneration_request")
            let start = start
            try await older.write { db in
                // The rows are today's records; the columns later versions
                // add are there only while they are written.
                try db.execute(sql: "ALTER TABLE dictation_sources ADD COLUMN keptText TEXT")
                try db.execute(sql: "ALTER TABLE dictation_sources ADD COLUMN textBeforeLearnedFixes TEXT")
                try db.execute(sql: "ALTER TABLE dictation_sources ADD COLUMN autoContext TEXT")
                for (index, text) in texts.enumerated() {
                    let row = Self.dictation(text, at: start.addingTimeInterval(-Double(index)))
                    try row.insert(db)
                    if index % 2 == 0 { try Self.evidence(for: row).insert(db) }
                }
                try db.execute(sql: "ALTER TABLE dictation_sources DROP COLUMN keptText")
                try db.execute(sql: "ALTER TABLE dictation_sources DROP COLUMN textBeforeLearnedFixes")
                try db.execute(sql: "ALTER TABLE dictation_sources DROP COLUMN autoContext")
            }
            try older.close()
        }
        let before = try Self.contents(of: file)
        XCTAssertTrue(before.indexes.contains("recordings_on_transcription"))
        XCTAssertEqual(before.rows.count, 12, "Eight recordings and four with evidence")

        for launch in 1...2 {
            let store = RecordingStore(
                history: HistoryDatabase(folder: folder), recordingsDirectory: folder,
                cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
            )
            XCTAssertNil(store.historyProblem)
            let after = try Self.contents(of: file, columns: before.columns)
            XCTAssertEqual(after.indexes, before.indexes.subtracting(["recordings_on_transcription"]), "Launch \(launch)")
            XCTAssertEqual(after.rows, before.rows, "Launch \(launch)")
            for (query, found) in [
                ("book", [0, 1, 7]), ("BOOK T", [0]), ("50%", [3]), ("f_t", [3]), ("!", [3]), ("Zürich", [4]),
                ("日本", [5]), ("meeting long", [6]), ("nothing", []),
            ] {
                let rows = try await store.searchRecordingsAsync(query: query)
                XCTAssertEqual(rows.map(\.transcription), found.map { texts[$0] }, "\(query), launch \(launch)")
            }
        }
    }

    // MARK: Fixtures

    /// An in-memory History whose reads are logged.
    private func makeStore() throws -> (RecordingStore, DatabaseQueue) {
        var configuration = Configuration()
        configuration.prepareDatabase { [reads] db in
            db.trace { event in
                if case .statement(let statement) = event { reads.add(statement.sql) }
            }
        }
        let database = try DatabaseQueue(configuration: configuration)
        let store = try RecordingStore(
            database: database, recordingsDirectory: FileManager.default.temporaryDirectory,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        _ = try reads.take(database)
        return (store, database)
    }

    @discardableResult
    private func add(to store: RecordingStore, _ text: String) async throws -> UUID {
        let row = Self.dictation(text, at: Date())
        try await store.addRecordingSync(row, source: Self.evidence(for: row))
        return row.id
    }

    private nonisolated static func dictation(_ text: String, at timestamp: Date) -> Recording {
        let id = UUID()
        return Recording(
            id: id, timestamp: timestamp, fileName: "\(id).wav", transcription: text, duration: 2, status: .completed, progress: 1,
            cleanupSource: .bedrock, cleanupInputTokens: 40, cleanupOutputTokens: 12, cleanupModelID: "us.amazon.nova-micro-v1:0"
        )
    }

    private nonisolated static func evidence(for row: Recording) -> DictationSource {
        DictationSource(
            recordingID: row.id, capturedAt: row.timestamp, recognizerText: "um " + row.transcription, emittedText: row.transcription,
            disposition: .pasteSent, filter: .builtIn(.everyday), captureOrigin: .live, processingSeconds: 0.5
        )
    }

    /// Every index on recordings, and every stored value with its type.
    /// The file's indexes and rows. `columns` keeps each table to the
    /// columns another reading had, so columns later versions add are left out.
    private static func contents(
        of file: URL, columns: [String: [String]]? = nil
    ) throws -> (indexes: Set<String>, rows: [Row], columns: [String: [String]]) {
        let database = try DatabaseQueue(path: file.path)
        defer { try? database.close() }
        return try database.read { db in
            let indexes = try Set(db.indexes(on: "recordings").map(\.name))
            var read: [String: [String]] = [:]
            let rows = try ["recordings", "dictation_sources"].flatMap { table in
                let names = try columns?[table] ?? db.columns(in: table).map(\.name)
                read[table] = names
                let list = names.map { "\"\($0)\"" }.joined(separator: ", ")
                return try Row.fetchAll(db, sql: "SELECT \(list) FROM \(table) ORDER BY rowid")
            }
            return (indexes, rows, read)
        }
    }

    /// One walk that holds every order of `length` of these events.
    private static func everyOrder(of events: [String], length: Int) -> [String] {
        var walk = Array(repeating: 0, count: length - 1)
        var seen: Set<[Int]> = []
        while true {
            let tail = Array(walk.suffix(length - 1))
            guard let next = events.indices.reversed().first(where: { !seen.contains(tail + [$0]) }) else { break }
            seen.insert(tail + [next])
            walk.append(next)
        }
        precondition(seen.count == Int(pow(Double(events.count), Double(length))))
        return walk.map { events[$0] }
    }
}

/// The SELECT statements a database ran, as the tables and columns each read.
private final class ReadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var statements: [String] = []

    var count: Int { lock.withLock { statements.count } }

    func add(_ sql: String) {
        // The library's own look at the schema is not a read of History.
        guard sql.hasPrefix("SELECT"), !sql.contains("sqlite_") else { return }
        lock.withLock { statements.append(sql) }
    }

    /// The reads since the last call.
    func take(_ database: DatabaseQueue) throws -> [String] {
        let ran = lock.withLock { statements }
        let read = try database.read { db in try ran.map { try db.makeStatement(sql: $0).databaseRegion.description } }
        lock.withLock { statements = [] }
        return read
    }
}
