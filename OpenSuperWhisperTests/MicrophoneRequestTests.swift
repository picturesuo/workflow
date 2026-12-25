import DictationCore
import XCTest
@testable import OpenSuperWhisper

/// The ask: a browser's microphone button starts, stops and cancels a
/// dictation, is told listening, done or unavailable, and gets the words as
/// spoken whatever the cleanup settings say. While another app is in front,
/// its requests do nothing.
///
/// Requests and answers are real distributed notifications, under names of the
/// test's own. The rest is `ShortcutPressFixture`: the microphone, the speech
/// engine and the paste are scripted, and cleanup is on with a provider that
/// rewrites everything.
@MainActor
final class MicrophoneRequestTests: XCTestCase {
    private var app: ShortcutPressFixture!
    private var requests: MicrophoneRequests!
    private var button: ButtonStandIn!
    /// The app in front at each coming request; the allowed one once empty.
    private var frontApps: [String] = []
    private let rewriter = RewritingCleanup()

    override func setUp() async throws {
        let rewriter = rewriter
        app = try ShortcutPressFixture(cleanupPipeline: TranscriptCleanupPipeline(
            isEnabled: { true },
            providerResolver: { rewriter },
            vocabularyProvider: { [] },
            appRuleProvider: { _ in nil },
            bedrockBudgetProvider: { nil },
            filterProvider: { .builtIn(.everyday) },
            autoConfigProvider: { nil },
            failureRecorder: { _ in }
        ))
        button = ButtonStandIn()
        requests = MicrophoneRequests(
            indicator: app.indicator, requestName: button.requestName, answerName: button.answerName,
            frontApp: { [unowned self] in
                let bundleID = self.frontApps.isEmpty ? MicrophoneRequestCore.allowedApp : self.frontApps.removeFirst()
                return PasteTarget(pid: nil, bundleID: bundleID, appName: nil)
            }
        )
    }

    override func tearDown() async throws {
        requests = nil
        button = nil
        try await app.tearDown()
        app = nil
    }

    func testTwoPressesDictateTheWordsAsSpoken() async throws {
        button.send("start")
        await answers(["listening"])
        XCTAssertEqual(app.indicator.window?.isVisible, true, "The capsule shows")
        try await app.recording(1).feed(seconds: 1)

        button.send("stop")
        await app.wait("recognition") { !self.app.engine.enteredURLs.isEmpty }
        XCTAssertEqual(button.answers, ["listening"], "Not done before the words are in")
        app.engine.finish(try XCTUnwrap(app.engine.enteredURLs.first), text: "um open YouTube, um, and Docs")
        await answers(["listening", "done"])
        XCTAssertEqual(app.pasted, ["um open YouTube, um, and Docs"])
        XCTAssertEqual(rewriter.received, [], "No words went to the cleanup provider")
    }

    /// Each group ends with a request that is obeyed, since macOS keeps the
    /// order they were sent in: its answer shows the ones before had none.
    func testRequestsWhileAnotherAppIsInFrontDoNothing() async throws {
        frontApps = ["com.apple.TextEdit"]
        button.send("start")
        button.send("stop")
        await answers(["done"])
        XCTAssertNil(app.capsule)
        XCTAssertEqual(app.hardware.captures.count, 0)

        button.send("start")
        await answers(["done", "listening"])
        let capture = try await app.recording(1)
        frontApps = ["com.apple.TextEdit", "com.apple.TextEdit"]
        button.send("stop")
        button.send("cancel")
        button.send("start")
        await answers(["done", "listening", "listening"])
        XCTAssertEqual(capture.finishCount, 0)
        XCTAssertEqual(app.capsule, .recording)
    }

    func testCancelPastesNothing() async throws {
        button.send("start")
        await answers(["listening"])
        let capture = try await app.recording(1)
        capture.feed(seconds: 1)

        button.send("cancel")
        await answers(["listening", "done"])
        await app.wait("the capture to close") { capture.finishCount == 1 }
        await app.wait("the capsule to go") { self.app.capsule == nil }
        XCTAssertEqual(app.engine.enteredURLs, [])
        XCTAssertEqual(app.pasted, [])
    }

    func testAMicrophoneThatCannotStartIsUnavailable() async throws {
        app.connectMicrophone(false)
        button.send("start")
        await answers(["unavailable"])
        XCTAssertEqual(app.capsule, .noMicrophone)

        app.connectMicrophone(true)
        app.hardware.failStandardCapture(with: CocoaError(.fileWriteUnknown))
        button.send("start")
        await answers(["unavailable", "unavailable"])
        XCTAssertEqual(app.capsule, .recordingFailed)
    }

    /// The ask: a dictation started while a password field has focus is not
    /// recorded, whichever way it is started, and the capsule says so.
    func testAStartInAPasswordFieldIsUnavailable() async throws {
        app.passwordFieldHasFocus = true
        button.send("start")
        await answers(["unavailable"])
        XCTAssertEqual(app.capsule, .passwordField)
        XCTAssertEqual(app.indicator.window?.isVisible, true, "The notice shows")
        XCTAssertEqual(app.hardware.captures.count, 0)

        app.passwordFieldHasFocus = false
        button.send("start")
        await answers(["unavailable", "listening"])
    }

    func testTheShortcutAndEscEndTheRequestedDictation() async throws {
        button.send("start")
        await answers(["listening"])
        try await app.recording(1).feed(seconds: 1)
        await app.tap()
        await app.wait("recognition") { !self.app.engine.enteredURLs.isEmpty }
        app.engine.finish(try XCTUnwrap(app.engine.enteredURLs.first), text: "open Docs")
        await answers(["listening", "done"])
        XCTAssertEqual(app.pasted, ["open Docs"])
        await app.wait("the capsule to go") { self.app.capsule == nil }

        button.send("start")
        await answers(["listening", "done", "listening"])
        app.escape()
        await answers(["listening", "done", "listening", "done"])
    }

    func testADictationBegunWithTheShortcutIsLeftAlone() async throws {
        await app.tap()
        let capture = try await app.recording(1)
        capture.feed(seconds: 1)
        button.send("start")
        await answers(["unavailable"])
        button.send("stop")
        button.send("cancel")
        await answers(["unavailable", "done", "done"])
        XCTAssertEqual(capture.finishCount, 0)
        XCTAssertEqual(app.capsule, .recording)

        await app.tap()
        await app.wait("recognition") { !self.app.engine.enteredURLs.isEmpty }
        app.engine.finish(try XCTUnwrap(app.engine.enteredURLs.first), text: "open Docs")
        await app.wait("the paste") { !self.app.pasted.isEmpty }
        XCTAssertEqual(rewriter.received, ["open Docs"], "Its own cleanup still runs")
    }

    private func answers(_ expected: [String], file: StaticString = #filePath, line: UInt = #line) async {
        await app.wait("\(expected)", file: file, line: line) { self.button.answers.count >= expected.count }
        XCTAssertEqual(button.answers, expected, file: file, line: line)
    }
}

/// The other app's side: sends requests and keeps the answers.
@MainActor
private final class ButtonStandIn: NSObject {
    let requestName = Notification.Name("com.picturesuo.WorkFlow.tests.request.\(UUID())")
    let answerName = Notification.Name("com.picturesuo.WorkFlow.tests.state.\(UUID())")
    private(set) var answers: [String] = []

    override init() {
        super.init()
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(answered(_:)), name: answerName,
            object: nil, suspensionBehavior: .deliverImmediately
        )
    }

    deinit { DistributedNotificationCenter.default().removeObserver(self) }

    func send(_ request: String) {
        DistributedNotificationCenter.default().postNotificationName(requestName, object: request, deliverImmediately: true)
    }

    @objc private func answered(_ notification: Notification) {
        answers.append(notification.object as? String ?? "no word")
        XCTAssertNil(notification.userInfo)
    }
}

/// Changes every transcript, so words that came through it are told apart.
private final class RewritingCleanup: TranscriptCleanupProviding, @unchecked Sendable {
    let providerID: CleanupProviderID = .bedrock
    private let lock = NSLock()
    private var transcripts: [String] = []

    var received: [String] { lock.withLock { transcripts } }

    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        lock.withLock { transcripts.append(transcript) }
        return CleanupProviderResult(text: transcript + ".", inputTokens: 1, outputTokens: 1, modelID: "fixture")
    }
}
