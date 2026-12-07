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
/// so both runs can match. WF_CAPSULE_PAGE_CENTER=x,y (screen points from
/// the top left) moves the backdrop from the screen's center, to keep it
/// clear of a window the probe must not cover or move, such as another
/// app's alert.
///
/// A small backdrop window, half white page and half dark page, sits behind
/// the capsule. The listening sample counts only when, at every check during
/// it, the panel is in, settled and fully opaque, the whole capsule lies on
/// the backdrop, no other window lies over any part of the backdrop (read
/// from window bounds only), and Reduce Transparency and
/// Increase Contrast are off (the comparison is of the default capsule on
/// each revision); and when both window server readings parse, come from the
/// same process and do not go backwards. Otherwise the test fails and writes
/// no `cost.json`. The output folder must be new or empty, so a result can
/// only come from this run. After the listening sample, the
/// capsule shows and hides WF_CAPSULE_SPRING_CYCLES times while the probe
/// samples its layer's presentation opacity, then moves between the halves
/// and through its states by setting the panel's origin (a scripted move,
/// not a drag). Each pose writes `pose.json` (its name and screen rectangle,
/// top-left origin) and holds for WF_CAPSULE_POSE_SECONDS, so a screen
/// capture taken outside the test can photograph or record it.
///
/// With WF_CAPSULE_SELF_CAPTURE=1 the probe photographs each pose itself
/// (`<pose>.png`), keeps 24 frames a second of the spring cycles
/// (`spring-frames/`), and photographs Recording cut short every quarter
/// second for 2 s after it replaces a settled Transcribing capsule in place
/// over each page (`cut-short-in-place-*.png`). A process may capture its own windows without the
/// Screen Recording grant; without it, other apps' windows drop out of the
/// image, which is harmless here because the page and the capsule, both
/// this process's, cover the whole rectangle. The window server composites
/// the glass in such a capture, while an offscreen render does not draw it.
/// Frame capture adds work during the spring, so a self-capture run's
/// spring counts are not comparable with a run without it.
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
        guard try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty else {
            throw ProbeError("\(out.path) is not empty; give each run a new output folder")
        }
        let poseMarker = out.appendingPathComponent("pose.json")
        // unlink, not FileManager: a Swift error raised by `try?` inside this
        // defer replaced the probe's own thrown error, so a failed run
        // reported "pose.json couldn't be removed" instead of its cause.
        defer { unlink(poseMarker.path) }
        let measureSeconds = Double(environment["WF_CAPSULE_MEASURE_SECONDS"] ?? "") ?? 30
        let poseSeconds = Double(environment["WF_CAPSULE_POSE_SECONDS"] ?? "") ?? 0
        let springCycles = Int(environment["WF_CAPSULE_SPRING_CYCLES"] ?? "") ?? 0
        let selfCapture = environment["WF_CAPSULE_SELF_CAPTURE"] == "1"
        switch environment["WF_CAPSULE_APPEARANCE"] {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
        let screen = try XCTUnwrap(NSScreen.screens.first)

        // Backdrop: a white page on the left, a dark editor on the right.
        let backdropSize = NSSize(width: 560, height: 140)
        let pageCenter = try Self.pageCenter(environment["WF_CAPSULE_PAGE_CENTER"], on: screen)
        let backdrop = NSWindow(
            contentRect: NSRect(x: pageCenter.x - backdropSize.width / 2, y: pageCenter.y - backdropSize.height / 2,
                                width: backdropSize.width, height: backdropSize.height),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        backdrop.isReleasedWhenClosed = false
        // Above the Dock's level (20), where macOS keeps a transparent window
        // over the whole screen, and just under the capsule's status-bar
        // level, so no window lies between the page and the glass.
        backdrop.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)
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
        let idle = try measure(seconds: min(measureSeconds, 15)) {}

        // Listening on screen, as in a dictation.
        var session = try startSession()
        backdrop.orderFrontRegardless()
        manager.presentWindow(for: session, nearPoint: anchor)
        placeCapsule(overLeftHalf: true)
        feed.start(.speech)
        spin(1.5)
        try assertUnobstructed(panel, on: backdrop)
        let layerClasses = Self.layerClassNames(in: try XCTUnwrap(panel.contentView?.layer))
        let listening = try measure(seconds: measureSeconds) { try assertUnobstructed(panel, on: backdrop) }

        // Show and hide, sampling the spring as the window server draws it.
        var springs: [[String: Any]] = []
        if springCycles > 0 { try writePose("spring", backdrop: backdrop, screen: screen, to: out) }
        let springFrames = FrameStore()
        var frameTimer: Timer?
        if selfCapture, springCycles > 0 {
            let rect = Self.topLeftRect(of: backdrop, on: screen)
            let timer = Timer(timeInterval: 1.0 / 24, repeats: true) { _ in
                MainActor.assumeIsolated {
                    if let image = Self.captureOwnWindows(in: rect) { springFrames.images.append(image) }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            frameTimer = timer
        }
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
        frameTimer?.invalidate()
        if springCycles > 0 { try assertUnobstructed(panel, on: backdrop) }
        if selfCapture, springCycles > 0 {
            let folder = out.appendingPathComponent("spring-frames", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (index, image) in springFrames.images.enumerated() {
                try Self.writePNG(image, to: folder.appendingPathComponent(String(format: "%04d.png", index)))
            }
        }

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
                    if selfCapture {
                        try assertUnobstructed(panel, on: backdrop)
                        let image = try XCTUnwrap(Self.captureOwnWindows(in: Self.topLeftRect(of: backdrop, on: screen)),
                                                  "No capture of \(pose)")
                        try Self.writePNG(image, to: out.appendingPathComponent("\(pose).png"))
                    }
                }
            }
        }

        // A warning message shown in place, the way a dictation ends in one:
        // the capsule settles over a page while transcribing, then switches
        // to the message without moving, as finishDecoding does. The product
        // dismisses a message after 2 s, so the frames cover that life.
        var messageFrames: [[String: Any]] = []
        if selfCapture, poseSeconds > 0 {
            let rect = Self.topLeftRect(of: backdrop, on: screen)
            for left in [true, false] {
                session.state = .decoding
                placeCapsule(overLeftHalf: left)
                spin(poseSeconds)
                try assertUnobstructed(panel, on: backdrop)
                session.state = .recordingCutShort
                let switched = ProcessInfo.processInfo.systemUptime
                var frames: [(Double, CGImage)] = []
                for offset in [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0] {
                    spin(max(0, switched + offset - ProcessInfo.processInfo.systemUptime))
                    let taken = ProcessInfo.processInfo.systemUptime - switched
                    frames.append((taken, try XCTUnwrap(Self.captureOwnWindows(in: rect), "No in-place capture")))
                }
                try assertUnobstructed(panel, on: backdrop)
                for (taken, image) in frames {
                    let name = String(format: "cut-short-in-place-over-%@-%.2fs", left ? "white" : "dark", taken)
                    try Self.writePNG(image, to: out.appendingPathComponent("\(name).png"))
                    messageFrames.append(["name": name, "secondsAfterSwitch": taken])
                }
            }
        }
        unlink(poseMarker.path)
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
            "messageInPlace": messageFrames,
        ]
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: out.appendingPathComponent("cost.json"), options: .atomic)
    }

    // MARK: Helpers

    /// CPU over `seconds`, as percent of one core: this process from
    /// getrusage and the window server from `ps`, timed on the monotonic
    /// clock. `check` runs every quarter second and throws to void the
    /// sample. The raw readings are kept so the rates can be audited.
    private func measure(seconds: TimeInterval, check: () throws -> Void) throws -> [String: Any] {
        let appStart = processCPUSeconds()
        let serverStart = try XCTUnwrap(windowServerReading(), "No window server reading")
        let start = ProcessInfo.processInfo.systemUptime
        while ProcessInfo.processInfo.systemUptime - start < seconds {
            spin(0.25)
            try check()
        }
        let serverEnd = try XCTUnwrap(windowServerReading(), "No window server reading")
        let appEnd = processCPUSeconds()
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        guard serverEnd.pid == serverStart.pid else {
            throw ProbeError("The window server restarted during the sample: \(serverStart.pid) then \(serverEnd.pid)")
        }
        guard serverEnd.cpuSeconds >= serverStart.cpuSeconds else {
            throw ProbeError("The window server's CPU time went backwards: \(serverStart.cpuSeconds) then \(serverEnd.cpuSeconds)")
        }
        return [
            "seconds": elapsed,
            "appCPUSeconds": [appStart, appEnd],
            "appPercent": (appEnd - appStart) / elapsed * 100,
            "windowServerPID": Int(serverStart.pid),
            "windowServerCPUSeconds": [serverStart.cpuSeconds, serverEnd.cpuSeconds],
            "windowServerPercent": (serverEnd.cpuSeconds - serverStart.cpuSeconds) / elapsed * 100,
        ]
    }

    /// The backdrop's center in AppKit coordinates: the screen's center, or
    /// WF_CAPSULE_PAGE_CENTER given as "x,y" from the screen's top left.
    static func pageCenter(_ value: String?, on screen: NSScreen) throws -> CGPoint {
        guard let value, !value.isEmpty else { return CGPoint(x: screen.frame.midX, y: screen.frame.midY) }
        let parts = value.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 2 else { throw ProbeError("WF_CAPSULE_PAGE_CENTER must be x,y; got \(value)") }
        return CGPoint(x: screen.frame.minX + parts[0], y: screen.frame.maxY - parts[1])
    }

    /// The panel is in, settled and fully opaque; the whole capsule lies on
    /// the backdrop and on screen; no other window crosses it from above the
    /// backdrop; and neither
    /// accessibility setting that swaps the capsule's surface is on.
    private func assertUnobstructed(_ panel: NSWindow, on backdrop: NSWindow) throws {
        guard panel.isVisible, panel.occlusionState.contains(.visible), panel.alphaValue == 1 else {
            throw ProbeError("The capsule is not visible on screen: occlusion \(panel.occlusionState.rawValue)")
        }
        let layer = try XCTUnwrap(panel.contentView?.layer)
        let opacity = layer.presentation()?.opacity ?? layer.opacity
        guard opacity > 0.99, layer.animationKeys()?.isEmpty ?? true else {
            throw ProbeError("The capsule is not settled: opacity \(opacity), animations \(layer.animationKeys() ?? [])")
        }
        let workspace = NSWorkspace.shared
        guard !workspace.accessibilityDisplayShouldReduceTransparency, !workspace.accessibilityDisplayShouldIncreaseContrast else {
            throw ProbeError("Reduce Transparency or Increase Contrast is on; the probe measures the default capsule")
        }
        let card = panel.frame.insetBy(dx: IndicatorWindow.panelPadding, dy: IndicatorWindow.panelPadding)
        let screen = try XCTUnwrap(panel.screen)
        guard backdrop.isVisible, backdrop.frame.contains(card), screen.frame.contains(card) else {
            throw ProbeError("The capsule \(card) is not wholly on the backdrop \(backdrop.frame) and screen")
        }
        // Every on-screen window above the backdrop, which lies under the
        // capsule's higher level: the capsule itself must be among them, and
        // no other may cross the page, in front of it or between it and the
        // capsule. The page, not only the capsule, because the glass samples
        // the page around it and a window's shadow reaches past its bounds:
        // a permission alert over the top of the page shaded the capsule
        // below it. Only bounds, alpha and window numbers are read, and
        // nothing about other windows is kept or reported.
        let top = NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY
        let page = backdrop.frame
        let pageTopLeft = CGRect(x: page.minX, y: top - page.maxY, width: page.width, height: page.height)
        guard let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements],
                                                     CGWindowID(backdrop.windowNumber)) as? [[String: Any]] else {
            throw ProbeError("The window list is unavailable, so the capsule's view of the page cannot be confirmed")
        }
        let capsuleNumber = panel.windowNumber
        var capsuleListed = false
        for info in above {
            if info[kCGWindowNumber as String] as? Int == capsuleNumber {
                capsuleListed = true
                continue
            }
            guard (info[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { continue }
            guard let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo) else {
                throw ProbeError("A window above the backdrop has no readable bounds")
            }
            if bounds.intersects(pageTopLeft) {
                throw ProbeError("Another window crosses the capsule or the page behind it")
            }
        }
        guard capsuleListed else { throw ProbeError("The capsule is not among the windows above the backdrop") }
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

    /// The window server's process and accumulated CPU, from
    /// `ps -o pid=,time=,comm=` (time as m:ss.cc or h:mm:ss.cc). `comm` comes
    /// last because ps cuts a column that is not last to 16 characters, which
    /// leaves the window server's path as "/System/Library/".
    private func windowServerReading() -> (pid: pid_t, cpuSeconds: Double)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-ax", "-o", "pid=,time=,comm="]
        let pipe = Pipe()
        process.standardOutput = pipe
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let line = String(decoding: data, as: UTF8.self).split(separator: "\n").first { $0.hasSuffix("/WindowServer") }
        guard let fields = line?.split(separator: " "), fields.count >= 3,
              let pid = pid_t(fields[0]) else { return nil }
        let time = fields[1]
        let parts = time.split(separator: ":", omittingEmptySubsequences: false).map { Double($0) }
        guard (2...3).contains(parts.count), !parts.contains(nil) else { return nil }
        return (pid, parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 })
    }

    private func loadAverage() -> Double {
        var load = [Double](repeating: 0, count: 3)
        return getloadavg(&load, 3) > 0 ? load[0] : -1
    }

    /// Screen captures take a top-left origin; Cocoa's is bottom-left.
    private static func topLeftRect(of window: NSWindow, on screen: NSScreen) -> CGRect {
        let frame = window.frame
        return CGRect(x: frame.minX, y: screen.frame.maxY - frame.maxY, width: frame.width, height: frame.height)
    }

    /// CGWindowListCreateImage is unavailable to Swift in the macOS 15 and
    /// later SDKs but still exported, and unlike ScreenCaptureKit it captures
    /// the caller's own windows without the Screen Recording grant.
    private static func captureOwnWindows(in rect: CGRect) -> CGImage? {
        typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        let create = unsafeBitCast(symbol, to: CreateImage.self)
        // kCGWindowListOptionOnScreenOnly, no window, kCGWindowImageDefault.
        return create(rect, 1, 0, 0)?.takeRetainedValue()
    }

    private static func writePNG(_ image: CGImage, to url: URL) throws {
        let data = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try data.write(to: url, options: .atomic)
    }

    private func writePose(_ name: String, backdrop: NSWindow, screen: NSScreen, to out: URL) throws {
        let rect = Self.topLeftRect(of: backdrop, on: screen)
        let pose: [String: Any] = [
            "name": name,
            "x": Int(rect.minX), "y": Int(rect.minY), "width": Int(rect.width), "height": Int(rect.height),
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

@MainActor
private final class FrameStore {
    var images: [CGImage] = []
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
