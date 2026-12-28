import Foundation

/// Recognizes a dictation while it is being recorded, so that when the key is
/// released only its last piece is left to recognize.
///
/// It follows the recording file as the recorder writes it, reading again only
/// once there has been time for another whole piece, and feeds the same
/// piece-by-piece recognizer that a finished file goes through. When the
/// recording stops it reads the rest. If the finished recording is another file or another
/// length, or anything went wrong while following, it returns nil and the
/// finished file is recognized as usual.
actor LiveTranscription {
    /// Why the finished file is recognized instead; for diagnostics only.
    enum Fallback: Equatable {
        /// The recording fit one piece, so nothing was recognized ahead and
        /// the file is as quick.
        case onePiece
        case unreadable
        case tooLong
        case audioChanged
        case engineChanged
        case languageChanged
    }

    /// The shortest wait between two reads of the recording file.
    static let pollInterval: Duration = .milliseconds(250)

    /// The engine whose model hears the pieces; held so a reloaded engine is
    /// never mistaken for it.
    let engine: AnyObject
    let language: String
    /// Told the transcript after each piece, so its finished sentences can
    /// be cleaned up while the person still speaks; cancelled with this.
    nonisolated let earlyCleanup: EarlyCleanup?
    private let reader: GrowingWAVReader
    private let transcriber: SegmentedTranscriber
    private var task: Task<Void, Never>?
    /// The wait between reads, cut short by a stop.
    private var nap: Task<Void, Never>?
    private var stopRequested = false
    private var isCancelled = false
    /// Calls to `finish` still running; each ends the recognition on return.
    private var finishesRunning = 0
    private(set) var fallback: Fallback?
    /// Runs once when this recognition stops for good: finished, cancelled,
    /// or released unfinished. Its owner releases the model it holds.
    private var onEnd: (@Sendable () -> Void)?

    init(
        reader: GrowingWAVReader, transcriber: SegmentedTranscriber, engine: AnyObject, language: String,
        earlyCleanup: EarlyCleanup? = nil, onEnd: (@Sendable () -> Void)? = nil
    ) {
        self.reader = reader
        self.earlyCleanup = earlyCleanup
        self.transcriber = transcriber
        self.engine = engine
        self.language = language
        self.onEnd = onEnd
    }

    deinit {
        onEnd?()
    }

    private func end() {
        let body = onEnd
        onEnd = nil
        body?()
    }

    /// Begins following the recording.
    func start() {
        guard task == nil, !isCancelled else { return }
        task = Task { await self.follow() }
    }

    /// Stops following and forgets everything; the recording was discarded.
    /// A piece the model is still hearing keeps the model held until it
    /// returns, because recognition does not stop on cancellation.
    func cancel() {
        isCancelled = true
        stopRequested = true
        earlyCleanup?.cancel()
        nap?.cancel()
        task?.cancel()
        guard finishesRunning == 0 else { return }
        if let task {
            Task {
                await task.value
                self.end()
            }
        } else {
            end()
        }
    }

    /// The transcript of the finished recording at `url`, or nil when it has
    /// to be recognized from the file instead. Throws only on cancellation.
    func finish(finalAudio url: URL, engine currentEngine: AnyObject, language currentLanguage: String) async throws -> String? {
        finishesRunning += 1
        defer {
            finishesRunning -= 1
            end()
        }
        stopRequested = true
        nap?.cancel()
        // Let a piece in progress finish so the recognizer's state stays whole.
        await task?.value
        task = nil
        try Task.checkCancellation()
        if fallback == nil, currentEngine !== engine { fallback = .engineChanged }
        if fallback == nil, currentLanguage != language { fallback = .languageChanged }
        guard fallback == nil, !isCancelled else { return nil }
        guard transcriber.recognizedPieces > 0 else {
            fallback = .onePiece
            return nil
        }

        guard let rest = try? reader.readRest(of: url) else {
            fallback = .audioChanged
            return nil
        }
        // The last audio can take it past the limit, where the finished file
        // goes to the long-form recognizer and could read differently.
        guard !isTooLong else {
            fallback = .tooLong
            return nil
        }
        try await transcriber.append(rest)
        return try await transcriber.finish()
    }

    private var isTooLong: Bool {
        reader.samplesRead > Int(FluidAudioEngine.segmentedLimitSeconds) * SpeechSegmenter.sampleRate
    }

    private func follow() async {
        while !stopRequested, !Task.isCancelled {
            do {
                let samples = try reader.readAvailable()
                if isTooLong {
                    fallback = .tooLong
                    return
                }
                let heard = transcriber.recognizedPieces
                try await transcriber.append(samples)
                if transcriber.recognizedPieces > heard, !stopRequested {
                    await earlyCleanup?.offer(transcriber.transcript)
                }
            } catch {
                if !isCancelled { fallback = fallback ?? .unreadable }
                return
            }
            guard !stopRequested else { return }
            let wait = max(Self.pollInterval, .seconds(Double(transcriber.samplesToNextPiece) / Double(SpeechSegmenter.sampleRate)))
            let nap = Task<Void, Never> { try? await Task.sleep(for: wait) }
            self.nap = nap
            await nap.value
            self.nap = nil
        }
    }
}
