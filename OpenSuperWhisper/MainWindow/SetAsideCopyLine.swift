import Combine
import SwiftUI

/// One line on a list's page while a copy WorkFlow could not fully read is
/// set aside, with a way to save it and a way to delete it.
struct SetAsideCopyLine: View {
    /// What the list holds, such as "words".
    let entries: String
    @StateObject private var copies: Shown
    /// What the confirmation is about; Delete removes exactly this.
    @State private var toDelete: SetAsideCopies?
    @State private var isConfirming = false
    @State private var saveError: String?

    init(entries: String, listKeys: [String], defaults: UserDefaults = .standard) {
        self.entries = entries
        _copies = StateObject(wrappedValue: Shown(listKeys: listKeys, defaults: defaults))
    }

    /// Kept outside the body, because SwiftUI delivers nothing to a view that
    /// shows nothing, and a copy can be set aside while the page is open.
    private final class Shown: ObservableObject {
        let listKeys: [String]
        let defaults: UserDefaults
        @Published private(set) var exist: Bool
        private var changes: AnyCancellable?

        init(listKeys: [String], defaults: UserDefaults) {
            self.listKeys = listKeys
            self.defaults = defaults
            exist = SetAsideCopies(of: listKeys, in: defaults) != nil
            changes = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    guard let self, (self.read() != nil) != self.exist else { return }
                    self.exist.toggle()
                }
        }

        func read() -> SetAsideCopies? { SetAsideCopies(of: listKeys, in: defaults) }
    }

    static func message(_ entries: String) -> String {
        "Some \(entries) could not be read. A copy of the list was set aside."
    }

    var body: some View {
        Group {
            if copies.exist {
                SettingsGroup {
                    SettingsRow(title: Self.message(entries), detail: saveError) {
                        HStack(spacing: WFSpace.sm) {
                            Button("Save…", action: save)
                                .accessibilityLabel("Save the copy of your \(entries)")
                            Button("Delete…") {
                                toDelete = copies.read()
                                isConfirming = toDelete != nil
                            }
                            .accessibilityLabel("Delete the copy of your \(entries)")
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
        .alert("Delete the Copy?", isPresented: $isConfirming) {
            Button("Delete", role: .destructive) { toDelete?.delete() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The \(entries) WorkFlow could not read are only in this copy. Your current list stays as it is.")
        }
    }

    private func save() {
        guard let copies = copies.read() else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "WorkFlow-\(entries.replacingOccurrences(of: " ", with: "-"))-copy.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try copies.file().write(to: url, options: .atomic)
            saveError = nil
        } catch {
            saveError = "Not saved: \(error.localizedDescription)"
        }
    }
}
