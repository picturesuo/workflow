import AppKit
import SwiftUI

/// A thin strip that resizes the pane on its right by dragging, with the
/// resize pointer over it.
///
/// It is an AppKit view rather than a SwiftUI drag gesture because the
/// strip moves with the pane while the drag runs, and hides with it: it
/// measures the drag in window coordinates from where the mouse went down,
/// so neither the move nor SwiftUI rebuilding the pane ends the drag.
struct PaneResizeHandle: NSViewRepresentable {
    /// The total horizontal drag so far, in points, positive to the right.
    var onChanged: (CGFloat) -> Void
    var onEnded: (CGFloat) -> Void
    var accessibilityLabel: String

    func makeNSView(context: Context) -> HandleView {
        let view = HandleView()
        view.handle = self
        return view
    }

    func updateNSView(_ view: HandleView, context: Context) {
        view.handle = self
        view.setAccessibilityLabel(accessibilityLabel)
    }

    final class HandleView: NSView {
        var handle: PaneResizeHandle?
        private var startX: CGFloat?

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        // The main window moves by its background, and a view that is not
        // opaque lets a drag on it move the window; this strip resizes.
        override var mouseDownCanMoveWindow: Bool { false }

        override func mouseDown(with event: NSEvent) {
            startX = event.locationInWindow.x
        }

        override func mouseDragged(with event: NSEvent) {
            guard let startX else { return }
            handle?.onChanged(event.locationInWindow.x - startX)
        }

        override func mouseUp(with event: NSEvent) {
            guard let startX else { return }
            self.startX = nil
            handle?.onEnded(event.locationInWindow.x - startX)
        }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .splitter }
    }
}

/// What the View menu's Show Inspector item acts on: the focused main
/// window's inspector, where that window shows History with room for it.
struct InspectorCommand {
    var isShown: Bool
    var toggle: () -> Void
}

private struct InspectorCommandKey: FocusedValueKey {
    typealias Value = InspectorCommand
}

extension FocusedValues {
    var inspectorCommand: InspectorCommand? {
        get { self[InspectorCommandKey.self] }
        set { self[InspectorCommandKey.self] = newValue }
    }
}

/// View > Show Inspector, Option-Command-I, the macOS shortcut for an
/// inspector pane. Disabled where no window can show it.
struct InspectorMenuItem: View {
    @FocusedValue(\.inspectorCommand) private var command

    var body: some View {
        Button(command?.isShown == true ? "Hide Inspector" : "Show Inspector") { command?.toggle() }
            .keyboardShortcut("i", modifiers: [.command, .option])
            .disabled(command == nil)
    }
}
