import AppKit
import SwiftUI

/// A saved filter's paste style on its own page: the font, size, color, bold
/// and italic its dictations paste in, and Use Copied Style, which reads them
/// from an answer already formatted in Docs or Word.
struct PasteStyleCard: View {
    let filter: CustomCleanupFilter
    var defaults: UserDefaults = .standard
    var pasteboard: NSPasteboard = .general

    @State private var fontName = ""
    @State private var sizeText = ""
    @State private var message: String?
    /// The style switched off last, brought back when it is switched on again.
    @State private var lastStyle: PasteStyle?
    @FocusState private var focusedField: Field?

    private enum Field { case font, size }

    static let limits = "Docs and Slides need Chrome or Safari. Pages styles only an empty line. PowerPoint uses the slide’s font, size and color. Other apps get plain text."
    static let noStyleMessage = "The clipboard holds no formatted text. Copy a formatted answer in Docs or Word, then try again."
    /// Turning the style on starts bold dark red, the class-answer style,
    /// leaving font and size to the app until those are set.
    static let starter = PasteStyle(colorHex: "#8B0000", bold: true)

    private var style: PasteStyle? { filter.pasteStyle }

    var body: some View {
        FilterPanel {
            HStack {
                FilterPanelTitle("Paste style").accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Toggle("Paste in this style", isOn: Binding(
                    get: { style != nil },
                    set: { on in
                        if on {
                            save(lastStyle ?? Self.starter)
                        } else {
                            lastStyle = style.map(withTyped)
                            save(nil)
                        }
                    }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                .accessibilityLabel("Paste \(filter.name) dictations in a style")
            }
            Text("For Google Docs, Slides, Word, PowerPoint and Pages.")
                .font(.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .help(Self.limits)
                .accessibilityHint(Self.limits)
            if let style {
                PasteStyleSample(style: style)
                controls(style)
            }
            HStack(spacing: WFSpace.sm) {
                Button("Use Copied Style", action: useCopiedStyle)
                    .help("Copy a formatted answer in Docs or Word first")
                if let message {
                    Text(message)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onAppear { loadFields(from: style) }
        // The saved style comes in as the argument: a closure reading this
        // view's own filter can see the one from before the save, and the
        // boxes then show a style the next click saves back.
        .onChange(of: filter.pasteStyle) { _, saved in loadFields(from: saved) }
    }

    private func controls(_ style: PasteStyle) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                Text("Font").font(.body).foregroundStyle(.secondary)
                TextField("App’s choice", text: $fontName)
                    .textFieldStyle(.roundedBorder)
                    .focused($focusedField, equals: .font)
                    .onSubmit(commitTyped)
                    .accessibilityLabel("Font name")
            }
            GridRow {
                Text("Size").font(.body).foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    TextField("App’s", text: $sizeText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 80)
                        .focused($focusedField, equals: .size)
                        .onSubmit(commitTyped)
                        .accessibilityLabel("Size in points")
                    Text("pt").font(.body).foregroundStyle(.secondary)
                }
            }
            GridRow {
                Text("Color").font(.body).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    ColorPicker("Color", selection: colorBinding(style), supportsOpacity: false)
                        .labelsHidden()
                    Text(style.colorHex ?? "App’s choice")
                        .font(.body.monospaced())
                        .foregroundStyle(.secondary)
                    if style.colorHex != nil {
                        Button("Clear") { update { $0.colorHex = nil } }
                            .buttonStyle(.borderless)
                            .tint(ThemePalette.actionTint)
                            .accessibilityLabel("Leave the color to the app")
                    }
                }
            }
            GridRow {
                Text("Style").font(.body).foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    Toggle("Bold", isOn: Binding(get: { style.bold }, set: { on in update { $0.bold = on } }))
                    Toggle("Italic", isOn: Binding(get: { style.italic }, set: { on in update { $0.italic = on } }))
                }
                .toggleStyle(.checkbox)
            }
        }
        .onChange(of: focusedField) { previous, _ in
            if previous != nil { commitTyped() }
        }
        // Sidebar buttons and closing the window take no focus, so leaving
        // the page saves what is typed too.
        .onDisappear(perform: commitTyped)
    }

    private func colorBinding(_ style: PasteStyle) -> Binding<Color> {
        Binding(
            get: { PasteStyleSample.color(style) ?? .black },
            set: { color in
                guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
                let hex = String(
                    format: "#%02X%02X%02X",
                    Int((rgb.redComponent * 255).rounded()),
                    Int((rgb.greenComponent * 255).rounded()),
                    Int((rgb.blueComponent * 255).rounded())
                )
                guard hex != style.colorHex else { return }
                update { $0.colorHex = hex }
            }
        )
    }

    private func loadFields(from style: PasteStyle?) {
        fontName = style?.fontFamily ?? ""
        sizeText = style?.pointSize.map(PasteStyle.format) ?? ""
    }

    /// Saves the typed font and size, as Return or leaving a field does.
    private func commitTyped() {
        // The saved filter, not this view's copy: a field losing focus to the
        // switch must not turn a style just switched off back on.
        guard let style = CustomCleanupFilterStore.load(from: defaults).first(where: { $0.id == filter.id })?.pasteStyle,
              withTyped(style) != style else { return }
        update { _ in }
    }

    /// The style with the typed font and size in it. A size that does not
    /// read as a number keeps the saved one.
    private func withTyped(_ style: PasteStyle) -> PasteStyle {
        var next = style
        let font = fontName.trimmingCharacters(in: .whitespacesAndNewlines)
        next.fontFamily = font.isEmpty ? nil : font
        let size = sizeText.trimmingCharacters(in: .whitespaces)
        if size.isEmpty {
            next.pointSize = nil
        } else if let points = Self.points(size) {
            next.pointSize = points
        }
        return next
    }

    /// "12", "12 pt", "12pt" and "10,5" are all sizes in points.
    static func points(_ typed: String) -> Double? {
        var text = typed.lowercased().trimmingCharacters(in: .whitespaces)
        if text.hasSuffix("pt") { text = String(text.dropLast(2)).trimmingCharacters(in: .whitespaces) }
        return Double(text.replacingOccurrences(of: ",", with: "."))
    }

    private func useCopiedStyle() {
        guard let copied = CopiedStyleReader.style(from: pasteboard) else {
            message = Self.noStyleMessage
            return
        }
        save(copied)
        message = "Copied: \(copied.summary)."
    }

    /// Changes one part, keeping whatever is typed in Font and Size, so a
    /// click on Bold or the color well never throws that typing away.
    /// Clearing every part switches the style off.
    private func update(_ change: (inout PasteStyle) -> Void) {
        var next = withTyped(style ?? Self.starter)
        change(&next)
        save(next)
    }

    private func save(_ next: PasteStyle?) {
        guard (try? Self.save(next, to: filter, in: defaults)) != nil else {
            message = "Could not save the paste style."
            return
        }
    }

    /// Saves the style onto the filter as it is stored now.
    @MainActor
    static func save(_ style: PasteStyle?, to filter: CustomCleanupFilter, in defaults: UserDefaults) throws {
        var updated = CustomCleanupFilterStore.load(from: defaults).first { $0.id == filter.id } ?? filter
        updated.pasteStyle = style?.validated
        try CustomCleanupFilterStore.upsert(updated, in: defaults)
        NotificationCenter.default.post(name: .cleanupModeChanged, object: nil)
    }
}

/// "Sample answer" in a paste style. It sits on white, as the answer will on
/// a document page: a dark color such as #8B0000 on the dark mode card reads
/// at 1.6:1.
struct PasteStyleSample: View {
    let style: PasteStyle

    var body: some View {
        Text("Sample answer")
            .font(font)
            .bold(style.bold)
            .italic(style.italic)
            .foregroundStyle(Self.color(style) ?? .black)
            .padding(.horizontal, WFSpace.md)
            .padding(.vertical, WFSpace.sm)
            .background(.white, in: RoundedRectangle(cornerRadius: WFRadius.panel, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: WFRadius.panel, style: .continuous)
                    .strokeBorder(ThemePalette.cardBorder(.light))
            )
            .accessibilityLabel("Sample in \(style.summary)")
    }

    static func color(_ style: PasteStyle) -> Color? {
        style.rgb.map { Color(red: Double($0.red) / 255, green: Double($0.green) / 255, blue: Double($0.blue) / 255) }
    }

    private var font: Font {
        let size = CGFloat(min(style.pointSize ?? 13, 28))
        guard let family = style.fontFamily else { return .system(size: size) }
        return .custom(family, size: size)
    }
}
