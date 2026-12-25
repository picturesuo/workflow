import SwiftUI

/// A filter's icon in its rounded tile, the way the sidebar, cards and
/// pages draw it. One color, the window's ink: vermilion stays for a live
/// recording only.
struct FilterIconTile: View {
    let symbol: String
    var size: CGFloat = 30
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.5, weight: FilterSymbol.weight))
            .foregroundStyle(Color.primary)
            .frame(width: size, height: size)
            .background(
                ThemePalette.panelSurface(colorScheme),
                in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                    .strokeBorder(ThemePalette.panelBorder(colorScheme), lineWidth: 1)
            )
            .accessibilityHidden(true)
    }
}

/// A compact icon choice: the icon as a button whose menu lists the rest.
struct FilterIconMenu: View {
    let symbol: String
    let onPick: (String) -> Void
    var size: CGFloat = 28

    var body: some View {
        Menu {
            ForEach(FilterSymbol.choices, id: \.self) { choice in
                Button { onPick(choice) } label: {
                    Label(Self.name(choice).capitalized, systemImage: choice)
                }
            }
        } label: {
            FilterIconTile(symbol: symbol, size: size)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Change icon")
        .accessibilityLabel("Change icon")
        .accessibilityValue(Self.name(symbol))
    }

    /// What VoiceOver calls an icon: the symbol's own words.
    static func name(_ symbol: String) -> String {
        switch symbol {
        case "chevron.left.forwardslash.chevron.right": "code"
        case "text.bubble": "speech bubble"
        case "bubble.left.and.bubble.right": "conversation"
        case "quote.opening": "quote"
        case "list.bullet": "list"
        case "doc.text": "document"
        case "building.columns": "institution"
        case "music.note": "music"
        default: symbol.replacingOccurrences(of: ".", with: " ")
        }
    }
}
