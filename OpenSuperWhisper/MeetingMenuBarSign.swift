import AppKit

/// WorkFlow's menu bar item: its icon, and while a meeting records a red dot
/// and the running time beside it, so a forgotten meeting is seen.
enum MeetingMenuBarSign {
    /// The icon's file draws its wave in the middle of a wide empty square.
    /// Beside the time only the middle is wanted, or the empty edge would
    /// push the time away.
    static let icon: NSImage? = {
        guard let drawing = NSImage(named: "tray_icon") else {
            return NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)
        }
        let full: CGFloat = 48, shown: CGFloat = 22
        let icon = NSImage(size: NSSize(width: shown, height: shown), flipped: false) { _ in
            drawing.draw(in: NSRect(x: (shown - full) / 2, y: (shown - full) / 2, width: full, height: full))
            return true
        }
        icon.isTemplate = true
        return icon
    }()

    /// Shows a meeting that has recorded for `elapsed` seconds, or the plain
    /// icon for nil.
    static func show(_ elapsed: TimeInterval?, on button: NSButton) {
        button.image = icon
        button.imagePosition = elapsed == nil ? .imageOnly : .imageLeading
        button.attributedTitle = elapsed.map(title) ?? NSAttributedString()
        button.setAccessibilityLabel(elapsed.map(spoken) ?? AppIdentity.productName)
    }

    /// Whole hours and minutes, as in 1:24.
    static func time(_ elapsed: TimeInterval) -> String {
        let (hours, minutes) = hoursAndMinutes(elapsed)
        return String(format: "%d:%02d", hours, minutes)
    }

    /// The same for VoiceOver, as in "Meeting recording, 1 hour 24 minutes".
    static func spoken(_ elapsed: TimeInterval) -> String {
        let (hours, minutes) = hoursAndMinutes(elapsed)
        func count(_ number: Int, _ unit: String) -> String { "\(number) \(unit)\(number == 1 ? "" : "s")" }
        let time = hours == 0 ? count(minutes, "minute") : "\(count(hours, "hour")) \(count(minutes, "minute"))"
        return "Meeting recording, \(time)"
    }

    /// Seconds until the shown time changes.
    static func untilNextMinute(_ elapsed: TimeInterval) -> TimeInterval {
        elapsed < 0 ? 60 : 60 - elapsed.truncatingRemainder(dividingBy: 60)
    }

    private static func hoursAndMinutes(_ elapsed: TimeInterval) -> (Int, Int) {
        let minutes = max(0, Int(elapsed / 60))
        return (minutes / 60, minutes % 60)
    }

    private static func title(_ elapsed: TimeInterval) -> NSAttributedString {
        let size = NSFont.menuBarFont(ofSize: 0).pointSize
        let title = NSMutableAttributedString(
            string: "● ",
            attributes: [.font: NSFont.systemFont(ofSize: size * 0.7), .foregroundColor: NSColor.systemRed, .baselineOffset: size * 0.1]
        )
        // Digits of one width, so the items beside it do not shift each minute.
        title.append(NSAttributedString(
            string: time(elapsed),
            attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular), .foregroundColor: NSColor.controlTextColor]
        ))
        return title
    }
}
