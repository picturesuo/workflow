import AppKit
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// Photographs the colored capsule and the Settings sample on screen, where
/// macOS 26 draws their Liquid Glass; offscreen renders draw no glass. It
/// asserts the Capsule look's wash shows its hue: the test app is normally
/// in the background, as WorkFlow is while someone dictates, and there
/// macOS draws a glass's own tint grey. Skipped unless
/// WF_CAPSULE_COLOR_ONSCREEN_OUT names a new or empty folder for the PNGs.
///
/// It orders in a small backdrop (a white page beside a dark editor) and the
/// real panel from IndicatorWindowManager, then a Settings group window in
/// light and dark, both reading the color from private preferences so
/// WorkFlow's own settings are never written. Every window
/// ignores clicks. No microphone is opened: the meter gets fixed levels. A
/// process may capture its own windows without the Screen Recording grant,
/// and the window server composites the glass in that capture.
@MainActor
final class CapsuleColorOnScreenTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "CapsuleColorOnScreenTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        InputLevelMeter.shared.reset()
        NSApp.appearance = nil
        super.tearDown()
    }

    func testTintedGlassOnScreen() throws {
        guard let outPath = ProcessInfo.processInfo.environment["WF_CAPSULE_COLOR_ONSCREEN_OUT"], !outPath.isEmpty else {
            throw XCTSkip("Shows windows on screen; set WF_CAPSULE_COLOR_ONSCREEN_OUT to run it")
        }
        guard CapsuleSurface.glassAvailable else { throw XCTSkip("Liquid Glass needs macOS 26") }
        let workspace = NSWorkspace.shared
        XCTAssertFalse(workspace.accessibilityDisplayShouldReduceTransparency, "Reduce Transparency would show charcoal, not glass")
        XCTAssertFalse(workspace.accessibilityDisplayShouldIncreaseContrast, "Increase Contrast would show today's capsule")
        let out = URL(fileURLWithPath: outPath, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty, "The output folder must be new or empty")
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)

        for _ in 0..<InputLevelMeter.historyLength { InputLevelMeter.shared.push(0.7) }

        // The real capsule over a white page and a dark editor.
        let backdropSize = NSSize(width: 560, height: 140)
        let backdrop = window(NSHostingView(rootView: CapsuleBackdrop()), size: backdropSize,
                              center: CGPoint(x: screen.frame.midX, y: screen.frame.midY), level: level)
        defer { backdrop.orderOut(nil) }
        backdrop.orderFrontRegardless()
        let manager = IndicatorWindowManager(defaults: defaults)
        manager.warmUp()
        let panel = try XCTUnwrap(manager.window)
        panel.ignoresMouseEvents = true
        defer {
            manager.stopForce()
            spin(1)
            panel.orderOut(nil)
        }
        let picks: [(String, CapsuleColorChoice)] = [("blue", .preset(.blue)), ("pale-yellow", .custom(CapsuleRGB(hex: "#FFF176")!))]
        for (name, choice) in picks {
            for target in CapsuleColorTarget.allCases {
                defaults.set(choice.storedValue, forKey: CapsuleColorChoice.key)
                defaults.set(target.rawValue, forKey: CapsuleColorTarget.key)
                let host = try XCTUnwrap(panel.contentView as? IndicatorHostingView)
                let session = host.rootView.viewModel
                session.delegate = manager
                manager.viewModel = session
                session.recordingStartedAt = Date().addingTimeInterval(-7)
                session.state = .recording
                for (half, fraction) in [("white", 0.25), ("dark", 0.75)] {
                    let center = CGPoint(x: backdrop.frame.minX + backdropSize.width * fraction, y: backdrop.frame.midY)
                    manager.presentWindow(for: session, nearPoint: center)
                    panel.setFrameOrigin(IndicatorPlacement.windowOrigin(forCardCenter: center, windowSize: panel.frame.size))
                    spin(1.2)
                    XCTAssertTrue(panel.isVisible, "\(name) \(target) over \(half): the capsule is on screen")
                    let bitmap = try capture(backdrop, on: screen, to: out.appendingPathComponent("capsule-\(name)-\(target.rawValue)-over-\(half).png"))
                    // Just above the pill's bottom edge, below the bars.
                    let scale = CGFloat(bitmap.pixelsWide) / backdropSize.width
                    let fill = try XCTUnwrap(bitmap.colorAt(x: Int(backdropSize.width * fraction * scale),
                                                            y: Int((backdropSize.height / 2 + IndicatorWindow.cardSize.height / 2 - 4) * scale))?
                        .usingColorSpace(.sRGB))
                    // Chroma, not saturation: the dark glass is a near-black
                    // grey whose saturation reads high.
                    let chroma = max(fill.redComponent, fill.greenComponent, fill.blueComponent)
                        - min(fill.redComponent, fill.greenComponent, fill.blueComponent)
                    if target == .capsule {
                        XCTAssertGreaterThan(chroma, 0.06, "\(name) Capsule over \(half): the glass shows the color, not grey (\(fill))")
                    } else {
                        XCTAssertLessThan(chroma, 0.03, "\(name) Waveform over \(half): the glass stays neutral (\(fill))")
                    }
                }
                manager.stopForce()
                XCTAssertTrue(spin(until: { manager.viewModel == nil }, timeout: 5), "hide() did not finish")
            }
        }
        panel.orderOut(nil)
        backdrop.orderOut(nil)

        // The Settings group, whose sample is drawn on the glass here.
        for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            for target in CapsuleColorTarget.allCases {
                defaults.set(CapsuleColorChoice.preset(.blue).storedValue, forKey: CapsuleColorChoice.key)
                defaults.set(target.rawValue, forKey: CapsuleColorTarget.key)
                let size = NSSize(width: 620, height: 230)
                let group = RecordingCapsuleSettingsGroup()
                    .defaultAppStorage(defaults)
                    .padding(.horizontal, 28).padding(.vertical, WFSpace.lg)
                    .frame(width: size.width, height: size.height)
                    .background(Color(nsColor: .windowBackgroundColor))
                let settings = window(NSHostingView(rootView: group), size: size,
                                      center: CGPoint(x: screen.frame.midX, y: screen.frame.midY), level: level)
                settings.appearance = NSAppearance(named: appearance)
                settings.orderFrontRegardless()
                spin(1.2)
                try capture(settings, on: screen, to: out.appendingPathComponent("settings-blue-\(target.rawValue)-\(appearanceName).png"))
                settings.orderOut(nil)
            }
        }
    }

    // MARK: Helpers

    private func window(_ content: NSView, size: NSSize, center: CGPoint, level: NSWindow.Level) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = level
        window.ignoresMouseEvents = true
        window.contentView = content
        return window
    }

    /// Writes and returns this process's windows inside `window`'s frame,
    /// after checking the image is not one flat color.
    @discardableResult
    private func capture(_ window: NSWindow, on screen: NSScreen, to url: URL) throws -> NSBitmapImageRep {
        let frame = window.frame
        let rect = CGRect(x: frame.minX, y: screen.frame.maxY - frame.maxY, width: frame.width, height: frame.height)
        let image = try XCTUnwrap(Self.captureOwnWindows(in: rect), "No capture for \(url.lastPathComponent)")
        let bitmap = NSBitmapImageRep(cgImage: image)
        var colors = Set<UInt32>()
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 4) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                colors.insert(UInt32(c.redComponent * 255) << 16 | UInt32(c.greenComponent * 255) << 8 | UInt32(c.blueComponent * 255))
            }
        }
        XCTAssertGreaterThan(colors.count, 20, "\(url.lastPathComponent) is nearly one color")
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url, options: .atomic)
        return bitmap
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

/// A white page with dark words beside a dark editor with light words.
private struct CapsuleBackdrop: View {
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
