import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// Cmd+, asks for Settings from outside the main window. On a menu-bar-only
/// launch the window, and so its listener, does not exist yet when it asks.
@MainActor
final class SettingsRequestTests: XCTestCase {
    private final class Presentation: ObservableObject {
        @Published var isPresented = false
    }

    private struct Host: View {
        @ObservedObject var presentation: Presentation
        var body: some View {
            Color.clear
                .frame(width: 40, height: 40)
                .modifier(OpenSettingsRequests(isPresented: $presentation.isPresented))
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

    func testRequestBeforeTheMainWindowExistsOpensSettingsWhenItAppears() async {
        SettingsRequest.open()
        let presentation = Presentation()
        let (window, _) = host(presentation)
        await settle()

        XCTAssertTrue(presentation.isPresented, "Before the fix the request was lost on a menu-bar-only launch")
        XCTAssertFalse(window.isVisible, "Verified offscreen")
    }

    func testEachRequestWhileTheWindowIsOpenOpensSettingsOnce() async {
        let presentation = Presentation()
        let (window, _) = host(presentation)
        await settle()
        XCTAssertFalse(presentation.isPresented, "Nothing was requested")

        SettingsRequest.open()
        await settle()
        XCTAssertTrue(presentation.isPresented)

        presentation.isPresented = false
        SettingsRequest.open()
        await settle()
        XCTAssertTrue(presentation.isPresented)

        // A handled request is not replayed by the next window.
        let next = Presentation()
        let (nextWindow, _) = host(next)
        await settle()
        XCTAssertFalse(next.isPresented)
        XCTAssertFalse(window.isVisible || nextWindow.isVisible)
    }

    /// With two main windows, Settings opens in the one whose sidebar was
    /// pressed, whichever opened first. A window that is never ordered in
    /// builds its Settings sheet without showing it, so nothing appears and
    /// the stored keys a window asks for say which one opened Settings.
    func testTheSidebarOpensSettingsInTheWindowItWasPressedIn() throws {
        let suite = "SettingsRequestTests-\(UUID().uuidString)"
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
