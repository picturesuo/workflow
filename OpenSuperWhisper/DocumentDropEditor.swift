import AppKit
import SwiftUI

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
