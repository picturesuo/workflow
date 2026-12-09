import FluidAudio
import Foundation

/// Rewrites one recognized piece where the audio supports a vocabulary term
/// better than the words Parakeet chose.
protocol PieceRescoring: Sendable {
    /// The piece's text with any supported vocabulary terms written in, or
    /// nil to keep `text`. `tokenTimings` are on the clock of `audioSamples`.
    func rescoredText(_ text: String, tokenTimings: [TokenTiming], audioSamples: [Float]) async -> String?
}

extension VocabularyBoostingSession: PieceRescoring {
    func rescoredText(_ text: String, tokenTimings: [TokenTiming], audioSamples: [Float]) async -> String? {
        // FluidAudio's exact preflight: without a candidate the CTC model
        // would change nothing, so most pieces skip running it.
        guard hasCTCRescoringCandidates(text: text, tokenTimings: tokenTimings) else { return nil }
        let output = await rescore(
            text: text, tokenTimings: tokenTimings, audioSamples: audioSamples
        )
        guard let output, output.wasModified else { return nil }
        return output.text
    }
}

/// Where the boosting model stands, for Settings.
enum VocabularyBoostingState: Equatable, Sendable {
    case idle
    case loading
    case ready
    case failed
}

/// Vocabulary boosting for the Parakeet engine: FluidAudio's CTC keyword
/// spotting, which runs a second, smaller model (Parakeet CTC 110M, about
/// 98 MB) over each piece's audio and puts a vocabulary term in place of the
/// words Parakeet heard only when the term scores better on that audio.
///
/// The CTC model loads once, on first use or when the setting is turned on;
/// until it has loaded, dictations are recognized without boosting rather
/// than wait for it. The rescorer for a list of terms is built once and kept
/// until the list changes.
actor VocabularyBooster<Models: Sendable> {
    typealias State = VocabularyBoostingState

    private let loadModels: @Sendable () async throws -> Models
    private let makeRescorer: @Sendable (Models, [VocabularyTerms.Term]) async throws -> any PieceRescoring
    private let onStateChange: @Sendable (State) -> Void
    private let now: @Sendable () -> Date

    private var models: Models?
    private var modelLoad: Task<Void, Never>?
    /// Raised by `release`, so a load that finishes afterward is dropped.
    private var generation = 0
    private var lastFailure: Date?
    private var cached: (terms: [VocabularyTerms.Term], rescorer: any PieceRescoring)?
    private var building: (terms: [VocabularyTerms.Term], task: Task<(any PieceRescoring)?, Never>)?
    private(set) var state: State = .idle {
        didSet { if state != oldValue { onStateChange(state) } }
    }

    /// After a failed load, a dictation tries again only after this long, so
    /// a Mac without a network is not asked to download at every dictation.
    /// Turning the setting on tries again at once.
    static var retryAfterFailure: TimeInterval { 300 }

    init(
        loadModels: @escaping @Sendable () async throws -> Models,
        makeRescorer: @escaping @Sendable (Models, [VocabularyTerms.Term]) async throws -> any PieceRescoring,
        onStateChange: @escaping @Sendable (State) -> Void = { _ in },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.loadModels = loadModels
        self.makeRescorer = makeRescorer
        self.onStateChange = onStateChange
        self.now = now
    }

    /// Starts loading the CTC model unless it is loaded or loading.
    func prepare() {
        startLoading(force: true)
    }

    /// Drops the model and every rescorer, so turning boosting off frees
    /// their memory. A later use loads the model again.
    func release() {
        generation += 1
        modelLoad?.cancel()
        modelLoad = nil
        models = nil
        cached = nil
        building = nil
        lastFailure = nil
        state = .idle
    }

    /// Waits for a load in progress; for tests and the benchmark.
    func waitForLoad() async {
        await modelLoad?.value
    }

    /// The rescorer for `terms`, or nil when there are none or the CTC model
    /// has not loaded yet; a model not loaded starts loading, so a later
    /// dictation is boosted.
    func rescorer(for terms: [VocabularyTerms.Term]) async -> (any PieceRescoring)? {
        guard !terms.isEmpty else { return nil }
        guard let models else {
            startLoading(force: false)
            return nil
        }
        if let cached, cached.terms == terms { return cached.rescorer }
        if let building, building.terms == terms { return await building.task.value }
        let makeRescorer = makeRescorer
        let generation = generation
        let task = Task<(any PieceRescoring)?, Never> {
            do {
                return try await makeRescorer(models, terms)
            } catch {
                print("Vocabulary boosting could not use these terms; recognizing without it.")
                return nil
            }
        }
        building = (terms, task)
        let rescorer = await task.value
        guard generation == self.generation else { return nil }
        if building?.terms == terms {
            building = nil
            cached = rescorer.map { (terms, $0) }
        }
        return rescorer
    }

    private func startLoading(force: Bool) {
        guard models == nil, modelLoad == nil else { return }
        if !force, let lastFailure, now().timeIntervalSince(lastFailure) < Self.retryAfterFailure { return }
        state = .loading
        let loadModels = loadModels
        let generation = generation
        modelLoad = Task {
            do {
                let loaded = try await loadModels()
                self.finishLoading(loaded, generation: generation)
            } catch {
                self.failLoading(generation: generation)
            }
        }
    }

    private func finishLoading(_ loaded: Models, generation: Int) {
        guard generation == self.generation else { return }
        models = loaded
        modelLoad = nil
        lastFailure = nil
        state = .ready
    }

    private func failLoading(generation: Int) {
        guard generation == self.generation else { return }
        modelLoad = nil
        lastFailure = now()
        state = .failed
        print("Vocabulary boosting model could not be loaded; recognizing without it.")
    }
}

/// The booster Parakeet uses, with FluidAudio's CTC model in its own cache.
typealias ParakeetVocabularyBooster = VocabularyBooster<CtcModels>

extension VocabularyBooster where Models == CtcModels {
    /// Thresholds for dictation, where a correctly heard word replaced costs
    /// more than a term missed: the term must win on the audio alone (no
    /// added weight), and a term found by comparing spellings must resemble
    /// the words it replaces at least 0.7. FluidAudio's own defaults (weight
    /// 4.5, similarity 0.5 to 0.6) are tuned for recall and, on its dictation
    /// clips, replaced three correctly heard words that these thresholds kept
    /// (FluidAudio issue #967).
    static var dictationThresholds: VocabularyBoostingSession.Thresholds {
        VocabularyBoostingSession.Thresholds(cbw: 0, minSimilarity: 0.7)
    }

    /// FluidAudio's rescorer with its acoustic rescue turned off. For a list
    /// of 10 or fewer terms the rescue places a term wherever the CTC model
    /// hears one, with no similarity floor, and Parakeet writes numbers as
    /// digits, so on the benchmark it put terms over spoken numbers ("60
    /// miles" became "Postgres"). Above 10 terms the rescue never runs.
    /// docs/perf/vocabulary-boosting.md has the numbers.
    static var dictationConfig: VocabularyRescorer.Config {
        VocabularyRescorer.Config(spotterRescueEnabled: false)
    }

    /// The rescorer dictation uses; the benchmark measures this same one.
    static func dictationSession(
        terms: [VocabularyTerms.Term],
        models: CtcModels,
        thresholds: VocabularyBoostingSession.Thresholds = dictationThresholds
    ) async throws -> VocabularyBoostingSession {
        try await VocabularyBoostingSession(
            vocabulary: vocabulary(terms), ctcModels: models, config: dictationConfig, thresholds: thresholds
        )
    }

    static func vocabulary(_ terms: [VocabularyTerms.Term]) -> CustomVocabularyContext {
        CustomVocabularyContext(terms: terms.map { term in
            CustomVocabularyTerm(text: term.text, aliases: term.heardAs.isEmpty ? nil : term.heardAs)
        })
    }

    static func parakeet(
        thresholds: VocabularyBoostingSession.Thresholds = dictationThresholds,
        onStateChange: @escaping @Sendable (State) -> Void = { _ in }
    ) -> ParakeetVocabularyBooster {
        ParakeetVocabularyBooster(
            loadModels: { try await CtcModels.downloadAndLoad(variant: .ctc110m) },
            makeRescorer: { models, terms in
                try await dictationSession(terms: terms, models: models, thresholds: thresholds)
            },
            onStateChange: onStateChange
        )
    }
}

/// Whether vocabulary boosting is on, and the state of its model, for
/// Settings.
@MainActor
final class VocabularyBoosting: ObservableObject {
    static let shared = VocabularyBoosting()

    @Published private(set) var state: VocabularyBoostingState = .idle

    /// The one booster every Parakeet engine shares, so the CTC model is
    /// loaded once however often the engine reloads.
    nonisolated static let booster: ParakeetVocabularyBooster = .parakeet(onStateChange: { state in
        Task { @MainActor in VocabularyBoosting.shared.state = state }
    })

    /// The terms to boost, or nil when boosting is off.
    nonisolated static func currentTerms() -> [VocabularyTerms.Term]? {
        guard AppPreferences.shared.vocabularyBoostingEnabled else { return nil }
        return VocabularyTerms.preferred(VocabularyStore.load())
    }

    var isEnabled: Bool {
        get { AppPreferences.shared.vocabularyBoostingEnabled }
        set {
            objectWillChange.send()
            AppPreferences.shared.vocabularyBoostingEnabled = newValue
            if !newValue {
                Task { await Self.booster.release() }
            } else if AppPreferences.shared.selectedEngine == "fluidaudio", Self.currentTerms()?.isEmpty == false {
                Task { await Self.booster.prepare() }
            }
        }
    }
}
