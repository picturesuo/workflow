import AppKit

/// Reads the names VoiceOver hears from SwiftUI views rendered offscreen.
@MainActor
enum AccessibilityTree {
    /// SwiftUI builds its accessibility tree only once an assistive client
    /// asks, so act as one (the way VoiceOver does) and stop afterwards.
    static func withSwiftUITree<T>(_ body: () throws -> T) rethrows -> T {
        let setValue = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApp.perform(setValue, with: NSNumber(value: true), with: "AXEnhancedUserInterface")
        defer { _ = NSApp.perform(setValue, with: NSNumber(value: false), with: "AXEnhancedUserInterface") }
        return try body()
    }

    /// The names VoiceOver reads for elements with these roles, in tree order:
    /// the label or, for a menu button on macOS 27.3, the title.
    static func labels(in element: Any, roles: Set<NSAccessibility.Role>) -> [String] {
        zip(strings("accessibilityLabel", in: element, roles: roles), strings("accessibilityTitle", in: element, roles: roles))
            .map { $0.isEmpty ? $1 : $0 }
    }

    /// The text VoiceOver reads on the page, in tree order: a SwiftUI Text
    /// carries it as its label or, on some systems, as its value. Some
    /// systems give a heading a role of its own.
    static func texts(in element: Any) -> [String] {
        let roles: Set<NSAccessibility.Role> = [.staticText, NSAccessibility.Role(rawValue: "AXHeading")]
        return zip(strings("accessibilityLabel", in: element, roles: roles), strings("accessibilityValue", in: element, roles: roles))
            .map { $0.isEmpty ? $1 : $0 }
    }

    /// The hints VoiceOver reads for elements with these roles, in tree order.
    static func hints(in element: Any, roles: Set<NSAccessibility.Role>) -> [String] {
        strings("accessibilityHelp", in: element, roles: roles)
    }

    /// SwiftUI's own elements, such as a Button's or a Toggle's, are
    /// NSObjects that answer the accessibility getters without conforming to
    /// NSAccessibilityProtocol in Swift, so a cast to it skips them and
    /// everything below them. Read every element through the getters instead.
    private static func strings(_ getter: String, in element: Any, roles: Set<NSAccessibility.Role>, depth: Int = 0) -> [String] {
        guard depth < 60, let node = element as? NSObject else { return [] }
        var found: [String] = []
        if let role = read("accessibilityRole", of: node) as? String, roles.contains(NSAccessibility.Role(rawValue: role)) {
            switch read(getter, of: node) {
            case let text as String: found.append(text)
            case let text as NSAttributedString: found.append(text.string)
            default: found.append("")
            }
        }
        for child in read("accessibilityChildren", of: node) as? [Any] ?? [] {
            found += strings(getter, in: child, roles: roles, depth: depth + 1)
        }
        return found
    }

    private static func read(_ getter: String, of node: NSObject) -> Any? {
        let selector = NSSelectorFromString(getter)
        guard node.responds(to: selector) else { return nil }
        return node.perform(selector)?.takeUnretainedValue()
    }
}
