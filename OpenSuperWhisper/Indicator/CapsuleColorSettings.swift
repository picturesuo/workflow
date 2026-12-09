import AppKit
import SwiftUI

/// Settings → Dictation → Recording capsule: the floating capsule's color,
/// what it colors, and a sample drawn the way the capsule will be.
struct RecordingCapsuleSettingsGroup: View {
    @AppStorage(CapsuleColorChoice.key) private var colorValue = CapsuleColorChoice.standard.storedValue
    @AppStorage(CapsuleColorTarget.key) private var targetValue = CapsuleColorTarget.waveform.rawValue
    @ObservedObject private var accent = SystemAccentColor.shared
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private var choice: CapsuleColorChoice { CapsuleColorChoice(storedValue: colorValue) }
    private var target: CapsuleColorTarget { CapsuleColorTarget(storedValue: targetValue) }

    var body: some View {
        SettingsGroup(title: "Recording capsule") {
            SettingsRow(title: "Color", detail: Self.colorDetail(choice, increaseContrast: contrast == .increased)) {
                CapsuleSwatches(choice: choice, accent: accent.rgb) { colorValue = $0.storedValue }
            }
            if case .custom(let rgb) = choice {
                SettingsDivider()
                SettingsRow(title: "Custom color", detail: Self.customDetail(rgb)) {
                    ColorPicker("Custom color", selection: customBinding(rgb), supportsOpacity: false)
                        .labelsHidden()
                }
            }
            SettingsDivider()
            SettingsRow(title: "Color the", detail: Self.targetDetail(target)) {
                Picker("Color the", selection: Binding(get: { target }, set: { targetValue = $0.rawValue })) {
                    ForEach(CapsuleColorTarget.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            SettingsDivider()
            SettingsRow(title: "Preview", detail: "How the capsule looks while you dictate.") {
                CapsuleSample(surface: surface, ink: ink)
            }
        }
    }

    private var surface: CapsuleSurface {
        CapsuleSurface.resolve(
            glassAvailable: CapsuleSurface.glassAvailable,
            reduceTransparency: reduceTransparency,
            increaseContrast: contrast == .increased
        )
    }

    private var ink: CapsuleInk {
        .resolve(surface: surface, choice: choice, target: target, accent: accent.rgb, increaseContrast: contrast == .increased)
    }

    private func customBinding(_ rgb: CapsuleRGB) -> Binding<Color> {
        Binding(
            get: { rgb.color },
            set: { picked in
                if let picked = CapsuleRGB(NSColor(picked)) { colorValue = CapsuleColorChoice.custom(picked).storedValue }
            }
        )
    }

    static func colorDetail(_ choice: CapsuleColorChoice, increaseContrast: Bool) -> String {
        if increaseContrast, choice != .standard {
            return "Increase Contrast is on, so the capsule keeps its standard look."
        }
        return switch choice {
        case .standard: "The standard capsule, with no color."
        case .accent: "Follows the accent color in System Settings."
        case .preset(let preset): preset.name
        case .custom: "Custom"
        }
    }

    static func customDetail(_ rgb: CapsuleRGB) -> String {
        let glass = rgb.tone(luminance: CapsuleTone.glassBarLuminance).hex
        let charcoal = rgb.tone(luminance: CapsuleTone.charcoalBarLuminance).hex
        return "\(rgb.hex), drawn as \(glass) on glass and \(charcoal) on the dark capsule so it stays readable."
    }

    static func targetDetail(_ target: CapsuleColorTarget) -> String {
        switch target {
        case .waveform: "Waveform keeps the capsule neutral."
        case .capsule: "Capsule tints the capsule; the waveform and words stay neutral."
        }
    }
}

/// One round swatch per choice: Default, Follow macOS accent, the Mac's
/// eight accent colors, and Custom.
struct CapsuleSwatches: View {
    let choice: CapsuleColorChoice
    let accent: CapsuleRGB
    let select: (CapsuleColorChoice) -> Void

    static let diameter: CGFloat = 20
    static let spacing: CGFloat = 7

    /// Every swatch in order; Custom starts from the color drawn now.
    static func choices(current: CapsuleColorChoice, accent: CapsuleRGB) -> [CapsuleColorChoice] {
        let custom: CapsuleColorChoice
        if case .custom = current { custom = current } else { custom = .custom(current.source(accent: accent) ?? CapsulePreset.blue.source) }
        return [.standard, .accent] + CapsulePreset.allCases.map(CapsuleColorChoice.preset) + [custom]
    }

    static func name(_ choice: CapsuleColorChoice) -> String {
        switch choice {
        case .standard: "Default"
        case .accent: "Follow macOS accent"
        case .preset(let preset): preset.name
        case .custom: "Custom"
        }
    }

    var body: some View {
        HStack(spacing: Self.spacing) {
            ForEach(Self.choices(current: choice, accent: accent), id: \.self) { item in
                let isSelected = Self.isSame(item, choice)
                Button { select(item) } label: {
                    swatch(item)
                        .frame(width: Self.diameter, height: Self.diameter)
                        .overlay { Circle().strokeBorder(Color.primary.opacity(0.2), lineWidth: 0.5) }
                        .padding(3)
                        .overlay {
                            if isSelected { Circle().strokeBorder(Color.primary, lineWidth: 2) }
                        }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(Self.name(item))
                .accessibilityLabel(Self.name(item))
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
    }

    private static func isSame(_ a: CapsuleColorChoice, _ b: CapsuleColorChoice) -> Bool {
        if case .custom = a, case .custom = b { return true }
        return a == b
    }

    @ViewBuilder
    private func swatch(_ item: CapsuleColorChoice) -> some View {
        switch item {
        case .standard:
            // Today's capsule: charcoal and ivory.
            Circle().fill(BrandPalette.ivory)
                .overlay { Circle().trim(from: 0.125, to: 0.625).fill(BrandPalette.charcoal) }
        case .accent:
            Circle().fill(AngularGradient(colors: CapsulePreset.allCases.map(\.source.color) + [CapsulePreset.blue.source.color],
                                          center: .center))
        case .preset(let preset):
            Circle().fill(preset.source.color)
        case .custom(let rgb):
            if case .custom = choice {
                Circle().fill(rgb.color)
            } else {
                Circle().fill(AngularGradient(colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red], center: .center))
                    .overlay {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.5), radius: 1)
                    }
            }
        }
    }
}

/// A still listening capsule in the picked colors, on the surface the real
/// capsule uses here: Liquid Glass where the Mac draws it, else charcoal.
struct CapsuleSample: View {
    let surface: CapsuleSurface
    let ink: CapsuleInk

    static let levels: [CGFloat] = [0.3, 0.7, 0.5, 0.9, 0.4, 0.6, 0.8, 0.45]

    var body: some View {
        HStack(spacing: IndicatorWindow.spacing) {
            RecordingIndicator(color: ink.dot, ring: ink.dotRing)
            IndicatorWaveform(levels: Self.levels, color: ink.waveform, fade: ink.waveformFade)
            Text(verbatim: "0:07")
                .font(IndicatorWindow.clockFont)
                .foregroundStyle(ink.clock)
                .fixedSize()
        }
        .padding(.horizontal, IndicatorWindow.horizontalPadding)
        .frame(height: IndicatorWindow.cardSize.height)
        .fixedSize()
        .capsuleSurface(surface, ink: ink)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sample recording capsule")
    }
}
