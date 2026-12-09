import Darwin
import FluidAudio
import XCTest
@testable import OpenSuperWhisper

/// Opt-in measurement of Parakeet vocabulary boosting on a fixed set of
/// recordings: each recording is recognized through the engine's own
/// piece-by-piece path without boosting (`off`), with WorkFlow's dictation
/// settings (`dictation`), with those thresholds but FluidAudio's acoustic
/// rescue left on (`dictation-rescue`), and with FluidAudio's defaults
/// (`fluid-default`), interleaved, and
/// each call is written as one JSON line with its text and time. It also
/// writes the CTC model's load time and the process's memory before and
/// after. `Scripts/dictation-benchmark/score_vocabulary.py` scores the rows.
///
/// It skips unless `TEST_RUNNER_WF_BENCH_CORPUS` names a folder of 16 kHz
/// WAV files and `TEST_RUNNER_WF_BENCH_VOCAB` a vocabulary JSON file (a list
/// of `{spoken, replacement}`). FluidAudio reads the CTC model's tokenizer
/// only from its cache in the home folder, so this runs only with
/// `TEST_RUNNER_CFFIXED_USER_HOME` naming a scratch home, where the model is
/// downloaded, or on a disposable machine that sets
/// `TEST_RUNNER_WF_PARAKEET_DOWNLOAD=1`.
final class VocabularyBoostingBenchmarkTests: XCTestCase {
    private struct Row: Encodable {
        let cell: String
        let fixture: String
        let iteration: Int
        let audioSeconds: Double
        let wallSeconds: Double
        let rssBytes: UInt64
        let text: String
    }

    func testBoostingOffAndOn() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let corpusPath = environment["WF_BENCH_CORPUS"], let vocabularyPath = environment["WF_BENCH_VOCAB"] else {
            throw XCTSkip("Set TEST_RUNNER_WF_BENCH_CORPUS and TEST_RUNNER_WF_BENCH_VOCAB to measure vocabulary boosting")
        }
        try ParakeetFixture.requireV3()
        guard environment["WF_PARAKEET_DOWNLOAD"] == "1" || environment["CFFIXED_USER_HOME"] != nil else {
            throw XCTSkip("The CTC model goes to FluidAudio's cache in the home folder: set TEST_RUNNER_CFFIXED_USER_HOME to a scratch folder, or TEST_RUNNER_WF_PARAKEET_DOWNLOAD=1 on a disposable machine")
        }
        let iterations = Int(environment["WF_BENCH_ITERATIONS"] ?? "") ?? 3
        let corpus = URL(fileURLWithPath: corpusPath)
        let outURL = URL(fileURLWithPath: environment["WF_BENCH_OUT"] ?? corpusPath)
            .appendingPathComponent("vocabulary-\(environment["WF_BENCH_LABEL"] ?? "run").jsonl")
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        let output = try FileHandle(forWritingTo: outURL)
        defer { try? output.close() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func write(_ row: Row) {
            guard var data = try? encoder.encode(row) else { return }
            data.append(0x0A)
            output.write(data)
        }

        struct Item: Decodable { let spoken: String; let replacement: String }
        let entries = try JSONDecoder().decode([Item].self, from: Data(contentsOf: URL(fileURLWithPath: vocabularyPath)))
            .map { VocabularyEntry(spoken: $0.spoken, replacement: $0.replacement) }
        let terms = VocabularyTerms.preferred(entries)
        let files = try FileManager.default.contentsOfDirectory(at: corpus, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "wav" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertFalse(files.isEmpty)

        AppPreferences.shared.whisperLanguage = "en"
        let engine = FluidAudioEngine(modelVersion: "v3", modelDirectory: ParakeetFixture.directory, booster: nil, boostTerms: { nil })
        try await engine.initialize()
        let settings = Settings()
        // One recognition first, so the memory before boosting includes a
        // used Parakeet, as in the app after its first dictation.
        _ = try await engine.transcribeSegmented(FluidAudioEngine.segmentedSamples(of: files[0]), settings: settings, rescorer: nil)
        write(Row(cell: "memory-before-ctc", fixture: "-", iteration: 0, audioSeconds: 0, wallSeconds: 0,
                  rssBytes: Self.footprint(), text: ""))

        let directory = try await CtcModels.download(variant: .ctc110m)
        var start = ContinuousClock.now
        let models = try await CtcModels.load(from: directory, variant: .ctc110m)
        write(Row(cell: "ctc-load", fixture: "-", iteration: 0, audioSeconds: 0,
                  wallSeconds: Self.seconds(start.duration(to: .now)), rssBytes: Self.footprint(), text: ""))

        let vocabulary = ParakeetVocabularyBooster.vocabulary(terms)
        start = ContinuousClock.now
        let dictation = try await VocabularyBoostingSession(
            vocabulary: vocabulary, ctcModels: models, config: ParakeetVocabularyBooster.dictationConfig,
            thresholds: ParakeetVocabularyBooster.dictationThresholds
        )
        write(Row(cell: "session-build", fixture: "-", iteration: 0, audioSeconds: 0,
                  wallSeconds: Self.seconds(start.duration(to: .now)), rssBytes: Self.footprint(), text: ""))
        let dictationRescue = try await VocabularyBoostingSession(
            vocabulary: vocabulary, ctcModels: models, thresholds: ParakeetVocabularyBooster.dictationThresholds
        )
        let fluidDefault = try await VocabularyBoostingSession(vocabulary: vocabulary, ctcModels: models)

        let arms: [(String, (any PieceRescoring)?)] = [
            ("off", nil), ("dictation", dictation), ("dictation-rescue", dictationRescue), ("fluid-default", fluidDefault),
        ]
        for iteration in 0..<iterations {
            for file in files {
                let samples = try FluidAudioEngine.segmentedSamples(of: file)
                let audioSeconds = Double(samples.count) / 16_000
                for (cell, rescorer) in arms {
                    let start = ContinuousClock.now
                    let text = try await engine.transcribeSegmented(samples, settings: settings, rescorer: rescorer)
                    write(Row(cell: cell, fixture: file.deletingPathExtension().lastPathComponent, iteration: iteration,
                              audioSeconds: audioSeconds, wallSeconds: Self.seconds(start.duration(to: .now)),
                              rssBytes: Self.footprint(), text: text))
                }
            }
        }
        write(Row(cell: "memory-after", fixture: "-", iteration: 0, audioSeconds: 0, wallSeconds: 0,
                  rssBytes: Self.footprint(), text: ""))
    }

    /// The process's physical footprint, as Activity Monitor's Memory column shows it.
    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
