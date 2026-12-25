import XCTest
@testable import DictationCore

/// Intent, asked for by the user: a meeting ends after 60 minutes of recorded
/// audio without speech, a dictation after 2, and audio that cannot be read
/// counts as speech.
final class LongSilenceCoreTests: XCTestCase {
    /// What one check finds in the audio recorded since the last one.
    private enum Finding: CaseIterable {
        case speechToTheEnd, speechInTheFirstHalf, quiet, unreadable
    }

    /// Rule: a recording ends at the first check where at least `limit`
    /// seconds have passed since the last speech or unreadable audio, or
    /// since its start, and at no other. Every order of up to 9 findings,
    /// with a limit of 4 checks, for a dictation's limit and a meeting's.
    func testARecordingEndsExactlyWhenTheLimitPassesWithoutSpeech() {
        // A broken rule fails in thousands of orders; the first says enough.
        continueAfterFailure = false
        for limit in [120.0, 3_600.0] {
            let check = limit / 4
            var orders = 0

            func explore(_ findings: [Finding], _ core: LongSilenceCore) {
                orders += 1
                guard findings.count < 9 else { return }
                for finding in Finding.allCases {
                    let order = findings + [finding]
                    let total = Double(order.count) * check
                    var core = core
                    // The recorder may hold audio not on disk yet; none here.
                    let readFrom = total - core.secondsToRead(received: total)
                    XCTAssertLessThanOrEqual(readFrom, total - check, "Skipped audio in \(order)")

                    let ended: Bool
                    switch finding {
                    case .speechToTheEnd: ended = core.read(total: total, lastSpeechEnd: total)
                    case .speechInTheFirstHalf: ended = core.read(total: total, lastSpeechEnd: total - check / 2)
                    case .quiet: ended = core.read(total: total, lastSpeechEnd: nil)
                    case .unreadable: core.couldNotRead(received: total); ended = false
                    }

                    // Quiet counted back from the end of the order alone.
                    let quietChecks = order.reversed().prefix { $0 == .quiet }.count
                    let before = order.dropLast(quietChecks).last
                    let quiet = Double(quietChecks) * check + (before == .speechInTheFirstHalf ? check / 2 : 0)
                    XCTAssertEqual(ended, quiet >= limit, "After \(order) with a limit of \(limit) s")
                    if !ended { explore(order, core) }
                }
            }
            explore([], LongSilenceCore(limit: limit))
            XCTAssertGreaterThan(orders, 200_000)
        }
    }

    /// Unreadable audio is given up once: an hour of it was otherwise read
    /// again at every check of a meeting.
    func testUnreadableAudioIsNotReadAgain() {
        var core = LongSilenceCore(limit: 3_600)
        core.couldNotRead(received: 1_800)
        XCTAssertEqual(core.secondsToRead(received: 1_810), 11)
    }
}
