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

        let models = try await AsrModels.downloadAndLoad(to: modelDirectory, version: version)
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)

        asrManager = manager
        asrModels = models
        pieceManagers = [manager] + (1..<Self.pieceConcurrency).map { _ in AsrManager(config: .default, models: models) }
        if let booster, let terms = boostTerms(), !terms.isEmpty {
            await booster.prepare()
        }
    }

    func transcribeAudio(url: URL, settings: Settings) async throws -> String {
        guard let asrManager = asrManager else {
            throw TranscriptionError.contextInitializationFailed
        }

        isCancelled = false

        // Notify start
        onProgressUpdate?(0.02)

        guard !isCancelled else {
            throw CancellationError()
        }

        let audioFile = try AVAudioFile(forReading: url)
        let seconds = Double(audioFile.length) / audioFile.processingFormat.sampleRate
        let text: String
        if seconds > Self.segmentedLimitSeconds {
            text = try await transcribeLongForm(url: url, manager: asrManager, settings: settings)
        } else {
            text = try await transcribeSegmented(
                Self.segmentedSamples(of: url), settings: settings, rescorer: await vocabularyRescorer()
            )
        }

        guard !isCancelled else {
            throw CancellationError()
        }

        onProgressUpdate?(1.0)
        return Self.postprocess(text, settings: settings)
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
        var segmenter = SpeechSegmenter()
        var pieces = segmenter.append(samples)
        if let last = segmenter.finish() { pieces.append(last) }
        let managers = pieceManagers.isEmpty ? [asrManager].compactMap { $0 } : pieceManagers
        let languageHint = Language(rawValue: settings.selectedLanguage)
        let onProgress = onProgressUpdate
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
                if isCancelled { throw CancellationError() }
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

    private func transcribeLongForm(url: URL, manager asrManager: AsrManager, settings: Settings) async throws -> String {
        // FluidAudio's long-form path takes only a file and reads its first
        // channel, so a recording with several channels reaches it as a
        // 16 kHz mix, which it reads in place.
        guard let plan = try SpeechAudioReader.channelPlan(for: url) else {
            return try await transcribeLongFormFile(url, manager: asrManager, settings: settings)
        }
        let mixURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("workflow-speech-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: mixURL) }
        try SpeechAudioReader.writeSpeechFile(of: url, plan: plan, to: mixURL)
        return try await transcribeLongFormFile(mixURL, manager: asrManager, settings: settings)
    }

    private func transcribeLongFormFile(_ url: URL, manager asrManager: AsrManager, settings: Settings) async throws -> String {
        // Start progress monitoring task using FluidAudio's transcriptionProgressStream
        let onProgress = onProgressUpdate
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            guard let self = self else { return }

            do {
                // Get the real progress stream from FluidAudio
                let progressStream = await asrManager.transcriptionProgressStream

                for try await progress in progressStream {
                    guard !Task.isCancelled, !self.isCancelled else { break }

                    // FluidAudio reports 0.0-1.0, we map to 0.05-0.95
                    let scaledProgress = 0.05 + Float(progress) * 0.90

                    await MainActor.run {
                        onProgress?(scaledProgress)
                    }
                }
            } catch {
                // Stream finished or error
            }
        }

        defer {
            progressTask?.cancel()
            progressTask = nil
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
