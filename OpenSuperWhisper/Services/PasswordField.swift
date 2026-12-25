import ApplicationServices
import Carbon
import Foundation

/// Tells whether a dictation is about to start in a password field.
enum PasswordField {
    /// macOS turns secure typing on for the whole Mac while a password field
    /// is in use, but other apps can leave it on, so it is only the reason to
    /// look at the field. While it is off, no app is asked and nothing waits.
    static func hasFocus(
        in pid: pid_t?,
        secureTyping: () -> Bool = { IsSecureEventInputEnabled() },
        focusedSubrole: (pid_t) -> String? = { focusedSubrole(pid: $0) }
    ) -> Bool {
        guard secureTyping(), let pid else { return false }
        return focusedSubrole(pid) == kAXSecureTextFieldSubrole
    }

    /// Nil when Accessibility is not granted or the app does not answer. The
    /// first call an app leaves unanswered ends the read, so a frozen app
    /// holds the press for one time limit, not three.
    private static func focusedSubrole(pid: pid_t) -> String? {
        guard PrivacyAccess.allowsReadingOtherApps() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        // Chrome describes its pages only after something asks for its role.
        guard read(kAXRoleAttribute, of: app) != nil,
              let focused = read(kAXFocusedUIElementAttribute, of: app),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        return read(kAXSubroleAttribute, of: focused as! AXUIElement) as? String
    }

    private static func read(_ attribute: String, of element: AXUIElement) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, WindowTitleReader.timeoutSeconds)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }
}
