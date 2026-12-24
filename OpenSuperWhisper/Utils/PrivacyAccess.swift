import ApplicationServices
import Foundation

/// Accessibility and Input Monitoring answers that leave no trace for a copy.
///
/// macOS keeps one privacy row per bundle identifier, and two calls that look
/// like reads write one: AXIsProcessTrusted() adds a switched-off
/// Accessibility row, and an event tap macOS refuses adds an Input Monitoring
/// row and shows its Keystroke Receiving dialog. The installed app needs both,
/// so there is a row to switch on. A build under any other identifier uses the
/// CGPreflight calls, which write nothing and are true once it is allowed.
enum PrivacyAccess {
    static func hasAccessibility(
        identifier: String? = Bundle.main.bundleIdentifier,
        readAndAddRow: () -> Bool = { AXIsProcessTrusted() },
        readOnly: () -> Bool = { CGPreflightPostEventAccess() }
    ) -> Bool {
        identifier == AppIdentity.bundleIdentifier ? readAndAddRow() : readOnly()
    }

    /// Input Monitoring covers a tap that only listens; one that can swallow
    /// events needs Accessibility.
    static func allowsEventTap(
        _ options: CGEventTapOptions,
        identifier: String? = Bundle.main.bundleIdentifier,
        canListen: () -> Bool = { CGPreflightListenEventAccess() },
        canPost: () -> Bool = { CGPreflightPostEventAccess() }
    ) -> Bool {
        if identifier == AppIdentity.bundleIdentifier { return true }
        return options == .listenOnly ? canListen() : canPost()
    }
}
