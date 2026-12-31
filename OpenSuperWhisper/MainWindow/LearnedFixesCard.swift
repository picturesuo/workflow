import SwiftUI

/// Learn's list of the small fixes WorkFlow learned from what the person
/// kept after a paste, newest first, each with Undo.
struct LearnedFixesCard: View {
    @ObservedObject var fixes: LearnedFixes
    let isOn: Bool
    var openSettings: () -> Void = {}
    @State private var showsAll: Bool

    init(fixes: LearnedFixes, isOn: Bool, openSettings: @escaping () -> Void = {}, showsAll: Bool = false) {
        self.fixes = fixes
        self.isOn = isOn
        self.openSettings = openSettings
        _showsAll = State(initialValue: showsAll)
    }

    /// Fixes shown before Show all.
    static let shown = 3

    var body: some View {
        PageCard(title: "Learned from your fixes", detail: detail) {
            if fixes.state.fixes.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: WFSpace.sm) {
                    Text(isOn ? Self.waitingText : Self.offText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !isOn { Button("Open Settings", action: openSettings) }
                }
            } else {
                let all = fixes.state.fixes
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array((showsAll ? all : Array(all.prefix(Self.shown))).enumerated()), id: \.element.id) { index, fix in
                        if index > 0 { Divider().padding(.vertical, 8) }
                        row(fix)
                    }
                    if all.count > Self.shown {
                        Button(showsAll ? "Show fewer" : "Show all \(all.count)") { showsAll.toggle() }
                            .buttonStyle(.link)
                            .padding(.top, 8)
                    }
                }
            }
        }
    }

    static let offText = "Turn on Learn from what you change after a paste to have small fixes you repeat made for you."
    static let waitingText = "Nothing learned yet. A name you fix once, or a word you change the same way 3 times, shows up here."

    private var detail: String? {
        guard !fixes.state.fixes.isEmpty else { return nil }
        let done = fixes.state.repeatFixesDone
        let made = done == 1 ? "1 repeat fix done for you" : "\(done) repeat fixes done for you"
        return isOn ? made : "\(made). Off in Settings, Dictation, so none are made now."
    }

    private func row(_ fix: LearnedFix) -> some View {
        HStack(alignment: .top, spacing: WFSpace.sm) {
            VStack(alignment: .leading, spacing: 4) {
                Text(fix.summary)
                    .font(.body.weight(.medium))
                    .foregroundStyle(fix.isOff ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(fix.isOff ? "Off: you changed it back twice" : seen(fix.times))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !fix.before.isEmpty || !fix.after.isEmpty {
                    Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 2) {
                        GridRow {
                            Text("Before").foregroundStyle(.secondary)
                            Text(fix.before).foregroundStyle(fix.isOff ? .secondary : .primary).textSelection(.enabled)
                        }
                        GridRow {
                            Text("After").foregroundStyle(.secondary)
                            Text(fix.after).foregroundStyle(fix.isOff ? .secondary : .primary).textSelection(.enabled)
                        }
                    }
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // On an off row the same button reads Remove: it does not turn the
            // fix back on.
            Button(fix.isOff ? "Remove" : "Undo") { fixes.undo(fix) }
                .help(fix.isOff ? "Remove this fix. It won’t be learned again by itself." : "Stop making this fix. It won’t be learned again by itself.")
                .accessibilityLabel("\(fix.isOff ? "Remove" : "Undo") fix: \(fix.summary)")
        }
        .accessibilityElement(children: .contain)
    }

    private func seen(_ times: Int) -> String {
        times == 1 ? "Seen in 1 dictation" : "Seen in \(times) dictations"
    }
}
