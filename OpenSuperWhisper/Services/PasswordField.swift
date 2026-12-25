import ApplicationServices
import Carbon
import Foundation

/// Tells whether a dictation is about to start in a password field.
enum PasswordField {
    /// What the app says about the element that has its focus.
    enum Focus {
        case element(subrole: String?)
        /// It answers, but names no element.
        case nothing
        /// Accessibility is not granted, or the app did not answer in time.
        case noAnswer
    }

    /// macOS turns secure typing on for the whole Mac while a password field
    /// is in use, but other apps can leave it on, so it is only the reason to
    /// look at the field. While it is off, no app is asked and nothing waits.
    ///
    /// Chrome builds its page information only once something asks, so its
    /// first answer names no element and one a moment later names the field.
    /// The wait for that runs on the main thread. No round of questions starts
    /// after one time limit, but the last may ask three, each with its own
    /// limit, so an app that answers slowly can hold the press for about 1 s.
    static func hasFocus(
        in pid: pid_t?,
        secureTyping: () -> Bool = { IsSecureEventInputEnabled() },
        focus: (pid_t) -> Focus = { focus(in: $0) }
    ) -> Bool {
        guard secureTyping(), let pid else { return false }
        let deadline = ContinuousClock.now + .seconds(Double(WindowTitleReader.timeoutSeconds))
        while true {
            switch focus(pid) {
            case .element(let subrole): return subrole == kAXSecureTextFieldSubrole
            case .noAnswer: return false
            case .nothing:
                guard ContinuousClock.now < deadline else { return false }
                usleep(5_000)
            }
        }
    }

    /// The first call left unanswered ends the read, so a frozen app holds
    /// the press for one time limit, not three.
    private static func focus(in pid: pid_t) -> Focus {
        guard PrivacyAccess.allowsReadingOtherApps() else { return .noAnswer }
        let app = AXUIElementCreateApplication(pid)
        // The role is the read that makes Chrome describe its pages.
        guard read(kAXRoleAttribute, of: app).error == .success else { return .noAnswer }
        let focused = read(kAXFocusedUIElementAttribute, of: app)
        if focused.error == .noValue { return .nothing }
        guard focused.error == .success, let element = focused.value,
              CFGetTypeID(element) == AXUIElementGetTypeID() else { return .noAnswer }
        return .element(subrole: read(kAXSubroleAttribute, of: element as! AXUIElement).value as? String)
    }

    private static func read(_ attribute: String, of element: AXUIElement) -> (error: AXError, value: CFTypeRef?) {
        AXUIElementSetMessagingTimeout(element, WindowTitleReader.timeoutSeconds)
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return (error, value)
    }
}
