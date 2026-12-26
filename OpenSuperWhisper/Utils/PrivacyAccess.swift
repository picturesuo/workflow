import ApplicationServices
import Foundation
import os

/// Accessibility and Input Monitoring answers that leave no trace for a copy.
///
/// macOS keeps one privacy row per bundle identifier, and three calls that
/// look like reads write one: AXIsProcessTrusted() adds a switched-off
/// Accessibility row, a refused look at another app's focused field or window
/// adds that row and opens a dialog, and a refused event tap adds an Input
/// Monitoring row and opens a dialog. The installed app needs them, so there
/// is a row to switch on. A build under any other identifier first uses the
/// CGPreflight calls, which write nothing. They keep their first answer until
/// the process ends, so once a person presses Enable, that copy asks like the
/// installed app and sees the switch change; one allowed any other way has to
/// be reopened.
enum PrivacyAccess {
    private static let pressed = OSAllocatedUnfairLock(initialState: false)

    static var grantPressed: Bool {
        get { pressed.withLock { $0 } }
        set { pressed.withLock { $0 = newValue } }
    }

    static func hasAccessibility(
        identifier: String? = Bundle.main.bundleIdentifier,
        grantPressed: Bool = PrivacyAccess.grantPressed,
        readAndAddRow: () -> Bool = { AXIsProcessTrusted() },
        readOnly: () -> Bool = { CGPreflightPostEventAccess() }
    ) -> Bool {
        identifier == AppIdentity.bundleIdentifier || grantPressed ? readAndAddRow() : readOnly()
    }

    /// Input Monitoring covers a tap that only listens; one that can swallow
    /// events needs Accessibility.
    static func allowsEventTap(
        _ options: CGEventTapOptions,
        identifier: String? = Bundle.main.bundleIdentifier,
        grantPressed: Bool = PrivacyAccess.grantPressed,
        canListen: () -> Bool = { CGPreflightListenEventAccess() },
        canPost: () -> Bool = { CGPreflightPostEventAccess() }
    ) -> Bool {
        if identifier == AppIdentity.bundleIdentifier || grantPressed { return true }
        return options == .listenOnly ? canListen() : canPost()
    }

    static func allowsReadingOtherApps(
        identifier: String? = Bundle.main.bundleIdentifier,
        grantPressed: Bool = PrivacyAccess.grantPressed,
        canPost: () -> Bool = { CGPreflightPostEventAccess() }
    ) -> Bool {
        identifier == AppIdentity.bundleIdentifier || grantPressed || canPost()
    }
}
