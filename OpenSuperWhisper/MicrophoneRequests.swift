import AppKit
import DictationCore

/// Lets one other app's microphone button start, stop and cancel a dictation
/// (`MicrophoneRequestCore` says which app and when). Requests and answers are
/// distributed notifications whose `object` is the one word they carry; no
/// spoken words travel in them. The words are pasted into that app, as spoken.
@MainActor
final class MicrophoneRequests: NSObject {
    static let shared = MicrophoneRequests(indicator: .shared)

    nonisolated static let requestName = Notification.Name("com.picturesuo.WorkFlow.dictation.request")
    nonisolated static let answerName = Notification.Name("com.picturesuo.WorkFlow.dictation.state")

    private let indicator: IndicatorWindowManager
    private let answerName: Notification.Name
    private let frontApp: () -> PasteTarget
    private var state = MicrophoneRequestCore.State.idle
    private var dictation: IndicatorViewModel?

    /// Tests pass names of their own, since every app on the Mac hears the real ones.
    init(
        indicator: IndicatorWindowManager,
        requestName: Notification.Name = MicrophoneRequests.requestName,
        answerName: Notification.Name = MicrophoneRequests.answerName,
        frontApp: @escaping () -> PasteTarget = PasteTarget.captureFrontmost
    ) {
        self.indicator = indicator
        self.answerName = answerName
        self.frontApp = frontApp
        super.init()
        // AppKit holds distributed notifications back until the app is in
        // front, which WorkFlow is not while someone dictates into another app.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(requested(_:)), name: requestName,
            object: nil, suspensionBehavior: .deliverImmediately
        )
    }

    deinit { DistributedNotificationCenter.default().removeObserver(self) }

    @objc private func requested(_ notification: Notification) {
        guard let request = (notification.object as? String).flatMap(MicrophoneRequestCore.Request.init) else { return }
        // Read once, so the app that was checked is the one pasted into.
        let app = frontApp()
        let isRecording = indicator.viewModel?.isCapturing == true
        handle(.request(request, frontApp: app.bundleID, isRecording: isRecording), app: app)
    }

    private func handle(_ event: MicrophoneRequestCore.Event, app: PasteTarget? = nil) {
        let (next, effects) = MicrophoneRequestCore.reduce(state, event)
        state = next
        for effect in effects {
            switch effect {
            case .begin: begin(pasteTarget: app)
            case .stop: dictation?.startDecoding()
            case .cancel: cancel()
            case .answer(let answer):
                DistributedNotificationCenter.default().postNotificationName(
                    answerName, object: answer.rawValue, deliverImmediately: true
                )
            }
        }
        if state == .idle { dictation = nil }
    }

    private func begin(pasteTarget: PasteTarget?) {
        let dictation = indicator.prepare(pasteTarget: pasteTarget)
        self.dictation = dictation
        dictation.pastesAsSpoken = true
        dictation.onProgress = { [weak self, weak dictation] progress in
            // A cancelled dictation still ends later, while the next one may be open.
            guard let self, let dictation, self.dictation === dictation else { return }
            self.handle(progress)
        }
        dictation.startRecording()
        indicator.presentWindow(for: dictation)
    }

    private func cancel() {
        guard let dictation else { return }
        self.dictation = nil
        // The capsule may already show a newer dictation begun with the shortcut.
        if indicator.viewModel === dictation {
            indicator.stopForce()
        } else {
            dictation.cancelRecording()
        }
    }
}
