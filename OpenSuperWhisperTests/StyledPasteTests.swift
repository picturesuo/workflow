import AppKit
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// Styled paste: a saved filter can paste its dictations in a chosen font,
/// size, color, bold and italic, such as Georgia 12 pt bold dark red for class
/// answers, into Google Docs and Slides (Chrome, Safari), Word, PowerPoint and
/// Pages, while every other app keeps getting plain text.
final class StyledPasteTests: XCTestCase {

    /// The captain's class-answer style.
    private let classAnswers = PasteStyle(fontFamily: "Georgia", pointSize: 12, colorHex: "#8B0000", bold: true, italic: false)
    private let answer = "The derivative of x² is 2x, so the slope at x = 3 is 6 — café prices aside."

    // MARK: Which apps get styled text

    func testStyledFilterIntoEachListedAppPutsHTMLAndRTFBesideThePlainText() {
        for bundleID in ["com.google.Chrome", "com.apple.Safari", "com.microsoft.Word", "com.microsoft.Powerpoint", "com.apple.iWork.Pages"] {
            let payload = ClipboardPayload.make(answer, style: classAnswers, targetBundleID: bundleID)
            XCTAssertEqual(payload.plain, answer, bundleID)
            XCTAssertNotNil(payload.html, bundleID)
            XCTAssertNotNil(payload.rtf, bundleID)
        }
    }

    func testOtherAppsAndUnstyledFiltersGetPlainTextOnly() {
        XCTAssertEqual(ClipboardPayload.make(answer, style: classAnswers, targetBundleID: "com.apple.TextEdit"), .plain(answer))
        XCTAssertEqual(ClipboardPayload.make(answer, style: classAnswers, targetBundleID: nil), .plain(answer))
        XCTAssertEqual(ClipboardPayload.make(answer, style: nil, targetBundleID: "com.google.Chrome"), .plain(answer))
    }

    // MARK: What the styled types say

    func testHTMLCarriesTheStyleInlineWithACharsetTag() {
        let html = PasteStyleRenderer.html("a < b & \"c\"\nnext line", style: classAnswers)
        XCTAssertEqual(
            html,
            "<meta charset=\"utf-8\"><span style=\"font-family:'Georgia';font-size:12pt;color:#8B0000;font-weight:bold;font-style:normal;white-space:pre-wrap\">a &lt; b &amp; &quot;c&quot;<br>next line</span>"
        )
    }

    func testRTFReadsBackAsTheSameTextInGeorgia12BoldDarkRed() throws {
        let rtf = try XCTUnwrap(ClipboardPayload.make(answer, style: classAnswers, targetBundleID: "com.microsoft.Word").rtf)
        let read = try NSAttributedString(data: rtf, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        XCTAssertEqual(read.string, answer)
        let font = try XCTUnwrap(read.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(font.familyName, "Georgia")
        XCTAssertEqual(font.pointSize, 12)
        XCTAssertTrue(NSFontManager.shared.traits(of: font).contains(.boldFontMask))
        let color = try XCTUnwrap((read.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)?.usingColorSpace(.sRGB))
        XCTAssertEqual(Int((color.redComponent * 255).rounded()), 139)
        XCTAssertEqual(Int((color.greenComponent * 255).rounded()), 0)
        XCTAssertEqual(Int((color.blueComponent * 255).rounded()), 0)
    }

    func testDarkRedBoldWithoutFontOrSizeLeavesThemToTheApp() {
        let starter = PasteStyleCard.starter
        let html = PasteStyleRenderer.html("x", style: starter)
        XCTAssertFalse(html.contains("font-family"))
        XCTAssertFalse(html.contains("font-size"))
        XCTAssertTrue(html.contains("color:#8B0000;font-weight:bold"))
        let rtf = String(decoding: PasteStyleRenderer.rtf("x", style: starter), as: UTF8.self)
        XCTAssertEqual(rtf, "{\\rtf1\\ansi\\ansicpg1252\\uc0{\\colortbl;\\red139\\green0\\blue0;}{\\*\\expandedcolortbl;\\cssrgb\\c54510\\c0\\c0;}\\pard\\plain\\b\\cf1 x}")
    }

    func testRTFKeepsAFontNameThisMacDoesNotHave() throws {
        var style = classAnswers
        style.fontFamily = "Lora"
        let rtf = String(decoding: PasteStyleRenderer.rtf("x", style: style), as: UTF8.self)
        XCTAssertTrue(rtf.contains("{\\fonttbl\\f0\\fnil Lora;}"), rtf)
    }

    func testStoredStyleCannotInjectMarkupOrRTF() {
        let hostile = PasteStyle(fontFamily: "Georgia'\"><script>", pointSize: 400, colorHex: "red", bold: false, italic: false)
        XCTAssertNil(hostile.validated?.fontFamily)
        XCTAssertEqual(hostile.validated?.pointSize, 96)
        XCTAssertNil(hostile.validated?.colorHex)
    }

    // MARK: The clipboard during a paste

    private var pasteboard: NSPasteboard!

    override func setUp() {
        super.setUp()
        pasteboard = NSPasteboard(name: NSPasteboard.Name("workflow-styled-paste-\(UUID().uuidString)"))
    }

    override func tearDown() {
        pasteboard.releaseGlobally()
        pasteboard = nil
        super.tearDown()
    }

    func testStyledPasteWritesEveryTypeThenRestoresEveryTypeOfTheEarlierClipboard() throws {
        // A formatted answer copied in a word processor: plain, RTF, HTML and
        // an app's own private type.
        let privateType = NSPasteboard.PasteboardType("com.microsoft.Word.private")
        let earlierRTF = PasteStyleRenderer.rtf("earlier", style: PasteStyle(fontFamily: "Arial", bold: false))
        pasteboard.declareTypes([.rtf, .html, privateType, .string], owner: nil)
        pasteboard.setString("earlier", forType: .string)
        pasteboard.setData(earlierRTF, forType: .rtf)
        pasteboard.setString("<b>earlier</b>", forType: .html)
        pasteboard.setData(Data([0, 1, 2, 3]), forType: privateType)

        let payload = ClipboardPayload.make(answer, style: classAnswers, targetBundleID: "com.google.Chrome")
        var seenAtPaste: [NSPasteboard.PasteboardType] = []
        XCTAssertTrue(ClipboardUtil.insertText(payload, pasteboard: pasteboard, restoreDelay: 0.2) { _ in
            seenAtPaste = self.pasteboard.types ?? []
            return true
        })
        // macOS lists legacy aliases (NSStringPboardType and the like)
        // beside each declared type, so only the declared ones and their
        // order are compared.
        XCTAssertEqual(seenAtPaste.filter { [.rtf, .html, .string].contains($0) }, [.rtf, .html, .string])
        // Word reads its own private type first, so one left over from the
        // earlier copy would paste the earlier text instead of the dictation.
        XCTAssertFalse(seenAtPaste.contains(privateType))
        XCTAssertEqual(pasteboard.string(forType: .string), answer)
        XCTAssertEqual(pasteboard.string(forType: .html), payload.html)
        XCTAssertEqual(pasteboard.data(forType: .rtf), payload.rtf)

        let restored = expectation(description: "restore delay elapsed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { restored.fulfill() }
        wait(for: [restored], timeout: 2)

        XCTAssertTrue(Set(pasteboard.types ?? []).isSuperset(of: [.rtf, .html, privateType, .string]))
        XCTAssertEqual(pasteboard.string(forType: .string), "earlier")
        XCTAssertEqual(pasteboard.data(forType: .rtf), earlierRTF)
        XCTAssertEqual(pasteboard.string(forType: .html), "<b>earlier</b>")
        XCTAssertEqual(pasteboard.data(forType: privateType), Data([0, 1, 2, 3]))
    }

    /// Intent: the user's ask that a paste's font, size and color are accurate.
    /// An app reads the styled types from its own process, one at a time.
    func testAnotherProcessReadsTheStyledPasteAsWritten() throws {
        let payload = ClipboardPayload.make(answer, style: classAnswers, targetBundleID: "com.google.Chrome")
        XCTAssertTrue(ClipboardUtil.insertText(payload, pasteboard: pasteboard, restoreDelay: 5) { _ in true })

        let reader = Process()
        reader.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        reader.arguments = ["-l", "JavaScript", "-e", """
            ObjC.import('AppKit')
            function run([name]) {
                const pasteboard = $.NSPasteboard.pasteboardWithName(name)
                return ['public.rtf', 'public.html', 'public.utf8-plain-text']
                    .map(type => pasteboard.dataForType(type).base64EncodedStringWithOptions(0).js).join(' ')
            }
            """, pasteboard.name.rawValue]
        let output = Pipe()
        reader.standardOutput = output
        try reader.run()
        // The words are handed over on this thread, so it keeps running.
        while reader.isRunning { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02)) }

        let read = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(whereSeparator: \.isWhitespace).map { Data(base64Encoded: String($0)) }
        XCTAssertEqual(read, [payload.rtf, payload.html.map { Data($0.utf8) }, Data(answer.utf8)])
    }

    // MARK: Use Copied Style

    func testCopiedStyleFromWordProcessorRTF() throws {
        // AppKit's own RTF writer, the one Pages and TextEdit put on the clipboard.
        let font = NSFontManager.shared.convert(try XCTUnwrap(NSFont(name: "Georgia", size: 12)), toHaveTrait: .boldFontMask)
        let copied = NSAttributedString(string: "  Answer: 42", attributes: [
            .font: font,
            .foregroundColor: NSColor(srgbRed: 139 / 255, green: 0, blue: 0, alpha: 1)
        ])
        let rtf = try copied.data(from: NSRange(location: 0, length: copied.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        pasteboard.declareTypes([.rtf, .string], owner: nil)
        pasteboard.setData(rtf, forType: .rtf)
        pasteboard.setString(copied.string, forType: .string)

        XCTAssertEqual(CopiedStyleReader.style(from: pasteboard), classAnswers)
    }

    func testCopiedStyleFromWordKeepsAnOfficeOnlyFontName() throws {
        // Copied in Microsoft Word for Mac: "Answer: the slope is 6." in
        // Aptos 12 pt bold, color 139, 0, 0. Aptos ships inside Office, so
        // AppKit alone would read it as Helvetica.
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/StyledPaste/word-aptos-12-bold-dark-red.rtf")
        pasteboard.declareTypes([.rtf, .string], owner: nil)
        pasteboard.setData(try Data(contentsOf: url), forType: .rtf)
        pasteboard.setString("Answer: the slope is 6.", forType: .string)

        XCTAssertEqual(
            CopiedStyleReader.style(from: pasteboard),
            PasteStyle(fontFamily: "Aptos", pointSize: 12, colorHex: "#8B0000", bold: true, italic: false)
        )
    }

    func testTypedSizesInPoints() {
        XCTAssertEqual(PasteStyleCard.points("12"), 12)
        XCTAssertEqual(PasteStyleCard.points("12pt"), 12)
        XCTAssertEqual(PasteStyleCard.points("10,5 pt"), 10.5)
        XCTAssertNil(PasteStyleCard.points("large"))
    }

    func testCopiedStyleFromGoogleDocsHTML() {
        // The shape Google Docs puts on the clipboard: a charset tag, an outer
        // <b> that turns bold off, and spans carrying every property inline.
        let html = """
        <meta charset="utf-8"><b style="font-weight:normal;" id="docs-internal-guid-1a2b3c4d-7fff-1234-5678-9abcdef01234"><span style="font-size:12pt;font-family:Georgia,serif;color:#8b0000;background-color:transparent;font-weight:700;font-style:normal;font-variant:normal;text-decoration:none;vertical-align:baseline;white-space:pre;white-space:pre-wrap;">Answer: 42</span></b>
        """
        pasteboard.declareTypes([.html, .string], owner: nil)
        pasteboard.setString(html, forType: .html)
        pasteboard.setString("Answer: 42", forType: .string)

        XCTAssertEqual(CopiedStyleReader.style(from: pasteboard), classAnswers)
    }

    func testCopiedStyleReadsPixelsAndRGBFromBrowserHTML() {
        let html = "<html><head><style>p{color:blue}</style></head><body><p><span style=\"font-family: 'Times New Roman'; font-size: 16px; color: rgb(139, 0, 0); font-style: italic\">Answer</span></p></body></html>"
        XCTAssertEqual(
            CopiedStyleReader.style(html: html),
            PasteStyle(fontFamily: "Times New Roman", pointSize: 12, colorHex: "#8B0000", bold: false, italic: true)
        )
    }

    func testPlainClipboardHasNoStyleToCopy() {
        pasteboard.declareTypes([.string], owner: nil)
        pasteboard.setString("just words", forType: .string)
        XCTAssertNil(CopiedStyleReader.style(from: pasteboard))
    }

    // MARK: Saved on the filter

    func testStyleSurvivesSavingAndReachesTheDictationSnapshot() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: testSuiteName("workflow-styled-paste")))
        let filter = CustomCleanupFilter(name: "Class answers", baseMode: .everyday, instructions: "Answer in full sentences.", pasteStyle: classAnswers)
        try CustomCleanupFilterStore.upsert(filter, in: defaults)
        CustomCleanupFilterStore.select(.custom(filter.id), in: defaults)

        XCTAssertEqual(CustomCleanupFilterStore.load(from: defaults).first?.pasteStyle, classAnswers)
        XCTAssertEqual(CustomCleanupFilterStore.currentSnapshot(in: defaults).pasteStyle, classAnswers)
        XCTAssertNil(CleanupFilterSnapshot.builtIn(.everyday).pasteStyle)
    }

    func testFiltersSavedBeforePasteStylesDecodeWithout() throws {
        let saved = #"[{"id":"3F2504E0-4F89-11D3-9A0C-0305E82C3301","name":"Notes","baseMode":"everyday","instructions":"Short lines.","writesDigits":false,"triggers":[]}]"#
        XCTAssertNil(CustomCleanupFilterStore.filters(from: Data(saved.utf8)).first?.pasteStyle)
        XCTAssertEqual(CustomCleanupFilterStore.filters(from: Data(saved.utf8)).count, 1)
    }

    @MainActor
    func testSwitchingTheStyleOffAndOnSavesItOnTheFilter() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: testSuiteName("workflow-styled-paste")))
        let filter = CustomCleanupFilter(name: "Class answers", baseMode: .everyday, instructions: "Answer in full sentences.", pasteStyle: classAnswers)
        try CustomCleanupFilterStore.upsert(filter, in: defaults)
        try PasteStyleCard.save(nil, to: filter, in: defaults)
        XCTAssertNil(CustomCleanupFilterStore.load(from: defaults).first?.pasteStyle)
        try PasteStyleCard.save(classAnswers, to: filter, in: defaults)
        XCTAssertEqual(CustomCleanupFilterStore.load(from: defaults).first?.pasteStyle, classAnswers)
    }

    // MARK: Typing in the card

    /// After each save the Font and Size boxes show the style just saved, so
    /// a later click keeps the typed font and size.
    @MainActor
    func testTypedFontAndSizeSurviveTwoBoldClicks() throws {
        let card = try CardFixture(style: PasteStyleCard.starter)
        defer { card.close() }

        try card.type("Georgia", into: .font)
        try card.type("12pt", into: .size)
        try card.click("Bold")
        XCTAssertEqual(card.savedStyle, PasteStyle(fontFamily: "Georgia", pointSize: 12, colorHex: "#8B0000", bold: false, italic: false),
                       "Bold off keeps the typed font and size")
        XCTAssertEqual(try card.boxes(), ["Georgia", "12"], "The boxes show the style just saved")

        try card.click("Bold")
        XCTAssertEqual(card.savedStyle, classAnswers, "Bold on again still has the font and the size")
        XCTAssertEqual(try card.boxes(), ["Georgia", "12"])
    }

    /// Picking another sidebar page takes no focus from a box, so leaving the
    /// page saves a font typed without Return.
    @MainActor
    func testAFontTypedWithoutReturnIsSavedOnLeavingThePage() throws {
        let card = try CardFixture(style: classAnswers)
        defer { card.close() }

        try card.type("Garamond", into: .font)
        card.leavePage()
        XCTAssertEqual(card.savedStyle, PasteStyle(fontFamily: "Garamond", pointSize: 12, colorHex: "#8B0000", bold: true, italic: false))

        card.comeBack()
        XCTAssertEqual(try card.boxes(), ["Garamond", "12"], "Coming back shows what was saved")
    }
}

/// The paste style card in an offscreen window on a filter saved in scratch
/// preferences, driven the way a person drives it.
@MainActor
private final class CardFixture {
    private let suite = testSuiteName("workflow-styled-paste")
    private let defaults: UserDefaults
    private let page = ShownPage()
    private let host: OffscreenHost<AnyView>

    init(style: PasteStyle) throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let filter = CustomCleanupFilter(name: "Class answers", baseMode: .everyday, instructions: "Answer in full sentences.", pasteStyle: style)
        try CustomCleanupFilterStore.upsert(filter, in: defaults)
        host = OffscreenHost(
            AnyView(CardOnItsSavedFilter(page: page, id: filter.id, defaults: defaults).defaultAppStorage(defaults)),
            size: CGSize(width: 700, height: 420)
        )
        settle()
    }

    func close() {
        host.window.close()
        defaults.removePersistentDomain(forName: suite)
    }

    var savedStyle: PasteStyle? { CustomCleanupFilterStore.load(from: defaults).first?.pasteStyle }

    enum Box: Int { case font, size }

    /// What the Font and Size boxes show, in that order.
    func boxes() throws -> [String] {
        try [Box.font, .size].map { try field($0).stringValue }
    }

    /// Types into a box through its editor, as the keyboard does, without Return.
    func type(_ text: String, into box: Box) throws {
        let field = try field(box)
        XCTAssertTrue(host.window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView, "The \(box) box takes typing")
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        settle()
    }

    /// Presses the checkbox VoiceOver names `label`.
    func click(_ label: String) throws {
        let pressed = AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: host.host) {
                HostedAction.read("accessibilityRole", of: $0) as? String == NSAccessibility.Role.checkBox.rawValue
                    && HostedAction.spokenText(of: $0) == label
            }?.press()
        }
        XCTAssertEqual(pressed, true, "The \(label) checkbox takes a press")
        settle()
    }

    /// Takes the card off screen, as picking another sidebar page does.
    func leavePage() {
        page.showsFilter = false
        settle()
    }

    func comeBack() {
        page.showsFilter = true
        settle()
    }

    /// The card's two boxes are its only editable fields, Font above Size.
    private func field(_ box: Box) throws -> NSTextField {
        let fields = host.allViews().compactMap { $0 as? NSTextField }.filter(\.isEditable)
            .sorted { host.frameInHost($0).minY < host.frameInHost($1).minY }
        XCTAssertEqual(fields.count, 2, "The card shows a Font box and a Size box")
        return try XCTUnwrap(fields.indices.contains(box.rawValue) ? fields[box.rawValue] : nil, "The \(box) box")
    }

    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        host.host.layoutSubtreeIfNeeded()
    }
}

private final class ShownPage: ObservableObject {
    @Published var showsFilter = true
}

/// The card on its saved filter, which it gets the way the filter's page
/// gets it: from the saved filters, read again whenever they change.
private struct CardOnItsSavedFilter: View {
    @ObservedObject var page: ShownPage
    let writingFilter = WritingFilterPreferences()
    let id: CustomCleanupFilter.ID
    let defaults: UserDefaults

    var body: some View {
        if page.showsFilter, let filter = writingFilter.filters.first(where: { $0.id == id }) {
            PasteStyleCard(filter: filter, defaults: defaults)
        }
    }
}
