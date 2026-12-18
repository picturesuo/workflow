import AppKit
import Foundation

/// How a saved filter's dictations look when pasted into an app that keeps
/// formatting, such as Georgia 12 pt bold dark red for class answers. Font,
/// size and color are optional: one left unset is left to the app pasted
/// into. Bold and italic off paste regular, upright text.
struct PasteStyle: Codable, Equatable, Hashable, Sendable {
    var fontFamily: String?
    var pointSize: Double?
    /// `#RRGGBB`, uppercase.
    var colorHex: String?
    var bold = false
    var italic = false

    static let pointSizeRange: ClosedRange<Double> = 6...96
    static let maximumFontNameLength = 64

    /// The style with invalid parts dropped, or nil when nothing is left, so a
    /// stored style can never put markup or RTF control words on the clipboard.
    var validated: PasteStyle? {
        var style = PasteStyle(bold: bold, italic: italic)
        if let family = fontFamily?.trimmingCharacters(in: .whitespacesAndNewlines),
           !family.isEmpty, family.count <= Self.maximumFontNameLength,
           family.unicodeScalars.allSatisfy(Self.isAllowedInFontName) {
            style.fontFamily = family
        }
        if let pointSize, pointSize.isFinite {
            // Half points are the finest step RTF can say (\fs is in half points).
            let rounded = (min(max(pointSize, Self.pointSizeRange.lowerBound), Self.pointSizeRange.upperBound) * 2).rounded() / 2
            style.pointSize = rounded
        }
        style.colorHex = colorHex.flatMap(Self.normalizedHex)
        return style.isEmpty ? nil : style
    }

    var isEmpty: Bool {
        fontFamily == nil && pointSize == nil && colorHex == nil && !bold && !italic
    }

    /// Quotes, semicolons, angle brackets, braces and backslashes would end the
    /// CSS value or the RTF font table early.
    private static func isAllowedInFontName(_ scalar: Unicode.Scalar) -> Bool {
        !CharacterSet.controlCharacters.contains(scalar) && !"\"'<>;{}\\".unicodeScalars.contains(scalar)
    }

    static func normalizedHex(_ value: String) -> String? {
        var hex = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.hasPrefix("#") { hex.removeFirst() }
        if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
        guard hex.count == 6, hex.allSatisfy(\.isHexDigit) else { return nil }
        return "#" + hex.uppercased()
    }

    /// Red, green and blue from 0 to 255.
    var rgb: (red: Int, green: Int, blue: Int)? {
        guard let hex = colorHex.flatMap(Self.normalizedHex),
              let value = Int(hex.dropFirst(), radix: 16) else { return nil }
        return ((value >> 16) & 0xFF, (value >> 8) & 0xFF, value & 0xFF)
    }

    /// One line for lists and the filter page, such as "Georgia, 12 pt, bold, #8B0000".
    var summary: String {
        var parts: [String] = []
        if let fontFamily { parts.append(fontFamily) }
        if let pointSize { parts.append("\(Self.format(pointSize)) pt") }
        if bold { parts.append("bold") }
        if italic { parts.append("italic") }
        if let colorHex { parts.append(colorHex) }
        return parts.joined(separator: ", ")
    }

    static func format(_ size: Double) -> String {
        size == size.rounded() ? String(Int(size)) : String(size)
    }
}

/// The apps that receive a styled paste. Each reads HTML or RTF from the
/// clipboard; Chrome and Safari cover Google Docs and Slides. Two keep less
/// than the whole style, by their own paste rules: PowerPoint keeps bold but
/// uses the slide's font, size and color, and Pages gives a paste into a line
/// that already has text that text's style. Both stay listed, because plain
/// text would lose the bold in PowerPoint and the whole style on an empty
/// line in Pages. Every other app gets plain text, because many show HTML or
/// RTF they cannot use as stray formatting or ignore the plain text entirely.
enum StyledPasteTargets {
    static let bundleIDs: Set<String> = [
        "com.google.Chrome",
        "com.apple.Safari",
        "com.microsoft.Word",
        "com.microsoft.Powerpoint",
        "com.apple.iWork.Pages"
    ]

    static func accepts(_ bundleID: String?) -> Bool {
        bundleID.map(bundleIDs.contains) ?? false
    }
}

/// What a dictation puts on the clipboard: always the plain text, and HTML
/// and RTF in the filter's style only for a styled-paste app.
struct ClipboardPayload: Equatable {
    let plain: String
    let html: String?
    let rtf: Data?

    static func plain(_ text: String) -> ClipboardPayload {
        ClipboardPayload(plain: text, html: nil, rtf: nil)
    }

    static func make(_ text: String, style: PasteStyle?, targetBundleID: String?) -> ClipboardPayload {
        guard let style = style?.validated, StyledPasteTargets.accepts(targetBundleID) else {
            return .plain(text)
        }
        return ClipboardPayload(
            plain: text,
            html: PasteStyleRenderer.html(text, style: style),
            rtf: PasteStyleRenderer.rtf(text, style: style)
        )
    }

    var isStyled: Bool { html != nil || rtf != nil }
}

enum PasteStyleRenderer {
    /// One inline-styled span. Google Docs and Slides keep only inline styles
    /// from pasted HTML, and without the charset tag Chrome reads the bytes
    /// as Latin-1, so accents and symbols would arrive garbled.
    static func html(_ text: String, style: PasteStyle) -> String {
        var css: [String] = []
        if let family = style.fontFamily { css.append("font-family:'\(family)'") }
        if let size = style.pointSize { css.append("font-size:\(PasteStyle.format(size))pt") }
        if let color = style.colorHex { css.append("color:\(color)") }
        css.append("font-weight:\(style.bold ? "bold" : "normal")")
        css.append("font-style:\(style.italic ? "italic" : "normal")")
        // Without it Docs and Slides drop the trailing space "Add space after
        // sentence" leaves, running the next dictation into this one.
        css.append("white-space:pre-wrap")
        return "<meta charset=\"utf-8\"><span style=\"\(css.joined(separator: ";"))\">\(escapeHTML(text))</span>"
    }

    static func escapeHTML(_ text: String) -> String {
        var out = ""
        for character in text.replacingOccurrences(of: "\r\n", with: "\n") {
            switch character {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "\n", "\r": out += "<br>"
            default: out.append(character)
            }
        }
        return out
    }

    /// Plain RTF that names the font as given, whether or not it is installed
    /// on this Mac, so a Google font such as Lora reaches Word unchanged.
    static func rtf(_ text: String, style: PasteStyle) -> Data {
        var rtf = "{\\rtf1\\ansi\\ansicpg1252\\uc0"
        if let family = style.fontFamily {
            rtf += "{\\fonttbl\\f0\\fnil \(escapeRTF(family));}"
        }
        if let rgb = style.rgb {
            // The expanded table marks the color as sRGB: without it AppKit,
            // and so Pages, reads the plain table as generic RGB and shows
            // #8B0000 as about #9E1300. \c is the channel in thousandths of a percent.
            rtf += "{\\colortbl;\\red\(rgb.red)\\green\(rgb.green)\\blue\(rgb.blue);}"
            rtf += "{\\*\\expandedcolortbl;\\cssrgb\\c\(Self.percent(rgb.red))\\c\(Self.percent(rgb.green))\\c\(Self.percent(rgb.blue));}"
        }
        rtf += "\\pard\\plain"
        if style.fontFamily != nil { rtf += "\\f0" }
        if let size = style.pointSize { rtf += "\\fs\(Int((size * 2).rounded()))" }
        if style.bold { rtf += "\\b" }
        if style.italic { rtf += "\\i" }
        if style.rgb != nil { rtf += "\\cf1" }
        rtf += " " + escapeRTF(text) + "}"
        return Data(rtf.utf8)
    }

    private static func percent(_ channel: Int) -> Int {
        Int((Double(channel) / 255 * 100_000).rounded())
    }

    /// RTF is 7-bit: every other character is a \u control word with its
    /// UTF-16 unit as a signed 16-bit number, and \uc0 says no fallback follows.
    static func escapeRTF(_ text: String) -> String {
        var out = ""
        for unit in text.replacingOccurrences(of: "\r\n", with: "\n").utf16 {
            switch unit {
            case 0x5C: out += "\\\\"
            case 0x7B: out += "\\{"
            case 0x7D: out += "\\}"
            case 0x0A, 0x0D: out += "\\par "
            case 0x09: out += "\\tab "
            case 0x20..<0x7F: out.append(Character(Unicode.Scalar(unit)!))
            default: out += "\\u\(Int16(bitPattern: unit)) "
            }
        }
        return out
    }
}

/// Reads the style of formatted text the person copied, such as an answer
/// already styled in Word or Google Docs: the first visible character's font,
/// size, color, bold and italic.
enum CopiedStyleReader {
    static func style(from pasteboard: NSPasteboard) -> PasteStyle? {
        // Word and Pages put RTF beside HTML; their RTF is exact, while their
        // HTML leans on stylesheets this reader does not follow.
        if let data = pasteboard.data(forType: .rtf), let style = style(rtf: data, type: .rtf) {
            return style
        }
        if let data = pasteboard.data(forType: .rtfd), let style = style(rtf: data, type: .rtfd) {
            return style
        }
        if let html = pasteboard.string(forType: .html) {
            return style(html: html)
        }
        return nil
    }

    static func style(rtf data: Data, type: NSAttributedString.DocumentType = .rtf) -> PasteStyle? {
        guard let text = try? NSAttributedString(
            data: data, options: [.documentType: type], documentAttributes: nil
        ) else { return nil }
        let string = text.string as NSString
        let first = string.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted)
        guard first.location != NSNotFound else { return nil }
        let attributes = text.attributes(at: first.location, effectiveRange: nil)
        var style = PasteStyle()
        if let font = attributes[.font] as? NSFont {
            // AppKit substitutes Helvetica for a font it cannot load, such as
            // Office's own Aptos or Calibri, so the name comes from the RTF.
            // AppKit's own writer (Pages, TextEdit) names fonts by PostScript
            // name, such as Georgia-Bold, so a name this Mac can load is
            // turned into its family.
            if type == .rtf, let named = RTFFontScanner.firstVisibleFont(in: data) {
                style.fontFamily = NSFont(name: named, size: font.pointSize)?.familyName ?? named
            } else {
                style.fontFamily = font.familyName
            }
            style.pointSize = Double(font.pointSize)
            let traits = NSFontManager.shared.traits(of: font)
            style.bold = traits.contains(.boldFontMask)
            style.italic = traits.contains(.italicFontMask)
        }
        if let color = (attributes[.foregroundColor] as? NSColor).flatMap(rgbComponents) {
            style.colorHex = String(
                format: "#%02X%02X%02X",
                Int((color.redComponent * 255).rounded()),
                Int((color.greenComponent * 255).rounded()),
                Int((color.blueComponent * 255).rounded())
            )
        }
        return style.validated
    }

    /// The color's own red, green and blue. AppKit reads RTF color tables
    /// into generic RGB, and converting that to sRGB turns Word's 139, 0, 0
    /// into 158, 19, 0, while Word, Docs and this app's RTF all mean the
    /// numbers as written.
    private static func rgbComponents(_ color: NSColor) -> NSColor? {
        if color.type == .componentBased, color.colorSpace.colorSpaceModel == .rgb { return color }
        return color.usingColorSpace(.sRGB)
    }

    /// Follows tags and inline `style` attributes down to the first visible
    /// text, as Google Docs writes them: an outer `<b style="font-weight:normal">`
    /// around spans that carry every property inline.
    static func style(html: String) -> PasteStyle? {
        let source = html.replacingOccurrences(of: "<!--[\\s\\S]*?-->", with: "", options: .regularExpression)
        guard let tagPattern = try? NSRegularExpression(pattern: "<(/?)([A-Za-z][A-Za-z0-9:-]*)([^>]*)>") else { return nil }
        var stack: [(name: String, declarations: [(String, String)])] = []
        var cursor = source.startIndex
        let skipped: Set<String> = ["style", "script", "title", "head"]
        let void: Set<String> = ["meta", "br", "img", "hr", "link", "input", "col", "wbr", "base"]

        func visible(_ text: Substring) -> Bool {
            !stack.contains { skipped.contains($0.name) } &&
                text.replacingOccurrences(of: "&nbsp;", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }

        for match in tagPattern.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let range = Range(match.range, in: source),
                  let nameRange = Range(match.range(at: 2), in: source),
                  let slashRange = Range(match.range(at: 1), in: source),
                  let attributesRange = Range(match.range(at: 3), in: source) else { continue }
            if visible(source[cursor..<range.lowerBound]) {
                return resolve(stack.flatMap(\.declarations))
            }
            cursor = range.upperBound
            let name = source[nameRange].lowercased()
            if !source[slashRange].isEmpty {
                if let index = stack.lastIndex(where: { $0.name == name }) {
                    stack.removeSubrange(index...)
                }
                continue
            }
            let attributes = String(source[attributesRange])
            if void.contains(name) || attributes.hasSuffix("/") { continue }
            stack.append((name, declarations(tag: name, attributes: attributes)))
        }
        if visible(source[cursor...]) {
            return resolve(stack.flatMap(\.declarations))
        }
        return nil
    }

    /// The tag's own meaning first, then its inline style, which overrides it.
    private static func declarations(tag: String, attributes: String) -> [(String, String)] {
        var result: [(String, String)] = []
        switch tag {
        case "b", "strong": result.append(("font-weight", "bold"))
        case "i", "em": result.append(("font-style", "italic"))
        case "font":
            if let face = attribute("face", in: attributes) { result.append(("font-family", face)) }
            if let color = attribute("color", in: attributes) { result.append(("color", color)) }
        default: break
        }
        if let style = attribute("style", in: attributes) {
            for declaration in style.split(separator: ";") {
                let parts = declaration.split(separator: ":", maxSplits: 1)
                guard parts.count == 2 else { continue }
                result.append((
                    parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                    parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                ))
            }
        }
        return result
    }

    private static func attribute(_ name: String, in attributes: String) -> String? {
        let pattern = "(?:^|\\s)\(name)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: attributes, range: NSRange(attributes.startIndex..., in: attributes)) else {
            return nil
        }
        for group in 1...3 {
            if let range = Range(match.range(at: group), in: attributes) {
                return String(attributes[range]).replacingOccurrences(of: "&quot;", with: "\"")
                    .replacingOccurrences(of: "&#39;", with: "'")
            }
        }
        return nil
    }

    private static func resolve(_ declarations: [(String, String)]) -> PasteStyle? {
        var style = PasteStyle()
        for (property, value) in declarations {
            let lower = value.lowercased().replacingOccurrences(of: "!important", with: "")
                .trimmingCharacters(in: .whitespaces)
            switch property {
            case "font-family":
                let first = value.split(separator: ",").first.map(String.init) ?? value
                let family = first.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                let generic: Set<String> = ["serif", "sans-serif", "monospace", "cursive", "fantasy", "system-ui", "inherit"]
                if !family.isEmpty, !generic.contains(family.lowercased()) { style.fontFamily = family }
            case "font-size":
                if let size = pointSize(lower) { style.pointSize = size }
            case "color":
                if let hex = hexColor(lower) { style.colorHex = hex }
            case "font-weight":
                if lower == "bold" || lower == "bolder" { style.bold = true }
                else if lower == "normal" || lower == "lighter" { style.bold = false }
                else if let weight = Int(lower) { style.bold = weight >= 600 }
            case "font-style":
                style.italic = lower == "italic" || lower == "oblique"
            default:
                break
            }
        }
        return style.validated
    }

    /// CSS pixels are 3/4 of a point.
    private static func pointSize(_ value: String) -> Double? {
        if value.hasSuffix("pt"), let number = Double(value.dropLast(2)) { return number }
        if value.hasSuffix("px"), let number = Double(value.dropLast(2)) { return number * 0.75 }
        return nil
    }

    private static func hexColor(_ value: String) -> String? {
        if value.hasPrefix("#") { return PasteStyle.normalizedHex(value) }
        guard value.hasPrefix("rgb"),
              let open = value.firstIndex(of: "("), let close = value.firstIndex(of: ")") else { return nil }
        let channels = value[value.index(after: open)..<close]
            .split(whereSeparator: { $0 == "," || $0 == " " || $0 == "/" })
            .prefix(3)
            .compactMap { Double($0) }
        guard channels.count == 3 else { return nil }
        let bytes = channels.map { Int(min(max($0, 0), 255).rounded()) }
        return String(format: "#%02X%02X%02X", bytes[0], bytes[1], bytes[2])
    }
}

/// Finds the font an RTF document's first visible character is set in, by
/// the name its font table gives, whether or not this Mac has that font.
enum RTFFontScanner {
    static func firstVisibleFont(in data: Data) -> String? {
        // RTF is 7-bit; Latin-1 decodes any byte without failing.
        guard let rtf = String(data: data, encoding: .isoLatin1) else { return nil }
        let chars = Array(rtf.unicodeScalars)
        let fonts = fontTable(chars)
        var current = Int(controlValue("deff", in: rtf) ?? 0)
        var stack: [Int] = []
        var index = 0
        let skippedDestinations: Set<String> = [
            "fonttbl", "colortbl", "stylesheet", "info", "listtable", "listoverridetable", "rsidtbl",
            "generator", "latentstyles", "themedata", "colorschememapping", "datastore", "xmlnstbl",
            "pict", "header", "footer", "headerl", "headerr", "footerl", "footerr", "fldinst", "filetbl", "revtbl"
        ]
        while index < chars.count {
            let c = chars[index]
            switch c {
            case "{":
                stack.append(current)
                let (word, _, _) = readControl(chars, from: index + 1)
                if word == "*" || skippedDestinations.contains(word ?? "") {
                    index = groupEnd(chars, from: index)
                    current = stack.popLast() ?? current
                }
                index += 1
            case "}":
                current = stack.popLast() ?? current
                index += 1
            case "\\":
                let (word, value, next) = readControl(chars, from: index)
                index = next
                guard let word else { continue }
                switch word {
                case "f": current = value ?? current
                case "u", "'": return fonts[current]
                case "{", "}", "\\": return fonts[current]
                default: continue
                }
            case "\r", "\n", " ", "\t":
                index += 1
            default:
                return fonts[current]
            }
        }
        return nil
    }

    /// Reads the control word starting at the backslash at `start`: its name,
    /// numeric value and the index after it. A control symbol such as `\{`
    /// or `\*` comes back as its one character.
    private static func readControl(_ chars: [Unicode.Scalar], from start: Int) -> (String?, Int?, Int) {
        guard start < chars.count, chars[start] == "\\", start + 1 < chars.count else { return (nil, nil, start + 1) }
        var index = start + 1
        let first = chars[index]
        guard first.properties.isAlphabetic, first.isASCII else {
            // \'hh is a hex-escaped character: skip its two digits.
            return (String(first), nil, first == "'" ? index + 3 : index + 1)
        }
        var word = ""
        while index < chars.count, chars[index].isASCII, chars[index].properties.isAlphabetic {
            word.unicodeScalars.append(chars[index]); index += 1
        }
        var digits = ""
        if index < chars.count, chars[index] == "-" { digits = "-"; index += 1 }
        while index < chars.count, ("0"..."9").contains(chars[index]) {
            digits.unicodeScalars.append(chars[index]); index += 1
        }
        if index < chars.count, chars[index] == " " { index += 1 }
        return (word, Int(digits), index)
    }

    /// The index of the brace closing the group that opens at `start`.
    private static func groupEnd(_ chars: [Unicode.Scalar], from start: Int) -> Int {
        var depth = 0
        var index = start
        while index < chars.count {
            switch chars[index] {
            case "\\": index += 1
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 { return index }
            default: break
            }
            index += 1
        }
        return chars.count - 1
    }

    /// Font numbers to names. Word writes one group per font with nested
    /// alternative-name and panose groups; AppKit writes `\f0 Name;` entries
    /// side by side. Removing the nested starred groups and every brace
    /// leaves `;`-separated entries in both.
    static func fontTable(_ chars: [Unicode.Scalar]) -> [Int: String] {
        let text = String(String.UnicodeScalarView(chars))
        guard let open = text.range(of: "{\\fonttbl") else { return [:] }
        let startOffset = text.unicodeScalars.distance(from: text.unicodeScalars.startIndex, to: open.lowerBound)
        let end = groupEnd(chars, from: startOffset)
        var body: [Unicode.Scalar] = []
        var index = startOffset + 1
        while index < end {
            if chars[index] == "{", index + 2 < end, chars[index + 1] == "\\", chars[index + 2] == "*" {
                index = groupEnd(chars, from: index) + 1
                continue
            }
            if chars[index] != "{" && chars[index] != "}" { body.append(chars[index]) }
            index += 1
        }
        var table: [Int: String] = [:]
        for entry in String(String.UnicodeScalarView(body)).split(separator: ";") {
            guard let number = controlValue("f", in: String(entry)) else { continue }
            let name = String(entry)
                .replacingOccurrences(of: "\\\\'[0-9a-fA-F]{2}", with: "", options: .regularExpression)
                .replacingOccurrences(of: "\\\\[A-Za-z]+-?[0-9]* ?", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, table[number] == nil { table[number] = name }
        }
        return table
    }

    private static func controlValue(_ word: String, in text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: "\\\\\(word)(-?[0-9]+)"),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return Int(text[range])
    }
}
