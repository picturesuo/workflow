import AppKit
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// Guards the WorkFlow brand: ivory and charcoal ink, neutral surfaces around
/// them, the white wave W of the app icon and menu bar, no leftover violet
/// palette, and readable contrast in light and dark.
@MainActor
final class BrandPaletteTests: XCTestCase {
    private static let sourceRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("OpenSuperWhisper")

    func testSourcesHaveNoRetiredPurplePalette() throws {
        let banned = ["violet", "lavender", "midnight", "brandGradient", "iconAccent"]
        let files = try XCTUnwrap(FileManager.default.enumerator(at: Self.sourceRoot, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 50)
        var hits: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() where banned.contains(where: { line.contains($0) }) {
                hits.append("\(file.lastPathComponent):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        XCTAssertEqual(hits, [], "Use ThemePalette tokens instead of the retired violet palette")
    }

    func testAccentColorAssetIsNeutralInBothAppearances() throws {
        let url = Self.sourceRoot.appendingPathComponent("Assets.xcassets/AccentColor.colorset/Contents.json")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let entries = try XCTUnwrap(json["colors"] as? [[String: Any]])
        XCTAssertEqual(entries.count, 2, "Light and dark accents must both be explicit")
        for entry in entries {
            let components = try XCTUnwrap((entry["color"] as? [String: Any])?["components"] as? [String: String])
            func channel(_ key: String) throws -> CGFloat {
                let raw = try XCTUnwrap(components[key])
                return CGFloat(try XCTUnwrap(UInt8(raw.dropFirst(2), radix: 16))) / 255
            }
            let color = NSColor(srgbRed: try channel("red"), green: try channel("green"), blue: try channel("blue"), alpha: 1)
            assertNotPurple(color, "AccentColor")
            XCTAssertLessThan(color.saturationComponent, 0.05, "The accent is a gray, so a tinted control never recolors the app")
        }
    }

    func testTokensAreNeutralsWithReadableContrast() {
        for scheme in [ColorScheme.light, .dark] {
            let card = resolved(ThemePalette.cardBackground(scheme), scheme)
            let window = resolved(ThemePalette.windowBackground(scheme), scheme)
            let content = resolved(ThemePalette.contentBackground(scheme), scheme)
            let chrome = resolved(ThemePalette.chromeBackground(scheme), scheme)
            let ink = resolved(ThemePalette.ink(scheme), scheme)
            let onInk = resolved(ThemePalette.onInk(scheme), scheme)
            let link = resolved(ThemePalette.linkText(scheme), scheme)
            let tint = resolved(ThemePalette.controlTint, scheme)
            let action = resolved(ThemePalette.actionTint, scheme)
            for (name, color) in [("card", card), ("window", window), ("ink", ink), ("onInk", onInk), ("link", link), ("tint", tint), ("action", action)] {
                assertNotPurple(color, "\(name) \(scheme)")
            }
            // Surfaces carry no tint of their own; the brand's ivory and
            // charcoal are the only warmth.
            for (name, surface) in [("card", card), ("window", window), ("content", content), ("chrome", chrome), ("tint", tint)] {
                XCTAssertLessThan(surface.saturationComponent, 0.06, "\(name) \(scheme) is a neutral")
            }
            XCTAssertEqual(chrome, content, "The toolbar and the History are one surface \(scheme)")
            XCTAssertEqual(ink, resolved(scheme == .dark ? BrandPalette.ivory : BrandPalette.charcoal, scheme), "Ink is the brand's own color \(scheme)")
            // Quiet links and the success color are still text.
            XCTAssertGreaterThanOrEqual(contrastOfTranslucent(ThemePalette.quietLink(scheme), on: content, scheme), 4.5,
                                        "quiet link on History \(scheme)")
            XCTAssertLessThan(contrastOfTranslucent(ThemePalette.ink(scheme).opacity(0.3), on: content, scheme), 4.5,
                              "A fainter link would be caught \(scheme)")
            let success = resolved(ThemePalette.success(scheme), scheme)
            for (name, surface) in [("card", card), ("window", window), ("content", content)] {
                XCTAssertGreaterThanOrEqual(contrast(success, surface), 4.5, "success text on \(name) \(scheme)")
                XCTAssertGreaterThanOrEqual(contrast(action, surface), 7, "a plain button's words on \(name) \(scheme)")
            }
            XCTAssertGreaterThanOrEqual(contrast(ink, card), 7, "ink on card \(scheme)")
            XCTAssertGreaterThanOrEqual(contrast(ink, window), 7, "ink on window \(scheme)")
            XCTAssertGreaterThanOrEqual(contrast(onInk, ink), 7, "glyph on record button \(scheme)")
            XCTAssertGreaterThanOrEqual(contrast(link, card), 4.5, "link text on card \(scheme)")
            XCTAssertGreaterThanOrEqual(contrast(.white, tint), 4.5, "white label on tinted control \(scheme)")
            XCTAssertGreaterThanOrEqual(contrast(tint, card), 3, "tinted control against card \(scheme)")
        }
        XCTAssertNotEqual(resolved(ThemePalette.controlTint, .light), resolved(ThemePalette.controlTint, .dark))
        XCTAssertEqual(resolved(ThemePalette.actionTint, .light), resolved(ThemePalette.controlTint, .light),
                       "Light mode's buttons keep the one color they had")
    }

    func testMarkIsTheBundledWhiteWaveOnBlackAppIcon() throws {
        let icon = try XCTUnwrap(WorkFlowMark.image, "AppIcon.icns must ship in the app bundle")
        XCTAssertNotNil(Bundle.main.url(forResource: "AppIcon", withExtension: "icns"))
        let side = 256
        let bitmap = try draw(icon, side: side)
        var black = 0, white = 0, purple = 0
        var mark = WaveMeasure(), tile = WaveMeasure()
        for x in 0..<side {
            for y in 0..<side {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.alphaComponent > 0.5 { tile.add(x, y) }
                guard color.alphaComponent > 0.9 else { continue }
                if color.brightnessComponent < 0.15 { black += 1 }
                if color.brightnessComponent > 0.5 { mark.add(x, y) }
                if color.brightnessComponent > 0.9, color.saturationComponent < 0.15 { white += 1 }
                if isPurple(color) { purple += 1 }
            }
        }
        XCTAssertGreaterThan(black, side * side / 4, "black tile")
        XCTAssertGreaterThan(Double(white), 0.8 * Double(mark.count), "the wave is white")
        XCTAssertEqual(mark.aspect, WaveReference.aspect, accuracy: 0.1, "the wave's width to height, not the retired ribbon W")
        XCTAssertEqual(mark.coverage, WaveReference.coverage, accuracy: 0.01, "the wave's stroke weight for its width")
        XCTAssertEqual(mark.width / tile.width, WaveReference.widthInTile, accuracy: 0.02, "the wave's size on its tile")
        XCTAssertEqual(mark.midX, tile.midX, accuracy: 1, "centered across the tile")
        XCTAssertEqual(mark.midY, tile.midY, accuracy: 1, "centered down the tile")
        XCTAssertEqual(purple, 0)
    }

    /// Asks the icon service Finder draws from for this built app's icon. On
    /// macOS 26 it drew the 16 to 32 px icon shrunk inside a light gray frame
    /// while 64 px and up filled the icon shape.
    func testSmallAppIconFillsItsShapeWithoutAGrayFrame() throws {
        // Apple's icon grid puts the tile at 824 of 1024 px (0.80); the
        // framed icon's tile was 0.50 to 0.58 of the canvas.
        let smallestFilledShare = 0.7
        let icon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        for side in [16, 18, 24, 32] {
            let bitmap = try draw(icon, side: side)
            var tile = WaveMeasure()
            var opaqueLight: [(x: Int, y: Int)] = []
            for x in 0..<side {
                for y in 0..<side {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if color.alphaComponent > 0.8, color.brightnessComponent < 0.25 { tile.add(x, y) }
                    if color.alphaComponent > 0.5, color.brightnessComponent > 0.5 { opaqueLight.append((x, y)) }
                }
            }
            guard tile.count > 0 else {
                XCTFail("\(side) px: no black tile, so not WorkFlow's icon")
                continue
            }
            XCTAssertGreaterThanOrEqual(tile.width / Double(side), smallestFilledShare, "\(side) px: the black tile fills the icon shape")
            let frame = opaqueLight.filter { !tile.contains($0.x, $0.y) }
            XCTAssertEqual(frame.count, 0, "\(side) px: no light gray frame around the tile")
        }
    }

    func testMenuBarTemplateIsTheWaveMark() throws {
        let image = try XCTUnwrap(NSImage(named: "tray_icon"))
        let side = 256
        let bitmap = try draw(image, side: side)
        var mark = WaveMeasure()
        for x in 0..<side {
            for y in 0..<side where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 {
                mark.add(x, y)
            }
        }
        XCTAssertEqual(mark.aspect, WaveReference.aspect, accuracy: 0.1, "the app icon's wave, not the retired ribbon W")
        XCTAssertEqual(mark.coverage, WaveReference.coverage, accuracy: 0.01, "the app icon's stroke weight for its width")
        XCTAssertEqual(mark.midX, Double(side) / 2, accuracy: 4, "Centered for the status item")
        XCTAssertEqual(mark.midY, Double(side) / 2, accuracy: 4, "Centered for the status item")
    }

    private func draw(_ image: NSImage, side: Int) throws -> NSBitmapImageRep {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        return bitmap
    }

    private func assertNotPurple(_ color: NSColor, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(isPurple(color), "\(label) \(color) is purple", file: file, line: line)
    }
}

/// Renders the rebranded surfaces offscreen with synthetic fixtures and
/// isolated defaults. Nothing reads preferences, Keychain, or History.
@MainActor
final class BrandLayoutTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = testSuiteName("BrandLayoutTests")
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testMainWindowUsesTheMarkAndNoPurpleAtCompactAndWideSizes() throws {
        for width in [440.0, 640.0] {
            for scheme in [ColorScheme.light, .dark] {
                let window = try MainWindowHost(recordings: MainWindowFixtures.history(), size: CGSize(width: width, height: 640),
                                                scheme: scheme, appStorage: defaults)
                let bitmap = try window.render()
                attach(bitmap, name: "brand-main-\(Int(width))-\(scheme == .dark ? "dark" : "light")")
                XCTAssertEqual(purplePixels(in: bitmap), 0, "main \(Int(width)) \(scheme)")
                XCTAssertFalse(window.window.isVisible, "Visual verification must stay offscreen")
                window.close()
            }
        }
    }

    private func attach(_ bitmap: NSBitmapImageRep, name: String) {
        guard let data = bitmap.representation(using: .png, properties: [:]) else { return }
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testRecordControlStatesStayDistinctAndOnBrand() throws {
        let states: [DictationStatus] = [.ready, .recording(83), .transcribing, .loadingModel, .noMicrophone, .meeting(754)]
        for scheme in [ColorScheme.light, .dark] {
            let bitmap = try render(AnyView(VStack(alignment: .trailing, spacing: 8) {
                ForEach(Array(states.enumerated()), id: \.offset) { _, status in
                    RecordControlView(status: status, shortcut: "fn", onRecord: {})
                }
            }.padding().background(ThemePalette.windowBackground(scheme))), name: "brand-record-states", width: 300, scheme: scheme)
            XCTAssertEqual(purplePixels(in: bitmap), 0, "record control \(scheme)")
        }
        XCTAssertEqual(DictationStatus.ready.detail(shortcut: "fn"), "Press fn to dictate anywhere")
        XCTAssertEqual(DictationStatus.ready.detail(shortcut: ""), "Click the microphone to start")
    }

    /// Words on History's chips and on the inspector's change marks keep
    /// 4.5:1 on what they are drawn over, a selected row included.
    func testChipsAndChangeMarksKeepTheirWordsReadable() {
        for scheme in [ColorScheme.light, .dark] {
            let content = resolved(ThemePalette.contentBackground(scheme), scheme)
            let selected = layered(ThemePalette.rowSelection(scheme), over: content, scheme)
            let hovered = layered(ThemePalette.panelSurface(scheme), over: content, scheme)
            for (name, row) in [("plain", content), ("selected", selected), ("hovered", hovered)] {
                let chip = layered(ThemePalette.chipFill(scheme), over: row, scheme)
                XCTAssertGreaterThanOrEqual(contrast(layered(ThemePalette.chipText(scheme), over: chip, scheme), chip), 4.5,
                                            "Filter chip words on a \(name) row, \(scheme)")
                let warning = layered(ThemePalette.warningChipFill(scheme), over: row, scheme)
                XCTAssertGreaterThanOrEqual(contrast(layered(ThemePalette.warningChipText(scheme), over: warning, scheme), warning), 4.5,
                                            "Warning chip words on a \(name) row, \(scheme)")
            }
            let mark = layered(ThemePalette.changeMark(scheme), over: content, scheme)
            XCTAssertGreaterThanOrEqual(contrast(resolved(ThemePalette.ink(scheme), scheme), mark), 4.5,
                                        "A changed word keeps its own color readable, \(scheme)")
            XCTAssertGreaterThan(contrast(mark, content), 1.08, "The mark can be seen against the inspector, \(scheme)")
            XCTAssertLessThanOrEqual(resolved(ThemePalette.changeMark(scheme), scheme).saturationComponent, 0.05,
                                     "The mark is neutral, never an error or match color, \(scheme)")
        }
    }

    func testOnboardingAndSettingsSurfaces() throws {
        CustomCleanupFilterStore.save([CustomCleanupFilterStore.examples[0]], to: defaults)
        CustomCleanupFilterStore.select(.custom(CustomCleanupFilterStore.examples[0].id), in: defaults)
        for scheme in [ColorScheme.light, .dark] {
            let bitmaps = [
                try render(AnyView(OnboardingWelcomeHeader().padding(20).frame(maxWidth: .infinity, alignment: .leading)
                    .background(ThemePalette.windowBackground(scheme))), name: "brand-onboarding-header", width: 440, scheme: scheme),
                try render(AnyView(HistoryEmptyState(isSearching: false).background(ThemePalette.windowBackground(scheme))),
                           name: "brand-empty-history", width: 440, scheme: scheme),
                try render(AnyView(FiltersOverviewPage(writingFilter: WritingFilterPreferences(), onOpen: { _ in }).frame(height: 900)
                    .padding().background(Color(.windowBackgroundColor))), name: "brand-settings-filters", width: 560, scheme: scheme),
                try render(AnyView(VStack(alignment: .leading, spacing: 12) {
                    Toggle("Hold to record", isOn: .constant(true)).toggleStyle(SwitchToggleStyle(tint: ThemePalette.controlTint))
                    Button("Done") {}.buttonStyle(.borderedProminent)
                    PermissionNotices(
                        permissions: PermissionsManager(microphone: false, accessibility: false, inputMonitoring: true),
                        inputMonitoringShortcut: nil
                    )
                }.padding().background(Color(.windowBackgroundColor))), name: "brand-settings-controls", width: 440, scheme: scheme),
            ]
            for bitmap in bitmaps {
                XCTAssertEqual(purplePixels(in: bitmap), 0, "\(scheme)")
            }
        }
    }

    /// Regression: in dark mode a working button without a fill had its words
    /// in the gray meant for fills, 3.3:1 to 3.7:1, and looked switched off.
    func testWorkingButtonsDoNotLookSwitchedOff() throws {
        let history = MainWindowFixtures.readmeHistory()
        let saved = Self.setupKeys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        defer { for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) } }
        for scheme in [ColorScheme.light, .dark] {
            let main = try MainWindowHost(recordings: history.recordings, sources: history.sources, size: MainWindowPanes.opening,
                                          scheme: scheme, appStorage: defaults, inFront: true)
            defer { main.close() }
            let copy = try look(of: "inspector.copy", in: main)
            XCTAssertLessThanOrEqual(distance(copy.behind, resolved(ThemePalette.controlTint, scheme)), 2, "A filled button keeps its fill, \(scheme)")
            var working = ["Copy Heard": try look(of: "Copy Heard", in: main), "Trash": try look(of: "Delete Recording", in: main)]
            XCTAssertEqual(action("Everyday", in: main) { $0.press() }, true)
            main.settle()
            working["A filter's menu"] = try look(of: "More for Everyday", in: main)

            let cards = OffscreenHost(VStack {
                OnboardingUnifiedModelItemView(model: .constant(OnboardingUnifiedModels.availableModels[0]), viewModel: OnboardingViewModel())
                PasteStyleCard(filter: CustomCleanupFilter(name: "Class answers", baseMode: .everyday, instructions: "Answer in full sentences.",
                                                           pasteStyle: PasteStyleCard.starter), defaults: defaults)
            }
            .workFlowControlColors()
            .background(ThemePalette.windowBackground(scheme))
            .environment(\.appearsActive, true)
            .environment(\.colorScheme, scheme), size: CGSize(width: 640, height: 480))
            cards.window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            working["Setup's Download"] = try look(of: "Download", in: cards)
            working["Paste style's Clear"] = try look(of: "Leave the color to the app", in: cards)
            for (name, button) in working {
                XCTAssertTrue(button.isEnabled, name)
                XCTAssertGreaterThanOrEqual(contrast(button.words, button.behind), 7, "\(name) \(scheme)")
            }

            let unheard = try MainWindowHost(recordings: [MainWindowFixtures.history()[2]], size: MainWindowPanes.opening,
                                             scheme: scheme, appStorage: defaults, inFront: true)
            defer { unheard.close() }
            let off = try look(of: "Copy Heard", in: unheard)
            let trash = try look(of: "Delete Recording", in: unheard)
            XCTAssertFalse(off.isEnabled)
            XCTAssertLessThan(contrast(off.words, off.behind), contrast(trash.words, trash.behind) / 2,
                              "A disabled button looks weaker than the working one beside it, \(scheme)")
        }
    }

    /// What a first start writes to the preferences when setup's model is made.
    private static let setupKeys = ["whisperLanguage", "modifierOnlyHotkey"]

    private func action<T>(_ name: String, in host: some HostedControls, _ body: (HostedAction) -> T) -> T? {
        AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: host.host) {
                HostedAction.read("accessibilityIdentifier", of: $0) as? String == name || HostedAction.spokenText(of: $0) == name
            }.map(body)
        }
    }

    /// A button as it is drawn: the most common color is what its words sit
    /// on, and the words are the color furthest from it that covers more than
    /// a stray edge. At 1x a thin symbol is all edge, so it is drawn at 2x on
    /// every screen.
    private func look(of name: String, in host: some HostedControls) throws -> (words: NSColor, behind: NSColor, isEnabled: Bool) {
        let window = try XCTUnwrap(host.host.window)
        let button = try XCTUnwrap(action(name, in: host) { button in
            (isEnabled: button.isEnabled, frame: (button.node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue ?? .zero)
        }, "No button \(name)")
        let frame = host.host.convert(window.convertFromScreen(button.frame), from: nil).insetBy(dx: 2, dy: 2)
        XCTAssertTrue(host.host.bounds.contains(frame) && frame.width > 6, "\(name) is not whole in the window: \(frame)")
        let scale: CGFloat = 2
        let size = host.host.bounds.size
        let drawn = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        drawn.size = size
        host.host.cacheDisplay(in: host.host.bounds, to: drawn)
        let bitmap = try XCTUnwrap(drawn.converting(to: .sRGB, renderingIntent: .default))
        var counts: [NSColor: Int] = [:]
        for y in Int(frame.minY * scale)..<Int(frame.maxY * scale) {
            for x in Int(frame.minX * scale)..<Int(frame.maxX * scale) {
                // `colorAt` labels the bitmap's sRGB numbers Generic RGB, which
                // `contrast` would convert once more.
                guard let read = bitmap.colorAt(x: x, y: y) else { continue }
                counts[NSColor(srgbRed: read.redComponent, green: read.greenComponent, blue: read.blueComponent, alpha: 1), default: 0] += 1
            }
        }
        let behind = try XCTUnwrap(counts.max { $0.value < $1.value }?.key)
        var seen = 0
        let words = counts.sorted { contrast($0.key, behind) > contrast($1.key, behind) }.first { seen += $0.value; return seen >= 6 }
        return (try XCTUnwrap(words?.key), behind, button.isEnabled)
    }

    /// The largest difference in any channel, in steps of 255.
    private func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
        max(abs(a.redComponent - b.redComponent), abs(a.greenComponent - b.greenComponent), abs(a.blueComponent - b.blueComponent)) * 255
    }

    func testIndicatorMessagesFitTheCardAndStayOnBrand() throws {
        let viewModel = IndicatorViewModel(
            latestDictationGate: LatestDictationGate(),
            transcriptionService: TranscriptionService(engine: ControlledTranscriptionEngine { _ in })
        )
        defer { viewModel.cleanup() }
        let states: [RecordingState] = [
            .connecting, .recording, .decoding, .busy, .noMicrophone, .passwordField,
            .recordingFailed, .recordingCutShort, .transcriptionFailed, .pasteFailed, .clipboardFailed, .notSaved
        ]
        for scheme in [ColorScheme.light, .dark] {
            for state in states {
                viewModel.state = state
                let bitmap = try render(AnyView(IndicatorWindow(viewModel: viewModel)),
                                        name: "brand-indicator-\(state)", width: IndicatorWindow.windowSize.width, scheme: scheme)
                XCTAssertEqual(purplePixels(in: bitmap), 0, "\(state) \(scheme)")
            }
        }
    }

    @discardableResult
    private func render(_ view: AnyView, name: String, width: CGFloat, scheme: ColorScheme) throws -> NSBitmapImageRep {
        let content = view
            .frame(width: width)
            .workFlowControlColors()
            .environment(\.colorScheme, scheme)
            .defaultAppStorage(defaults)
        let host = NSHostingView(rootView: content)
        let size = host.fittingSize
        XCTAssertGreaterThan(size.height, 20)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: size.height),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: width, height: size.height)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = "\(name)-\(scheme == .dark ? "dark" : "light")"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertFalse(window.isVisible, "Visual verification must stay offscreen")
        return bitmap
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

/// The contrast of a see-through token as it is drawn on `surface`: its own
/// resolved color at its own resolved alpha.
@MainActor
private func contrastOfTranslucent(_ token: Color, on surface: NSColor, _ scheme: ColorScheme) -> CGFloat {
    let color = resolved(token, scheme)
    return contrast(blend(color, over: surface, alpha: color.alphaComponent), surface)
}

/// A token, at its own alpha, drawn over an opaque surface.
@MainActor
private func layered(_ token: Color, over surface: NSColor, _ scheme: ColorScheme) -> NSColor {
    let color = resolved(token, scheme)
    return blend(color, over: surface, alpha: color.alphaComponent)
}

/// One color at `alpha` over another, as the eye sees it.
private func blend(_ top: NSColor, over bottom: NSColor, alpha: CGFloat) -> NSColor {
    NSColor(
        srgbRed: top.redComponent * alpha + bottom.redComponent * (1 - alpha),
        green: top.greenComponent * alpha + bottom.greenComponent * (1 - alpha),
        blue: top.blueComponent * alpha + bottom.blueComponent * (1 - alpha),
        alpha: 1
    )
}

/// Violet through lavender: the retired palette spans hues 235-257 degrees.
private func isPurple(_ color: NSColor) -> Bool {
    guard let srgb = color.usingColorSpace(.sRGB) else { return false }
    let hue = srgb.hueComponent * 360
    return (225...335).contains(hue) && srgb.saturationComponent > 0.3 && srgb.brightnessComponent > 0.25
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

/// Counts opaque purple pixels after converting the render to 8-bit sRGB.
private func purplePixels(in bitmap: NSBitmapImageRep) -> Int {
    guard let srgb = bitmap.converting(to: .sRGB, renderingIntent: .default),
          srgb.bitsPerSample == 8, srgb.samplesPerPixel == 4, !srgb.isPlanar,
          let data = srgb.bitmapData else { return Int.max }
    var count = 0
    for y in 0..<srgb.pixelsHigh {
        for x in 0..<srgb.pixelsWide {
            let p = data + y * srgb.bytesPerRow + x * 4
            guard p[3] > 127 else { continue }
            let color = NSColor(srgbRed: CGFloat(p[0]) / 255, green: CGFloat(p[1]) / 255, blue: CGFloat(p[2]) / 255, alpha: 1)
            if isPurple(color) { count += 1 }
        }
    }
    return count
}

/// The wave W as measured in the reference artwork for the app icon: on the
/// full-bleed picture the mark is 814 by 275 px, drawn with a 44 px stroke
/// that fills 57,817 pixels; on the rounded-square picture it is 685 px wide
/// on a 962 px tile.
private enum WaveReference {
    static let aspect = 814.0 / 275.0
    static let coverage = 57_817.0 / (814.0 * 814.0)
    static let widthInTile = 685.0 / 962.0
}

/// The bounding box and pixel count of one shape in a render.
private struct WaveMeasure {
    private(set) var count = 0
    private var minX = Int.max, maxX = Int.min, minY = Int.max, maxY = Int.min

    mutating func add(_ x: Int, _ y: Int) {
        count += 1
        minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
    }

    /// Whether a pixel lies inside the bounding box.
    func contains(_ x: Int, _ y: Int) -> Bool {
        x >= minX && x <= maxX && y >= minY && y <= maxY
    }

    var width: Double { Double(maxX - minX + 1) }
    var height: Double { Double(maxY - minY + 1) }
    var aspect: Double { width / height }
    /// Filled pixels per square of the width, which tracks stroke weight.
    var coverage: Double { Double(count) / (width * width) }
    var midX: Double { Double(minX + maxX + 1) / 2 }
    var midY: Double { Double(minY + maxY + 1) / 2 }
}
