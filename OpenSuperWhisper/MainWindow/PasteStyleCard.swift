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

    static let detail = "Google Docs and Slides in Chrome or Safari, Word, PowerPoint and Pages paste its dictations in this style. Other apps get plain text."
    static let noStyleMessage = "The clipboard holds no formatted text. Copy a formatted answer in Docs or Word, then try again."
    /// Turning the style on starts bold dark red, the class-answer style, in
    /// the document's own font and size until those are set.
    static let starter = PasteStyle(colorHex: "#8B0000", bold: true)

    private var style: PasteStyle? { filter.pasteStyle }

    var body: some View {
        PageCard(title: "Paste style", detail: Self.detail) {
            Toggle("Paste in this style", isOn: Binding(
                get: { style != nil },
                set: { on in
                    if on {
                        save(lastStyle ?? Self.starter)
                    } else {
                        lastStyle = style
                        save(nil)
                    }
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .accessibilityLabel("Paste \(filter.name) dictations in a style")
        } content: {
            if let style {
                Text("Sample answer")
                    .font(previewFont(style))
                    .bold(style.bold)
                    .italic(style.italic)
                    .foregroundStyle(style.rgb.map { Color(red: Double($0.red) / 255, green: Double($0.green) / 255, blue: Double($0.blue) / 255) } ?? .primary)
                    .accessibilityLabel("Sample in \(style.summary)")
                controls(style)
            }
            HStack(spacing: WFSpace.sm) {
                Button("Use Copied Style", action: useCopiedStyle)
                    .controlSize(.small)
                    .help("Copy a formatted answer in Docs or Word first")
                if let message {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onAppear(perform: loadFields)
        .onChange(of: filter.pasteStyle) { _ in loadFields() }
    }

    private func controls(_ style: PasteStyle) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                Text("Font").font(.caption).foregroundStyle(.secondary)
                TextField("Document’s font", text: $fontName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(commitFont)
                    .accessibilityLabel("Font name")
            }
            GridRow {
                Text("Size").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    TextField("Document’s", text: $sizeText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 80)
                        .onSubmit(commitSize)
                        .accessibilityLabel("Size in points")
                    Text("pt").font(.caption).foregroundStyle(.secondary)
                }
            }
            GridRow {
                Text("Color").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    ColorPicker("Color", selection: colorBinding(style), supportsOpacity: false)
                        .labelsHidden()
                    Text(style.colorHex ?? "Document’s color")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    if style.colorHex != nil {
                        Button("Clear") { update { $0.colorHex = nil } }
                            .controlSize(.small)
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Use the document’s color")
                    }
                }
            }
            GridRow {
                Text("Style").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    Toggle("Bold", isOn: Binding(get: { style.bold }, set: { on in update { $0.bold = on } }))
                    Toggle("Italic", isOn: Binding(get: { style.italic }, set: { on in update { $0.italic = on } }))
                }
                .toggleStyle(.checkbox)
            }
        }
        // Typed font and size save when the field loses focus, too.
        .onDisappear {
            commitFont()
            commitSize()
        }
    }

    private func previewFont(_ style: PasteStyle) -> Font {
        let size = CGFloat(min(style.pointSize ?? 13, 28))
        guard let family = style.fontFamily else { return .system(size: size) }
        return .custom(family, size: size)
    }

    private func colorBinding(_ style: PasteStyle) -> Binding<Color> {
        Binding(
            get: {
                style.rgb.map { Color(red: Double($0.red) / 255, green: Double($0.green) / 255, blue: Double($0.blue) / 255) } ?? .black
            },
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

    private func loadFields() {
        fontName = style?.fontFamily ?? ""
        sizeText = style?.pointSize.map(PasteStyle.format) ?? ""
    }

    private func commitFont() {
        let typed = fontName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard style != nil, typed != (style?.fontFamily ?? "") else { return }
        update { $0.fontFamily = typed.isEmpty ? nil : typed }
    }

    private func commitSize() {
        let typed = sizeText.trimmingCharacters(in: .whitespaces)
        guard style != nil else { return }
        let size = Double(typed.replacingOccurrences(of: ",", with: "."))
        guard size != style?.pointSize else { return }
        update { $0.pointSize = typed.isEmpty ? nil : size }
        loadFields()
    }

    private func useCopiedStyle() {
        guard let copied = CopiedStyleReader.style(from: pasteboard) else {
            message = Self.noStyleMessage
            return
        }
        save(copied)
        message = "Copied: \(copied.summary)."
    }

    /// Changes one part. Clearing every part switches the style off.
    private func update(_ change: (inout PasteStyle) -> Void) {
        var next = style ?? Self.starter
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
