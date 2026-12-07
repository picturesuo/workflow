import Foundation

/// Whether a stopped recording still needs its stop tail: the extra
/// `AudioRecorder.stopTailDuration` of capture after the key is released,
/// which keeps a last word released together with the key.
///
/// The tail is skipped only when the speech already ended before the key
/// came up, the audio on disk reaches the release, and two checks both pass
/// on its last 0.3 s: the Silero speech detector gives every window there a
/// speech probability below the level at which it ends speech, and that
/// stretch is no louder than the recording's quietest moments and does not
/// rise at its very end, where a word just begun is still soft. Each check
/// alone can keep the tail. The loudness check counts only in a quiet room,
/// so a noisy one always keeps it; anything uncertain keeps it, so the
/// result is never worse than always keeping it.
enum StopTailVerdict: Equatable {
    case skip
    case keep(Reason)

    enum Reason: String {
        /// The detector or the loudness heard speech in the last 0.3 s.
        case speech
        /// Nothing in the analyzed audio stands well above the room's noise,
        /// so loudness cannot show where a word begins: a noisy room, or a
        /// pause longer than the analyzed audio.
        case noisy
        /// The audio on disk did not reach the release before the tail ended.
        case unwritten
        /// Too little audio on disk to judge.
        case tooShort
        /// Not a 16 kHz mono file, or it could not be read.
        case unreadable
        /// The detector could not run.
        case detectorUnavailable
    }

    /// A fixed code string for logs and signposts; never user content.
    var code: String {
        switch self {
        case .skip: "skipped"
        case .keep(let reason): "kept_\(reason.rawValue)"
        }
    }
}

/// The end of a recording on disk, read after key release.
struct StopTailAudio: Equatable {
    /// The last samples on disk, 16 kHz mono.
    let samples: [Float]
    /// Seconds of audio on disk in all.
    let totalSeconds: TimeInterval
    /// Seconds the microphone had delivered when the key came up, whether or
    /// not they were on disk.
    let releaseSeconds: TimeInterval

    /// Audio up to the release that is not on disk, unseen by the decision.
    var unwrittenSeconds: TimeInterval { max(0, releaseSeconds - totalSeconds) }
}

enum StopTailRule {
    static let sampleRate = 16_000.0
    /// How much of the recording's end is analyzed.
    static let analyzedSeconds: TimeInterval = 1.5
    /// Less than this on disk is too little for the detector to judge.
    static let minimumAnalyzedSeconds: TimeInterval = 0.5
    /// Silence needed after the last speech, ending where the disk ends.
    static let requiredSilenceSeconds: TimeInterval = 0.3
    /// Audio up to the release that is not on disk yet is unseen; more than
    /// this keeps the tail. It covers the voice-processing resampler's held
    /// samples, too short to hold a word; a word spoken into a buffer the
    /// microphone has not delivered is never judged unseen.
    static let maximumUnwrittenSeconds: TimeInterval = 0.03
    /// The silent stretch may be at most this much louder than the quietest
    /// tenth of the analyzed audio. Speech is usually 20 dB or more above
    /// that floor; a breath or a soft word the detector missed is not quiet.
    static let quietMarginDecibels: Float = 12
    /// The analyzed audio's loudest `sustainedFrames` must all be at least
    /// this far above the quietest tenth, or the room counts as noisy and
    /// the tail is kept. A
    /// word's first syllables can start about 12 dB under the loudest
    /// speech, so in a room whose noise is closer than the quiet margin plus
    /// that to the speech, an onset can hide under the margin; there only
    /// Silero could hear it, and its probabilities near the limit differ
    /// from one Mac to another.
    static let minimumSpeechRangeDecibels: Float = 24
    /// The last `risingFrames` may each be at most this much louder than
    /// the median of the silent stretch before them. A word's first 60 ms
    /// can still sit under the quiet margin: on the public benchmark, a word
    /// begun 70 ms before the release in noise 30 dB below the speech rose
    /// 8 to 10 dB above the rest of the pause yet stayed under the quiet
    /// margin, and Silero missed it too. A recorded room's own tone also varies from
    /// frame to frame, so this costs some skips: about 7% of the releases
    /// that benchmark skipped before this check.
    static let risingMarginDecibels: Float = 4
    /// 60 ms ending on the last sample.
    static let risingFrames = 3
    /// 100 ms: a click or a plosive into the microphone is shorter, so it
    /// cannot make a noisy room count as quiet.
    static let sustainedFrames = 5
    /// Loudness is compared over 20 ms frames.
    static let frameSamples = 320

    /// Silero's speech probability at or above this is speech still going
    /// on: whisper.cpp ends a speech segment only once the probability
    /// falls below its 0.5 threshold minus 0.15.
    static let speechProbabilityLimit: Float = 0.35

    /// Windows of `SileroSpeechDetector.windowSamples` covering the last
    /// `requiredSilenceSeconds`.
    static var trailingWindows: Int {
        let window = Double(SileroSpeechDetector.windowSamples)
        return Int((requiredSilenceSeconds * sampleRate / window).rounded(.up))
    }

    /// The samples handed to the detector: the analyzed audio less its first
    /// `count % windowSamples`, so the last window ends on the last sample
    /// instead of being zero-padded.
    static func detectorInput(_ samples: [Float]) -> [Float] {
        Array(samples.dropFirst(samples.count % SileroSpeechDetector.windowSamples))
    }

    /// What the loudness of `samples` says about its end.
    enum Loudness: Equatable {
        /// The last `requiredSilenceSeconds` is no louder than the quietest
        /// tenth plus `quietMarginDecibels` and does not rise at its end, in
        /// a quiet room.
        case quietEnd
        case loudEnd
        /// The end is quiet, but fewer than `sustainedFrames` frames stand
        /// `minimumSpeechRangeDecibels` above the quietest tenth.
        case noisyRoom
    }

    static func loudness(_ samples: [Float]) -> Loudness {
        // Frames are laid from the end, so the last sample is always judged.
        let first = samples.count % frameSamples
        let energies = stride(from: first, to: samples.count - frameSamples + 1, by: frameSamples).map { start -> Float in
            var sum: Float = 0
            for sample in samples[start..<(start + frameSamples)] { sum += sample * sample }
            return sum / Float(frameSamples)
        }
        let trailingFrames = Int((requiredSilenceSeconds * sampleRate).rounded(.up)) / frameSamples
        guard energies.count > trailingFrames else { return .loudEnd }
        let sorted = energies.sorted()
        let floor = max(sorted[energies.count / 10], 1e-9)
        let loudestEnd = energies.suffix(trailingFrames).max() ?? .infinity
        if loudestEnd > floor * powf(10, quietMarginDecibels / 10) { return .loudEnd }
        let pause = energies.suffix(trailingFrames).dropLast(risingFrames).sorted()
        let pauseLevel = max(pause[pause.count / 2], floor)
        let end = energies.suffix(risingFrames).max() ?? .infinity
        if end > pauseLevel * powf(10, risingMarginDecibels / 10) { return .loudEnd }
        let sustained = sorted[max(0, energies.count - sustainedFrames)]
        return sustained >= floor * powf(10, minimumSpeechRangeDecibels / 10) ? .quietEnd : .noisyRoom
    }

    /// The keep that needs no detector: too much unwritten, too little
    /// audio, a loud end or a noisy room. Nil when only the detector can decide.
    static func keepBeforeDetection(for audio: StopTailAudio) -> StopTailVerdict? {
        guard audio.unwrittenSeconds <= maximumUnwrittenSeconds else { return .keep(.unwritten) }
        guard Double(audio.samples.count) / sampleRate >= minimumAnalyzedSeconds else { return .keep(.tooShort) }
        switch loudness(audio.samples) {
        case .loudEnd: return .keep(.speech)
        case .noisyRoom: return .keep(.noisy)
        case .quietEnd: return nil
        }
    }

    /// The verdict once `keepBeforeDetection` passed, from Silero's
    /// per-window probabilities for `detectorInput(audio.samples)`. These
    /// are read directly, with no minimum speech length, because whisper.cpp's
    /// segments drop speech at the end of the audio that began less than
    /// 250 ms earlier: the first syllables of a word cut off by the release.
    static func verdict(afterProbabilities probabilities: [Float]) -> StopTailVerdict {
        guard probabilities.count >= trailingWindows else { return .keep(.tooShort) }
        let highest = probabilities.suffix(trailingWindows).max() ?? 1
        return highest < speechProbabilityLimit ? .skip : .keep(.speech)
    }

    static func verdict(for audio: StopTailAudio, probabilities: [Float]) -> StopTailVerdict {
        keepBeforeDetection(for: audio) ?? verdict(afterProbabilities: probabilities)
    }
}

/// Decides at key release whether the stop tail can be skipped.
protocol StopTailDeciding: AnyObject {
    /// Loads what the decision needs, ahead of the first stop.
    func prepare()
    func verdict(for audio: StopTailAudio) async -> StopTailVerdict
}

/// The bundled Silero model, with a context of its own so a decision never
/// waits behind History measuring a long recording.
final class SileroStopTailDecider: StopTailDeciding {
    private let detector: SileroSpeechDetector

    init(modelPath: String? = WhisperEngine.vadModelPath) {
        detector = SileroSpeechDetector(modelPath: modelPath)
    }

    func prepare() {
        Task.detached(priority: .userInitiated) { [detector] in
            await detector.prepare()
        }
    }

    func verdict(for audio: StopTailAudio) async -> StopTailVerdict {
        if let keep = StopTailRule.keepBeforeDetection(for: audio) { return keep }
        do {
            let probabilities = try await detector.speechProbabilities(inSamples: StopTailRule.detectorInput(audio.samples))
            return StopTailRule.verdict(afterProbabilities: probabilities)
        } catch {
            return .keep(.detectorUnavailable)
        }
    }
}
