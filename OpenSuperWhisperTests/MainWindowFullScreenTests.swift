import AppKit
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// Reported defect: in full screen an empty bar covered the main window's
/// toolbar. Takes the real main window into full screen and back and photographs each
/// step, since only the window server draws the full-screen bar.
///
/// It takes over the display it runs on, so it is skipped unless
/// WF_FULL_SCREEN_OUT names a folder for the PNGs. History is synthetic and
/// no microphone is opened.
@MainActor
final class MainWindowFullScreenTests: XCTestCase {
    func testTheToolbarShowsInFullScreenAndAfterIt() throws {
        guard let outPath = ProcessInfo.processInfo.environment["WF_FULL_SCREEN_OUT"], !outPath.isEmpty else {
            throw XCTSkip("Takes over the display; set WF_FULL_SCREEN_OUT to run it")
        }
        let out = URL(fileURLWithPath: outPath, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let suite = "MainWindowFullScreenTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let main = try MainWindowHost(recordings: MainWindowFixtures.history(), size: MainWindowLayoutTests.opening,
                                      scheme: .dark, appStorage: defaults)
        defer { main.close() }
        let window = main.window
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.center()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        main.settle(timeout: 5) { window.isKeyWindow }

        let windowed = try photograph(main, "windowed", to: out)
        XCTAssertGreaterThan(windowed, 0, "The windowed toolbar is drawn")
        let lights = try trafficLightCenter(window)

        try toggleFullScreen(main, until: NSWindow.didEnterFullScreenNotification)
        let full = try photograph(main, "full-screen", to: out)
        XCTAssertGreaterThan(full, windowed / 2, "WorkFlow's toolbar is drawn in full screen, not an empty dark bar")
        XCTAssertLessThan(full, windowed * 2, "WorkFlow's toolbar is drawn in full screen, not an empty light bar")

        try toggleFullScreen(main, until: NSWindow.didExitFullScreenNotification)
        _ = try photograph(main, "windowed-again", to: out)
        XCTAssertEqual(try trafficLightCenter(window), lights, accuracy: 0.5, "The traffic lights return to the toolbar's middle")
    }

    private func toggleFullScreen(_ main: MainWindowHost, until name: NSNotification.Name) throws {
        let done = expectation(forNotification: name, object: main.window)
        main.window.toggleFullScreen(nil)
        wait(for: [done], timeout: 20)
        main.settle()
    }

    private func trafficLightCenter(_ window: NSWindow) throws -> CGFloat {
        let close = try XCTUnwrap(window.standardWindowButton(.closeButton))
        return window.frame.height - close.convert(close.bounds, to: nil).midY
    }

    /// Saves what the display shows of this app over the window, and returns
    /// the light area, in square points, of the toolbar row beside the
    /// sidebar: in dark mode its title, icons and labels. An area, not a
    /// share, because the row widens with the display and they do not.
    private func photograph(_ main: MainWindowHost, _ name: String, to out: URL) throws -> Double {
        let frame = main.window.frame
        let top = try XCTUnwrap(NSScreen.screens.first).frame.maxY
        let rect = CGRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height)
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(Self.captureOwnWindows(in: rect), "No capture for \(name)"))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: out.appendingPathComponent("\(name).png"), options: .atomic)

        let scale = CGFloat(bitmap.pixelsWide) / frame.width
        var light = 0
        for y in 0..<Int(WFChrome.titleBarHeight * scale) {
            for x in Int(MainWindowPanes.sidebarWidth * scale)..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.brightnessComponent > 0.6 { light += 1 }
            }
        }
        return Double(light) / Double(scale * scale)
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
}
