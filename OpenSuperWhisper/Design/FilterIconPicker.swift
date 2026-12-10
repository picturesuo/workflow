import SwiftUI

/// A filter's icon in its rounded tile, the way the sidebar, cards and
/// pages draw it. One color, the window's ink: vermilion stays for a live
/// recording only.
struct FilterIconTile: View {
    let symbol: String
    var size: CGFloat = 30
    var isSelected = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.5, weight: FilterSymbol.weight))
            .foregroundStyle(isSelected ? ThemePalette.onInk(colorScheme) : Color.primary)
            .frame(width: size, height: size)
            .background(
                isSelected ? ThemePalette.ink(colorScheme) : ThemePalette.panelSurface(colorScheme),
                in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                    .strokeBorder(isSelected ? Color.clear : ThemePalette.panelBorder(colorScheme), lineWidth: 1)
            )
            .accessibilityHidden(true)
    }
}

/// Every icon a saved filter can pick, as a grid of tiles.
struct FilterIconGrid: View {
    let selection: String?
    let onPick: (String) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 30, maximum: 34), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(FilterSymbol.choices, id: \.self) { symbol in
                Button { onPick(symbol) } label: {
                    FilterIconTile(symbol: symbol, size: 30, isSelected: symbol == selection)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(FilterIconGrid.name(symbol))
                .accessibilityLabel("Icon: \(FilterIconGrid.name(symbol))")
                .accessibilityAddTraits(symbol == selection ? [.isButton, .isSelected] : .isButton)
            }
        }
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

/// A compact icon choice: the icon as a button whose menu lists the rest.
struct FilterIconMenu: View {
    let symbol: String
    let onPick: (String) -> Void
    var size: CGFloat = 28

    var body: some View {
        Menu {
            ForEach(FilterSymbol.choices, id: \.self) { choice in
                Button { onPick(choice) } label: {
                    Label(FilterIconGrid.name(choice).capitalized, systemImage: choice)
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
        .accessibilityValue(FilterIconGrid.name(symbol))
    }
}
