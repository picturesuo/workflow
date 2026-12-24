import ApplicationServices
import Foundation

/// Reads the focused window's title of the app a dictation goes to, through
/// the Accessibility access WorkFlow already holds for pasting.
enum WindowTitleReader {
    /// Each Accessibility call is a synchronous round trip to the app with a
    /// 6 second default limit; a busy app must not hold the dictation that long.
    static let timeoutSeconds: Float = 0.25
    /// A title is only matched against short rule words.
    static let maximumLength = 300

    /// Nil when Accessibility is not granted, the app has no focused window,
    /// or it did not answer in time.
    static func focusedWindowTitle(pid: pid_t) -> String? {
        guard PrivacyAccess.allowsReadingOtherApps() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeoutSeconds)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        let element = window as! AXUIElement
        AXUIElementSetMessagingTimeout(element, timeoutSeconds)
        var title: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &title) == .success,
              let text = title as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(maximumLength))
    }
}
