import AppKit
import UniformTypeIdentifiers

/// Opens the open panel for finished writing as a sheet on the window the
/// press came from.
@MainActor
enum FilePicker {
    static func chooseDocument(_ completion: @escaping (URL?) -> Void) {
        present(multiple: false) { completion($0.first) }
    }

    static func chooseDocuments(_ completion: @escaping ([URL]) -> Void) {
        present(multiple: true, completion)
    }

    private static func present(multiple: Bool, _ completion: @escaping ([URL]) -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = DocumentTextExtractor.supportedTypes
        panel.allowsMultipleSelection = multiple
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            completion(response == .OK ? panel.urls : [])
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }
}
