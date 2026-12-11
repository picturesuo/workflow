import SwiftUI

/// WorkFlow's two brand colors, ivory and charcoal. Interface tokens in
/// `ThemePalette` derive from these; the app icon (`AppIcon.icns`) is plain
/// white on black and does not use them.
enum BrandPalette {
    static let ivory = Color(red: 250 / 255, green: 244 / 255, blue: 231 / 255)
    static let charcoal = Color(red: 24 / 255, green: 24 / 255, blue: 24 / 255)
    /// Warnings on charcoal, such as the floating indicator (8.7:1).
    static let amber = Color(red: 242 / 255, green: 166 / 255, blue: 58 / 255)
}
