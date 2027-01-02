import SwiftUI

/// Learn's one button for the person's own AI: untick what it may not see,
/// copy the text, paste its answer, and keep or skip each change.
struct AISetupSheet: View {
    @StateObject private var session: AISetupSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var showsAllApps = false
    @State private var showsAllFilters = false

    private let height: CGFloat

    init(session: @autoclosure @escaping () -> AISetupSession, height: CGFloat = AISetupSheet.size.height) {
        _session = StateObject(wrappedValue: session())
        self.height = height
    }

    static let size = CGSize(width: 680, height: 640)
    static let neverIncluded = "Never included: audio, password fields, any dictation that looks like it holds a key, "
        + "window titles, the rest of the text box, and 1 in 4 changes, kept back to score rules later."
    static let switchOff = "No changed dictations. To save them, turn on Learn from what you change after a paste in Settings."
    /// Apps or filters listed before Show all. An unticked one always shows.
    static let listed = 8

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: WFSpace.sm) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Set up with your AI")
                        .font(WFType.title)
                        .accessibilityAddTraits(.isHeader)
                    Text("Your AI sees only what is ticked. Nothing changes until you press Keep.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: WFSpace.sm)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(WFSpace.lg)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: WFSpace.lg) {
                    choicesCard
                    copyCard
                    answerCard
                }
                .padding(WFSpace.lg)
            }
        }
        .frame(width: Self.size.width, height: height)
        .background(ThemePalette.contentBackground(colorScheme))
        .task { await session.load() }
    }

    // MARK: 1

    private var choicesCard: some View {
        PageCard(title: "1. What your AI may see") {
            HStack(alignment: .top, spacing: WFSpace.lg) {
                choiceList(
                    "Apps", session.share.apps, unticked: session.choices.apps, showsAll: $showsAllApps, set: session.setApp
                )
                choiceList(
                    "Filters", session.share.filters, unticked: session.choices.filters, showsAll: $showsAllFilters, set: session.setFilter
                )
            }
            Text(Self.neverIncluded)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func choiceList(
        _ title: String, _ all: [AIShare.Choice], unticked: Set<String>, showsAll: Binding<Bool>,
        set: @escaping (String, Bool) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(WFType.sectionLabel)
                .accessibilityAddTraits(.isHeader)
            if all.isEmpty {
                Text(session.historyError ?? (session.savesChanges ? "No changed dictations yet." : Self.switchOff))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(all.enumerated().filter { showsAll.wrappedValue || $0.offset < Self.listed || unticked.contains($0.element.id) }.map(\.element)) { choice in
                HStack(spacing: WFSpace.sm) {
                    Toggle(isOn: Binding(get: { !unticked.contains(choice.id) }, set: { set(choice.id, $0) })) {
                        Text(choice.name).lineLimit(1).truncationMode(.middle).help(choice.name)
                    }
                    .toggleStyle(.checkbox)
                    .accessibilityLabel("\(title): \(choice.name)")
                    Spacer(minLength: 4)
                    if choice.count > 0 {
                        Text("\(choice.count) changed").foregroundStyle(.secondary).monospacedDigit().fixedSize()
                    }
                }
            }
            if all.count > Self.listed {
                Button(showsAll.wrappedValue ? "Show fewer" : "Show all \(all.count)") { showsAll.wrappedValue.toggle() }
                    .buttonStyle(.link)
                    .accessibilityLabel(showsAll.wrappedValue ? "Show fewer \(title.lowercased())" : "Show all \(all.count) \(title.lowercased())")
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    // MARK: 2

    private var copyCard: some View {
        PageCard(title: "2. Copy this and send it to your AI") {
            HStack(spacing: WFSpace.md) {
                Button("Copy prompt") { session.copyPrompt() }
                    .buttonStyle(.borderedProminent)
                let count = session.share.dictations.count
                Text("\(count) \(count == 1 ? "dictation" : "dictations"), \(session.share.text.count.formatted()) characters")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                if session.copiedText == session.share.text {
                    Label("Copied", systemImage: "checkmark").foregroundStyle(.secondary)
                }
            }
            ReadOnlyText(text: session.share.text, label: "Text to copy")
                .frame(height: 190)
                .background(ThemePalette.chipFill(colorScheme))
                .clipShape(RoundedRectangle(cornerRadius: WFRadius.panel, style: .continuous))
        }
    }

    // MARK: 3

    private var answerCard: some View {
        PageCard(title: "3. Paste your AI’s answer") {
            HStack(spacing: WFSpace.md) {
                Button("Paste answer") { session.pasteAnswer() }
                if !session.rows.isEmpty {
                    Text(summary).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            if let problem = session.pasteProblem { caution(problem) }
            if !session.note.isEmpty {
                Text("Your AI said: \(session.note)")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if session.unread > 0 {
                caution("Your AI sent \(session.rows.count + session.unread) changes. Only the first \(AISetupAnswer.maximumChanges) were read.")
            }
            ForEach(session.rows) { row in
                Divider()
                rowView(row)
            }
            if !session.removed.isEmpty {
                Divider()
                removedList
            }
        }
    }

    private var summary: String {
        let refused = session.rows.filter { $0.refusal != nil }.count
        let waiting = session.rows.filter { $0.refusal == nil && $0.state == .waiting }.count
        return [waiting > 0 ? "\(waiting) to review" : nil, refused > 0 ? "\(refused) refused" : nil]
            .compactMap { $0 }.joined(separator: ", ")
    }

    private func caution(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(ThemePalette.caution(colorScheme))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func rowView(_ row: AISetupSession.Row) -> some View {
        let name = "\(row.kind?.title ?? "Unknown change"): \(row.filterName)"
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: WFSpace.sm) {
                Text(name)
                    .font(.body.weight(.medium))
                    .foregroundStyle(row.refusal != nil || row.state == .skipped ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if row.proposal != nil { actions(row, name: name) }
            }
            if let refusal = row.refusal { caution("Refused. \(refusal)") }
            if let proposal = row.proposal {
                details(proposal)
                ForEach(proposal.notes, id: \.self, content: caution)
            }
            if !row.why.isEmpty {
                Text("Why: \(row.why)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = row.error { caution(error) }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func actions(_ row: AISetupSession.Row, name: String) -> some View {
        let number = "change \(row.id + 1), \(name)"
        switch row.state {
        case .waiting:
            Button("Keep") { session.keep(row.id) }
                .accessibilityLabel("Keep \(number)")
            Button("Skip") { session.skip(row.id) }
                .accessibilityLabel("Skip \(number)")
        case .skipped, .kept:
            Text(row.state == .skipped ? "Skipped" : "Kept").foregroundStyle(.secondary)
            Button("Undo") { session.undo(row.id) }
                .accessibilityLabel("Undo \(number)")
        }
    }

    /// The rules before and after, or the whole new or removed filter.
    private func details(_ proposal: AISetupProposal) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 4) {
            switch proposal.edit {
            case .rules(_, let before, let after):
                let shown = AISetupProposal.shownRules(before: before, after: after)
                detail("Before", shown.before.isEmpty ? "No such rule" : shown.before.joined(separator: "\n"))
                detail("After", shown.after.isEmpty ? "Rule removed" : shown.after.joined(separator: "\n"))
            case .add(let filter):
                detail("Rules", filter.instructions)
                detail("Based on", filter.baseMode.displayName)
                if !filter.useIn.isEmpty { detail("Used in", filter.useIn.map(\.summary).joined(separator: "\n")) }
            case .remove(let filter):
                detail("Rules", filter.instructions)
            }
        }
        .font(.callout)
    }

    private func detail(_ label: String, _ text: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).fixedSize()
            Text(text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var removedList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Removed")
                .font(WFType.sectionLabel)
                .accessibilityAddTraits(.isHeader)
            ForEach(session.removed) { removed in
                HStack(spacing: WFSpace.sm) {
                    Text(removed.filter.name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Bring back") { session.bringBack(removed.id) }
                        .accessibilityLabel("Bring back \(removed.filter.name)")
                }
            }
            if let error = session.bringBackError { caution(error) }
        }
    }
}

/// Text to read and select. An AppKit view, because a SwiftUI Text lays out
/// a prompt with 200 dictations again on every tick.
private struct ReadOnlyText: NSViewRepresentable {
    let text: String
    let label: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        if let view = scroll.documentView as? NSTextView {
            view.drawsBackground = false
            view.isEditable = false
            view.font = .preferredFont(forTextStyle: .callout)
            view.textColor = .labelColor
            view.textContainerInset = NSSize(width: 6, height: 8)
            view.setAccessibilityLabel(label)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        view.string = text
    }
}
