import Foundation

/// Recognitions run one at a time within a lane, and the two lanes run side
/// by side, so saved audio that takes minutes never holds up speech a
/// person is waiting for.
enum TranscriptionLane: Hashable {
    /// Speech a person is waiting for: a dictation, a recording made in the
    /// window, voice input to the filter assistant.
    case live
    /// Saved audio worked through in order: meetings, imported files and
    /// regenerations. Its progress and cancellation are the published ones.
    case queue
}

@MainActor
class TranscriptionService: ObservableObject {
    static let shared = TranscriptionService()
    
    /// True while either lane is recognizing.
    @Published private(set) var isTranscribing = false
    @Published private(set) var transcribedText = ""
    @Published private(set) var currentSegment = ""
    @Published private(set) var isLoading = false
    @Published private(set) var progress: Float = 0.0
    @Published private(set) var isConverting = false
    @Published private(set) var conversionProgress: Float = 0.0
    
    private final class TranscriptionTaskBox {
        let requestID: UUID
        let token: UUID
        let task: Task<String, Error>
        var engine: (any TranscriptionEngine)?

        init(requestID: UUID, token: UUID, task: Task<String, Error>) {
            self.requestID = requestID
            self.token = token
            self.task = task
        }
    }
    
    private var currentEngine: TranscriptionEngine? {
        didSet {
            // The loaded engine holds its model until it is replaced, so
            // Settings never removes it; see SpeechModelStorage's uses.
            if let currentEngineChoice { SpeechModelStorage.endUse(currentEngineChoice) }
            currentEngineChoice = currentEngine.flatMap(SpeechModelStorage.choice(of:))
            if let currentEngineChoice { SpeechModelStorage.beginUse(currentEngineChoice) }
        }
    }
    private var currentEngineChoice: SpeechModelChoice?
    private var engineLoadTask: Task<any TranscriptionEngine, Error>?
    private var engineLoadGeneration: UInt64 = 0
    private var transcriptionTasks: [TranscriptionLane: TranscriptionTaskBox] = [:]
    
    init() {
        loadEngine()
    }
    
    /// Supplies an already loaded engine without starting model downloads.
    init(engine: any TranscriptionEngine) {
        currentEngine = engine
    }

    /// Whether `lane` holds a recognition, from its reservation until its
    /// engine returns.
    func isTranscribing(in lane: TranscriptionLane) -> Bool {
        transcriptionTasks[lane] != nil
    }

    func cancelTranscription(requestID: UUID) {
        guard let (lane, request) = transcriptionTasks.first(where: { $0.value.requestID == requestID }) else { return }
        // The reservation stays until the engine actually returns. Starting
        // another transcription in this lane while cancellation unwinds would
        // reuse the decoding state it is still using.
        request.task.cancel()
        // The engine's own cancel stops its queue recognition, whichever
        // request asks, so a live request ends with its task alone.
        guard lane == .queue else { return }
        request.engine?.cancelTranscription()
        currentSegment = ""
        progress = 0
    }

    private func loadEngine() {
        let selectedEngine = AppPreferences.shared.selectedEngine
        print("Loading engine: \(selectedEngine)")
        
        isLoading = true
        currentEngine = nil
        engineLoadGeneration &+= 1
        let generation = engineLoadGeneration
        // The engine is made here, with its model fixed, so the model
        // reserved below is exactly the one it loads.
        let engine: any TranscriptionEngine = selectedEngine == "fluidaudio" ? FluidAudioEngine() : WhisperEngine()
        // Only Parakeet uses the boosting model; another engine frees it.
        if selectedEngine != "fluidaudio" { Task { await VocabularyBoosting.booster.release() } }
        let choice = SpeechModelStorage.choice(of: engine)
        if let choice { SpeechModelStorage.beginUse(choice) }
        
        let task = Task.detached(priority: .userInitiated) { () throws -> any TranscriptionEngine in
            try await engine.initialize()
            return engine
        }
        engineLoadTask = task

        Task { [weak self] in
            // Every load, a superseded one too, holds its model until it ends.
            defer { if let choice { SpeechModelStorage.endUse(choice) } }
            do {
                let engine = try await task.value
                guard let self, self.engineLoadGeneration == generation else { return }
                self.currentEngine = engine
                self.engineLoadTask = nil
                self.isLoading = false
                PerfSignpost.eventSinceProcessStart("engine_ready")
                print("Engine loaded: \(selectedEngine)")
            } catch {
                guard let self, self.engineLoadGeneration == generation else { return }
                self.engineLoadTask = nil
                self.isLoading = false
                print("Failed to load the transcription engine.")
            }
        }
    }
    
    func reloadEngine() {
        loadEngine()
    }
    
    func reloadModel(with path: String) {
        if AppPreferences.shared.selectedEngine == "whisper" {
            AppPreferences.shared.selectedWhisperModelPath = path
            reloadEngine()
        }
    }
    
    /// Starts recognizing a dictation while it is still being recorded to
    /// `url`, when the loaded engine can. Nil means it is recognized from the
    /// file once it stops, as before.
    func beginLiveTranscription(audioAt url: URL, settings: Settings) -> LiveTranscription? {
        guard let engine = currentEngine as? FluidAudioEngine else { return nil }
        // Held until the live recognition finishes, is cancelled or is
        // released, even if the engine is reloaded meanwhile.
        let model = SpeechModelChoice.parakeet(version: engine.modelVersion)
        SpeechModelStorage.beginUse(model)
        guard let live = engine.makeLiveTranscription(audioAt: url, settings: settings, onEnd: {
            Task { @MainActor in SpeechModelStorage.endUse(model) }
        }) else {
            SpeechModelStorage.endUse(model)
            return nil
        }
        Task { await live.start() }
        return live
    }

    /// `live` is the dictation's recognition while it was recorded; its
    /// result is used when it covers this exact audio, the same engine, and
    /// the same language, and the file is recognized otherwise.
    func transcribeAudio(
        url: URL,
        settings: Settings,
        requestID: UUID = UUID(),
        live: LiveTranscription? = nil,
        lane: TranscriptionLane = .queue
    ) async throws -> String {
        try Task.checkCancellation()
        while let existing = transcriptionTasks[lane] {
            _ = try? await existing.task.value
            // Cancelling a queued caller must not let it enter the engine after
            // the unrelated active request finishes.
            try Task.checkCancellation()
            if transcriptionTasks[lane] === existing {
                transcriptionTasks[lane] = nil
            }
        }

        // Reserve before the task can suspend in readyEngine(), including the
        // first transcription while a model is still loading.
        let token = UUID()
        let task = Task {
            try await performTranscription(url: url, settings: settings, token: token, live: live, lane: lane)
        }
        transcriptionTasks[lane] = TranscriptionTaskBox(requestID: requestID, token: token, task: task)
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func performTranscription(
        url: URL, settings: Settings, token: UUID, live: LiveTranscription?, lane: TranscriptionLane
    ) async throws -> String {
        defer {
            // Cleanup runs before waiters resume and cannot clear a newer request.
            if transcriptionTasks[lane]?.token == token {
                transcriptionTasks[lane] = nil
                isTranscribing = !transcriptionTasks.isEmpty
                if lane == .queue {
                    isConverting = false
                    currentSegment = ""
                }
            }
        }
        try Task.checkCancellation()
        isTranscribing = true
        transcribedText = ""
        // The queue's History row follows these, so a live recognition
        // beside it leaves them alone.
        if lane == .queue {
            progress = 0
            conversionProgress = 0
            isConverting = true
            currentSegment = ""
        }

        let engine = try await readyEngine()
        // A recognition keeps its model even if the engine is replaced
        // while it runs.
        let modelInUse = SpeechModelStorage.choice(of: engine)
        if let modelInUse { SpeechModelStorage.beginUse(modelInUse) }
        defer { if let modelInUse { SpeechModelStorage.endUse(modelInUse) } }
        try Task.checkCancellation()
        transcriptionTasks[lane]?.engine = engine

        if lane == .queue {
            let reportProgress: @Sendable (Float) -> Void = { [weak self] newProgress in
                Task { @MainActor in
                    guard let self, let request = self.transcriptionTasks[.queue],
                          request.token == token, !request.task.isCancelled else { return }
                    self.progress = newProgress
                }
            }
            if let whisperEngine = engine as? WhisperEngine {
                whisperEngine.onProgressUpdate = reportProgress
            } else if let fluidEngine = engine as? FluidAudioEngine {
                fluidEngine.onProgressUpdate = reportProgress
            }
        }

        let engineTask = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            if let live, let text = try await live.finish(
                finalAudio: url, engine: engine, language: settings.selectedLanguage
            ) {
                try Task.checkCancellation()
                return FluidAudioEngine.postprocess(text, settings: settings)
            }
            let result = switch lane {
            case .live: try await engine.transcribeLiveAudio(url: url, settings: settings)
            case .queue: try await engine.transcribeAudio(url: url, settings: settings)
            }
            try Task.checkCancellation()
            return result
        }
        let result = try await withTaskCancellationHandler {
            try await engineTask.value
        } onCancel: {
            engineTask.cancel()
        }
        try Task.checkCancellation()
        transcribedText = result
        if lane == .queue { progress = 1 }
        return result
    }

    /// Waits for the newest load only. If the user changes engines while an
    /// older load is finishing, loop onto the replacement task instead of
    /// publishing the stale engine or clearing the new task.
    private func readyEngine() async throws -> any TranscriptionEngine {
        while true {
            if let currentEngine {
                return currentEngine
            }
            guard let loadTask = engineLoadTask else {
                throw TranscriptionError.contextInitializationFailed
            }

            let generation = engineLoadGeneration
            do {
                let loadedEngine = try await loadTask.value
                guard generation == engineLoadGeneration else { continue }
                currentEngine = loadedEngine
                engineLoadTask = nil
                isLoading = false
                return loadedEngine
            } catch {
                guard generation == engineLoadGeneration else { continue }
                engineLoadTask = nil
                isLoading = false
                throw TranscriptionError.contextInitializationFailed
            }
        }
    }
}

enum TranscriptionError: LocalizedError {
    case contextInitializationFailed
    case audioConversionFailed
    case processingFailed

    /// Shown in History next to Regenerate, so it names what went wrong.
    var errorDescription: String? {
        switch self {
        case .contextInitializationFailed: "The speech model could not be loaded."
        case .audioConversionFailed: "The audio could not be converted."
        case .processingFailed: "The speech model could not process the audio."
        }
    }
}
