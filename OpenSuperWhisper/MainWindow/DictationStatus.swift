import Foundation

/// What the window's dictation is doing, for the toolbar's record control.
enum DictationStatus: Equatable {
    case ready, connecting, transcribing, loadingModel, processingQueue, savingMeeting, noMicrophone
    /// A meeting was started and its microphone has not delivered audio yet.
    case meetingConnecting
    case recording(TimeInterval)
    case meeting(TimeInterval)

    /// A meeting that was started and not stopped. While its microphone is
    /// still connecting it records nothing yet, and can still be stopped.
    static func startedMeeting(isConnecting: Bool) -> DictationStatus {
        isConnecting ? .meetingConnecting : .meeting(0)
    }

    /// The status from the services' states, in priority order: this
    /// window's dictation, which can run beside a meeting and is what the
    /// person is watching, then a meeting, then the shared services.
    static func current(
        meetingSaving: Bool,
        meetingRecording: Bool,
        meetingConnecting: Bool,
        dictationState: RecordingState,
        isRecording: Bool,
        isLoadingModel: Bool,
        isProcessing: Bool,
        hasMicrophone: Bool
    ) -> DictationStatus {
        if dictationState == .decoding { return .transcribing }
        // Stopping dictation must remain available even when another service becomes busy.
        if isRecording { return .recording(0) }
        if dictationState == .connecting || dictationState == .recording { return .connecting }
        if meetingSaving { return .savingMeeting }
        if meetingRecording { return .startedMeeting(isConnecting: meetingConnecting) }
        if isLoadingModel { return .loadingModel }
        if isProcessing { return .processingQueue }
        if !hasMicrophone { return .noMicrophone }
        return .ready
    }

    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }
    var canActivate: Bool { recordPhase.isEnabled }

    /// What the record control draws. Listening needs a recorder-owned
    /// session; an optimistic start shows Connecting until audio arrives.
    var recordPhase: RecordButtonPhase {
        switch self {
        case .ready: .ready
        case .recording: .listening
        case .meeting: .meeting
        case .meetingConnecting: .meetingConnecting
        case .connecting: .connecting
        case .transcribing, .loadingModel, .processingQueue, .savingMeeting: .working
        case .noMicrophone: .unavailable
        }
    }

    /// The words beside the toolbar's record button: the timer while
    /// recording, otherwise what keeps it from starting. Ready and
    /// transcribing say nothing here; History's live row says Transcribing.
    var toolbarLabel: String? {
        switch self {
        case .recording(let duration): WFTime.clock(duration)
        case .meeting(let duration): "Meeting \(WFTime.clock(duration))"
        case .connecting, .meetingConnecting: "Connecting…"
        case .loadingModel: "Loading model…"
        case .processingQueue: "Processing…"
        case .savingMeeting: "Saving meeting…"
        case .noMicrophone: "No microphone"
        case .ready, .transcribing: nil
        }
    }

    var title: String {
        switch self {
        case .ready: return "Ready to dictate"
        case .recording: return "Listening"
        case .connecting, .meetingConnecting: return "Connecting microphone…"
        case .transcribing: return "Transcribing your dictation…"
        case .loadingModel: return "Loading speech model…"
        case .processingQueue: return "Processing audio…"
        case .meeting: return "Recording meeting"
        case .savingMeeting: return "Saving meeting…"
        case .noMicrophone: return "No microphone available"
        }
    }

    func detail(shortcut: String) -> String {
        switch self {
        case .recording(let duration): return "\(WFTime.clock(duration)) · Stop when you’re finished"
        case .meeting(let duration): return "\(WFTime.clock(duration)) · Stop to save it to History"
        case .ready: return shortcut.isEmpty ? "Click the microphone to start" : "Press \(shortcut) to dictate anywhere"
        case .connecting: return "Your microphone is getting ready"
        case .meetingConnecting: return "The meeting starts when your microphone is ready"
        case .transcribing, .loadingModel, .processingQueue, .savingMeeting: return "You can keep browsing your history"
        case .noMicrophone: return "Connect a microphone to start dictating"
        }
    }

    var recordAccessibilityLabel: String {
        switch self {
        case .recording: "Stop recording"
        case .meeting: "Stop & save meeting"
        case .meetingConnecting: "Stop meeting"
        default: "Start recording"
        }
    }

    func recordAccessibilityHint(shortcut: String) -> String {
        switch self {
        case .recording: "Stops recording and begins transcription"
        case .meeting: "Stops the meeting recording and adds it to History"
        case .meetingConnecting: "Stops the meeting; audio recorded by then is added to History"
        default: detail(shortcut: shortcut)
        }
    }
}
