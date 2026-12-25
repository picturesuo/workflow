import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// A Settings request names a pane; Cmd+, reopens the last pane viewed. On
/// a menu-bar-only launch the window, and so its listener, does not exist
/// yet when the request is made.
@MainActor
final class SettingsRequestTests: XCTestCase {
    private final class Presentation: ObservableObject {
        @Published var isPresented = false
        @Published var pane = SettingsPane.dictation
    }

    private struct Host: View {
        @ObservedObject var presentation: Presentation
        var body: some View {
            Color.clear
                .frame(width: 40, height: 40)
                .modifier(OpenSettingsRequests(isPresented: $presentation.isPresented, pane: $presentation.pane))
        }
    }

    private func host(_ presentation: Presentation) -> (NSWindow, NSHostingView<Host>) {
        let view = NSHostingView(rootView: Host(presentation: presentation))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        return (window, view)
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield(); try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    func testRequestBeforeTheMainWindowExistsOpensItsPaneWhenItAppears() async {
        SettingsRequest.open(pane: .ai)
        let presentation = Presentation()
        let (window, _) = host(presentation)
        await settle()

        XCTAssertTrue(presentation.isPresented, "Before the fix the request was lost on a menu-bar-only launch")
        XCTAssertEqual(presentation.pane, .ai)
        XCTAssertFalse(window.isVisible, "Verified offscreen")
    }

    func testRequestWhileTheWindowIsOpenStillOpensTheRequestedTab() async {
        let presentation = Presentation()
        let (window, _) = host(presentation)
        await settle()
        XCTAssertFalse(presentation.isPresented, "Nothing was requested")

        SettingsRequest.open()
        await settle()
        XCTAssertTrue(presentation.isPresented)
        XCTAssertEqual(presentation.pane, .dictation)

        presentation.isPresented = false
        SettingsRequest.open(pane: .ai)
        await settle()
        XCTAssertTrue(presentation.isPresented)
        XCTAssertEqual(presentation.pane, .ai)

        // Cmd+, names no pane, so Settings reopens where the person left it.
        presentation.isPresented = false
        SettingsRequest.open()
        await settle()
        XCTAssertTrue(presentation.isPresented)
        XCTAssertEqual(presentation.pane, .ai)

        // A handled request is not replayed by the next window.
        let next = Presentation()
        let (nextWindow, _) = host(next)
        await settle()
        XCTAssertFalse(next.isPresented)
        XCTAssertFalse(window.isVisible || nextWindow.isVisible)
    }

    /// Two main windows, as after a second tab is opened: Settings shows in
    /// the window whose sidebar was pressed, whichever opened first.
    func testTheSidebarOpensSettingsInTheWindowItWasPressedIn() throws {
        let suite = "SettingsRequestTests-\(UUID().uuidString)"
        let appStorage = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { appStorage.removePersistentDomain(forName: suite) }

        for pressed in 0..<2 {
            let windows = try (0..<2).map { _ in
                try MainWindowHost(recordings: [], size: MainWindowPanes.opening, scheme: .light, appStorage: appStorage)
            }
            defer { windows.forEach { $0.close() } }
            for host in windows {
                // AppKit attaches a sheet only to a window that is ordered
                // in, so these are, without anyone seeing them.
                host.window.alphaValue = 0
                host.window.ignoresMouseEvents = true
                host.window.orderBack(nil)
            }

            let didPress = AccessibilityTree.withSwiftUITree {
                HostedAction.first(in: windows[pressed].host) {
                    HostedAction.read("accessibilityRole", of: $0) as? String == NSAccessibility.Role.button.rawValue
                        && HostedAction.spokenText(of: $0) == "Settings"
                }?.press()
            }
            XCTAssertEqual(didPress, true, "The sidebar has a Settings button")
            windows[pressed].settle { windows.contains { $0.window.attachedSheet != nil } }

            XCTAssertEqual(windows.map { $0.window.attachedSheet != nil }, [pressed == 0, pressed == 1])
            for host in windows { host.window.attachedSheet.map(host.window.endSheet) }
        }
    }
}
