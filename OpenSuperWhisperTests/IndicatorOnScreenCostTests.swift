import AppKit
import XCTest
@testable import OpenSuperWhisper

/// What the floating capsule costs while it is on screen: this process's CPU
/// and the window server's, which composites the capsule (and, on macOS 26,
/// draws its Liquid Glass). Offscreen renders cannot measure either, so this
/// probe orders the real panel in and is skipped unless
/// WF_CAPSULE_ONSCREEN_OUT names a folder for its results. No microphone is
/// opened: the meter is fed synthetic speech.
///
/// While it runs, a small backdrop window, half white page and half dark
/// page, sits behind the capsule, and the capsule moves between the halves
/// and through its states. Each pose writes `pose.json` (its name and screen
/// rectangle, top-left origin) and holds for WF_CAPSULE_POSE_SECONDS, so a
/// screen capture taken outside the test can photograph it.
@MainActor
final class IndicatorOnScreenCostTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private let feed = SyntheticMeterFeed()

    override func setUp() {
        super.setUp()
        suiteName = "IndicatorOnScreenCostTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        feed.stop()
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testListeningCapsuleOnScreenCost() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let outPath = environment["WF_CAPSULE_ONSCREEN_OUT"], !outPath.isEmpty else {
            throw XCTSkip("Shows a window on screen; set WF_CAPSULE_ONSCREEN_OUT to run it")
        }
        let out = URL(fileURLWithPath: outPath, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let measureSeconds = Double(environment["WF_CAPSULE_MEASURE_SECONDS"] ?? "") ?? 30
        let poseSeconds = Double(environment["WF_CAPSULE_POSE_SECONDS"] ?? "") ?? 0
        let screen = try XCTUnwrap(NSScreen.screens.first)

        // Backdrop: a white page on the left, a dark editor on the right.
        let backdropSize = NSSize(width: 560, height: 140)
        let backdrop = NSWindow(
            contentRect: NSRect(x: screen.frame.midX - backdropSize.width / 2, y: screen.frame.midY - backdropSize.height / 2,
                                width: backdropSize.width, height: backdropSize.height),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        backdrop.isReleasedWhenClosed = false
        backdrop.level = .floating
        backdrop.ignoresMouseEvents = true
        backdrop.contentView = NSHostingView(rootView: BackdropPages())
        defer { backdrop.orderOut(nil) }

        let manager = IndicatorWindowManager(defaults: defaults)
        manager.warmUp()
        let panel = try XCTUnwrap(manager.window)
        let host = try XCTUnwrap(panel.contentView as? IndicatorHostingView)
        let session = host.rootView.viewModel
        session.delegate = manager
        manager.viewModel = session
        defer {
            manager.stopForce()
            spin(1)
            panel.orderOut(nil)
        }

        func placeCapsule(overLeftHalf: Bool) {
            let x = backdrop.frame.minX + backdropSize.width * (overLeftHalf ? 0.25 : 0.75)
            let center = CGPoint(x: x, y: backdrop.frame.midY)
            panel.setFrameOrigin(IndicatorPlacement.windowOrigin(forCardCenter: center, windowSize: panel.frame.size))
        }

        // Idle: nothing of ours on screen.
        let idle = measure(seconds: min(measureSeconds, 15))

        // Listening on screen, as in a dictation.
        session.recordingStartedAt = Date()
        session.state = .recording
        backdrop.orderFrontRegardless()
        manager.presentWindow(for: session, nearPoint: CGPoint(x: backdrop.frame.minX + 140, y: backdrop.frame.midY))
        placeCapsule(overLeftHalf: true)
        feed.start(.speech)
        spin(1)
        XCTAssertTrue(panel.isVisible, "The capsule is on screen")
        let listening = measure(seconds: measureSeconds)

        // Poses for photographs.
        var poses: [String] = []
        if poseSeconds > 0 {
            let states: [(String, RecordingState)] = [
                ("listening", .recording), ("transcribing", .decoding), ("cut-short", .recordingCutShort),
            ]
            for (name, state) in states {
                session.state = state
                for left in [true, false] {
                    placeCapsule(overLeftHalf: left)
                    spin(0.6)
                    let pose = "\(name)-over-\(left ? "white" : "dark")"
                    poses.append(pose)
                    try writePose(pose, panel: panel, backdrop: backdrop, screen: screen, to: out)
                    spin(poseSeconds)
                }
            }
            try? FileManager.default.removeItem(at: out.appendingPathComponent("pose.json"))
        }
        feed.stop()

        let surface = CapsuleSurface.resolve(
            glassAvailable: CapsuleSurface.glassAvailable,
            reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
            increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        )
        let result: [String: Any] = [
            "surface": "\(surface)",
            "os": ProcessInfo.processInfo.operatingSystemVersionString,
            "loadAverage": loadAverage(),
            "idle": idle,
            "listeningOnScreen": listening,
            "poses": poses,
        ]
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: out.appendingPathComponent("cost.json"))
    }

    // MARK: Helpers

    /// CPU over `seconds`, as percent of one core: this process from
    /// getrusage and the window server from `ps`.
    private func measure(seconds: TimeInterval) -> [String: Double] {
        let appStart = processCPUSeconds(), serverStart = windowServerCPUSeconds()
        let start = Date()
        spin(seconds)
        let elapsed = Date().timeIntervalSince(start)
        let app = (processCPUSeconds() - appStart) / elapsed * 100
        var result: [String: Double] = ["seconds": elapsed, "appPercent": app]
        if let a = serverStart, let b = windowServerCPUSeconds() {
            result["windowServerPercent"] = (b - a) / elapsed * 100
        }
        return result
    }

    private func processCPUSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    /// The window server's accumulated CPU, from `ps -o time=` (m:ss.cc or
    /// h:mm:ss.cc).
    private func windowServerCPUSeconds() -> Double? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-ax", "-o", "comm=,time="]
        let pipe = Pipe()
        process.standardOutput = pipe
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let line = String(decoding: data, as: UTF8.self).split(separator: "\n").first { $0.contains("/WindowServer ") }
        guard let line, let field = line.split(separator: " ").last else { return nil }
        let parts = field.split(separator: ":").compactMap { Double($0) }
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    private func loadAverage() -> Double {
        var load = [Double](repeating: 0, count: 3)
        return getloadavg(&load, 3) > 0 ? load[0] : -1
    }

    private func writePose(_ name: String, panel: NSWindow, backdrop: NSWindow, screen: NSScreen, to out: URL) throws {
        // Screen captures take a top-left origin; Cocoa's is bottom-left.
        let top = screen.frame.maxY
        let frame = backdrop.frame
        let pose: [String: Any] = [
            "name": name,
            "x": Int(frame.minX), "y": Int(top - frame.maxY), "width": Int(frame.width), "height": Int(frame.height),
        ]
        let data = try JSONSerialization.data(withJSONObject: pose)
        try data.write(to: out.appendingPathComponent("pose.json"), options: .atomic)
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }
}

/// A white page with dark words beside a dark editor with light words.
private struct BackdropPages: View {
    var body: some View {
        HStack(spacing: 0) {
            Text("Problem 3. Find the derivative of f(x) = x³ − 4x and state where f is increasing.")
                .font(.system(size: 13))
                .foregroundStyle(Color.black)
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color.white)
            Text("let plan = \"Math & science\"\nif margin >= 3 { use(plan) }")
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Color(white: 0.85))
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(red: 30 / 255, green: 31 / 255, blue: 34 / 255))
        }
    }
}
