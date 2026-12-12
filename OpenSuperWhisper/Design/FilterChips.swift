import AppKit
import SwiftUI

// MARK: - Filter symbols

/// One SF Symbol per filter, drawn at one weight everywhere a filter
/// appears: the sidebar, History's chips, the toolbar chip and the inspector.
enum FilterSymbol {
    /// Every symbol in the main window is drawn at this weight.
    static let weight: Font.Weight = .regular

    /// Auto routes each dictation to a filter.
    static let auto = "arrow.triangle.branch"

    static func symbol(for mode: CleanupMode) -> String {
        switch mode {
        case .everyday: "text.bubble"
        case .technical: "chevron.left.forwardslash.chevron.right"
        case .homework: "graduationcap"
        case .writing: "pencil"
        }
    }

    /// A saved filter shows the symbol the person picked, or the one of
    /// the built-in filter it is based on.
    static func symbol(for filter: CustomCleanupFilter) -> String {
        filter.symbol ?? symbol(for: filter.baseMode)
    }

    /// The symbols a saved filter can pick, in the icon picker's order.
    /// The built-ins' own symbols come first so a filter can match its base.
    static let choices: [String] = [
        "text.bubble", "chevron.left.forwardslash.chevron.right", "graduationcap", "pencil",
        "function", "flask", "envelope", "list.bullet", "quote.opening", "leaf",
        "doc.text", "book", "briefcase", "megaphone", "heart", "globe",
        "terminal", "number", "bubble.left.and.bubble.right", "music.note",
        "stethoscope", "building.columns", "cart", "lightbulb",
    ]

    /// A stored symbol, kept only when it is one the picker offers, so a
    /// hand-edited or future name can never draw an empty image.
    static func validated(_ name: String?) -> String? {
        guard let name, choices.contains(name) else { return nil }
        return name
    }

    /// Words that suggest a symbol, checked in order against a draft's name
    /// and instructions. Matching is on this Mac and sends nothing.
    private static let suggestions: [(words: [String], symbol: String)] = [
        (["calculus", "math", "equation", "derivative", "integral", "algebra", "formula"], "function"),
        (["lab", "chemistry", "biology", "experiment", "titration", "physics", "science"], "flask"),
        (["email", "mail", "reply", "inbox"], "envelope"),
        (["code", "commit", "programming", "developer", "pull request"], "chevron.left.forwardslash.chevron.right"),
        (["terminal", "shell", "command"], "terminal"),
        (["list", "bullet", "steps", "checklist", "notes"], "list.bullet"),
        (["quote", "interview", "transcript"], "quote.opening"),
        (["essay", "story", "novel", "blog", "article", "draft"], "pencil"),
        (["homework", "class", "assignment", "school", "lecture"], "graduationcap"),
        (["meeting", "chat", "slack", "message", "conversation"], "bubble.left.and.bubble.right"),
        (["medical", "clinical", "patient", "doctor"], "stethoscope"),
        (["legal", "law", "contract", "policy"], "building.columns"),
        (["business", "work", "client", "report"], "briefcase"),
        (["number", "digits", "quantities"], "number"),
        (["announcement", "marketing", "post", "social"], "megaphone"),
        (["journal", "diary", "personal"], "book"),
        (["translation", "language", "spanish", "french", "british"], "globe"),
        (["idea", "brainstorm"], "lightbulb"),
    ]

    /// The symbol a new filter starts with: one its words suggest, else
    /// its base filter's.
    static func suggested(name: String, instructions: String, baseMode: CleanupMode) -> String {
        let text = (name + " " + instructions).lowercased()
        for suggestion in suggestions where suggestion.words.contains(where: { text.contains($0) }) {
            return suggestion.symbol
        }
        return symbol(for: baseMode)
    }

    static func symbol(for selection: CleanupFilterSelection, filters: [CustomCleanupFilter]) -> String {
        switch selection {
        case .builtIn(let mode):
            return symbol(for: mode)
        case .custom(let id):
            return filters.first { $0.id == id }.map(symbol(for:)) ?? symbol(for: .everyday)
        }
    }

    /// The order filters are listed in the sidebar: Auto first, then the
    /// built-ins from the most general to the most specific.
    static let sidebarModes: [CleanupMode] = [.everyday, .technical, .homework, .writing]
}

// MARK: - Chip palette

extension ThemePalette {
    /// The fill behind a filter chip: the quiet panel surface.
    static func chipFill(_ scheme: ColorScheme) -> Color {
        panelSurface(scheme)
    }

    /// Words on a filter chip: the ink at reduced strength, which keeps
    /// 4.5:1 on the chip's fill over a selected or hovered row.
    static func chipText(_ scheme: ColorScheme) -> Color {
        ink(scheme).opacity(scheme == .dark ? 0.74 : 0.70)
    }

    /// The fill behind a warning chip: the caution color, faint enough
    /// that its own words keep 4.5:1 on it.
    static func warningChipFill(_ scheme: ColorScheme) -> Color {
        caution(scheme).opacity(0.12)
    }

    /// Words on a warning chip. In light mode the caution color is darkened,
    /// because on its own tint over a selected row it falls to about 4.1:1.
    static func warningChipText(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? caution(.dark) : Color(red: 120 / 255, green: 68 / 255, blue: 0 / 255)
    }

    /// The fill behind a word cleanup changed: a gray wash with no hue, so
    /// the words keep their own color and the mark never reads as an error
    /// or a match. The ink is warm, so it is not used here.
    static func changeMark(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.09)
    }
}

/// A small rounded label with a symbol: which filter wrote a dictation,
/// or a warning about how it was written.
struct WFChip: View {
    enum Tone { case neutral, warning }

    let title: String
    let systemImage: String
    var tone: Tone = .neutral
    @Environment(\.colorScheme) private var colorScheme

    static let height: CGFloat = 18

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 9.5, weight: FilterSymbol.weight))
                .accessibilityHidden(true)
            Text(title)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundStyle(tone == .warning ? ThemePalette.warningChipText(colorScheme) : ThemePalette.chipText(colorScheme))
        .padding(.horizontal, 6)
        .frame(height: Self.height)
        .background(
            tone == .warning ? ThemePalette.warningChipFill(colorScheme) : ThemePalette.chipFill(colorScheme),
            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(tone == .warning ? Color.clear : ThemePalette.panelBorder(colorScheme), lineWidth: 1)
        )
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

// MARK: - App icons

/// The icon of the app a dictation went into, read from the app's bundle;
/// a neutral symbol when the app is unknown or no longer installed.
struct AppIconView: View {
    let bundleID: String?
    /// Shown when there is no app icon to draw.
    var fallbackSymbol = "mic"
    var size: CGFloat = 20
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if let image = AppIdentityLookup.icon(for: bundleID) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
            } else {
                Image(systemName: fallbackSymbol)
                    .font(.system(size: size * 0.5, weight: FilterSymbol.weight))
                    .foregroundStyle(.secondary)
                    .frame(width: size, height: size)
                    .background(
                        ThemePalette.panelSurface(colorScheme),
                        in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    )
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Names and icons of apps by bundle identifier, looked up once each.
@MainActor
enum AppIdentityLookup {
    private static var names: [String: String?] = [:]
    private static var icons: [String: NSImage?] = [:]

    static func name(for bundleID: String?) -> String? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        if let cached = names[bundleID] { return cached }
        let name = url(for: bundleID).map { url in
            FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        names[bundleID] = name
        return name
    }

    static func icon(for bundleID: String?) -> NSImage? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        if let cached = icons[bundleID] { return cached }
        let icon = url(for: bundleID).map { NSWorkspace.shared.icon(forFile: $0.path) }
        icons[bundleID] = icon
        return icon
    }

    private static func url(for bundleID: String) -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
    }
}
