import AppKit
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// The Recording capsule color setting from the approved plan: every color,
/// look and surface keeps its contrast; Default and Increase Contrast keep
/// today's capsule; the stored value round-trips and anything unknown reads
/// as Default; a pale custom pick is drawn darker; the accent is followed.
@MainActor
final class CapsuleColorTests: XCTestCase {
    /// Every color a person can pick: the swatches, black and white as the
    /// color picker's extremes, and the plan's pale yellow (1.2:1 on white).
    /// Follow macOS accent draws through the same path as a custom color,
    /// with the Mac's accent, which is always one of the presets.
    static let picks: [(String, CapsuleRGB)] = CapsulePreset.allCases.map { ($0.name, $0.source) } + [
        ("pale yellow", CapsuleRGB(hex: "#FFF176")!),
        ("black", CapsuleRGB(hex: "#000000")!),
        ("white", CapsuleRGB(hex: "#FFFFFF")!),
    ]

    private static let darkGlass = NSColor(srgbRed: 29 / 255, green: 29 / 255, blue: 31 / 255, alpha: 1)
    private static let pages: [(String, NSColor)] = [("white page", .white), ("black page", .black), ("dark glass", darkGlass)]

    // MARK: Contrast

    /// Waveform look on glass: the newest, full-strength bar keeps 3:1 over
    /// a white page, a black page and the dark glass photographed on screen.
    func testGlassBarsKeepThreeToOneForEveryColor() {
        for (name, pick) in Self.picks {
            let ink = CapsuleInk.on(.glass, color: pick, target: .waveform)
            XCTAssertEqual(ink.waveformFade.upperBound, 1, "\(name): the newest bar is drawn at full strength")
            for appearance in [ColorScheme.light, .dark] {
                let bar = resolved(ink.waveform, appearance)
                for (page, color) in Self.pages {
                    XCTAssertGreaterThanOrEqual(contrast(bar, color), 3, "\(name) bars over the \(page) in \(appearance)")
                }
            }
        }
    }

    /// Waveform look on charcoal: bars keep 3:1 on the pill over white and
    /// black pages, and the words keep today's 7:1.
    func testCharcoalBarsKeepThreeToOneForEveryColor() {
        for (name, pick) in Self.picks {
            let ink = CapsuleInk.on(.charcoal, color: pick, target: .waveform)
            XCTAssertEqual(ink.fill, BrandPalette.charcoal, "\(name): the Waveform look keeps the capsule neutral")
            for backdrop in [NSColor.white, .black] {
                let pill = blend(resolved(ink.fill, .dark), over: backdrop, alpha: ink.fillOpacity)
                XCTAssertGreaterThanOrEqual(contrast(resolved(ink.waveform, .dark), pill), 3, "\(name) bars on charcoal over \(backdrop)")
                let words = resolved(ink.words, .dark)
                XCTAssertGreaterThanOrEqual(contrast(blend(words, over: pill, alpha: words.alphaComponent), pill), 7, "\(name) words")
            }
        }
    }

    /// Capsule look on charcoal: the deep tone replaces the charcoal; ivory
    /// words keep 7:1, the clock and amber warnings 4.5:1, and the red dot
    /// 3:1, over white and black pages.
    func testDeepCapsuleKeepsWordsAtSevenToOneForEveryColor() {
        for (name, pick) in Self.picks {
            let ink = CapsuleInk.on(.charcoal, color: pick, target: .capsule)
            XCTAssertNotEqual(ink.fill, BrandPalette.charcoal, "\(name): the Capsule look colors the capsule")
            for backdrop in [NSColor.white, .black] {
                let pill = blend(resolved(ink.fill, .dark), over: backdrop, alpha: ink.fillOpacity)
                let words = resolved(ink.words, .dark), clock = resolved(ink.clock, .dark)
                XCTAssertGreaterThanOrEqual(contrast(blend(words, over: pill, alpha: words.alphaComponent), pill), 7, "\(name) words over \(backdrop)")
                XCTAssertGreaterThanOrEqual(contrast(blend(clock, over: pill, alpha: clock.alphaComponent), pill), 4.5, "\(name) clock over \(backdrop)")
                XCTAssertGreaterThanOrEqual(contrast(resolved(ink.cautionWords, .dark), pill), 4.5, "\(name) warnings over \(backdrop)")
                XCTAssertGreaterThanOrEqual(contrast(resolved(ink.dot, .dark), pill), 3, "\(name) red dot over \(backdrop)")
            }
        }
    }

    /// Capsule look on glass: a light wash of the glass tone. The words
    /// follow the glass's light or dark appearance and keep 4.5:1 on the
    /// washed glass over each page; the red dot is ringed in the words' color.
    func testGlassWashKeepsWordsReadableForEveryColor() {
        for (name, pick) in Self.picks {
            let ink = CapsuleInk.on(.glass, color: pick, target: .capsule)
            let wash = resolved(try! XCTUnwrap(ink.glassWash), .light)
            XCTAssertEqual(ink.waveform, CapsuleInk.glass.waveform, "\(name): bars stay neutral in the Capsule look")
            XCTAssertEqual(ink.words, CapsuleInk.glass.words, "\(name): words stay adaptive")
            XCTAssertEqual(ink.dotRing, ink.words, "\(name): the red dot is ringed in the words' color")
            for (page, color, appearance) in [("white page", NSColor.white, ColorScheme.light), ("black page", .black, .dark),
                                              ("dark glass", Self.darkGlass, .dark)] {
                let glass = blend(wash, over: color, alpha: wash.alphaComponent)
                let words = resolved(ink.words, appearance)
                XCTAssertGreaterThanOrEqual(contrast(blend(words, over: glass, alpha: words.alphaComponent), glass), 4.5,
                                            "\(name) words on the washed glass over the \(page)")
            }
        }
    }

    // MARK: Default and Increase Contrast

    /// Default, and no color at all, draw exactly today's capsule.
    func testDefaultDrawsTodaysCapsule() {
        for surface in [CapsuleSurface.glass, .charcoal] {
            let today = CapsuleInk.on(surface)
            for target in CapsuleColorTarget.allCases {
                XCTAssertEqual(CapsuleInk.resolve(surface: surface, choice: .standard, target: target,
                                                  accent: CapsulePreset.blue.source, increaseContrast: false), today)
            }
            XCTAssertEqual(today.fill, BrandPalette.charcoal)
            XCTAssertEqual(today.fillOpacity, 0.82)
            XCTAssertEqual(today.waveformFade, 0.4...0.7)
            XCTAssertNil(today.glassWash)
            XCTAssertNil(today.dotRing)
        }
    }

    /// Increase Contrast ignores the color, as it already ignores the glass.
    func testIncreaseContrastIgnoresTheColor() {
        let choices: [CapsuleColorChoice] = [.accent, .custom(CapsuleRGB(hex: "#FFF176")!)] + CapsulePreset.allCases.map(CapsuleColorChoice.preset)
        for choice in choices {
            for target in CapsuleColorTarget.allCases {
                XCTAssertEqual(CapsuleInk.resolve(surface: .charcoal, choice: choice, target: target,
                                                  accent: CapsulePreset.pink.source, increaseContrast: true), CapsuleInk.charcoal,
                               "\(choice) \(target)")
            }
        }
    }

    // MARK: Preference

    func testEveryChoiceRoundTripsThroughOnePreferenceValue() throws {
        let suite = testSuiteName("CapsuleColorTests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let choices: [CapsuleColorChoice] = [.standard, .accent, .custom(CapsuleRGB(hex: "#3366CC")!)]
            + CapsulePreset.allCases.map(CapsuleColorChoice.preset)
        for choice in choices {
            defaults.set(choice.storedValue, forKey: CapsuleColorChoice.key)
            XCTAssertEqual(CapsuleColorChoice(storedValue: defaults.string(forKey: CapsuleColorChoice.key)), choice)
        }
        XCTAssertEqual(CapsuleColorChoice.custom(CapsuleRGB(hex: "#3366CC")!).storedValue, "custom:#3366CC")
        XCTAssertEqual(CapsuleColorChoice.preset(.green).storedValue, "green")
        for target in CapsuleColorTarget.allCases {
            defaults.set(target.rawValue, forKey: CapsuleColorTarget.key)
            XCTAssertEqual(CapsuleColorTarget(storedValue: defaults.string(forKey: CapsuleColorTarget.key)), target)
        }
    }

    func testMissingOrUnknownValuesMeanDefault() {
        for value in [nil, "", "Blue", "chartreuse", "custom:", "custom:#12345", "custom:#GGGGGG", "custom:blue", "#3366CC"] as [String?] {
            XCTAssertEqual(CapsuleColorChoice(storedValue: value), .standard, "\(value ?? "nil")")
        }
        for value in [nil, "", "bars", "Capsule"] as [String?] {
            XCTAssertEqual(CapsuleColorTarget(storedValue: value), .waveform, "\(value ?? "nil")")
        }
    }

    // MARK: Tones

    /// The plan's pale yellow is drawn darker: #7D7000 on glass and #C8B400
    /// on charcoal, as the plan's independent tone script worked out. That
    /// script rounded each channel inside its search, so a channel may
    /// differ by one step.
    func testPaleCustomYellowIsDrawnDarker() {
        let pale = CapsuleRGB(hex: "#FFF176")!
        for (target, expected) in [(CapsuleTone.glassBarLuminance, "#7D7000"), (CapsuleTone.charcoalBarLuminance, "#C8B400")] {
            let tone = pale.tone(luminance: target), plan = CapsuleRGB(hex: expected)!
            for (got, want) in [(tone.red, plan.red), (tone.green, plan.green), (tone.blue, plan.blue)] {
                XCTAssertEqual(got * 255, want * 255, accuracy: 1.01, "\(tone.hex) is \(expected) at luminance \(target)")
            }
        }
    }

    /// A tone keeps the pick's hue and lands on the target luminance.
    func testTonesKeepHueAndReachTheirLuminance() {
        for (name, pick) in Self.picks {
            for target in [CapsuleTone.glassBarLuminance, CapsuleTone.charcoalBarLuminance, CapsuleTone.deepFillLuminance] {
                let tone = pick.tone(luminance: target)
                XCTAssertEqual(tone.luminance, target, accuracy: 0.004, "\(name) at \(target)")
                let (pickHue, toneHue) = (NSColor(pick.color).usingColorSpace(.sRGB)!.hueComponent,
                                          NSColor(tone.color).usingColorSpace(.sRGB)!.hueComponent)
                let distance = min(abs(pickHue - toneHue), 1 - abs(pickHue - toneHue))
                XCTAssertLessThan(distance, 0.01, "\(name) keeps its hue at \(target)")
            }
        }
    }

    // MARK: Accent

    /// Follow macOS accent redraws when the system says its colors changed.
    func testAccentIsFollowedWhenTheSystemColorsChange() {
        let center = NotificationCenter()
        var current = CapsulePreset.blue.source
        let accent = SystemAccentColor(center: center) { current }
        XCTAssertEqual(accent.rgb, CapsulePreset.blue.source)
        current = CapsulePreset.orange.source
        center.post(name: NSColor.systemColorsDidChangeNotification, object: nil)
        let deadline = Date().addingTimeInterval(2)
        while accent.rgb != current, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertEqual(accent.rgb, CapsulePreset.orange.source)
        let ink = CapsuleInk.resolve(surface: .glass, choice: .accent, target: .waveform, accent: accent.rgb, increaseContrast: false)
        XCTAssertEqual(ink.waveform, CapsulePreset.orange.source.tone(luminance: CapsuleTone.glassBarLuminance).color)
    }
}

/// The charcoal capsule drawn in each color and look, under Reduce
/// Transparency, offscreen. PNGs land with ShareReadyRenderTests' renders.
@MainActor
final class CapsuleColorRenderTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = testSuiteName("CapsuleColorRenderTests")
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        InputLevelMeter.shared.reset()
        super.tearDown()
    }

    private let size = IndicatorWindow.windowSize

    private func render(_ choice: CapsuleColorChoice, _ target: CapsuleColorTarget, _ viewModel: IndicatorViewModel,
                        setting: (AnyView) -> AnyView = { AnyView($0.environment(\._accessibilityReduceTransparency, true)) }) throws -> NSBitmapImageRep {
        defaults.set(choice.storedValue, forKey: CapsuleColorChoice.key)
        defaults.set(target.rawValue, forKey: CapsuleColorTarget.key)
        // Reset per render so every render's clock reads 0:07; compared
        // renders would differ by a tick if one crossed a second.
        viewModel.recordingStartedAt = Date().addingTimeInterval(-7.5)
        let view = IndicatorWindow(viewModel: viewModel, defaults: defaults).environment(\.reduceMotionOverride, true)
        return try ShareReadyRenders.render(AnyView(setting(AnyView(view)).background(Color.white)), size: size, scheme: .light)
    }

    /// The first dark pixel along the middle row, in points.
    private func pillLeft(_ bitmap: NSBitmapImageRep) throws -> CGFloat {
        let scale = CGFloat(bitmap.pixelsWide) / size.width
        let row = Int(size.height / 2 * scale)
        let edge = try XCTUnwrap((0..<bitmap.pixelsWide).first {
            (bitmap.colorAt(x: $0, y: row)?.usingColorSpace(.sRGB)?.brightnessComponent ?? 1) < 0.5
        })
        return CGFloat(edge) / scale
    }

    private func pixel(_ bitmap: NSBitmapImageRep, x: CGFloat) throws -> NSColor {
        try XCTUnwrap(ShareReadyRenders.pixel(in: bitmap, at: CGPoint(x: x, y: size.height / 2), viewSize: size.width))
    }

    /// The brightest pixel along the waveform's middle row.
    private func brightestBar(_ bitmap: NSBitmapImageRep, from start: CGFloat) throws -> NSColor {
        let scale = CGFloat(bitmap.pixelsWide) / size.width
        let row = Int(size.height / 2 * scale)
        let from = Int(start * scale), to = Int((start + IndicatorWaveform.width(bars: InputLevelMeter.historyLength)) * scale)
        return try XCTUnwrap((from...to).compactMap { bitmap.colorAt(x: $0, y: row)?.usingColorSpace(.sRGB) }
            .max { $0.brightnessComponent < $1.brightnessComponent })
    }

    /// The newest bar of a full-strength waveform in `color`, drawn alone the
    /// same way. The renderer's color handling moves a drawn bar away from
    /// its sRGB value, so a drawn bar is the reference, not the number.
    private func drawnBar(_ color: Color) throws -> NSColor {
        let bars = InputLevelMeter.historyLength
        let wave = IndicatorWaveform(levels: Array(repeating: 1, count: bars), color: color, fade: CapsuleInk.coloredFade)
            .environment(\.reduceMotionOverride, true)
            .frame(width: size.width, height: size.height, alignment: .leading)
            .background(Color.black)
        let bitmap = try ShareReadyRenders.render(AnyView(wave), size: size, scheme: .light)
        return try brightestBar(bitmap, from: 0)
    }

    /// Intent: the person who approved the Settings page asked that its sample
    /// be the capsule exactly as it will look, so the two are drawn with the
    /// same levels and clock and compared pixel by pixel.
    func testTheSettingsSampleIsTheFloatingCapsule() throws {
        let viewModel = IndicatorViewModel(
            latestDictationGate: LatestDictationGate(),
            transcriptionService: TranscriptionService(engine: ControlledTranscriptionEngine { _ in })
        )
        defer { viewModel.cleanup() }
        InputLevelMeter.shared.show(CapsuleSample.levels)
        viewModel.state = .recording
        let picks: [(String, CapsuleColorChoice, CapsuleColorTarget)] = [
            ("default", .standard, .waveform), ("blue-waveform", .preset(.blue), .waveform), ("blue-capsule", .preset(.blue), .capsule),
        ]
        for (name, choice, target) in picks {
            let real = try render(choice, target, viewModel)
            let ink = CapsuleInk.resolve(surface: .charcoal, choice: choice, target: target,
                                         accent: CapsulePreset.blue.source, increaseContrast: false)
            let sample = try ShareReadyRenders.render(AnyView(
                CapsuleSample(surface: .charcoal, ink: ink)
                    .environment(\.reduceMotionOverride, true)
                    .frame(width: size.width, height: size.height)
                    .background(Color.white)
            ), size: size, scheme: .light)
            ShareReadyRenders.save(real, name: "capsule-real-\(name)", in: self)
            ShareReadyRenders.save(sample, name: "capsule-sample-\(name)", in: self)
            XCTAssertEqual(sample.pixelsWide, real.pixelsWide)
            var different = 0
            for y in 0..<real.pixelsHigh {
                for x in 0..<real.pixelsWide {
                    guard let a = real.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                          let b = sample.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return XCTFail("No pixel at \(x), \(y)") }
                    if distance(a, b) > 0.02 { different += 1 }
                }
            }
            XCTAssertEqual(different, 0, "\(name): the sample differs from the real capsule in \(different) pixels")
        }
    }

    func testCharcoalCapsuleDrawsEachColorInBothLooks() throws {
        let viewModel = IndicatorViewModel(
            latestDictationGate: LatestDictationGate(),
            transcriptionService: TranscriptionService(engine: ControlledTranscriptionEngine { _ in })
        )
        defer { viewModel.cleanup() }
        for _ in 0..<InputLevelMeter.historyLength { InputLevelMeter.shared.push(1) }
        viewModel.state = .recording

        let neutral = try render(.standard, .waveform, viewModel)
        ShareReadyRenders.save(neutral, name: "indicator-color-default", in: self)
        let neutralLeft = try pillLeft(neutral)
        let waveStart = IndicatorWindow.horizontalPadding + RecordingIndicator.diameter + IndicatorWindow.spacing
        let neutralFill = try pixel(neutral, x: neutralLeft + 6)
        let neutralBar = try brightestBar(neutral, from: neutralLeft + waveStart)
        // Just outside the dot, where the ring is drawn.
        let ringX = IndicatorWindow.horizontalPadding - 0.5
        let neutralRing = try pixel(neutral, x: neutralLeft + ringX)

        for (name, pick) in CapsuleColorTests.picks {
            let slug = name.replacingOccurrences(of: " ", with: "-")
            let choice = CapsuleColorChoice.custom(pick)

            let wave = try render(choice, .waveform, viewModel)
            ShareReadyRenders.save(wave, name: "indicator-color-\(slug)-waveform", in: self)
            let waveLeft = try pillLeft(wave)
            XCTAssertEqual(waveLeft, neutralLeft, "\(name): the capsule keeps its size and place")
            XCTAssertLessThan(distance(try pixel(wave, x: waveLeft + 6), neutralFill), 0.02, "\(name) Waveform: the capsule stays charcoal")
            let tone = try drawnBar(pick.tone(luminance: CapsuleTone.charcoalBarLuminance).color)
            let bar = try brightestBar(wave, from: waveLeft + waveStart)
            XCTAssertLessThan(distance(bar, tone), 0.02, "\(name) Waveform: the newest bar \(bar) is the drawn charcoal tone \(tone)")

            let capsule = try render(choice, .capsule, viewModel)
            ShareReadyRenders.save(capsule, name: "indicator-color-\(slug)-capsule", in: self)
            let capsuleLeft = try pillLeft(capsule)
            XCTAssertEqual(capsuleLeft, neutralLeft, "\(name): the capsule keeps its size and place")
            let fill = try pixel(capsule, x: capsuleLeft + 6)
            let deep = NSColor(pick.tone(luminance: CapsuleTone.deepFillLuminance, saturationScale: CapsuleTone.deepFillSaturationScale).color)
                .usingColorSpace(.sRGB)!
            // The fill sits over the thin material, which darkens the white
            // page; it is the deep tone within the material's shift.
            XCTAssertLessThan(distance(fill, deep), 0.08, "\(name) Capsule: the fill \(fill) is the deep tone \(deep)")
            // Neutral bars are at most 0.7 opaque, so the deep fill shows
            // through them a little; a colored tone sits 0.2 or more away.
            XCTAssertLessThan(distance(try brightestBar(capsule, from: capsuleLeft + waveStart), neutralBar), 0.06,
                              "\(name) Capsule: the bars stay ivory")
            let ring = try pixel(capsule, x: capsuleLeft + ringX)
            XCTAssertGreaterThan(ring.brightnessComponent, neutralRing.brightnessComponent + 0.3,
                                 "\(name) Capsule: a light ring \(ring) surrounds the red dot")
        }
    }

    /// With Increase Contrast a picked color draws exactly today's capsule.
    func testIncreaseContrastDrawsTodaysCapsuleWhateverTheColor() throws {
        let viewModel = IndicatorViewModel(
            latestDictationGate: LatestDictationGate(),
            transcriptionService: TranscriptionService(engine: ControlledTranscriptionEngine { _ in })
        )
        defer { viewModel.cleanup() }
        for _ in 0..<InputLevelMeter.historyLength { InputLevelMeter.shared.push(1) }
        viewModel.state = .recording
        let increase: (AnyView) -> AnyView = { AnyView($0.environment(\._colorSchemeContrast, .increased)) }
        let today = try render(.standard, .waveform, viewModel, setting: increase)
        for target in CapsuleColorTarget.allCases {
            let colored = try render(.preset(.pink), target, viewModel, setting: increase)
            ShareReadyRenders.save(colored, name: "indicator-color-pink-\(target.rawValue)-increase-contrast", in: self)
            XCTAssertEqual(colored.representation(using: .png, properties: [:]), today.representation(using: .png, properties: [:]),
                           "Increase Contrast draws today's capsule with Pink and \(target)")
        }
    }
}

@MainActor
private func resolved(_ color: Color, _ scheme: ColorScheme) -> NSColor {
    let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)!
    var result = NSColor.clear
    appearance.performAsCurrentDrawingAppearance {
        result = NSColor(color).usingColorSpace(.sRGB) ?? .clear
    }
    return result
}

private func blend(_ top: NSColor, over bottom: NSColor, alpha: CGFloat) -> NSColor {
    let t = top.usingColorSpace(.sRGB)!, b = bottom.usingColorSpace(.sRGB)!
    return NSColor(srgbRed: t.redComponent * alpha + b.redComponent * (1 - alpha),
                   green: t.greenComponent * alpha + b.greenComponent * (1 - alpha),
                   blue: t.blueComponent * alpha + b.blueComponent * (1 - alpha), alpha: 1)
}

private func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
    let x = a.usingColorSpace(.sRGB)!, y = b.usingColorSpace(.sRGB)!
    return max(abs(x.redComponent - y.redComponent), abs(x.greenComponent - y.greenComponent), abs(x.blueComponent - y.blueComponent))
}

private func contrast(_ a: NSColor, _ b: NSColor) -> CGFloat {
    func luminance(_ color: NSColor) -> CGFloat {
        let srgb = color.usingColorSpace(.sRGB) ?? color
        func linear(_ c: CGFloat) -> CGFloat { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(srgb.redComponent) + 0.7152 * linear(srgb.greenComponent) + 0.0722 * linear(srgb.blueComponent)
    }
    let (la, lb) = (luminance(a), luminance(b))
    return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
}

extension InputLevelMeter {
    /// Pushes the readings after which the smoothed history is exactly `levels`.
    func show(_ levels: [CGFloat], file: StaticString = #filePath, line: UInt = #line) {
        reset()
        for wanted in levels {
            push(level + (wanted - level) / (wanted > level ? 0.65 : 0.3))
        }
        XCTAssertEqual(history.count, levels.count, "The capsule draws \(history.count) bars", file: file, line: line)
        for (shown, wanted) in zip(history, levels) {
            XCTAssertEqual(shown, wanted, accuracy: 0.0001, "No microphone moves the meter that far at once", file: file, line: line)
        }
    }
}
