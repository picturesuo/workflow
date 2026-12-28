import Foundation
import SQLite3

// Compares cleanup models on the same dictations through WorkFlow's own
// pipeline, prompt and guard. See ../README.md, "Cleanup models".

struct Case: Codable {
    var id: String
    var text: String
    /// The text as live recognition heard it, piece by piece, which `early`
    /// offers as it would while the person speaks. Joined with spaces, they
    /// are the text every setup cleans.
    var pieces: [String]?
    var mode: CleanupMode = .everyday
    var filterName: String?
    var filterInstructions: String?
    var filterID: UUID?
    var writesDigits = false
    var learned: [LearnedPreference] = []
    var trained: [String] = []
    var typed: [String] = []
    /// Leaves the words out of this case's rows.
    var countsOnly: Bool?

    var filter: CleanupFilterSnapshot {
        CleanupFilterSnapshot(
            mode: mode, customName: filterName, customInstructions: filterInstructions,
            customID: filterID, customWritesDigits: writesDigits, learned: learned
        )
    }
}

struct CaseFile: Codable {
    var vocabulary: [VocabularyEntry]
    var cases: [Case]
}

struct Row: Encodable {
    var id: String
    var model: String
    /// The most characters sent in one part.
    var partSize: Int
    /// True when parts went out as the pieces were heard, before the release.
    var early: Bool
    /// Parts sent before the release.
    var sentEarly: Int
    /// From handing over the recognized words, at the release, to the final text.
    var seconds: Double
    /// `cleaned`, `partly_cleaned` or `original_kept`, as History saves it.
    var result: String
    var parts: Int
    var keptParts: Int
    var retries: Int
    var words: Int
    /// The spoken words in the parts that came back.
    var cleanedWords: Int
    var guardRejected: Bool
    var failure: String?
    /// The model's words after the guard, before WorkFlow removes "um".
    var reply: String?
    var text: String?
    var inputTokens: Int?
    var outputTokens: Int?
}

struct Model {
    let name: String
    let inputUSDPerMillion: Double
    let outputUSDPerMillion: Double
    let timeout: TimeInterval
    let provider: any TranscriptCleanupProviding

    func usd(input: Int, output: Int) -> Double {
        (Double(input) * inputUSDPerMillion + Double(output) * outputUSDPerMillion) / 1_000_000
    }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

/// Records each part's reply and stops before the run could pass its cost
/// limit. Parts arrive side by side, so everything it writes is locked.
final class Recorder: TranscriptCleanupProviding, @unchecked Sendable {
    struct Part {
        var reply: String?
        var guardRejected = false
        var failure: String?
    }

    struct OverBudget: Error {}

    static let limitUSD = 0.10
    private static let lock = NSLock()
    /// Spent so far, with each request on its way counted at its ceiling.
    private static var spentUSD = 0.0

    let model: Model
    let partCharacterLimit: Int
    private var recorded: [String: Part] = [:]
    /// Each part's words, in the order they were first sent.
    private var order: [String] = []
    private var stopped = false

    init(_ model: Model, partSize: Int) {
        self.model = model
        partCharacterLimit = partSize
    }

    var providerID: CleanupProviderID { model.provider.providerID }
    var timeout: TimeInterval { model.timeout }
    /// How each part ended, by its words.
    var parts: [String: Part] { Self.lock.withLock { recorded } }
    var sent: [String] { Self.lock.withLock { order } }
    var overBudget: Bool { Self.lock.withLock { stopped } }

    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        // One token per two bytes is more than either model counts for English.
        let ceiling = model.usd(
            input: (systemPrompt.utf8.count + transcript.utf8.count + 200) / 2,
            output: CleanupTokenBudget.outputTokenLimit(for: transcript, mode: filter.mode)
        )
        try Self.lock.withLock {
            guard Self.spentUSD + ceiling <= Self.limitUSD else {
                stopped = true
                throw OverBudget()
            }
            Self.spentUSD += ceiling
            if !order.contains(transcript) { order.append(transcript) }
        }
        do {
            let result = try await model.provider.clean(transcript: transcript, systemPrompt: systemPrompt, filter: filter)
            Self.lock.withLock {
                if let input = result.inputTokens, let output = result.outputTokens {
                    Self.spentUSD += model.usd(input: input, output: output) - ceiling
                }
                // A second try that worked leaves nothing refused.
                recorded[transcript] = Part(reply: result.text)
            }
            return result
        } catch {
            // A refused reply was still billed, and its tokens are not known
            // here, so its ceiling stays counted.
            Self.lock.withLock {
                var part = recorded[transcript] ?? Part()
                part.guardRejected = part.guardRejected || (error as? OpenAIChatCleanupError) == .unsafeRewrite
                    || (error as? BedrockCleanupError) == .unsafeRewrite
                part.failure = error.localizedDescription
                recorded[transcript] = part
            }
            throw error
        }
    }
}

/// How one run sends a dictation: its part size, nil for the model's own as
/// in the app, and whether its parts go out while the pieces are heard.
struct Setup {
    var partSize: Int?
    var early: Bool

    /// `own`, a number of characters, or either after `early`, such as `early900`.
    init?(_ name: String) {
        early = name.hasPrefix("early")
        let size = early ? String(name.dropFirst(5)) : name
        if size.isEmpty || size == "own" {
            partSize = nil
        } else if let value = Int(size) {
            partSize = value
        } else {
            return nil
        }
    }
}

/// Speaking pace for `early`, as Parakeet's pieces of 6 to 14 s hold 15 to 35 words.
let wordsPerSecond = 2.5

/// How long after a piece starts the app recognizes it, in seconds.
let pieceWait = Double(SpeechSegmenter().holdSamples) / Double(SpeechSegmenter.sampleRate)

/// Runs the models whose key is set.
func run(cases path: String, results: String, setups requested: [Setup]) async throws {
    let environment = ProcessInfo.processInfo.environment
    let amazon = environment["AWS_BEARER_TOKEN_BEDROCK"]
    let anthropic = environment["ANTHROPIC_API_KEY"]
    guard amazon != nil || anthropic != nil else {
        fail("Set AWS_BEARER_TOKEN_BEDROCK, ANTHROPIC_API_KEY or both for this process.")
    }
    let file = try JSONDecoder().decode(CaseFile.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    let configuration = BedrockCleanupConfiguration()
    var models: [Model] = []
    if let amazon {
        models.append(Model(
            name: "nova-micro",
            inputUSDPerMillion: BedrockPricing.novaMicroInputUSDPerMillionTokens,
            outputUSDPerMillion: BedrockPricing.novaMicroOutputUSDPerMillionTokens,
            timeout: configuration.timeout,
            provider: BedrockCleanupService(apiKey: amazon, configuration: configuration)
        ))
    }
    if let anthropic {
        models.append(Model(
            name: AnthropicCleanupService.recommendedModelID, inputUSDPerMillion: 0.10, outputUSDPerMillion: 0.50,
            timeout: AppPreferences.shared.anthropicTimeoutSeconds,
            provider: AnthropicCleanupService(
                modelID: AnthropicCleanupService.recommendedModelID, apiKey: anthropic,
                timeout: AppPreferences.shared.anthropicTimeoutSeconds
            )
        ))
    }
    guard FileManager.default.createFile(atPath: results, contents: nil, attributes: [.posixPermissions: 0o600]),
          let output = FileHandle(forWritingAtPath: results) else { fail("Cannot write \(results)") }

    let setups = models.flatMap { model in
        requested.map { setup in
            let own = setup.early ? model.provider.earlyPartCharacterLimit : model.provider.partCharacterLimit
            return (model: model, partSize: setup.partSize ?? own, early: setup.early)
        }
    }
    for (index, item) in file.cases.enumerated() {
        let text = item.pieces?.joined(separator: " ") ?? item.text
        // The order reverses on every other case, so no setup is always first.
        for (model, partSize, early) in index.isMultiple(of: 2) ? setups : setups.reversed() {
            // The app opens the connection as a dictation starts.
            if let origin = CleanupConnectionWarmer.origin(for: model.provider.providerID, preferences: .shared) {
                await withCheckedContinuation { done in
                    CleanupConnectionWarmer.warm(origin, on: .cleanup) {
                        done.resume()
                    }
                }
            }
            let recorder = Recorder(model, partSize: partSize)
            let pipeline = TranscriptCleanupPipeline(
                isEnabled: { true },
                providerResolver: { recorder },
                vocabularyProvider: { file.vocabulary },
                bedrockBudgetProvider: { nil },
                filterProvider: { item.filter },
                trainedRulesProvider: { _ in item.trained.map { CleanupTrainedRule(text: $0, file: "") } },
                typedRulesProvider: { _ in item.typed },
                autoConfigProvider: { nil },
                languageProvider: { "en" },
                failureRecorder: { _ in },
                selectedProviderID: { recorder.providerID },
                isOnThisMac: { false }
            )
            // The key is released once every piece is said. The app recognizes
            // a piece only when the recording reaches `pieceWait` past its
            // start, so a piece is offered then, and a piece whose time comes
            // after the release is left to the release, as in the app.
            var earlyCleanup: EarlyCleanup?
            if early, let pieces = item.pieces {
                earlyCleanup = pipeline.beginEarlyCleanup { nil }
                let said = pieces.map { Double($0.split(whereSeparator: \.isWhitespace).count) / wordsPerSecond }
                let release = said.reduce(0, +)
                let talking = ContinuousClock.now
                var start = 0.0
                for count in pieces.indices.dropLast() {
                    let recognized = start + pieceWait
                    start += said[count]
                    guard recognized < release else { break }
                    try await Task.sleep(until: talking + .seconds(recognized))
                    await earlyCleanup?.offer(pieces.prefix(count + 1).joined(separator: " "))
                }
                try await Task.sleep(until: talking + .seconds(release))
            }
            let sentEarly = await earlyCleanup?.partsSent ?? 0
            let clock = ContinuousClock()
            let start = clock.now
            let outcome = await pipeline.finalize(text, early: earlyCleanup)
            let elapsed = start.duration(to: clock.now).components
            if recorder.overBudget { fail("Stopped at the cost limit before case \(index + 1).") }
            let recorded = recorder.parts
            let sent = recorder.sent
            let replies = sent.compactMap { recorded[$0]?.reply }
            func words(_ parts: [String]) -> Int { parts.reduce(0) { $0 + $1.split(whereSeparator: \.isWhitespace).count } }
            let row = Row(
                id: item.id, model: model.name, partSize: partSize, early: early,
                sentEarly: sentEarly,
                seconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18,
                result: outcome.disposition?.result.rawValue ?? "none",
                parts: sent.count, keptParts: outcome.disposition?.failedChunks ?? 0, retries: outcome.disposition?.retries ?? 0,
                words: words(sent), cleanedWords: words(sent.filter { recorded[$0]?.reply != nil }),
                guardRejected: recorded.values.contains(where: \.guardRejected),
                failure: sent.lazy.compactMap { recorded[$0]?.failure }.first,
                reply: item.countsOnly == true || replies.isEmpty ? nil : replies.joined(separator: " "),
                text: item.countsOnly == true ? nil : outcome.text,
                inputTokens: outcome.inputTokens, outputTokens: outcome.outputTokens
            )
            output.write(try JSONEncoder().encode(row) + Data([0x0A]))
        }
    }
}

/// Takes the newest dictations that hold a hesitation sound or a sentence
/// that starts like the end of the one before it, or with `failed` the newest
/// that kept their words as spoken because no reply could be used, whose rows
/// then hold counts only. History is opened read-only.
func prepare(history: String, cases path: String, count: Int, failed: Bool) throws {
    guard let defaults = UserDefaults(suiteName: AppIdentity.bundleIdentifier) else { fail("No WorkFlow preferences.") }
    let vocabulary = defaults.data(forKey: "personalVocabularyData")
        .flatMap { try? JSONDecoder().decode([VocabularyEntry].self, from: $0) } ?? []

    var database: OpaquePointer?
    guard sqlite3_open_v2(history, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { fail("Cannot open History.") }
    defer { sqlite3_close(database) }
    let query = """
        SELECT r.id, COALESCE(s.cleanupInputText, s.recognizerText), s.selectedMode, s.filterName, s.filterInstructions,
               s.filterID, s.filterWritesDigits, s.learnedPreferences
        FROM recordings r JOIN dictation_sources s ON s.recordingID = r.id
        WHERE r.mode = 'dictation' AND r.status = 'completed' AND r.cleanupRequested = 1
        \(failed ? "AND json_extract(r.cleanupDisposition, '$.result') = 'original_kept' AND json_extract(r.cleanupDisposition, '$.reason') = 'unusable_reply'" : "")
        ORDER BY r.timestamp DESC
        """
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else {
        fail("Cannot read History: \(String(cString: sqlite3_errmsg(database)))")
    }
    defer { sqlite3_finalize(statement) }
    func text(_ column: Int32) -> String? { sqlite3_column_text(statement, column).map { String(cString: $0) } }
    func uuid(_ column: Int32) -> UUID? {
        guard sqlite3_column_type(statement, column) == SQLITE_BLOB, sqlite3_column_bytes(statement, column) == 16,
              let bytes = sqlite3_column_blob(statement, column) else { return text(column).flatMap(UUID.init) }
        return UUID(uuid: bytes.loadUnaligned(as: uuid_t.self))
    }

    let hesitation = #"(?i)\b(?:um+|uh+m?|erm+|hm+)\b"#
    let pauseBreak = #"[.!?…]\s+(?:And|But|So|Because|Or|Like|Which|Then|To|For|With|Of|In|On|That)\b"#
        + #"|\b(?:the|a|an|to|of|and|or|but|for|with|like|is|my|your|that|if)[.!?…]\s"#
    var cases: [Case] = []
    while cases.count < count, sqlite3_step(statement) == SQLITE_ROW {
        guard let id = uuid(0)?.uuidString, let words = text(1),
              failed || words.count <= 4_000 && (words.range(of: hesitation, options: .regularExpression) != nil
                || words.range(of: pauseBreak, options: .regularExpression) != nil),
              HesitationFilter.applies(toLanguage: "auto", text: words),
              let mode = text(2).flatMap(CleanupMode.init) else { continue }
        var item = Case(id: id, text: words, mode: mode)
        if failed { item.countsOnly = true }
        item.filterName = text(3)
        item.filterInstructions = text(4)
        item.filterID = uuid(5)
        item.writesDigits = sqlite3_column_int(statement, 6) != 0
        item.learned = (text(7)?.data(using: .utf8)).flatMap { try? JSONDecoder().decode([LearnedPreference].self, from: $0) } ?? []
        item.trained = FilterTrainingStore.activeRules(for: item.filter, in: defaults).map(\.text)
        item.typed = TypedRuleStore.rules(for: item.filter, in: defaults)
        cases.append(item)
    }
    let data = try JSONEncoder().encode(CaseFile(vocabulary: vocabulary, cases: cases))
    guard FileManager.default.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o600]) else {
        fail("Cannot write \(path)")
    }
    print("\(cases.count) dictations, \(vocabulary.count) words")
}

// AppPreferences migrates earlier settings on first use and saves these in a
// preferences file named for the program. Set in memory, they write no file.
UserDefaults.standard.register(defaults: [
    "didMigratePreferencesToWorkFlow": true, ProviderUsageStore.cleanupStartKey: Date(),
])

let arguments = CommandLine.arguments
switch arguments.dropFirst().first {
case "prepare" where arguments.count >= 4:
    try prepare(
        history: arguments[2], cases: arguments[3],
        count: arguments.count > 4 ? Int(arguments[4]) ?? 30 : 30, failed: arguments.last == "failed"
    )
case "run" where arguments.count >= 4:
    let names = arguments.count > 4 ? Array(arguments[4...]) : ["own"]
    let setups = names.compactMap(Setup.init)
    guard setups.count == names.count else { fail("A setup is own, a number of characters, or either after early.") }
    try await run(cases: arguments[2], results: arguments[3], setups: setups)
default:
    fail("usage: compare-cleanup prepare <History file> <cases.json> [count] [failed] | run <cases.json> <results.jsonl> [setup ...]")
}
