import SwiftUI
import UniformTypeIdentifiers

/// The one place on a filter's page that takes finished work: Import… or a
/// drop of many files, each listed with what it taught and the rules it
/// proposed for review.
struct FilterTrainingCard: View {
    let target: FilterTrainingTarget
    @ObservedObject var session: FilterTrainingSession

    @State private var isImporting = false
    @State private var isDropTargeted = false
    @Environment(\.colorScheme) private var colorScheme

    static let title = "Train from finished work"
    static let detail = "Import finished work, typed or dictated. WorkFlow keeps the rules it learns, never the file."

    private var canImport: Bool { session.isLearningEnabled && !session.isBusy && session.ask == nil }

    var body: some View {
        let files = session.files(for: target)
        PageCard(title: Self.title, detail: Self.detail) {
            if !session.isLearningEnabled {
                Text("Learning is off, so finished work can’t train \(target.name) and rules from files aren’t used. Turn it on in Learn.")
                    .font(.caption)
                    .foregroundStyle(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let ask = session.ask, ask.target.key == target.key {
                askPanel(ask)
            }
            if let activity = session.activity, activity.targetKey == target.key {
                activityRow(activity)
            }
            elsewhereRow
            ForEach(Array((session.notices[target.key] ?? []).enumerated()), id: \.offset) { _, notice in
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            dropArea
            ForEach(files) { file in
                fileRow(file)
            }
            disclosureRow
        }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: DocumentTextExtractor.supportedTypes,
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result { session.importFiles(urls, into: target) }
        }
    }

    // MARK: Parts

    private var dropArea: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.doc")
                .font(.system(size: 14, weight: FilterSymbol.weight))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Drop PDF, Word, OpenDocument, RTF, text, or Markdown files")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("Import…") { isImporting = true }
                .controlSize(.small)
                .disabled(!canImport)
                .help("Choose one or more files of finished work")
                .accessibilityLabel("Import finished work to train \(target.name)")
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .overlay(
            RoundedRectangle(cornerRadius: WFRadius.panel, style: .continuous)
                .strokeBorder(
                    Color.secondary.opacity(isDropTargeted ? 0.7 : 0.35),
                    style: StrokeStyle(lineWidth: isDropTargeted ? 2 : 1, dash: [5, 3])
                )
        )
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            guard canImport, !providers.isEmpty else { return false }
            Task { await Self.receive(providers, into: target, session: session) }
            return true
        }
    }

    /// Imports every dropped file at once.
    @MainActor
    static func receive(_ providers: [NSItemProvider], into target: FilterTrainingTarget, session: FilterTrainingSession) async {
        var urls: [URL] = []
        for provider in providers {
            if let url = await provider.loadedURL() { urls.append(url) }
        }
        session.importFiles(urls, into: target)
    }

    private func askPanel(_ ask: FilterTrainingSession.Ask) -> some View {
        let provider = ask.destination.summary
        return VStack(alignment: .leading, spacing: 8) {
            Text("Send finished work to \(provider)?")
                .font(.callout.weight(.semibold))
            Text("To propose rules, WorkFlow sends the first \((FilterTrainingPrompt.partLength * FilterTrainingPrompt.maximumParts).formatted()) characters of each file to \(provider), in parts of up to \(FilterTrainingPrompt.partLength.formatted()). Matching your dictations sends only short edits, as Learn does. WorkFlow remembers a yes for this provider.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            WrappingRow(spacing: 6) {
                Button("Send and propose rules") { session.answer(.send) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .accessibilityLabel("Send finished work to \(provider) and propose rules")
                Button("Only match my dictations") { session.answer(.matchOnly) }
                    .controlSize(.small)
                    .accessibilityLabel("Only match my dictations, sending no file text")
                Button("Cancel") { session.answer(.cancel) }
                    .controlSize(.small)
                    .accessibilityLabel("Don’t import these files")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ThemePalette.chipFill(colorScheme), in: RoundedRectangle(cornerRadius: WFRadius.panel, style: .continuous))
    }

    /// Imports run one at a time across filters, so this card's Import waits
    /// while another filter trains or its question waits; this says which.
    @ViewBuilder
    private var elsewhereRow: some View {
        if let ask = session.ask, ask.target.key != target.key {
            elsewhere("\(ask.target.name) is waiting for your answer about sending finished work. Import here after you answer it.") {
                Button("Cancel") { session.answer(.cancel) }
                    .controlSize(.small)
                    .accessibilityLabel("Don’t import the files waiting for \(ask.target.name)")
            }
        } else if let activity = session.activity, activity.targetKey != target.key {
            elsewhere("Training \(activity.targetName) from \(activity.fileName). Import here when it finishes.") {
                Button("Cancel") { session.cancel() }
                    .controlSize(.small)
                    .accessibilityLabel("Stop training \(activity.targetName)")
            }
        }
    }

    private func elsewhere<Cancel: View>(_ text: String, @ViewBuilder cancel: () -> Cancel) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            cancel()
        }
        .accessibilityElement(children: .contain)
    }

    private func activityRow(_ activity: FilterTrainingSession.Activity) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            VStack(alignment: .leading, spacing: 1) {
                Text(activity.count > 1 ? "\(activity.fileName) · \(activity.index) of \(activity.count)" : activity.fileName)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(activity.step)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button("Cancel") { session.cancel() }
                .controlSize(.small)
                .accessibilityLabel("Stop training \(target.name)")
        }
        .accessibilityElement(children: .contain)
    }

    private func fileRow(_ file: TrainedFile) -> some View {
        let proposed = file.proposedRules
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "doc.text")
                    .font(.system(size: 12, weight: FilterSymbol.weight))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(file.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(Self.taught(file))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Button("Remove") { session.remove(file) }
                    .controlSize(.small)
                    .help("Removes the file’s rules and what its dictations taught")
                    .accessibilityLabel("Remove \(file.name) and what it taught")
            }
            ForEach(file.approvedRules) { rule in
                ruleRow(rule, approved: true)
            }
            if !proposed.isEmpty {
                HStack(spacing: 6) {
                    Text(proposed.count == 1 ? "1 rule waiting for you" : "\(proposed.count) rules waiting for you")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if proposed.count > 1 {
                        Button("Approve All") { session.approveAll(in: file, target: target) }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                            .accessibilityLabel("Approve every rule from \(file.name)")
                    }
                }
                ForEach(proposed) { rule in
                    ruleRow(rule, approved: false)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(
            RoundedRectangle(cornerRadius: WFRadius.panel, style: .continuous)
                .strokeBorder(ThemePalette.panelBorder(colorScheme), lineWidth: 1)
        )
    }

    private func ruleRow(_ rule: TrainedRule, approved: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: approved ? "checkmark" : "sparkles")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(rule.text)
                .font(.callout)
                .foregroundStyle(approved ? Color.primary : Color.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if approved {
                Button {
                    session.removeRule(rule)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                }
                .buttonStyle(.borderless)
                .help("Stop using this rule")
                .accessibilityLabel("Remove rule: \(rule.text)")
            } else {
                Button("Approve") { session.approve(rule, in: target) }
                    .controlSize(.small)
                    .accessibilityLabel("Approve rule: \(rule.text)")
                Button("Dismiss") { session.removeRule(rule) }
                    .controlSize(.small)
                    .accessibilityLabel("Dismiss rule: \(rule.text)")
            }
        }
    }

    // MARK: Words

    /// "Dec 10, 2026 · Taught 2 rules and 1 learned preference · read 9,000 characters, matched 2 dictations"
    static func taught(_ file: TrainedFile) -> String {
        var taught: [String] = []
        let rules = file.approvedRules.count
        if rules > 0 { taught.append(rules == 1 ? "1 rule" : "\(rules) rules") }
        let preferences = file.contributions.count
        if preferences > 0 { taught.append(preferences == 1 ? "1 learned preference" : "\(preferences) learned preferences") }
        let matched = file.matchedDictations == 1 ? "1 dictation" : "\(file.matchedDictations) dictations"
        return [
            file.importedAt.formatted(date: .abbreviated, time: .omitted),
            taught.isEmpty ? "Taught nothing yet" : "Taught " + taught.joined(separator: " and "),
            "read \(file.characters.formatted()) characters, matched \(matched)"
                + (file.partsSent == 0 ? ", sent no text" : ""),
        ].joined(separator: " · ")
    }

    private var disclosureRow: some View {
        let destination = session.destination
        let remembered = !destination.isOnThisMac && session.sendsWithoutAsking(to: destination)
        let text = if destination.isOnThisMac {
            "Files are read on this Mac, and \(destination.summary) runs here too. Only rules you approve change cleanup."
        } else if remembered {
            "Files are read on this Mac. You said yes to sending finished work to \(destination.summary), so each file’s first parts go there to propose rules, and matching sends short edits from your dictations, as Learn does. Only rules you approve change cleanup."
        } else {
            "Files are read on this Mac. Matching sends only short edits from your dictations to \(destination.summary), as Learn does; after you say yes, each file’s first parts go there to propose rules. Only rules you approve change cleanup."
        }
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if remembered {
                Button("Ask Before Sending") { session.askBeforeSending() }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Ask again before finished work goes to \(destination.summary)")
                    .accessibilityLabel("Ask before sending finished work to \(destination.summary)")
            }
        }
    }
}
