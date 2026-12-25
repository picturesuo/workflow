import SwiftUI

/// The words each speaking-versus-typing surface shows, kept apart from the
/// views so tests read exactly what a person reads.
struct SpeakingPresentation: Equatable {
    let summary: SpeakingSummary
    let typingWPM: Double

    init(summary: SpeakingSummary, typingWPM: Double) {
        self.summary = summary
        self.typingWPM = SpeakingEfficiency.clampedTypingWPM(typingWPM)
    }

    var hasComparisons: Bool { !summary.counted.isEmpty }

    /// "≈930 min saved · 4.6× faster", or nil when nothing can be compared.
    var headline: String? { SpeakingFormat.headline(summary.counted, typingWPM: typingWPM) }

    /// The sidebar's row: the time saved, and how many times faster at the
    /// right, like History's count.
    var sidebarFigures: (title: String, trailing: String?)? {
        guard let text = stripText else { return nil }
        guard let ratio = summary.counted.speedup(atWPM: typingWPM) else {
            let words = text.replacingOccurrences(of: "This month: ", with: "")
            return (words.prefix(1).uppercased() + words.dropFirst(), nil)
        }
        let speed = SpeakingFormat.speedup(ratio).prefix { $0 != " " }
        return (SpeakingFormat.saved(summary.counted.savedSeconds(atWPM: typingWPM)), String(speed))
    }

    /// What the sidebar's row says aloud, or nil when there is nothing to say.
    var stripText: String? {
        if let headline {
            return "This month: \(headline)"
        }
        // Dictations from before active speech was measured are never shown as zero.
        guard summary.exclusions[.speechNotMeasured, default: 0] > 0 else { return nil }
        return "This month: time saved counts from your next dictation"
    }

    var savedDetail: String {
        let counted = summary.counted
        return "Typing the \(SpeakingFormat.words(counted.spokenWords)) you said in \(SpeakingFormat.dictations(counted.count)) at \(SpeakingFormat.wpm(typingWPM)) would take about \(SpeakingFormat.minutes(counted.typingSeconds(atWPM: typingWPM))); you spoke them in \(SpeakingFormat.minutes(counted.activeSpeechSeconds)) of active speech."
    }

    /// Present only when some History rows this month are not in the figures.
    var notCounted: String? {
        guard summary.excludedCount > 0 else { return nil }
        return "Not counted: " + exclusionLines.map { "\($0.label): \($0.count.formatted())" }.joined(separator: " · ")
    }

    var emptyDetail: String {
        if summary.exclusions[.speechNotMeasured, default: 0] > 0 {
            return "Dictations from before WorkFlow measured active speech aren’t counted. Your next dictation starts the count."
        }
        guard summary.excludedCount > 0 else { return "Dictate something and the comparison appears here." }
        return "Nothing this month can be compared yet."
    }

    /// Excluded rows by reason, in a stable order, zero counts left out.
    var exclusionLines: [(label: String, count: Int)] {
        SpeakingExclusion.allCases.compactMap { reason in
            guard let count = summary.exclusions[reason], count > 0 else { return nil }
            return (SpeakingFormat.exclusion(reason), count)
        }
    }

    static let method: [String] = [
        "Active speech is the time the speech detector on this Mac heard you talking. Pauses longer than about a quarter second, thinking, reading, and waiting for the text aren’t counted.",
        "Typing time is the words the recognizer heard ÷ the assumed typing speed. Cleanup that lengthens or shortens the text doesn’t change it.",
        "Time saved is typing time − active speech, in minutes. It can be negative.",
        "× faster is total typing time ÷ total active speech for the same dictations; totals are added up before dividing, never averaged per dictation.",
        "It’s an estimate: the detector can count other voices or a steady hum as speech and can miss whispers. Editing isn’t measured. Meetings, imports, failures, and dictations without measured active speech are left out, and a regenerated dictation keeps its first figures.",
    ]
}

/// The Settings page's This month group: the time saved, and how it is
/// calculated.
struct MonthSettingsSection: View {
    @ObservedObject var viewModel: SettingsViewModel
    @State private var showsMethod = false

    private var presentation: SpeakingPresentation {
        SpeakingPresentation(summary: viewModel.speakingSummary, typingWPM: SpeakingEfficiency.defaultTypingWPM)
    }

    var body: some View {
        SettingsPageSection(group: .month) {
            SettingsPageRow(
                presentation.headline ?? "No dictations to compare yet",
                hint: presentation.hasComparisons
                    ? "Against typing at \(Int(presentation.typingWPM)) words a minute."
                    : presentation.emptyDetail
            ) {
                Button(showsMethod ? "Hide" : "How it’s calculated") { showsMethod.toggle() }
                    .accessibilityLabel("How it’s calculated")
                    .accessibilityValue(showsMethod ? "Shown" : "Hidden")
            }
            if showsMethod {
                VStack(alignment: .leading, spacing: WFSpace.sm) {
                    ForEach(methodLines, id: \.self) { Text($0) }
                }
                .font(.system(size: SettingsPageStyle.hintSize))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task { await viewModel.refreshSpeakingSummary() }
        // A dictation's active speech is measured just after it is saved.
        .onReceive(NotificationCenter.default.publisher(for: RecordingStore.recordingsDidUpdateNotification)) { _ in
            Task { await viewModel.refreshSpeakingSummary() }
        }
    }

    private var methodLines: [String] {
        (presentation.hasComparisons ? [presentation.savedDetail] : [])
            + SpeakingPresentation.method
            + [presentation.notCounted].compactMap { $0 }
    }
}

/// The month's time saved at the foot of the main window's sidebar, drawn as
/// one more sidebar row; it opens the Settings page's This month group.
struct SpeakingSummaryStrip: View {
    let presentation: SpeakingPresentation
    let onOpenDetails: () -> Void

    var body: some View {
        if let text = presentation.stripText, let figures = presentation.sidebarFigures {
            Button(action: onOpenDetails) {
                SidebarRowLabel(title: figures.title, trailing: figures.trailing, wrapsTitle: figures.trailing == nil)
            }
            .buttonStyle(.plain)
            .help("\(text). Estimated active speech compared with typing at \(SpeakingFormat.wpm(presentation.typingWPM)); pauses and waiting for text aren’t counted.")
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(text)
            .accessibilityHint("Opens This month in Settings")
            // Ignoring the children replaces the button's own element, press included.
            .accessibilityAction(.default, onOpenDetails)
        }
    }
}
