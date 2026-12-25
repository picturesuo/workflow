import Foundation

/// Where a dictation's active-speech measurement stands. Rows saved before
/// WorkFlow measured active speech have none and are never guessed.
enum SpeechActivityStatus: String, Codable, Equatable {
    /// Saved; the speech detector has not finished with its audio yet.
    case measuring
    /// The detector heard speech; the evidence holds how many seconds.
    case measured
    /// The detector couldn't run, the audio couldn't be read, or it heard no
    /// speech. Never replaced by the recording length or counted as zero.
    case unavailable
}

/// One stretch the detector heard as speech, in seconds from the recording's start.
struct SpeechInterval: Equatable, Sendable {
    let start: TimeInterval
    let end: TimeInterval
}

/// What a detector found in one recording.
struct SpeechDetection: Equatable, Sendable {
    let intervals: [SpeechInterval]
    /// Length of the audio the detector analyzed.
    let analyzedSeconds: TimeInterval
}

/// Finds the stretches of a recording that are speech. Reads the audio and
/// never changes it.
protocol SpeechDetecting: Sendable {
    /// Identifies the detector and its settings in the stored evidence.
    var detectorID: String { get }
    func detectSpeech(in audioURL: URL) async throws -> SpeechDetection
}

/// The result written to a dictation's evidence, once.
struct SpeechActivityMeasurement: Equatable {
    let status: SpeechActivityStatus
    let activeSeconds: TimeInterval?
    let detectorID: String

    static func unavailable(_ detectorID: String) -> Self {
        Self(status: .unavailable, activeSeconds: nil, detectorID: detectorID)
    }
}

enum SpeechActivity {
    /// Seconds covered by the union of `intervals` after clamping each to
    /// [0, duration]: overlaps and repeats count once, and nothing outside
    /// the audio counts.
    static func unionSeconds(_ intervals: [SpeechInterval], within duration: TimeInterval) -> TimeInterval {
        guard duration.isFinite, duration > 0 else { return 0 }
        let clamped = intervals
            .compactMap { interval -> (TimeInterval, TimeInterval)? in
                guard interval.start.isFinite, interval.end.isFinite else { return nil }
                let start = min(max(interval.start, 0), duration)
                let end = min(max(interval.end, 0), duration)
                return end > start ? (start, end) : nil
            }
            .sorted { $0.0 < $1.0 }
        var total: TimeInterval = 0
        var current: (start: TimeInterval, end: TimeInterval)?
        for (start, end) in clamped {
            if let open = current, start <= open.end {
                current = (open.start, max(open.end, end))
            } else {
                if let open = current { total += open.end - open.start }
                current = (start, end)
            }
        }
        if let open = current { total += open.end - open.start }
        return total
    }

    /// Measures one recording's active speech. Any failure, or hearing no
    /// speech at all, is unavailable rather than a guessed or zero figure.
    static func measure(_ audioURL: URL, with detector: any SpeechDetecting) async -> SpeechActivityMeasurement {
        do {
            let detection = try await detector.detectSpeech(in: audioURL)
            let active = unionSeconds(detection.intervals, within: detection.analyzedSeconds)
            guard active.isFinite, active > 0 else { return .unavailable(detector.detectorID) }
            return SpeechActivityMeasurement(status: .measured, activeSeconds: active, detectorID: detector.detectorID)
        } catch {
            return .unavailable(detector.detectorID)
        }
    }
}

enum SpeechDetectionError: Error {
    case detectorUnavailable
    case unreadableAudio
}

/// The Silero voice-activity model bundled with WorkFlow, run on this Mac.
/// It classifies speech; it is not a loudness meter.
final class SileroSpeechDetector: SpeechDetecting {
    static let shared = SileroSpeechDetector()
    static let bundledModelPath = Bundle(for: SileroSpeechDetector.self).path(forResource: "ggml-silero-v5.1.2", ofType: "bin")

    /// Stored with every measurement. It keeps the name of whisper.cpp, which
    /// ran the model before, because `SileroNetwork` gives the same answers:
    /// measurements from before and after compare.
    let detectorID = "silero-v5.1.2/whisper.cpp-default"

    private let model: Model

    init(modelPath: String? = SileroSpeechDetector.bundledModelPath) {
        model = Model(path: modelPath)
    }

    func detectSpeech(in audioURL: URL) async throws -> SpeechDetection {
        guard let samples = try await SpeechAudioReader.samples(of: audioURL) else {
            throw SpeechDetectionError.unreadableAudio
        }
        let sampleRate = SpeechAudioReader.speechFormat.sampleRate
        // Whole hundredths of a second, as the stored measurements always were.
        func seconds(_ sample: Int) -> TimeInterval { (Double(sample) / sampleRate * 100).rounded() / 100 }
        return SpeechDetection(
            intervals: SileroNetwork.speechRanges(try await model.probabilities(samples)).map {
                SpeechInterval(start: seconds($0.lowerBound), end: seconds($0.upperBound))
            },
            analyzedSeconds: Double(samples.count) / sampleRate
        )
    }

    /// Silero's speech probability for each `windowSamples` window of
    /// `samples` (16 kHz mono), with no minimum speech length: a word that
    /// began only a few windows before the end still reads as speech.
    func speechProbabilities(inSamples samples: [Float]) async throws -> [Float] {
        try await model.probabilities(samples)
    }

    /// Samples Silero v5 judges at once at 16 kHz (32 ms).
    static let windowSamples = SileroNetwork.windowSamples

    /// Loads the model now, so the first detection does not wait for it.
    func prepare() async {
        _ = try? await model.load()
    }

    /// Loads the model once, and runs one detection at a time so a long
    /// recording never takes more than one core.
    private actor Model {
        private let path: String?
        private var network: SileroNetwork?

        init(path: String?) {
            self.path = path
        }

        func load() throws -> SileroNetwork {
            if let network { return network }
            guard let path, let loaded = SileroNetwork(path: path) else { throw SpeechDetectionError.detectorUnavailable }
            network = loaded
            return loaded
        }

        func probabilities(_ samples: [Float]) throws -> [Float] {
            try load().probabilities(samples)
        }
    }
}
