import Foundation
import SQLite3

// Compares cleanup models on the same dictations through WorkFlow's own
// pipeline, prompt and guard. See ../README.md, "Cleanup models".

struct Case: Codable {
    var id: String
    var text: String
    var mode: CleanupMode = .everyday
    var filterName: String?
    var filterInstructions: String?
    var filterID: UUID?
    var writesDigits = false
    var learned: [LearnedPreference] = []
    var trained: [String] = []
    var typed: [String] = []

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
    /// From handing over the recognized words to the final text.
    var seconds: Double
    /// `cleaned`, `partly_cleaned` or `original_kept`, as History saves it.
    var result: String
    var guardRejected: Bool
    var failure: String?
    /// The model's words after the guard, before WorkFlow removes "um".
    var reply: String?
    var text: String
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

/// Records each reply and stops before the run could pass its cost limit.
final class Recorder: TranscriptCleanupProviding {
    static var spentUSD = 0.0
    static let limitUSD = 0.01

    struct OverBudget: Error {}

    let model: Model
    private(set) var replies: [String] = []
    private(set) var guardRejected = false
    private(set) var failure: String?
    private(set) var overBudget = false

    init(_ model: Model) { self.model = model }

    var providerID: CleanupProviderID { model.provider.providerID }
    var timeout: TimeInterval { model.timeout }

    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        // One token per two bytes is more than either model counts for English.
        let ceiling = model.usd(
            input: (systemPrompt.utf8.count + transcript.utf8.count + 200) / 2,
            output: CleanupTokenBudget.outputTokenLimit(for: transcript, mode: filter.mode)
        )
        guard Self.spentUSD + ceiling <= Self.limitUSD else {
            overBudget = true
            throw OverBudget()
        }
        do {
            let result = try await model.provider.clean(transcript: transcript, systemPrompt: systemPrompt, filter: filter)
            if let input = result.inputTokens, let output = result.outputTokens {
                Self.spentUSD += model.usd(input: input, output: output)
            } else {
                Self.spentUSD += ceiling
            }
            replies.append(result.text)
            // A second try that worked leaves nothing refused.
            guardRejected = false
            failure = nil
            return result
        } catch {
            // A refused reply was still billed, and its tokens are not known here.
            Self.spentUSD += ceiling
            guardRejected = guardRejected || (error as? OpenAIChatCleanupError) == .unsafeRewrite
                || (error as? BedrockCleanupError) == .unsafeRewrite
            failure = error.localizedDescription
            throw error
        }
    }
}

func run(cases path: String, results: String) async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let amazon = environment["AWS_BEARER_TOKEN_BEDROCK"], let anthropic = environment["ANTHROPIC_API_KEY"] else {
        fail("Set AWS_BEARER_TOKEN_BEDROCK and ANTHROPIC_API_KEY for this process.")
    }
    let file = try JSONDecoder().decode(CaseFile.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    let configuration = BedrockCleanupConfiguration()
    let models = [
        Model(
            name: "nova-micro",
            inputUSDPerMillion: BedrockPricing.novaMicroInputUSDPerMillionTokens,
            outputUSDPerMillion: BedrockPricing.novaMicroOutputUSDPerMillionTokens,
            timeout: configuration.timeout,
            provider: BedrockCleanupProvider(service: .shared, apiKey: amazon, configuration: configuration)
        ),
        Model(
            name: AnthropicCleanupService.recommendedModelID, inputUSDPerMillion: 0.10, outputUSDPerMillion: 0.50,
            timeout: AppPreferences.shared.anthropicTimeoutSeconds,
            provider: AnthropicCleanupService(
                modelID: AnthropicCleanupService.recommendedModelID, apiKey: anthropic,
                timeout: AppPreferences.shared.anthropicTimeoutSeconds
            )
        ),
    ]
    guard FileManager.default.createFile(atPath: results, contents: nil, attributes: [.posixPermissions: 0o600]),
          let output = FileHandle(forWritingAtPath: results) else { fail("Cannot write \(results)") }

    for (index, item) in file.cases.enumerated() {
        // Each model goes first on half the cases.
        for model in index.isMultiple(of: 2) ? models : models.reversed() {
            // The app opens the connection as a dictation starts.
            if let origin = CleanupConnectionWarmer.origin(for: model.provider.providerID, preferences: .shared) {
                await withCheckedContinuation { done in
                    CleanupConnectionWarmer.warm(origin, on: CleanupConnectionWarmer.session(for: model.provider.providerID)) {
                        done.resume()
                    }
                }
            }
            let recorder = Recorder(model)
            let pipeline = TranscriptCleanupPipeline(
                isEnabled: { true },
                providerResolver: { recorder },
                vocabularyProvider: { file.vocabulary },
                appRuleProvider: { _ in nil },
                bedrockBudgetProvider: { nil },
                trainedRulesProvider: { _ in item.trained.map { CleanupTrainedRule(text: $0, file: "") } },
                typedRulesProvider: { _ in item.typed },
                autoConfigProvider: { nil },
                languageProvider: { "en" },
                failureRecorder: { _ in }
            )
            let clock = ContinuousClock()
            let start = clock.now
            let outcome = await pipeline.finalize(item.text, filterOverride: item.filter)
            let elapsed = start.duration(to: clock.now).components
            if recorder.overBudget { fail("Stopped at the cost limit before case \(index + 1).") }
            let row = Row(
                id: item.id, model: model.name,
                seconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18,
                result: outcome.disposition?.result.rawValue ?? "none",
                guardRejected: recorder.guardRejected, failure: recorder.failure,
                reply: recorder.replies.isEmpty ? nil : recorder.replies.joined(separator: " "),
                text: outcome.text, inputTokens: outcome.inputTokens, outputTokens: outcome.outputTokens
            )
            output.write(try JSONEncoder().encode(row) + Data([0x0A]))
        }
    }
}

/// Takes the newest dictations that hold a hesitation sound or a sentence
/// that starts like the end of the one before it. History is opened read-only.
func prepare(history: String, cases path: String, count: Int) throws {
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
        guard let id = uuid(0)?.uuidString, let words = text(1), words.count <= 4_000,
              words.range(of: hesitation, options: .regularExpression) != nil
                || words.range(of: pauseBreak, options: .regularExpression) != nil,
              HesitationFilter.applies(toLanguage: "auto", text: words),
              let mode = text(2).flatMap(CleanupMode.init) else { continue }
        var item = Case(id: id, text: words, mode: mode)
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

// AppPreferences migrates earlier settings on first use and saves this flag in
// a preferences file named for the program. Set in memory, it writes no file.
UserDefaults.standard.register(defaults: ["didMigratePreferencesToWorkFlow": true])

let arguments = CommandLine.arguments
switch arguments.dropFirst().first {
case "prepare" where arguments.count >= 4:
    try prepare(history: arguments[2], cases: arguments[3], count: arguments.count > 4 ? Int(arguments[4]) ?? 30 : 30)
case "run" where arguments.count == 4:
    try await run(cases: arguments[2], results: arguments[3])
default:
    fail("usage: compare-cleanup prepare <History file> <cases.json> [count] | run <cases.json> <results.jsonl>")
}
