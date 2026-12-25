/// Decides what a request from another app's microphone button does. One
/// allowed app may ask WorkFlow to start, stop or cancel a dictation, only
/// while it is the front app, and is told how that dictation goes.
///
/// Any app can send a request under the same name and macOS does not say who
/// sent it, so only the front app is checked. No answer carries spoken words.
///
/// | State | Event | Next | Effects |
/// |---|---|---|---|
/// | any | a request while another app is in front | unchanged | none |
/// | idle | start | opening | begin |
/// | idle | start, while another dictation records | idle | answer unavailable |
/// | idle | stop, cancel | idle | answer done |
/// | opening | start | opening | none: the answer is on its way |
/// | listening | start | listening | answer listening |
/// | opening, listening | stop | finishing | stop |
/// | finishing | start, stop | finishing | none: done is on its way |
/// | opening, listening, finishing | cancel | idle | cancel, answer done |
/// | opening | live | listening | answer listening |
/// | opening, listening, finishing | couldNotStart | idle | answer unavailable |
/// | opening, listening, finishing | ended | idle | answer done |
/// | otherwise | live, couldNotStart, ended | unchanged | none |
///
/// So a button that lost track, such as after WorkFlow was reopened, is put
/// right by its next stop.
public enum MicrophoneRequestCore {
    /// The one app whose requests are obeyed.
    public static let allowedApp = "io.github.picturesuo.loon-living"

    public enum Request: String, Sendable, CaseIterable {
        case start, stop, cancel
    }

    public enum Answer: String, Sendable {
        case listening, done, unavailable
    }

    public enum State: Sendable, Hashable, CaseIterable {
        case idle, opening, listening, finishing
    }

    public enum Event: Sendable, Hashable {
        /// `frontApp` is a bundle identifier. `isRecording` is whether any
        /// dictation records now, the requested one included.
        case request(Request, frontApp: String?, isRecording: Bool)
        /// The microphone of the requested dictation is on.
        case live
        case couldNotStart
        /// The requested dictation is over, however it ended.
        case ended
    }

    public enum Effect: Sendable, Hashable {
        case begin, stop, cancel
        case answer(Answer)
    }

    public static func reduce(_ state: State, _ event: Event) -> (State, [Effect]) {
        switch (state, event) {
        case (_, .request(_, let frontApp, _)) where frontApp != allowedApp: (state, [])

        case (.idle, .request(.start, _, isRecording: false)): (.opening, [.begin])
        case (.idle, .request(.start, _, isRecording: true)): (.idle, [.answer(.unavailable)])
        case (.idle, .request): (.idle, [.answer(.done)])
        case (_, .request(.cancel, _, _)): (.idle, [.cancel, .answer(.done)])
        case (.listening, .request(.start, _, _)): (.listening, [.answer(.listening)])
        case (.opening, .request(.stop, _, _)), (.listening, .request(.stop, _, _)): (.finishing, [.stop])
        case (.opening, .request), (.finishing, .request): (state, [])

        case (.idle, _): (.idle, [])
        case (.opening, .live): (.listening, [.answer(.listening)])
        case (_, .live): (state, [])
        case (_, .couldNotStart): (.idle, [.answer(.unavailable)])
        case (_, .ended): (.idle, [.answer(.done)])
        }
    }
}
