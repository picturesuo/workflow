import Foundation

/// Ends a recording left open in silence. A quick tap starts a dictation
/// that listens until the next press, and a stray one once kept the
/// microphone on for 50.7 hours; a meeting nobody stops records on too.
/// While a recording runs, the recorder asks this watch every
/// `checkInterval` where speech was last heard in the audio on disk; once
/// `limit` seconds of recorded audio pass with nothing the bundled Silero
/// detector hears as speech, the recording ends the way one whose microphone
/// went away ends, keeping its audio and words.
///
/// The limit counts recorded audio, not the clock: a Mac asleep records
/// nothing, so for a dictation sleep is ended separately, before it begins.
/// A locked screen and a switch to another user end a dictation separately
/// too; a meeting records through all three.
class LongSilenceWatch {
    static let standardLimit: TimeInterval = 120
    /// A meeting may hold long silences, so only an hour of one ends it.
    static let meetingLimit: TimeInterval = 3_600
    static let standardCheckInterval: TimeInterval = 10
    /// Where speech starts in the stretches History measures.
    static let speechProbability = SileroNetwork.startThreshold

    /// What the end of a recording on disk says.
    struct Reading: Equatable {
        /// Seconds of audio on disk in all.
        let totalSeconds: TimeInterval
        /// Seconds into the recording where the last speech in the read
        /// stretch ends; nil when that stretch held no speech.
        let lastSpeechEnd: TimeInterval?
    }

    let limit: TimeInterval
    let checkInterval: TimeInterval
    /// A detector of its own, so a check never waits behind History
    /// measuring a long recording on the shared one.
    private let detector = SileroSpeechDetector()

    init(
        limit: TimeInterval = LongSilenceWatch.standardLimit,
        checkInterval: TimeInterval = LongSilenceWatch.standardCheckInterval
    ) {
        self.limit = limit
        self.checkInterval = checkInterval
    }

    /// Loads the detector now, so the first check does not wait for it.
    func prepare() async {
        await detector.prepare()
    }

    /// Reads the last `seconds` of the recording at `url` and finds where
    /// speech in it last ends. Nil when the file is not 16 kHz, cannot be
    /// read, or the detector cannot run: the recorder then counts the audio
    /// as speech, so a doubt never ends a recording.
    func reading(of url: URL, lastSeconds seconds: TimeInterval) async -> Reading? {
        guard let end = try? GrowingWAVReader.trailingMix(of: url, seconds: seconds) else { return nil }
        let input = StopTailRule.detectorInput(end.samples)
        guard !input.isEmpty else { return Reading(totalSeconds: end.totalSeconds, lastSpeechEnd: nil) }
        guard let probabilities = try? await detector.speechProbabilities(inSamples: input) else { return nil }
        let sampleRate = Double(GrowingWAVReader.sampleRate)
        let windowSeconds = Double(SileroSpeechDetector.windowSamples) / sampleRate
        let start = end.totalSeconds - Double(input.count) / sampleRate
        guard let last = probabilities.lastIndex(where: { $0 >= Self.speechProbability }) else {
            return Reading(totalSeconds: end.totalSeconds, lastSpeechEnd: nil)
        }
        return Reading(totalSeconds: end.totalSeconds, lastSpeechEnd: start + Double(last + 1) * windowSeconds)
    }
}
