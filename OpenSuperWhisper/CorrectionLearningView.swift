import SwiftUI

/// What one built-in or saved filter learned from finished writing: each
/// preference to switch off or delete, those kept but not applied, and a
/// reset for this filter alone.
struct LearnedPreferencesList: View {
    let target: LearningTarget
    @ObservedObject var session: CorrectionLearningSession
    @AppStorage private var preferencesData: Data
    @AppStorage private var learningEnabled: Bool
    @State private var isConfirmingReset = false
    /// The preference a full Vocabulary last refused. Kept here because the
    /// session, and its notice, outlive the page.
    @State private var refusedID: UUID?
    @Environment(\.colorScheme) private var colorScheme
    private let defaults: UserDefaults

    init(target: LearningTarget, session: CorrectionLearningSession, defaults: UserDefaults = .standard) {
        self.target = target
        self.session = session
        _preferencesData = AppStorage(wrappedValue: Data(), LearnedPreferenceStore.dataKey, store: defaults)
        _learningEnabled = AppStorage(wrappedValue: true, LearnedPreferenceStore.enabledKey, store: defaults)
        self.defaults = defaults
    }

    private var viewedTarget: LearningTarget { target }

    private var preferences: [LearnedPreference] {
        LearnedPreferenceStore.preferences(from: preferencesData).filter { $0.target == target }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Learned from your writing")
                    .font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Reset \(viewedTarget.displayName)…", role: .destructive) {
                    isConfirmingReset = true
                }
                .disabled(preferences.isEmpty || session.isBusy)
            }

            if !learningEnabled {
                Text("Learning is off: nothing is learned or applied. Your learned preferences are kept for when you turn it back on.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            let applied = preferences.filter { $0.inactivity == nil }
            let retained = preferences.filter { $0.inactivity != nil }
            if preferences.isEmpty {
                Text("Nothing learned for \(viewedTarget.isFilter ? "the \(viewedTarget.displayName) filter" : viewedTarget.displayName) yet.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            ForEach(applied) { preference in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Toggle("", isOn: Binding(
                        get: { preference.isEnabled },
                        set: { LearnedPreferenceStore.setEnabled(preference.id, $0, in: defaults) }
                    ))
                    .labelsHidden()
                    .accessibilityLabel("Use learned preference: \(preference.instruction)")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(preference.instruction)
                            .font(.callout)
                            .foregroundColor(preference.isEnabled && learningEnabled ? .primary : .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(detail(for: preference))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    deleteButton(preference)
                }
            }

            if !retained.isEmpty {
                Text("Not applied: learned before WorkFlow stopped learning these on its own")
                    .font(.caption.weight(.medium))
                    .foregroundColor(.secondary)
                    .padding(.top, 4)
                ForEach(retained) { preference in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(preference.instruction)
                                .font(.callout)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(preference.inactivity == .wordChange
                                 ? "A word swapped for another can change a fact or a name. Move it to Vocabulary if WorkFlow always mishears it."
                                 : "This word is often part of what you mean, as in “I like it”, so WorkFlow doesn’t remove it on its own.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if refusedID == preference.id, let notice = session.vocabularyNotice {
                                Text(notice)
                                    .font(.caption)
                                    .foregroundColor(ThemePalette.caution(colorScheme))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer()
                        if preference.inactivity == .wordChange {
                            Button("Move to Vocabulary") {
                                session.moveToVocabulary(preference)
                                refusedID = session.vocabularyNotice == nil ? nil : preference.id
                            }
                            .controlSize(.small)
                            .accessibilityLabel("Move to Vocabulary: \(preference.instruction)")
                        }
                        deleteButton(preference)
                    }
                }
            }
        }
        .confirmationDialog(
            "Reset what WorkFlow learned for \(target.displayName)?",
            isPresented: $isConfirmingReset
        ) {
            Button("Reset \(target.displayName)", role: .destructive) {
                LearnedPreferenceStore.reset(target, in: defaults)
            }
        } message: {
            Text("Other filters keep what they learned, and saved filter instructions stay as they are.")
        }
    }

    private func deleteButton(_ preference: LearnedPreference) -> some View {
        Button(role: .destructive) {
            LearnedPreferenceStore.delete(preference.id, in: defaults)
        } label: {
            Image(systemName: "trash")
        }
        .buttonStyle(.plain)
        .help("Delete this learned preference")
        .accessibilityLabel("Delete learned preference: \(preference.instruction)")
    }

    private func detail(for preference: LearnedPreference) -> String {
        var parts = [preference.origin.label, "\(preference.evidence.count) \(preference.evidence.count == 1 ? "edit" : "edits")"]
        let sources = preference.sourceRecordingIDs
        if !sources.isEmpty {
            parts.append("\(sources.count) \(sources.count == 1 ? "dictation" : "dictations")")
            let missing = sources.filter(session.missingSources.contains).count
            if missing > 0 { parts.append("\(missing) no longer in History") }
        }
        if preference.fromLegacyOnly { parts.append("legacy History only") }
        return parts.joined(separator: " · ")
    }
}

/// A plain-text editor that hands dropped files to `onFileDrop` instead of
/// inserting their paths, so a PDF dropped on the document is read as text.
struct DocumentDropEditor: NSViewRepresentable {
    /// Set on the text view itself: SwiftUI's label on a representable reaches
    /// the hosted NSTextView only some of the time, so VoiceOver could find it unnamed.
    let label: String
    @Binding var text: String
    var isEditable: Bool
    @Binding var isDropTargeted: Bool
    var onFileDrop: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = FileDropTextView()
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = .preferredFont(forTextStyle: .title3)
        textView.textColor = .labelColor
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 0, height: 4)
        textView.delegate = context.coordinator
        textView.string = text
        textView.registerForDraggedTypes([.fileURL])
        textView.setAccessibilityLabel(label)
        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? FileDropTextView else { return }
        if textView.string != text { textView.string = text }
        textView.isEditable = isEditable
        textView.isSelectable = true
        textView.onTargetChange = { targeted in
            if context.coordinator.parent.isDropTargeted != targeted { context.coordinator.parent.isDropTargeted = targeted }
        }
        textView.onFileDrop = isEditable ? { context.coordinator.parent.onFileDrop($0) } : nil
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: DocumentDropEditor

        init(_ parent: DocumentDropEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
        }
    }
}

final class FileDropTextView: NSTextView {
    var onFileDrop: (([URL]) -> Void)?
    var onTargetChange: ((Bool) -> Void)?

    static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !Self.fileURLs(on: sender.draggingPasteboard).isEmpty else { return super.draggingEntered(sender) }
        onTargetChange?(onFileDrop != nil)
        return onFileDrop == nil ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !Self.fileURLs(on: sender.draggingPasteboard).isEmpty else { return super.draggingUpdated(sender) }
        return onFileDrop == nil ? [] : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onTargetChange?(false)
        super.draggingExited(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard !Self.fileURLs(on: sender.draggingPasteboard).isEmpty else { return super.prepareForDragOperation(sender) }
        return onFileDrop != nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = Self.fileURLs(on: sender.draggingPasteboard)
        guard !urls.isEmpty else { return super.performDragOperation(sender) }
        onTargetChange?(false)
        guard let onFileDrop else { return false }
        onFileDrop(urls)
        return true
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        if let sender, !Self.fileURLs(on: sender.draggingPasteboard).isEmpty { return }
        super.concludeDragOperation(sender)
    }
}
