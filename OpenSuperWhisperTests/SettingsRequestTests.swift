import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// Command-comma and the menu bar ask for Settings with `SettingsRequest`.
/// On a menu-bar-only launch the window, and so its listener, does not exist
/// yet when the request is made.
@MainActor
final class SettingsRequestTests: XCTestCase {
    private final class Opened { var count = 0 }

    override func setUp() {
        super.setUp()
        _ = SettingsRequest.take()
    }

    private func window(_ opened: Opened) -> NSWindow {
        let view = NSHostingView(rootView: Color.clear.frame(width: 40, height: 40)
            .modifier(OpenSettingsRequests { opened.count += 1 }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        return window
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield(); try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    func testARequestBeforeTheMainWindowExistsOpensSettingsWhenItAppears() async {
        SettingsRequest.open()
        let opened = Opened()
        let window = window(opened)
        await settle()

        XCTAssertEqual(opened.count, 1, "Before the fix the request was lost on a menu-bar-only launch")
        XCTAssertFalse(window.isVisible, "Verified offscreen")
    }

    func testEachRequestOpensSettingsOnceInOneWindow() async {
        let opened = Opened()
        let first = window(opened)
        await settle()
        XCTAssertEqual(opened.count, 0, "Nothing was requested")

        SettingsRequest.open()
        await settle()
        XCTAssertEqual(opened.count, 1)
        SettingsRequest.open()
        await settle()
        XCTAssertEqual(opened.count, 2)

        let next = Opened()
        let second = window(next)
        await settle()
        XCTAssertEqual(next.count, 0, "A handled request is not replayed by the next window")
        XCTAssertFalse(first.isVisible || second.isVisible)
    }

    /// With two main windows, Settings opens in the one whose sidebar was
    /// pressed, whichever opened first. The stored keys a window asks for say
    /// which one opened it.
    func testTheSidebarOpensSettingsInTheWindowItWasPressedIn() throws {
        let suite = testSuiteName("SettingsRequestTests")
        let appStorage = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { appStorage.removePersistentDomain(forName: suite) }
        let onScreen = NSApplication.shared.windows.filter(\.isVisible)

        for pressed in 0..<2 {
            var opened: Set<Int> = []
            let windows = try (0..<2).map { index in
                try MainWindowHost(
                    recordings: [], size: MainWindowPanes.opening, scheme: .light, appStorage: appStorage,
                    credentials: StoredCredentialStatus(
                        bedrock: { opened.insert(index); return false },
                        cleanup: { _ in false },
                        chatGPTPlan: ChatGPTPlanStandIn.account(nil)
                    )
                )
            }
            defer { windows.forEach { $0.close() } }

            let didPress = AccessibilityTree.withSwiftUITree {
                HostedAction.first(in: windows[pressed].host) {
                    HostedAction.read("accessibilityRole", of: $0) as? String == NSAccessibility.Role.button.rawValue
                        && HostedAction.spokenText(of: $0) == "Settings"
                }?.press()
            }
            XCTAssertEqual(didPress, true, "The sidebar has a Settings button")
            windows[pressed].settle { !opened.isEmpty }

            XCTAssertEqual(opened, [pressed])
            XCTAssertTrue(NSApplication.shared.windows.allSatisfy { !$0.isVisible || onScreen.contains($0) }, "Nothing appears on screen")
        }
    }
}
