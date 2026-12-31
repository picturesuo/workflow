import SwiftUI

/// Learn's list of the small fixes WorkFlow learned from what the person
/// kept after a paste, each with Undo.
struct LearnedFixesCard: View {
    @ObservedObject var fixes: LearnedFixes
    let isOn: Bool

    var body: some View {
        PageCard(title: "Learned from your fixes", detail: detail) {
            if fixes.state.fixes.isEmpty {
                Text(isOn ? Self.waitingText : Self.offText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(fixes.state.fixes.enumerated()), id: \.element.id) { index, fix in
                        if index > 0 { Divider().padding(.vertical, 8) }
                        row(fix)
                    }
                }
            }
        }
    }

    static let offText = "Turn on Learn from what you change after a paste in Settings, Dictation. A name you fix once, or a word you change the same way 3 times, is then fixed for you, on this Mac with no AI."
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
                    .fixedSize(horizontal: false, vertical: true)
                Text(fix.isOff ? "Off: you changed it back twice" : seen(fix.times))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 2) {
                    GridRow {
                        Text("Before").foregroundStyle(.secondary)
                        Text(fix.before).textSelection(.enabled)
                    }
                    GridRow {
                        Text("After").foregroundStyle(.secondary)
                        Text(fix.after).textSelection(.enabled)
                    }
                }
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            }
            .opacity(fix.isOff ? 0.6 : 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Undo") { fixes.undo(fix) }
                .help("Stop making this fix. It won’t be learned again by itself.")
                .accessibilityLabel("Undo fix: \(fix.summary)")
        }
        .accessibilityElement(children: .contain)
    }

    private func seen(_ times: Int) -> String {
        times == 1 ? "You made it in 1 dictation" : "You made it in \(times) dictations"
    }
}
