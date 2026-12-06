import AppKit
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// What the floating capsule costs while it is on screen: this process's CPU
/// and the window server's, which composites the capsule (and, on macOS 26,
/// draws its Liquid Glass). Offscreen renders cannot measure either, so this
/// probe orders the real panel in and is skipped unless
/// WF_CAPSULE_ONSCREEN_OUT names a folder for its results. No microphone is
/// opened: the meter is fed synthetic speech. Both windows ignore clicks.
///
/// The probe uses no type the capsule change added, so the same file runs
/// on the revision before it for a comparison: copy it onto that revision,
/// run both with the same environment, and give each its own
/// WF_CAPSULE_REVISION (required, written into the results) and output
/// folder. WF_CAPSULE_APPEARANCE=light|dark sets the test app's appearance,
/// so both runs can match.
///
/// A small backdrop window, half white page and half dark page, sits behind
/// the capsule. The listening sample counts only when the panel is ordered
/// in, unoccluded, fully opaque and settled, and both window server readings
/// parse; otherwise the test fails and writes no `cost.json`. After it, the
/// capsule shows and hides WF_CAPSULE_SPRING_CYCLES times while the probe
/// samples its layer's presentation opacity, then moves between the halves
/// and through its states by setting the panel's origin (a scripted move,
/// not a drag). Each pose writes `pose.json` (its name and screen rectangle,
/// top-left origin) and holds for WF_CAPSULE_POSE_SECONDS, so a screen
/// capture taken outside the test can photograph or record it.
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
        NSApp.appearance = nil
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
        let revision = try XCTUnwrap(environment["WF_CAPSULE_REVISION"].flatMap { $0.isEmpty ? nil : $0 },
                                     "Name the measured revision in WF_CAPSULE_REVISION")
        let out = URL(fileURLWithPath: outPath, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let measureSeconds = Double(environment["WF_CAPSULE_MEASURE_SECONDS"] ?? "") ?? 30
        let poseSeconds = Double(environment["WF_CAPSULE_POSE_SECONDS"] ?? "") ?? 0
        let springCycles = Int(environment["WF_CAPSULE_SPRING_CYCLES"] ?? "") ?? 0
        switch environment["WF_CAPSULE_APPEARANCE"] {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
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
        // The product's capsule takes drags; the probe's must not take the
        // person's clicks while it is up.
        panel.ignoresMouseEvents = true
        defer {
            manager.stopForce()
            spin(1)
            panel.orderOut(nil)
        }

        /// Binds the panel's current idle content to a listening session,
        /// the way a dictation does, without prepare()'s global Esc shortcut.
        func startSession() throws -> IndicatorViewModel {
            let host = try XCTUnwrap(panel.contentView as? IndicatorHostingView)
            let session = host.rootView.viewModel
            session.delegate = manager
            manager.viewModel = session
            session.recordingStartedAt = Date()
            session.state = .recording
            return session
        }
        let anchor = CGPoint(x: backdrop.frame.minX + backdropSize.width * 0.25, y: backdrop.frame.midY)
        func placeCapsule(overLeftHalf: Bool) {
            let x = backdrop.frame.minX + backdropSize.width * (overLeftHalf ? 0.25 : 0.75)
            let center = CGPoint(x: x, y: backdrop.frame.midY)
            panel.setFrameOrigin(IndicatorPlacement.windowOrigin(forCardCenter: center, windowSize: panel.frame.size))
        }

        // Idle: nothing of ours on screen.
        let idle = try measure(seconds: min(measureSeconds, 15))

        // Listening on screen, as in a dictation.
        var session = try startSession()
        backdrop.orderFrontRegardless()
        manager.presentWindow(for: session, nearPoint: anchor)
        placeCapsule(overLeftHalf: true)
        feed.start(.speech)
        spin(1.5)
        try assertSettledOnScreen(panel)
        let layerClasses = Self.layerClassNames(in: try XCTUnwrap(panel.contentView?.layer))
        let listening = try measure(seconds: measureSeconds)
        try assertSettledOnScreen(panel)

        // Show and hide, sampling the spring as the window server draws it.
        var springs: [[String: Any]] = []
        if springCycles > 0 { try writePose("spring", backdrop: backdrop, screen: screen, to: out) }
        for cycle in 0..<springCycles {
            manager.stopForce()
            let hide = sampleOpacity(of: panel, for: 0.6)
            XCTAssertTrue(spin(until: { manager.viewModel == nil }, timeout: 5), "hide() did not finish")
            session = try startSession()
            manager.presentWindow(for: session, nearPoint: anchor)
            placeCapsule(overLeftHalf: cycle % 2 == 0)
            let appear = sampleOpacity(of: panel, for: 0.8)
            springs.append(["cycle": cycle, "hide": hide, "appear": appear])
            spin(0.4)
        }
        if springCycles > 0 { try assertSettledOnScreen(panel) }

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
                    try writePose(pose, backdrop: backdrop, screen: screen, to: out)
                    spin(poseSeconds)
                }
            }
        }
        try? FileManager.default.removeItem(at: out.appendingPathComponent("pose.json"))
        feed.stop()

        let result: [String: Any] = [
            "revision": revision,
            "os": ProcessInfo.processInfo.operatingSystemVersionString,
            "loadAverage": loadAverage(),
            // Inputs, not the drawn result: what the system reports.
            "settings": [
                "reduceTransparency": NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
                "increaseContrast": NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
                "appearance": NSApp.effectiveAppearance.name.rawValue,
            ],
            // Observed: the Core Animation layer classes under the shown panel.
            "observedLayerClasses": layerClasses,
            "idle": idle,
            "listeningOnScreen": listening,
            "springs": springs,
            "poses": poses,
        ]
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: out.appendingPathComponent("cost.json"))
    }

    // MARK: Helpers

    /// CPU over `seconds`, as percent of one core: this process from
    /// getrusage and the window server from `ps`.
    private func measure(seconds: TimeInterval) throws -> [String: Double] {
        let appStart = processCPUSeconds()
        let serverStart = try XCTUnwrap(windowServerCPUSeconds(), "No window server reading")
        let start = Date()
        spin(seconds)
        let elapsed = Date().timeIntervalSince(start)
        let serverEnd = try XCTUnwrap(windowServerCPUSeconds(), "No window server reading")
        let app = (processCPUSeconds() - appStart) / elapsed * 100
        return ["seconds": elapsed, "appPercent": app, "windowServerPercent": (serverEnd - serverStart) / elapsed * 100]
    }

    /// The panel is in, nothing covers it, and the appear spring has ended.
    private func assertSettledOnScreen(_ panel: NSWindow) throws {
        guard panel.isVisible, panel.occlusionState.contains(.visible), panel.alphaValue == 1 else {
            throw ProbeError("The capsule is not visible on screen: occlusion \(panel.occlusionState.rawValue)")
        }
        let layer = try XCTUnwrap(panel.contentView?.layer)
        let opacity = layer.presentation()?.opacity ?? layer.opacity
        guard opacity > 0.99, layer.animationKeys()?.isEmpty ?? true else {
            throw ProbeError("The capsule is not settled: opacity \(opacity), animations \(layer.animationKeys() ?? [])")
        }
    }

    /// The hosting layer's presentation opacity every frame for `seconds`:
    /// how many frames sat strictly between hidden and shown, and the range.
    private func sampleOpacity(of panel: NSWindow, for seconds: TimeInterval) -> [String: Any] {
        var values: [Float] = []
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            spin(1.0 / 120)
            if let layer = panel.contentView?.layer { values.append(layer.presentation()?.opacity ?? layer.opacity) }
        }
        return [
            "frames": values.count,
            "inBetweenFrames": values.filter { $0 > 0.01 && $0 < 0.99 }.count,
            "min": Double(values.min() ?? -1), "max": Double(values.max() ?? -1),
        ]
    }

    private static func layerClassNames(in layer: CALayer) -> [String] {
        var names = Set<String>()
        var stack = [layer]
        while let next = stack.popLast() {
            names.insert(String(describing: type(of: next)))
            stack.append(contentsOf: next.sublayers ?? [])
        }
        return names.sorted()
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
        let parts = field.split(separator: ":", omittingEmptySubsequences: false).map { Double($0) }
        guard (2...3).contains(parts.count), !parts.contains(nil) else { return nil }
        return parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
    }

    private func loadAverage() -> Double {
        var load = [Double](repeating: 0, count: 3)
        return getloadavg(&load, 3) > 0 ? load[0] : -1
    }

    private func writePose(_ name: String, backdrop: NSWindow, screen: NSScreen, to out: URL) throws {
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

    @discardableResult
    private func spin(until condition: () -> Bool, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { spin(0.02) }
        return condition()
    }
}

private struct ProbeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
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
