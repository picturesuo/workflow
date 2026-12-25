import DictationCore
import XCTest

/// The ask: a browser's microphone button starts, stops and cancels a
/// dictation and is answered listening, done or unavailable; a request while
/// any other app is in front does nothing.
final class MicrophoneRequestCoreTests: XCTestCase {
    typealias Core = MicrophoneRequestCore

    private func request(_ request: Core.Request, isRecording: Bool = false) -> Core.Event {
        .request(request, frontApp: Core.allowedApp, isRecording: isRecording)
    }

    private func run(_ events: [Core.Event]) -> [Core.Effect] {
        var state = Core.State.idle
        return events.flatMap { event in
            let (next, effects) = Core.reduce(state, event)
            state = next
            return effects
        }
    }

    func testAPressStartsAndASecondPressStops() {
        XCTAssertEqual(
            run([request(.start), .live, request(.stop, isRecording: true), .ended]),
            [.begin, .answer(.listening), .stop, .answer(.done)]
        )
    }

    func testCancelAnswersAtOnceAndNothingFollows() {
        XCTAssertEqual(
            run([request(.start), .live, request(.cancel, isRecording: true), .ended]),
            [.begin, .answer(.listening), .cancel, .answer(.done)]
        )
    }

    func testAMicrophoneThatDoesNotOpenIsUnavailable() {
        XCTAssertEqual(run([request(.start), .couldNotStart]), [.begin, .answer(.unavailable)])
    }

    func testADictationBegunWithTheShortcutIsLeftAlone() {
        XCTAssertEqual(
            run([request(.start, isRecording: true), request(.stop, isRecording: true), request(.cancel, isRecording: true)]),
            [.answer(.unavailable), .answer(.done), .answer(.done)]
        )
    }

    func testAButtonThatLostTrackIsPutRight() {
        XCTAssertEqual(run([request(.stop)]), [.answer(.done)])
        XCTAssertEqual(
            run([request(.start), .live, request(.start, isRecording: true)]),
            [.begin, .answer(.listening), .answer(.listening)]
        )
    }

    /// Every order of up to 6 events keeps two rules:
    /// 1. A request while any app but the allowed one is in front does nothing.
    /// 2. Every dictation begun gets exactly one last answer, done or
    ///    unavailable; listening, stop and cancel come only before it; and the
    ///    next one begins only after it.
    func testEveryOrderOfSixEventsKeepsTheRules() {
        let others: [String?] = [nil, "", "com.apple.TextEdit", "io.github.picturesuo.loon", Core.allowedApp + ".preview"]
        let refused = others.flatMap { app in Core.Request.allCases.map { Core.Event.request($0, frontApp: app, isRecording: false) } }
        let obeyed: [Core.Event] = [
            request(.start), request(.start, isRecording: true), request(.stop), request(.cancel),
            .live, .couldNotStart, .ended,
        ]

        for state in Core.State.allCases {
            for event in refused {
                let (next, effects) = Core.reduce(state, event)
                XCTAssertEqual(next, state, "\(event)")
                XCTAssertEqual(effects, [], "\(event)")
            }
        }

        var orders = 0
        func follow(_ state: Core.State, open: Bool, _ trace: [Core.Event]) {
            orders += 1
            guard trace.count < 6 else { return }
            for event in obeyed {
                let trace = trace + [event]
                let (next, effects) = Core.reduce(state, event)
                var isOpen = open
                for effect in effects {
                    switch effect {
                    case .begin:
                        XCTAssertFalse(isOpen, "Two at once after \(trace)")
                        isOpen = true
                    case .stop, .cancel, .answer(.listening):
                        XCTAssertTrue(isOpen, "\(effect) with none open after \(trace)")
                    case .answer(.done), .answer(.unavailable):
                        if case .request = event {} else {
                            XCTAssertTrue(isOpen, "A second last answer after \(trace)")
                        }
                        isOpen = false
                    }
                }
                let ends = [.couldNotStart, .ended, request(.cancel)].contains(event)
                if ends { XCTAssertFalse(isOpen, "No last answer after \(trace)") }
                follow(next, open: isOpen, trace)
            }
        }
        follow(.idle, open: false, [])
        XCTAssertEqual(orders, 137_257, "Every order of 0 to 6 of the 7 events")
    }
}
