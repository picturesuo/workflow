import SwiftUI

/// The Settings page's own rows: History's white page, gray section names and
/// hairlines, with no cards. The Auto page keeps the grouped cards in
/// `SettingsLayout.swift`.
enum SettingsPageStyle {
    static let titleSize: CGFloat = 15
    static let hintSize: CGFloat = 13
    static let fieldWidth: CGFloat = 240
    static let maximumWidth: CGFloat = 760
    /// Under this page width, a row's wide controls go below its title.
    static let stackingWidth: CGFloat = 620
}

private struct SettingsPageIsNarrowKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var settingsPageIsNarrow: Bool {
        get { self[SettingsPageIsNarrowKey.self] }
        set { self[SettingsPageIsNarrowKey.self] = newValue }
    }
}

/// A gray section name over its rows.
struct SettingsPageSection<Content: View>: View {
    let group: SettingsPageGroup
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(group.title)
                .font(WFType.sectionLabel)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, WFSpace.sm)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .id(group)
    }
}

/// A setting's name, at most one line about it, and its control.
struct SettingsPageRow<Hint: View, Control: View>: View {
    let title: String
    /// The control is wide, so a narrow page puts it under the title.
    var isWide = false
    @ViewBuilder var hint: Hint
    @ViewBuilder var control: Control
    @Environment(\.settingsPageIsNarrow) private var isNarrow

    var body: some View {
        let layout = isWide && isNarrow
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: WFSpace.sm))
            : AnyLayout(HStackLayout(alignment: .center, spacing: WFSpace.md))
        layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: SettingsPageStyle.titleSize))
                hint
                    .font(.system(size: SettingsPageStyle.hintSize))
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            control
        }
        .settingsPageRow()
    }
}

extension SettingsPageRow where Hint == Text? {
    init(_ title: String, hint: String? = nil, isWide: Bool = false, @ViewBuilder control: () -> Control) {
        self.init(title: title, isWide: isWide, hint: { hint.map { Text($0) } }, control: control)
    }
}

/// A switch whose VoiceOver name is the title beside it.
struct SettingsPageToggle: View {
    let title: String
    var hint: String?
    @Binding var isOn: Bool

    init(_ title: String, hint: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.hint = hint
        _isOn = isOn
    }

    var body: some View {
        SettingsPageRow(title, hint: hint) {
            Toggle(title, isOn: $isOn)
                .toggleStyle(.switch)
                .labelsHidden()
                .accessibilityLabel(title)
                .accessibilityHint(hint ?? "")
        }
    }
}

/// A pop-up button whose VoiceOver name is the title beside it. The hidden
/// label already gives the name; an `accessibilityLabel` as well makes
/// VoiceOver say it twice.
struct SettingsPagePicker<Value: Hashable, Options: View>: View {
    let title: String
    var hint: String?
    @Binding var selection: Value
    @ViewBuilder var options: Options

    init(_ title: String, hint: String? = nil, selection: Binding<Value>, @ViewBuilder options: () -> Options) {
        self.title = title
        self.hint = hint
        _selection = selection
        self.options = options()
    }

    var body: some View {
        SettingsPageRow(title, hint: hint) {
            Picker(title, selection: $selection) { options }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
        }
    }
}

/// What is wrong, why it matters, and the button that fixes it.
struct SettingsPageNotice<Action: View>: View {
    let title: String
    let detail: String
    @ViewBuilder var action: Action
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: WFSpace.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: SettingsPageStyle.hintSize))
                .foregroundStyle(ThemePalette.caution(colorScheme))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: SettingsPageStyle.titleSize))
                Text(detail)
                    .font(.system(size: SettingsPageStyle.hintSize))
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            action
        }
        .settingsPageRow()
    }
}

/// What the last test, sign-in or key change came to.
struct SettingsPageStatus: View {
    let text: String
    @Environment(\.colorScheme) private var colorScheme

    init(_ text: String) { self.text = text }

    private var isProblem: Bool {
        text.localizedCaseInsensitiveContains("failed") || text.localizedCaseInsensitiveContains("couldn’t")
    }

    var body: some View {
        Text(text)
            .font(.system(size: SettingsPageStyle.hintSize))
            .foregroundStyle(isProblem ? ThemePalette.caution(colorScheme) : Color.secondary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 10)
            .accessibilityLabel("Connection status: \(text)")
    }
}

/// A line under a group's rows.
struct SettingsPageNote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: SettingsPageStyle.hintSize))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, WFSpace.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .top) { WFHairline() }
    }
}

/// A web link the size of a row's hint.
struct SettingsPageLink: View {
    let title: String
    let destination: URL
    @Environment(\.colorScheme) private var colorScheme

    init(_ title: String, destination: URL) {
        self.title = title
        self.destination = destination
    }

    var body: some View {
        Link(destination: destination) {
            Text(title)
                .font(.system(size: SettingsPageStyle.hintSize, weight: .medium))
                .foregroundStyle(ThemePalette.linkText(colorScheme))
        }
        .buttonStyle(.link)
        .help(destination.host ?? destination.absoluteString)
    }
}

private extension View {
    func settingsPageRow() -> some View {
        padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
            .overlay(alignment: .top) { WFHairline() }
    }
}
