import Foundation

/// Whether a stopped recording still needs its stop tail: the extra
/// `AudioRecorder.stopTailDuration` of capture after the key is released,
/// which keeps a last word released together with the key.
///
/// The tail is skipped only when the speech already ended before the key
/// came up, and two independent signals agree: the Silero speech detector
/// hears no speech at the end of what is on disk, and that stretch is no
/// louder than the recording's quietest moments. Anything uncertain keeps
/// the tail, so the result is never worse than always keeping it.
enum StopTailVerdict: Equatable {
    case skip
    case keep(Reason)

    enum Reason: String {
        /// The detector or the loudness heard speech near the end.
        case speech
        /// Too much of what the microphone delivered was not on disk yet.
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

/// The end of a recording as it stood on disk at key release.
struct StopTailAudio: Equatable {
    /// The last samples on disk, 16 kHz mono.
    let samples: [Float]
    /// Seconds of audio on disk in all.
    let totalSeconds: TimeInterval
    /// Audio the microphone had delivered that was not on disk yet.
    let unwrittenSeconds: TimeInterval
}

enum StopTailRule {
    static let sampleRate = 16_000.0
    /// How much of the recording's end is analyzed.
    static let analyzedSeconds: TimeInterval = 1.5
    /// Less than this on disk is too little for the detector to judge.
    static let minimumAnalyzedSeconds: TimeInterval = 0.5
    /// Silence needed after the last speech, ending where the disk ends.
    static let requiredSilenceSeconds: TimeInterval = 0.3
    /// Audio not yet on disk is unseen; more than this keeps the tail. It is
    /// still recorded, since the capture closes only after the verdict.
    static let maximumUnwrittenSeconds: TimeInterval = 0.2
    /// The silent stretch may be at most this much louder than the quietest
    /// tenth of the analyzed audio. Speech is usually 20 dB or more above
    /// that floor; a breath or a soft word the detector missed is not quiet.
    static let quietMarginDecibels: Float = 12
    /// Loudness is compared over 20 ms frames.
    static let frameSamples = 320

    /// Seconds of silence after the last speech interval, up to `analyzedSeconds`.
    static func trailingSilence(_ intervals: [SpeechInterval], analyzedSeconds: TimeInterval) -> TimeInterval {
        let lastSpeechEnd = intervals.map(\.end).filter(\.isFinite).max() ?? 0
        return max(0, analyzedSeconds - min(max(lastSpeechEnd, 0), analyzedSeconds))
    }

    /// Whether the last `requiredSilenceSeconds` of `samples` is no louder
    /// than the quietest tenth of `samples` plus `quietMarginDecibels`.
    static func endIsQuiet(_ samples: [Float]) -> Bool {
        let energies = stride(from: 0, to: samples.count - frameSamples + 1, by: frameSamples).map { start -> Float in
            var sum: Float = 0
            for sample in samples[start..<(start + frameSamples)] { sum += sample * sample }
            return sum / Float(frameSamples)
        }
        let trailingFrames = Int((requiredSilenceSeconds * sampleRate).rounded(.up)) / frameSamples
        guard energies.count > trailingFrames else { return false }
        let floor = max(energies.sorted()[energies.count / 10], 1e-9)
        let loudestEnd = energies.suffix(trailingFrames).max() ?? .infinity
        return loudestEnd <= floor * powf(10, quietMarginDecibels / 10)
    }

    /// The verdict from what the detector heard in `audio.samples`.
    static func verdict(for audio: StopTailAudio, speech intervals: [SpeechInterval]) -> StopTailVerdict {
        guard audio.unwrittenSeconds <= maximumUnwrittenSeconds else { return .keep(.unwritten) }
        let analyzed = Double(audio.samples.count) / sampleRate
        guard analyzed >= minimumAnalyzedSeconds else { return .keep(.tooShort) }
        guard trailingSilence(intervals, analyzedSeconds: analyzed) >= requiredSilenceSeconds,
              endIsQuiet(audio.samples) else { return .keep(.speech) }
        return .skip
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
        if let early = StopTailRule.verdict(for: audio, speech: []).earlyKeep { return early }
        do {
            let detection = try await detector.detectSpeech(inSamples: audio.samples)
            return StopTailRule.verdict(for: audio, speech: detection.intervals)
        } catch {
            return .keep(.detectorUnavailable)
        }
    }
}

private extension StopTailVerdict {
    /// A keep the detector cannot change: too much unwritten or too little audio.
    var earlyKeep: StopTailVerdict? {
        switch self {
        case .keep(.unwritten), .keep(.tooShort): self
        default: nil
        }
    }
}
