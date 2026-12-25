import SwiftUI

/// Says once what the removed app rules did, and gives back each saved style.
struct RemovedAppRulesNotice: View {
    @AppStorage private var saved: Data?
    private let defaults: UserDefaults
    private let copy: (String) -> Void
    @Environment(\.colorScheme) private var colorScheme

    init(defaults: UserDefaults = .standard, copy: @escaping (String) -> Void = { ClipboardUtil.copyToClipboard(.plain($0)) }) {
        self.defaults = defaults
        self.copy = copy
        _saved = AppStorage(RemovedAppRules.key, store: defaults)
    }

    var body: some View {
        if saved != nil, let removed = RemovedAppRules.pending(in: defaults) {
            HStack(alignment: .top, spacing: WFSpace.sm) {
                VStack(alignment: .leading, spacing: WFSpace.xs) {
                    Text("App rules are gone")
                        .font(.callout.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    if let cleanup = Self.cleanupText(removed) { note(cleanup) }
                    if let ended = Self.endedText(removed) { note(ended) }
                    if !removed.styles.isEmpty {
                        note("To keep a style, copy it into a filter’s rules and add the app under its Auto conditions.")
                        ScrollView {
                            VStack(alignment: .leading, spacing: WFSpace.sm) {
                                ForEach(Array(removed.styles.enumerated()), id: \.offset) { _, style in row(style) }
                            }
                        }
                        .frame(maxHeight: 180)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                Button("Got It") { saved = nil }
            }
            .controlSize(.small)
            .padding(.horizontal, WFSpace.md)
            .padding(.vertical, WFSpace.sm)
            .background(
                ThemePalette.caution(colorScheme).opacity(0.12),
                in: RoundedRectangle(cornerRadius: WFRadius.panel, style: .continuous)
            )
            .padding(.horizontal, WFSpace.md)
            .padding(.top, WFSpace.sm)
            .background(ThemePalette.contentBackground(colorScheme))
        }
    }

    static func cleanupText(_ removed: RemovedAppRules) -> String? {
        guard !removed.keptFromCleanup.isEmpty else { return nil }
        return "A rule kept \(removed.keptFromCleanup.formatted(.list(type: .and))) out of AI cleanup, so this update left AI cleanup off. Turning it on in Settings applies to every app."
    }

    static func endedText(_ removed: RemovedAppRules) -> String? {
        guard !removed.ended.isEmpty else { return nil }
        return "Dictations into \(removed.ended.formatted(.list(type: .and))) now follow the same paste and cleanup settings as every other app."
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
    }

    private func row(_ style: RemovedAppRules.Style) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: WFSpace.sm) {
            Text("\(Text(style.app).fontWeight(.medium)): \(style.text)")
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Copy") { copy(style.text) }
                .accessibilityLabel("Copy the style for \(style.app)")
        }
    }
}
