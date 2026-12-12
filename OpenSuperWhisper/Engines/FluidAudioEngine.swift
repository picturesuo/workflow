import Foundation
import AVFoundation
import FluidAudio

class FluidAudioEngine: TranscriptionEngine {
    var engineName: String { "FluidAudio" }

    /// Longer recordings, such as meetings, use FluidAudio's long-form path,
    /// which reads from disk instead of holding the audio in memory.
    static let segmentedLimitSeconds: Double = 20 * 60
    /// The pieces of a finished file are recognized this many at a time, as
    /// FluidAudio's own long-form path does.
    static let pieceConcurrency = 4

    private var asrManager: AsrManager?
    /// Recognizers sharing the loaded models, for pieces recognized at once.
    private var pieceManagers: [AsrManager] = []
    /// Recognizers of their own for speech a person is waiting for, so the
    /// pieces of queued audio never hold it up.
    private var liveManagers: [AsrManager] = []
    private var asrModels: AsrModels?
    private var isCancelled = false
    private var transcriptionTask: Task<String, Error>?
    private var progressTask: Task<Void, Never>?

    var onProgressUpdate: (@Sendable (Float) -> Void)?

    var isModelLoaded: Bool {
        asrManager != nil
    }

    /// The Parakeet version this engine loads, fixed when it is made so a
    /// preference changed during the load cannot swap the model under the
    /// reservation that protects it.
    let modelVersion: String
    /// FluidAudio's own cache when nil; tests give a private copy.
    private let modelDirectory: URL?
    /// Writes vocabulary terms in where the audio supports them better than
    /// the words heard; nil never boosts.
    private let booster: ParakeetVocabularyBooster?
    /// The terms to boost, read as each recognition starts; nil when
    /// boosting is off.
    private let boostTerms: @Sendable () -> [VocabularyTerms.Term]?

    init(
        modelVersion: String = AppPreferences.shared.fluidAudioModelVersion,
        modelDirectory: URL? = nil,
        booster: ParakeetVocabularyBooster? = VocabularyBoosting.booster,
        boostTerms: @escaping @Sendable () -> [VocabularyTerms.Term]? = { VocabularyBoosting.currentTerms() }
    ) {
        self.modelVersion = modelVersion
        self.modelDirectory = modelDirectory
        self.booster = booster
        self.boostTerms = boostTerms
    }

    /// The rescorer this recognition uses, or nil when boosting is off, the
    /// vocabulary is empty or the CTC model has not loaded yet.
    func vocabularyRescorer() async -> (any PieceRescoring)? {
        guard let booster, let terms = boostTerms(), !terms.isEmpty else { return nil }
        return await booster.rescorer(for: terms)
    }

    func initialize() async throws {
        let version: AsrModelVersion = modelVersion == "v2" ? .v2 : .v3

        try await load(try await AsrModels.downloadAndLoad(to: modelDirectory, version: version))
    }

    /// Takes models that are already loaded, so nothing is downloaded.
    func load(_ models: AsrModels) async throws {
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)

        asrManager = manager
        asrModels = models
        pieceManagers = [manager] + (1..<Self.pieceConcurrency).map { _ in AsrManager(config: .default, models: models) }
        liveManagers = (0..<Self.pieceConcurrency).map { _ in AsrManager(config: .default, models: models) }
        if let booster, let terms = boostTerms(), !terms.isEmpty {
            await booster.prepare()
        }
    }

    /// What one recognition runs on. Two recognitions at once share no
    /// recognizer, progress report or cancellation.
    private struct Run {
        let managers: [AsrManager]
        let onProgress: (@Sendable (Float) -> Void)?
        let isCancelled: () -> Bool
    }

    /// The run of queued audio: the shared recognizers, with the progress
    /// and the cancellation `cancelTranscription` reaches.
    private var queueRun: Run {
        Run(
            managers: pieceManagers.isEmpty ? [asrManager].compactMap { $0 } : pieceManagers,
            onProgress: onProgressUpdate,
            isCancelled: { [weak self] in self?.isCancelled ?? true }
        )
    }

    func transcribeAudio(url: URL, settings: Settings) async throws -> String {
        guard asrManager != nil else {
            throw TranscriptionError.contextInitializationFailed
        }

        isCancelled = false

        // Notify start
        onProgressUpdate?(0.02)

        guard !isCancelled else {
            throw CancellationError()
        }

        let text = try await recognize(url, settings: settings, run: queueRun)

        guard !isCancelled else {
            throw CancellationError()
        }

        onProgressUpdate?(1.0)
        return Self.postprocess(text, settings: settings)
    }

    func transcribeLiveAudio(url: URL, settings: Settings) async throws -> String {
        guard !liveManagers.isEmpty else {
            throw TranscriptionError.contextInitializationFailed
        }
        let run = Run(managers: liveManagers, onProgress: nil, isCancelled: { false })
        return Self.postprocess(try await recognize(url, settings: settings, run: run), settings: settings)
    }

    private func recognize(_ url: URL, settings: Settings, run: Run) async throws -> String {
        let audioFile = try AVAudioFile(forReading: url)
        let seconds = Double(audioFile.length) / audioFile.processingFormat.sampleRate
        if seconds > Self.segmentedLimitSeconds {
            return try await transcribeLongForm(url: url, settings: settings, run: run)
        }
        return try await transcribeSegmented(
            Self.segmentedSamples(of: url), settings: settings, rescorer: await vocabularyRescorer(), run: run
        )
    }

    /// The 16 kHz samples the segmented path recognizes: the mix of a
    /// recording with several channels, and a one-channel recording as it is.
    static func segmentedSamples(of url: URL) throws -> [Float] {
        if let plan = try SpeechAudioReader.channelPlan(for: url) {
            return try SpeechAudioReader.speechSamples(of: url, plan: plan)
        }
        return try AudioConverter().resampleAudioFile(url)
    }

    /// Starts recognizing a dictation that is still being recorded to `url`,
    /// or returns nil when this engine has no model loaded.
    func makeLiveTranscription(audioAt url: URL, settings: Settings, onEnd: (@Sendable () -> Void)? = nil) -> LiveTranscription? {
        guard asrManager != nil, let asrModels else { return nil }
        let manager = AsrManager(config: .default, models: asrModels)
        // Built while the person speaks, so the first piece does not wait for it.
        let rescorer = Task { await self.vocabularyRescorer() }
        let transcriber = makeTranscriber(manager: manager, settings: settings, rescorer: rescorer)
        return LiveTranscription(
            reader: GrowingWAVReader(url: url),
            transcriber: transcriber,
            engine: self,
            language: settings.selectedLanguage,
            onEnd: onEnd
        )
    }

    /// Recognizes a finished recording piece by piece, several pieces at a
    /// time. The pieces and their texts are those live recognition makes.
    func transcribeSegmented(
        _ samples: [Float], settings: Settings, rescorer: (any PieceRescoring)?
    ) async throws -> String {
        try await transcribeSegmented(samples, settings: settings, rescorer: rescorer, run: queueRun)
    }

    private func transcribeSegmented(
        _ samples: [Float], settings: Settings, rescorer: (any PieceRescoring)?, run: Run
    ) async throws -> String {
        var segmenter = SpeechSegmenter()
        var pieces = segmenter.append(samples)
        if let last = segmenter.finish() { pieces.append(last) }
        let managers = run.managers
        let languageHint = Language(rawValue: settings.selectedLanguage)
        let onProgress = run.onProgress
        var texts = [String](repeating: "", count: pieces.count)
        var done = 0
        try await withThrowingTaskGroup(of: (index: Int, slot: Int, text: String).self) { group in
            var next = 0
            func add(slot: Int) {
                guard next < pieces.count else { return }
                let index = next
                let piece = Array(samples[pieces[index]])
                let manager = managers[slot]
                next += 1
                group.addTask {
                    (index, slot, try await Self.recognize(piece, manager: manager, language: languageHint, rescorer: rescorer))
                }
            }
            for slot in managers.indices { add(slot: slot) }
            while let finished = try await group.next() {
                if run.isCancelled() { throw CancellationError() }
                texts[finished.index] = finished.text
                done += 1
                onProgress?(0.05 + Float(done) / Float(pieces.count) * 0.90)
                // The recognizer that finished takes the next piece.
                add(slot: finished.slot)
            }
        }
        return SegmentedTranscriber.join(texts)
    }

    /// Follows a recording as it is written, one piece at a time.
    private func makeTranscriber(
        manager: AsrManager, settings: Settings, rescorer: Task<(any PieceRescoring)?, Never>
    ) -> SegmentedTranscriber {
        let languageHint = Language(rawValue: settings.selectedLanguage)
        return SegmentedTranscriber { piece, _ in
            try await Self.recognize(piece, manager: manager, language: languageHint, rescorer: await rescorer.value)
        }
    }

    /// One piece in Parakeet's single 15 s window.
    private static func recognize(
        _ piece: [Float], manager: AsrManager, language: Language?, rescorer: (any PieceRescoring)?
    ) async throws -> String {
        try Task.checkCancellation()
        let minimumSamples = ASRConstants.minimumRequiredSamples(forSampleRate: SpeechSegmenter.sampleRate)
        var samples = piece
        if samples.count < minimumSamples {
            // A last piece can be a sliver after a cut; silence pads it.
            samples += [Float](repeating: 0, count: minimumSamples - samples.count)
        }
        // FluidAudio 0.15+ requires an explicit decoder state per window.
        var decoderState = try TdtDecoderState(decoderLayers: await manager.decoderLayerCount)
        // Parakeet v3 can use the selected language as a script constraint.
        // Passing it prevents acoustically similar tokens from another script
        // from winning while preserving automatic behavior for unsupported IDs.
        let result = try await manager.transcribe(samples, decoderState: &decoderState, language: language)
        guard let rescorer, let timings = result.tokenTimings, !timings.isEmpty else { return result.text }
        try Task.checkCancellation()
        // The timings start at the piece's first sample, the clock of `samples`.
        return await rescorer.rescoredText(result.text, tokenTimings: timings, audioSamples: samples) ?? result.text
    }

    private func transcribeLongForm(url: URL, settings: Settings, run: Run) async throws -> String {
        // FluidAudio's long-form path takes only a file and reads its first
        // channel, so a recording with several channels reaches it as a
        // 16 kHz mix, which it reads in place.
        guard let plan = try SpeechAudioReader.channelPlan(for: url) else {
            return try await transcribeLongFormFile(url, settings: settings, run: run)
        }
        let mixURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("workflow-speech-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: mixURL) }
        try SpeechAudioReader.writeSpeechFile(of: url, plan: plan, to: mixURL)
        return try await transcribeLongFormFile(mixURL, settings: settings, run: run)
    }

    private func transcribeLongFormFile(_ url: URL, settings: Settings, run: Run) async throws -> String {
        guard let asrManager = run.managers.first else {
            throw TranscriptionError.contextInitializationFailed
        }
        // Follows FluidAudio's transcriptionProgressStream for a run that
        // reports progress; `cancelTranscription` ends it through `progressTask`.
        let monitor = run.onProgress.map { onProgress in
            Task {
                do {
                    // Get the real progress stream from FluidAudio
                    let progressStream = await asrManager.transcriptionProgressStream

                    for try await progress in progressStream {
                        guard !Task.isCancelled, !run.isCancelled() else { break }

                        // FluidAudio reports 0.0-1.0, we map to 0.05-0.95
                        let scaledProgress = 0.05 + Float(progress) * 0.90

                        await MainActor.run {
                            onProgress(scaledProgress)
                        }
                    }
                } catch {
                    // Stream finished or error
                }
            }
        }
        if let monitor {
            progressTask?.cancel()
            progressTask = monitor
        }

        defer {
            if let monitor {
                monitor.cancel()
                progressTask = nil
            }
        }

        // FluidAudio 0.15+ requires an explicit decoder state per transcription.
        var decoderState = try TdtDecoderState(decoderLayers: await asrManager.decoderLayerCount)
        let languageHint = Language(rawValue: settings.selectedLanguage)
        let result = try await asrManager.transcribe(
            url,
            decoderState: &decoderState,
            language: languageHint
        )
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func postprocess(_ text: String, settings: Settings) -> String {
        var processedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if settings.shouldApplyAsianAutocorrect && !processedText.isEmpty {
            processedText = AutocorrectWrapper.format(processedText)
        }
        return processedText
    }

    func cancelTranscription() {
        isCancelled = true
        progressTask?.cancel()
        progressTask = nil
        transcriptionTask?.cancel()
        transcriptionTask = nil
    }

    func getSupportedLanguages() -> [String] {
        LanguageUtil.supportedLanguages(
            engine: "fluidaudio",
            fluidAudioModelVersion: AppPreferences.shared.fluidAudioModelVersion
        )
    }
}
