import AppKit
import Combine
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

// What a recording's level meter costs the main thread, and what it must
// not cost. No microphone is opened and nothing is recorded or played: the
// recording state is scripted and the levels are synthetic. No window is
// ever ordered in, so the owner sees nothing.

// MARK: - Helpers

/// Pushes synthetic levels into the shared meter the way
/// `AudioRecorder.startLevelMetering` does: 20 a second from a background
/// queue, hopping to the main queue.
final class SyntheticMeterFeed {
    enum Pattern {
        /// A silent room: every reading is 0.
        case silent
        /// Speech: the level changes on every reading.
        case speech
    }

    private let queue = DispatchQueue(label: "workflow.tests.synthetic-meter")
    private var timer: DispatchSourceTimer?
    private var tick = 0

    static func level(_ pattern: Pattern, tick: Int) -> CGFloat {
        switch pattern {
        case .silent: return 0
        case .speech:
            // Syllables: a slow swell with a faster ripple, always moving.
            let swell = 0.5 + 0.35 * sin(Double(tick) * 0.37)
            let ripple = 0.12 * sin(Double(tick) * 1.9)
            return CGFloat(min(max(swell + ripple, 0.05), 1))
        }
    }

    func start(_ pattern: Pattern) {
        stop()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.05, repeating: 0.05)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.tick += 1
            let level = Self.level(pattern, tick: self.tick)
            DispatchQueue.main.async {
                InputLevelMeter.shared.push(level)
            }
        }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }
}

/// A window that is never shown and answers for its own occlusion, so a test
/// can say "this window is on screen now" without putting one there. It
/// announces a change the way AppKit does.
final class ScriptedOcclusionWindow: NSWindow {
    var isOnScreen = false {
        didSet {
            guard isOnScreen != oldValue else { return }
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self)
        }
    }

    override var occlusionState: NSWindow.OcclusionState { isOnScreen ? .visible : [] }
}

/// The toolbar's record control alone in a window whose occlusion the test scripts.
@MainActor
private final class RecordControlHost: HostedControls {
    static let size = CGSize(width: 200, height: WFChrome.titleBarHeight)

    let window: ScriptedOcclusionWindow
    let hosting: LayoutCountingHostingView<AnyView>
    var host: NSView { hosting }

    init(status: DictationStatus, windowOnScreenOverride: Bool? = nil, reduceMotionOverride: Bool? = nil) {
        let control = RecordControlView(
            status: status, shortcut: "⌃ / fn",
            microphones: [MainWindowFixtures.microphone], currentMicrophoneID: MainWindowFixtures.microphone.id,
            onSelectMicrophone: { _ in }, onRecord: {}
        )
        .frame(width: Self.size.width, height: Self.size.height)
        .background(ThemePalette.contentBackground(.light))
        .environment(\.colorScheme, .light)
        .environment(\.windowOnScreenOverride, windowOnScreenOverride)
        .environment(\.reduceMotionOverride, reduceMotionOverride)
        window = ScriptedOcclusionWindow(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.borderless],
                                         backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        hosting = LayoutCountingHostingView(rootView: AnyView(control))
        window.contentView = hosting
        hosting.frame = NSRect(origin: .zero, size: Self.size)
        settle()
    }

    /// Lets SwiftUI finish what it has to draw, without showing anything.
    func settle(_ seconds: TimeInterval = 0.4) {
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        hosting.layoutSubtreeIfNeeded()
    }

    /// Runs the main run loop until `condition` holds; false if `timeout`
    /// passes first. A loaded machine only makes this take longer.
    func wait(timeout: TimeInterval = 5, until condition: () throws -> Bool) rethrows -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            hosting.layoutSubtreeIfNeeded()
            if try condition() { return true }
            guard Date() < deadline else { return false }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }

    func render() throws -> NSBitmapImageRep {
        hosting.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        return bitmap
    }

    /// Whether two renders `interval` apart differ within `timeout`: something is moving.
    func moves(interval: TimeInterval = 0.25, timeout: TimeInterval = 5) throws -> Bool {
        try wait(timeout: timeout) {
            let first = try XCTUnwrap(render().tiffRepresentation)
            RunLoop.main.run(until: Date().addingTimeInterval(interval))
            return try XCTUnwrap(render().tiffRepresentation) != first
        }
    }

    /// Whether two renders `interval` apart are identical within `timeout`: nothing is moving.
    func holdsStill(interval: TimeInterval = 0.25, timeout: TimeInterval = 5) throws -> Bool {
        try wait(timeout: timeout) {
            let first = try XCTUnwrap(render().tiffRepresentation)
            RunLoop.main.run(until: Date().addingTimeInterval(interval))
            return try XCTUnwrap(render().tiffRepresentation) == first
        }
    }

    /// The color between the resting halo and the record control's ring:
    /// the toolbar's surface while the halo rests, tinted while the halo has
    /// grown with a voice.
    func haloPixel() throws -> NSColor {
        let metrics = RecordControlView.metrics
        let record = try XCTUnwrap(buttons.first {
            abs($0.frame.width - metrics.size) < 1 && abs($0.frame.height - metrics.size) < 1
        }, "No record control")
        let frame = frameInHost(record)
        let bitmap = try render()
        let scale = CGFloat(bitmap.pixelsWide) / hosting.bounds.width
        let restingHalo = RecordButtonFace.haloDiameter(level: 0, reduceMotion: false, metrics: metrics) / 2
        let ringInside = metrics.size / 2 - metrics.ring
        let offset = (restingHalo + ringInside) / 2 * CGFloat(0.5).squareRoot()
        let color = bitmap.colorAt(x: Int((frame.midX + offset) * scale), y: Int((frame.midY + offset) * scale))
        return try XCTUnwrap(color?.usingColorSpace(.sRGB))
    }

    func close() {
        window.contentView = nil
        window.close()
    }
}

private func colorDistance(_ a: NSColor, _ b: NSColor) -> CGFloat {
    max(abs(a.redComponent - b.redComponent), abs(a.greenComponent - b.greenComponent), abs(a.blueComponent - b.blueComponent))
}

// MARK: - Regression

/// The level meter must not make the main thread draw what nobody can see.
/// Regression for the Nov 2026 observation of the installed app at 82 to 92
/// percent of a core on its main thread through a recording of almost an
/// hour while none of its windows was on screen: the record control kept
/// following the meter, and SwiftUI kept redrawing its window at the
/// display's rate for nobody. A silent microphone cost a redraw 20 times a
/// second as well, because the meter published readings that changed nothing.
@MainActor
final class RecordingMeterCostTests: XCTestCase {
    private final class ScriptedRecordingViewModel: ContentViewModel {
        var scriptedRecording = false
        override var isRecording: Bool { scriptedRecording }
    }

    private let feed = SyntheticMeterFeed()
    private var appStorage: UserDefaults!
    private var appStorageSuite: String!
    private var savedMicrophones: [MicrophoneService.AudioDevice] = []
    private var savedCurrentMicrophone: MicrophoneService.AudioDevice?

    override func setUp() {
        super.setUp()
        appStorageSuite = "RecordingMeterCostTests-\(UUID().uuidString)"
        appStorage = UserDefaults(suiteName: appStorageSuite)
        let microphones = MicrophoneService.shared
        savedMicrophones = microphones.availableMicrophones
        savedCurrentMicrophone = microphones.currentMicrophone
        microphones.availableMicrophones = [MainWindowFixtures.microphone]
        microphones.currentMicrophone = MainWindowFixtures.microphone
        InputLevelMeter.shared.reset()
    }

    override func tearDown() {
        feed.stop()
        InputLevelMeter.shared.reset()
        appStorage.removePersistentDomain(forName: appStorageSuite)
        MicrophoneService.shared.availableMicrophones = savedMicrophones
        MicrophoneService.shared.currentMicrophone = savedCurrentMicrophone
        super.tearDown()
    }

    // MARK: The meter

    /// Silence, and a tone once the smoothed level has settled, publish
    /// nothing: every published value redraws whatever watches the meter.
    func testAReadingThatChangesNothingIsNotPublished() {
        let meter = InputLevelMeter()
        var published = 0
        let watching = meter.objectWillChange.sink { published += 1 }
        defer { watching.cancel() }

        for _ in 0..<40 { meter.push(0) }
        XCTAssertEqual(published, 0, "A silent microphone published \(published) changes in two seconds")

        meter.push(0.8)
        XCTAssertGreaterThan(published, 0, "A voice is published")
        XCTAssertGreaterThan(meter.level, 0.4)
        XCTAssertEqual(meter.history.last, meter.level, "The newest reading ends the history")

        for _ in 0..<200 { meter.push(0) }
        XCTAssertEqual(meter.level, 0)
        XCTAssertEqual(meter.history, Array(repeating: 0, count: InputLevelMeter.historyLength))
        let afterSpeech = published
        for _ in 0..<40 { meter.push(0) }
        XCTAssertEqual(published, afterSpeech, "Silence after speech goes quiet again")

        for _ in 0..<400 { meter.push(0.5) }
        XCTAssertEqual(meter.level, 0.5, accuracy: 0.001)
        let settled = published
        for _ in 0..<40 { meter.push(0.5) }
        XCTAssertEqual(published, settled, "A steady tone stops publishing once its level has settled")
    }

    /// A view that watches a feed, not the meter, is redrawn only while its feed is on.
    func testAFeedFollowsTheMeterOnlyWhileItIsOn() {
        let meter = InputLevelMeter()
        let feed = InputLevelFeed(meter: meter)
        var published = 0
        let watching = feed.objectWillChange.sink { published += 1 }
        defer { watching.cancel() }

        meter.push(0.8)
        XCTAssertFalse(feed.isOn)
        XCTAssertEqual(feed.level, 0)
        XCTAssertEqual(published, 0, "A feed that is off publishes nothing")

        feed.isOn = true
        XCTAssertEqual(feed.level, meter.level, "Turned on, it takes the meter's level at once")
        meter.push(1)
        XCTAssertEqual(feed.level, meter.level, "and follows it")

        feed.isOn = false
        XCTAssertEqual(feed.level, 0, "Turned off, it rests")
        let whenOff = published
        meter.push(0.2)
        meter.push(0.9)
        XCTAssertEqual(published, whenOff, "and publishes nothing more")
        XCTAssertEqual(feed.level, 0)
    }

    /// The bug: the recorder read the microphone's loudness 20 times a
    /// second with nothing showing it.
    func testTheMicrophoneIsMeteredOnlyWhileAViewShowsItsLevel() async throws {
        let (capture, stop) = try await recordWithNothingShowingTheLevel()

        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 60, height: 30), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: LiveIndicatorWaveform())
        window.contentView?.layoutSubtreeIfNeeded()
        await waitUntil { InputLevelMeter.shared.level > 0.4 }
        XCTAssertGreaterThan(InputLevelMeter.shared.level, 0.4, "The capsule's bars follow the voice")

        window.contentView = nil
        await waitUntil { InputLevelMeter.shared.level == 0 }
        let readings = capture.levelReadings
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(capture.levelReadings, readings, "The capsule is gone")
        await stop()
    }

    /// A meeting has no capsule: the main window's record button, which
    /// watches a feed, is then all that keeps the microphone metered.
    func testTheRecordButtonsFeedAloneKeepsTheMicrophoneMetered() async throws {
        let (capture, stop) = try await recordWithNothingShowingTheLevel()
        let feed = InputLevelFeed()
        feed.isOn = true
        await waitUntil { feed.level > 0.4 }
        XCTAssertGreaterThan(feed.level, 0.4, "The record button follows the voice")

        feed.isOn = false
        await waitUntil { InputLevelMeter.shared.level == 0 }
        let readings = capture.levelReadings
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(capture.levelReadings, readings, "The record button is off screen")
        await stop()
    }

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private func recordWithNothingShowingTheLevel() async throws -> (capture: ScriptedCapture, stop: () async -> Void) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-meter-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let hardware = ScriptedRecordingHardware()
        let recorder = AudioRecorder(hardware: hardware, temporaryDirectory: directory, stopTail: 0.05)
        let session = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: session))
        await waitUntil { !hardware.captures.isEmpty }
        let capture = try XCTUnwrap(hardware.captures.first)
        XCTAssertFalse(InputLevelMeter.shared.isShown.value, "An earlier test left a level on show")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(capture.levelReadings, 0, "Nothing shows the level")
        return (capture, { _ = await recorder.stopRecording(sessionID: session) })
    }

    // MARK: The record control

    /// The halo grows with the voice while its window is on screen, rests
    /// while it is not, and SwiftUI lays the window out for none of the
    /// readings that arrive meanwhile.
    func testTheRecordControlFollowsTheMeterOnlyWhileItsWindowIsOnScreen() throws {
        let bar = RecordControlHost(status: .meeting(65))
        defer { bar.close() }
        let resting = try bar.haloPixel()
        func follows() throws -> Bool { colorDistance(try bar.haloPixel(), resting) > 0.04 }
        func rests() throws -> Bool { colorDistance(try bar.haloPixel(), resting) < 0.01 }

        bar.window.isOnScreen = true
        for _ in 0..<12 { InputLevelMeter.shared.push(0.9) }
        XCTAssertTrue(try bar.wait(until: follows), "On screen, the halo grows with the voice")

        bar.window.isOnScreen = false
        XCTAssertTrue(try bar.wait(until: rests), "Off screen, the halo rests")
        bar.settle()

        let before = bar.hosting.layoutPasses
        feed.start(.speech)
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        feed.stop()
        let passes = bar.hosting.layoutPasses - before
        XCTAssertLessThanOrEqual(passes, 4, "SwiftUI laid an off-screen window out \(passes) times in 1.5 s for the meter")
        XCTAssertTrue(try rests(), "and the halo stayed at rest")

        for _ in 0..<12 { InputLevelMeter.shared.push(0.9) }
        bar.window.isOnScreen = true
        XCTAssertTrue(try bar.wait(until: follows), "Seen again, the halo follows the voice again")
    }

    /// The arc that turns while the app transcribes turns on screen and
    /// holds still off screen.
    func testTheTurningArcHoldsStillWhileItsWindowIsOffScreen() throws {
        // Reduce Motion is pinned off: with it on, the control draws a steady
        // ring in place of the arc, and GitHub's macOS runner images turn it on.
        let bar = RecordControlHost(status: .transcribing, reduceMotionOverride: false)
        defer { bar.close() }

        bar.window.isOnScreen = true
        XCTAssertTrue(try bar.moves(), "On screen, the arc turns")

        bar.window.isOnScreen = false
        XCTAssertTrue(try bar.holdsStill(), "Off screen, the arc holds still")
        let before = bar.hosting.layoutPasses
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        let passes = bar.hosting.layoutPasses - before
        XCTAssertLessThanOrEqual(passes, 4, "SwiftUI laid an off-screen window out \(passes) times in 1.5 s for the arc")

        bar.window.isOnScreen = true
        XCTAssertTrue(try bar.moves(), "Seen again, the arc turns again")
    }

    // MARK: The main window

    /// The whole main window, recording: off screen it is not laid out for
    /// the meter whatever the microphone hears, and on screen a silent
    /// microphone redraws nothing. Only the bar's clock, once a second, does.
    func testTheMainWindowIsNotRedrawnForAMeterItCannotShow() throws {
        let cases: [(name: String, windowOnScreen: Bool?, meter: SyntheticMeterFeed.Pattern)] = [
            ("off screen, speech", nil, .speech),
            ("off screen, silence", nil, .silent),
            ("on screen, silence", true, .silent),
        ]
        for item in cases {
            let host = try MainWindowHost(
                recordings: MainWindowFixtures.history(), size: CGSize(width: 560, height: 720), scheme: .light,
                appStorage: appStorage, windowOnScreen: item.windowOnScreen
            ) { ScriptedRecordingViewModel(transcriptionService: $0, transcriptionQueue: $1, recordingStore: $2) }
            defer { host.close() }
            let model = try XCTUnwrap(host.viewModel as? ScriptedRecordingViewModel)
            model.scriptedRecording = true
            model.updateRecorderState(isRecording: true, isConnecting: false)
            host.settle()
            XCTAssertFalse(host.window.isVisible, "The window is never shown")

            InputLevelMeter.shared.reset()
            feed.start(item.meter)
            // Past the start: the window learns where it stands and the first
            // readings arrive. Counting begins once it has gone quiet, or
            // after 5 s if it never does.
            let deadline = Date().addingTimeInterval(5)
            var settling = host.layoutPasses()
            repeat {
                settling = host.layoutPasses()
                RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            } while host.layoutPasses() - settling > 1 && Date() < deadline
            let before = host.layoutPasses()
            RunLoop.main.run(until: Date().addingTimeInterval(1.5))
            let passes = host.layoutPasses() - before
            feed.stop()
            XCTAssertLessThanOrEqual(passes, 8, "\(item.name): the main window was laid out \(passes) times in 1.5 s")
        }
    }
}
