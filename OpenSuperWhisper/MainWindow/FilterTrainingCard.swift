import SwiftUI
import UniformTypeIdentifiers

/// The one place on a filter's page that takes finished work: Choose file…
/// or a drop of many files, each listed with what it taught and the rules
/// it suggested for Keep or Skip.
struct FilterTrainingCard: View {
    let target: FilterTrainingTarget
    @ObservedObject var session: FilterTrainingSession
    var onLearn: (() -> Void)?

    @State private var isDropTargeted = false
    @Environment(\.colorScheme) private var colorScheme

    private var canImport: Bool { session.isLearningEnabled && !session.isBusy && session.ask == nil }

    var body: some View {
        let files = session.files(for: target)
        VStack(alignment: .leading, spacing: 10) {
            DisclosureGroup {
                dropArea.padding(.top, 8)
                if let onLearn {
                    Button("Paste in Learn", action: onLearn)
                        .buttonStyle(.link)
                        .padding(.top, 4)
                }
            } label: {
                Text("Teach from file").font(.title3.weight(.semibold))
            }
            if !session.isLearningEnabled {
                Text("Learning is off, so finished work can’t train \(target.name) and rules from files aren’t used. Turn it on in Learn.")
                    .font(.body)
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
                    .font(.body)
                    .foregroundStyle(ThemePalette.caution(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(files) { file in
                fileRow(file)
            }
            disclosureRow
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsSurface()
    }

    private func chooseFiles() {
        FilePicker.chooseDocuments { urls in
            guard !urls.isEmpty else { return }
            session.importFiles(urls, into: target)
        }
    }

    // MARK: Parts

    private var dropArea: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.doc")
                .font(.system(size: 14, weight: FilterSymbol.weight))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Drop finished writing here")
                .font(.body)
            Spacer(minLength: 4)
            Button("Choose file…", action: chooseFiles)
                .disabled(!canImport)
                .help("Choose one or more files of finished writing")
                .accessibilityLabel("Choose finished writing to teach \(target.name)")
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
                .font(.body)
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
                .font(.body)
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
                    .font(.body)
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
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Button("Remove") { session.remove(file) }
                    .controlSize(.small)
                    .help("Removes the file’s rules and what its dictations taught")
                    .accessibilityLabel("Remove \(file.name) and what it taught")
            }
            if !proposed.isEmpty {
                HStack(spacing: 6) {
                    Text(proposed.count == 1 ? "1 suggested rule" : "\(proposed.count) suggested rules")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if proposed.count > 1 {
                        Button("Keep All") { session.approveAll(in: file, target: target) }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                            .accessibilityLabel("Keep every rule from \(file.name)")
                    }
                }
                ForEach(proposed) { rule in
                    ruleRow(rule)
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

    /// A suggested rule, for Keep or Skip. Kept rules are listed under Rules.
    private func ruleRow(_ rule: TrainedRule) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(rule.text)
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Keep") { session.approve(rule, in: target) }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .accessibilityLabel("Keep rule: \(rule.text)")
            Button("Skip") { session.removeRule(rule) }
                .controlSize(.small)
                .accessibilityLabel("Skip rule: \(rule.text)")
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

    /// The card's one line on what leaves this Mac. A remembered yes can be
    /// taken back here; until then each import asks first.
    private var disclosureRow: some View {
        let destination = session.destination
        let remembered = !destination.isOnThisMac && session.sendsWithoutAsking(to: destination)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            PrivacyLineText(text: remembered
                            ? "Sends excerpts to \(destination.summary) without asking."
                            : FilterPrivacyLine.teach(destination), font: .body)
                .frame(maxWidth: .infinity, alignment: .leading)
            if remembered {
                Button("Ask Before Sending") { session.askBeforeSending() }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Ask again before finished writing goes to \(destination.summary)")
                    .accessibilityLabel("Ask before sending finished writing to \(destination.summary)")
            }
        }
    }
}
