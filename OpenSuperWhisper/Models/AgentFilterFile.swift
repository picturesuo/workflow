import Foundation

/// A filter another program, such as a person's coding agent, proposes in a
/// `.workflowfilter` file: UTF-8 JSON in the format docs/AGENT_FILTERS.md
/// gives. Opening one only reads it; the person reviews it on New filter and
/// nothing is saved until Save filter.
///
/// The format has no id, so a file can only propose a new filter: the id is
/// made here, on each open, and no file can name, replace or read another
/// saved filter. Reading takes no `UserDefaults` for the same reason.
struct AgentFilterFile: Equatable {
    static let fileExtension = "workflowfilter"
    /// Declared in Info.plist under `UTExportedTypeDeclarations`.
    static let typeIdentifier = "com.picturesuo.WorkFlow.filter"
    static let maximumBytes = 64 * 1024
    static let maximumTrainingFiles = 40
    static let maximumMadeByLength = 40
    static let formatVersion = 1

    /// Who wrote it, as the file says, for "Made by …" on the review.
    let madeBy: String
    /// The proposed filter, with a new id. Its values are checked by the
    /// page's own rules on Save, so a name already taken shows the page's
    /// error and the person renames it there.
    let filter: CustomCleanupFilter
    /// Finished work to train the filter from after Save, as absolute paths.
    let trainFrom: [URL]

    enum ReadError: LocalizedError, Equatable {
        case unreadable
        case tooLarge
        case notJSONObject
        case unknownKey(String)
        case missingKey(String)
        case wrongType(String)
        case unsupportedVersion
        case unknownBaseMode
        case madeByLength
        case tooManyTrainingFiles
        case relativePath(String)
        case invalidPasteStyle(String)

        var errorDescription: String? {
            switch self {
            case .unreadable: "The file could not be read."
            case .tooLarge: "The file is larger than \(AgentFilterFile.maximumBytes / 1024) KB."
            case .notJSONObject: "The file is not one UTF-8 JSON object."
            case .unknownKey(let key): "“\(key)” is not part of the filter file format."
            case .missingKey(let key): "The file has no “\(key)”."
            case .wrongType(let key): "“\(key)” has the wrong type."
            case .unsupportedVersion: "This WorkFlow reads workflow_filter 1 only."
            case .unknownBaseMode: "base_mode must be everyday, technical, homework or writing."
            case .madeByLength: "made_by must be 1 to \(AgentFilterFile.maximumMadeByLength) characters."
            case .tooManyTrainingFiles: "train_from lists more than \(AgentFilterFile.maximumTrainingFiles) files."
            case .relativePath(let path): "“\(path)” in train_from is not an absolute path."
            case .invalidPasteStyle(let reason): "paste_style \(reason)."
            }
        }
    }

    static func isFilterFile(_ url: URL) -> Bool {
        url.pathExtension.caseInsensitiveCompare(fileExtension) == .orderedSame
    }

    private static let keys: Set<String> = [
        "workflow_filter", "name", "base_mode", "instructions", "digits", "auto_words", "paste_style", "train_from", "made_by"
    ]
    private static let requiredKeys = ["workflow_filter", "name", "base_mode", "instructions", "made_by"]
    private static let pasteStyleKeys: Set<String> = ["font", "size", "bold", "italic", "color"]

    static func read(_ url: URL) throws -> AgentFilterFile {
        // The size is checked before reading, so a huge file is never loaded.
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= maximumBytes else { throw ReadError.tooLarge }
        guard let data = try? Data(contentsOf: url) else { throw ReadError.unreadable }
        return try parse(data)
    }

    /// Accepts only the exact format: an unknown key, a missing one or a
    /// value of the wrong type refuses the whole file, as AI Draft's reply
    /// parser does, so what the person reviews is all the file said.
    static func parse(_ data: Data) throws -> AgentFilterFile {
        guard data.count <= maximumBytes else { throw ReadError.tooLarge }
        guard String(data: data, encoding: .utf8) != nil,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ReadError.notJSONObject
        }
        if let unknown = object.keys.sorted().first(where: { !keys.contains($0) }) {
            throw ReadError.unknownKey(unknown)
        }
        if let missing = requiredKeys.first(where: { object[$0] == nil }) {
            throw ReadError.missingKey(missing)
        }

        guard let version = object["workflow_filter"] as? NSNumber, !isBoolean(version) else {
            throw ReadError.wrongType("workflow_filter")
        }
        guard version == NSNumber(value: formatVersion) else { throw ReadError.unsupportedVersion }
        let name = try string(object, "name")
        let instructions = try string(object, "instructions")
        guard let mode = CleanupMode(rawValue: try string(object, "base_mode")) else { throw ReadError.unknownBaseMode }
        let madeBy = try string(object, "made_by").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !madeBy.isEmpty, madeBy.count <= maximumMadeByLength, !madeBy.contains(where: \.isNewline) else {
            throw ReadError.madeByLength
        }
        let digits = try object["digits"].map { value -> Bool in
            guard let number = value as? NSNumber, isBoolean(number) else { throw ReadError.wrongType("digits") }
            return number.boolValue
        } ?? false
        let autoWords = try object["auto_words"].map { value -> [String] in
            guard let words = value as? [String] else { throw ReadError.wrongType("auto_words") }
            return words
        } ?? []
        let trainFrom = try object["train_from"].map(trainingFiles) ?? []
        let pasteStyle = try object["paste_style"].flatMap(pasteStyle)

        return AgentFilterFile(
            madeBy: madeBy,
            filter: CustomCleanupFilter(
                id: UUID(), name: name, baseMode: mode, instructions: instructions,
                writesDigits: digits, triggers: autoWords, pasteStyle: pasteStyle
            ),
            trainFrom: trainFrom
        )
    }

    private static func string(_ object: [String: Any], _ key: String) throws -> String {
        guard let value = object[key] as? String else { throw ReadError.wrongType(key) }
        return value
    }

    /// JSONSerialization reads `true` as an NSNumber, so a boolean passes an
    /// `as? NSNumber` cast and a number passes `as? Bool`.
    private static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func trainingFiles(_ value: Any) throws -> [URL] {
        guard let paths = value as? [String] else { throw ReadError.wrongType("train_from") }
        guard paths.count <= maximumTrainingFiles else { throw ReadError.tooManyTrainingFiles }
        var seen = Set<URL>()
        return try paths.compactMap { path in
            guard path.hasPrefix("/") else { throw ReadError.relativePath(path) }
            let url = URL(fileURLWithPath: path).standardizedFileURL
            return seen.insert(url).inserted ? url : nil
        }
    }

    /// Unlike a style read from the clipboard, which is cleaned quietly, a
    /// written style that the cleaning would change is refused, other than
    /// a color's letter case, so the review shows what the file said.
    private static func pasteStyle(_ value: Any) throws -> PasteStyle? {
        guard let object = value as? [String: Any] else { throw ReadError.wrongType("paste_style") }
        if let unknown = object.keys.sorted().first(where: { !pasteStyleKeys.contains($0) }) {
            throw ReadError.unknownKey("paste_style.\(unknown)")
        }
        var style = PasteStyle()
        if let font = object["font"] {
            guard let font = font as? String else { throw ReadError.wrongType("paste_style.font") }
            style.fontFamily = font.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let size = object["size"] {
            guard let size = size as? NSNumber, !isBoolean(size) else { throw ReadError.wrongType("paste_style.size") }
            guard PasteStyle.pointSizeRange.contains(size.doubleValue) else {
                throw ReadError.invalidPasteStyle(
                    "size must be \(PasteStyle.format(PasteStyle.pointSizeRange.lowerBound)) to \(PasteStyle.format(PasteStyle.pointSizeRange.upperBound)) points"
                )
            }
            style.pointSize = size.doubleValue
        }
        if let color = object["color"] {
            guard let color = color as? String else { throw ReadError.wrongType("paste_style.color") }
            style.colorHex = color
        }
        for key in ["bold", "italic"] {
            guard let flag = object[key] else { continue }
            guard let number = flag as? NSNumber, isBoolean(number) else { throw ReadError.wrongType("paste_style.\(key)") }
            if key == "bold" { style.bold = number.boolValue } else { style.italic = number.boolValue }
        }
        let validated = style.validated
        if style.fontFamily != nil, validated?.fontFamily != style.fontFamily {
            throw ReadError.invalidPasteStyle("font must be a font name of up to \(PasteStyle.maximumFontNameLength) characters")
        }
        if let color = style.colorHex, validated?.colorHex?.caseInsensitiveCompare(color) != .orderedSame {
            throw ReadError.invalidPasteStyle("color must be #RRGGBB")
        }
        if style.pointSize != nil, validated?.pointSize != style.pointSize {
            throw ReadError.invalidPasteStyle("size must be in whole or half points")
        }
        return validated
    }
}

/// What New filter shows for an opened filter file: the proposal to review,
/// or why the file was refused.
enum AgentFilterOpening: Equatable {
    case review(AgentFilterFile)
    case refused(fileName: String, reason: String)

    /// Reads the file and nothing else: no preference, filter or file is
    /// written, and WorkFlow never answers the program that wrote it.
    static func open(_ url: URL) -> AgentFilterOpening {
        do {
            return .review(try AgentFilterFile.read(url))
        } catch {
            return .refused(fileName: url.lastPathComponent, reason: error.localizedDescription)
        }
    }
}
