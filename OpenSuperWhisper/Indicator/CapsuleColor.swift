import AppKit
import Combine
import SwiftUI

/// An sRGB color with components from 0 to 1, the unit the capsule's tone
/// math and its stored hex string use.
struct CapsuleRGB: Equatable, Hashable {
    var red: Double
    var green: Double
    var blue: Double

    init(red: Double, green: Double, blue: Double) {
        self.red = min(max(red, 0), 1)
        self.green = min(max(green, 0), 1)
        self.blue = min(max(blue, 0), 1)
    }

    /// `#RRGGBB`, with or without the `#`; nil for anything else.
    init?(hex: String) {
        var digits = Substring(hex.trimmingCharacters(in: .whitespaces))
        if digits.hasPrefix("#") { digits = digits.dropFirst() }
        guard digits.count == 6, digits.allSatisfy(\.isHexDigit), let value = UInt32(digits, radix: 16) else { return nil }
        self.init(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }

    init?(_ color: NSColor) {
        guard let srgb = color.usingColorSpace(.sRGB) else { return nil }
        self.init(red: Double(srgb.redComponent), green: Double(srgb.greenComponent), blue: Double(srgb.blueComponent))
    }

    var hex: String {
        String(format: "#%02X%02X%02X", Int((red * 255).rounded()), Int((green * 255).rounded()), Int((blue * 255).rounded()))
    }

    var color: Color { Color(.sRGB, red: red, green: green, blue: blue) }

    /// WCAG relative luminance.
    var luminance: Double {
        func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// The same hue at the HSL lightness whose relative luminance is
    /// `luminance`, with saturation scaled by `saturationScale`. A pale
    /// yellow and a deep one land on the same tone, so any pick keeps the
    /// contrast its surface needs. Luminance rises with HSL lightness at a
    /// fixed hue and saturation, so a bisection finds it.
    func tone(luminance target: Double, saturationScale: Double = 1) -> CapsuleRGB {
        let (hue, saturation, _) = hsl
        let scaled = min(saturation * saturationScale, 1)
        var low = 0.0, high = 1.0
        for _ in 0..<40 {
            let mid = (low + high) / 2
            if CapsuleRGB(hue: hue, saturation: scaled, lightness: mid).luminance < target { low = mid } else { high = mid }
        }
        return CapsuleRGB(hue: hue, saturation: scaled, lightness: (low + high) / 2)
    }

    private var hsl: (hue: Double, saturation: Double, lightness: Double) {
        let high = max(red, green, blue), low = min(red, green, blue)
        let lightness = (high + low) / 2
        guard high > low else { return (0, 0, lightness) }
        let delta = high - low
        let saturation = lightness > 0.5 ? delta / (2 - high - low) : delta / (high + low)
        let hue: Double
        switch high {
        case red: hue = (green - blue) / delta + (green < blue ? 6 : 0)
        case green: hue = (blue - red) / delta + 2
        default: hue = (red - green) / delta + 4
        }
        return (hue / 6, saturation, lightness)
    }

    private init(hue: Double, saturation: Double, lightness: Double) {
        guard saturation > 0 else {
            self.init(red: lightness, green: lightness, blue: lightness)
            return
        }
        let q = lightness < 0.5 ? lightness * (1 + saturation) : lightness + saturation - lightness * saturation
        let p = 2 * lightness - q
        func channel(_ t: Double) -> Double {
            var t = t
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1 / 6 { return p + (q - p) * 6 * t }
            if t < 1 / 2 { return q }
            if t < 2 / 3 { return p + (q - p) * (2 / 3 - t) * 6 }
            return p
        }
        self.init(red: channel(hue + 1 / 3), green: channel(hue), blue: channel(hue - 1 / 3))
    }
}

/// The Mac's eight accent colors, offered as the capsule's swatches.
enum CapsulePreset: String, CaseIterable, Identifiable {
    case blue, purple, pink, red, orange, yellow, green, graphite

    var id: String { rawValue }

    var name: String { rawValue.capitalized }

    /// The accent as macOS draws it in light mode; the capsule draws a tone
    /// of it, never this value itself.
    var source: CapsuleRGB {
        switch self {
        case .blue: CapsuleRGB(hex: "#007AFF")!
        case .purple: CapsuleRGB(hex: "#A550A7")!
        case .pink: CapsuleRGB(hex: "#F74F9E")!
        case .red: CapsuleRGB(hex: "#FF5257")!
        case .orange: CapsuleRGB(hex: "#F7821B")!
        case .yellow: CapsuleRGB(hex: "#FFC600")!
        case .green: CapsuleRGB(hex: "#62BA46")!
        case .graphite: CapsuleRGB(hex: "#8C8C8C")!
        }
    }
}

/// The color picked for the capsule.
enum CapsuleColorChoice: Equatable, Hashable {
    /// Today's neutral capsule, and everyone's starting value.
    case standard
    /// The Mac's accent color, followed as it changes.
    case accent
    case preset(CapsulePreset)
    case custom(CapsuleRGB)

    static let key = "indicatorCapsuleColor"
    private static let customPrefix = "custom:"

    /// What the preferences value holds: a preset's name, or `custom:` and a
    /// hex string. Anything else reads as `.standard`.
    init(storedValue: String?) {
        switch storedValue {
        case "accent": self = .accent
        case let value? where value.hasPrefix(Self.customPrefix):
            if let rgb = CapsuleRGB(hex: String(value.dropFirst(Self.customPrefix.count))) { self = .custom(rgb) } else { self = .standard }
        case let value?:
            if let preset = CapsulePreset(rawValue: value) { self = .preset(preset) } else { self = .standard }
        case nil: self = .standard
        }
    }

    var storedValue: String {
        switch self {
        case .standard: "default"
        case .accent: "accent"
        case .preset(let preset): preset.rawValue
        case .custom(let rgb): Self.customPrefix + rgb.hex
        }
    }

    /// The color whose tones the capsule draws, or nil for the neutral look.
    func source(accent: CapsuleRGB) -> CapsuleRGB? {
        switch self {
        case .standard: nil
        case .accent: accent
        case .preset(let preset): preset.source
        case .custom(let rgb): rgb
        }
    }
}

/// What the picked color colors.
enum CapsuleColorTarget: String, CaseIterable, Identifiable {
    /// The bars take the color; the capsule stays neutral.
    case waveform
    /// The capsule takes the color; the bars and words stay neutral.
    case capsule

    static let key = "indicatorCapsuleColorTarget"

    var id: String { rawValue }
    var title: String { rawValue.capitalized }

    init(storedValue: String?) {
        self = storedValue.flatMap(Self.init(rawValue:)) ?? .waveform
    }
}

/// The tones a picked color is drawn in. Each keeps the pick's hue at a
/// lightness chosen for its surface, so colored bars keep 3:1 and words keep
/// their contrast whatever was picked.
enum CapsuleTone {
    /// Bars on Liquid Glass: 5:1 on a white page, 4.2:1 on black and 3.4:1
    /// on the dark glass photographed on screen, rgb(29, 29, 31).
    static let glassBarLuminance = 0.16
    /// Bars on the charcoal pill.
    static let charcoalBarLuminance = 0.45
    /// The Capsule look's fill on charcoal, slightly desaturated so it reads
    /// as a deep tone rather than a vivid one.
    static let deepFillLuminance = 0.018
    static let deepFillSaturationScale = 0.9
    /// The Capsule look's wash inside Liquid Glass: the glass tone at this
    /// opacity, light enough that the glass keeps choosing dark or light words.
    static let glassWashOpacity = 0.3
    /// The deep fill's opacity over the thin material. The charcoal pill's
    /// 0.82 lets enough of a white page through a deep blue that ivory words
    /// fall to 6.7:1; at 0.9 every tone keeps 8.4:1.
    static let deepFillOpacity = 0.9
}

/// The Mac's accent color, republished when the person changes it in
/// System Settings so the capsule follows it without a relaunch.
@MainActor
final class SystemAccentColor: ObservableObject {
    static let shared = SystemAccentColor()

    @Published private(set) var rgb: CapsuleRGB
    private let read: () -> CapsuleRGB
    private var subscription: AnyCancellable?

    init(center: NotificationCenter = .default, read: @escaping () -> CapsuleRGB = SystemAccentColor.readControlAccent) {
        self.read = read
        rgb = read()
        subscription = center.publisher(for: NSColor.systemColorsDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
    }

    func refresh() {
        let current = read()
        if current != rgb { rgb = current }
    }

    nonisolated static func readControlAccent() -> CapsuleRGB {
        CapsuleRGB(NSColor.controlAccentColor) ?? CapsulePreset.blue.source
    }
}
