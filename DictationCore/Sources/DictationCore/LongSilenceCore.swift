import Foundation

/// Decides when a recording left open in silence ends: once `limit` seconds
/// of recorded audio pass with no speech heard in them.
///
/// The recorder asks every few seconds. Each answer is either a reading of
/// the audio since the last one, or none when that audio could not be read.
/// Unread audio counts as speech, so a doubt never ends a recording.
public struct LongSilenceCore: Sendable {
    public let limit: TimeInterval
    /// Seconds into the recording where speech was last heard; the start
    /// counts as speech.
    private var heardSpeechUntil: TimeInterval = 0
    /// Seconds of the recording already read, or given up as unreadable.
    private var judgedUntil: TimeInterval = 0

    public init(limit: TimeInterval) {
        self.limit = limit
    }

    /// How much of the end of a recording with `received` seconds to read
    /// next. One second overlaps the last reading, so speech split between
    /// the two is heard whole. More than the limit never changes the answer,
    /// since that much silence ends the recording whatever came before it.
    public func secondsToRead(received: TimeInterval) -> TimeInterval {
        min(max(received - judgedUntil + 1, 1), limit + 1)
    }

    /// Takes a reading that ends `total` seconds into the recording, with the
    /// end of the last speech in it, if any. True when the recording ends.
    public mutating func read(total: TimeInterval, lastSpeechEnd: TimeInterval?) -> Bool {
        judgedUntil = total
        if let lastSpeechEnd {
            heardSpeechUntil = max(heardSpeechUntil, lastSpeechEnd)
        }
        return total - heardSpeechUntil >= limit
    }

    /// The audio up to `received` seconds could not be read. It is not read
    /// again: an hour of it would be, at every check, for the same answer.
    public mutating func couldNotRead(received: TimeInterval) {
        heardSpeechUntil = max(heardSpeechUntil, received)
        judgedUntil = max(judgedUntil, received)
    }
}
