import SwiftUI

/// Storage: what WorkFlow keeps on this Mac - History's recordings, the
/// speech models no longer in use, and the folders of its earlier names.
struct StorageSettingsView: View {
    @ObservedObject var viewModel: SettingsViewModel
    @State private var showRemoveModelsConfirmation = false
    /// The models the confirmation names; Remove acts on exactly these.
    @State private var modelsToRemove: [SpeechModelStorage.InstalledModel] = []
    @State private var removeError: String?
    var oldFolders = OldAppFolders.standard
    @State private var oldFoldersLeft: OldAppFolders.Leftover?
    /// The folders the confirmation names; Remove acts on exactly these.
    @State private var foldersToRemove: OldAppFolders.Leftover?
    @State private var showRemoveFoldersConfirmation = false
    @State private var removeFoldersError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsPaneHeader(
                title: "Storage",
                subtitle: "Audio and speech models stay on this Mac. With cleanup on, transcript text goes to the provider you pick."
            )
            SettingsGroup(title: "History storage") {
                RecordingStorageSettingsView()
            }
            SettingsGroup(
                title: "Speech models",
                footer: "Download or switch models under Dictation. The model in use is never removed."
            ) {
                if viewModel.unusedSpeechModels.isEmpty {
                    SettingsRow(title: "Unused speech models", detail: "None. Only the model in use is on this Mac.") {
                        EmptyView()
                    }
                } else {
                    SettingsRow(title: "Unused speech models", detail: DictationSettingsView.modelList(viewModel.unusedSpeechModels)) {
                        Button("Remove…") {
                            modelsToRemove = viewModel.unusedSpeechModels
                            showRemoveModelsConfirmation = true
                        }
                        .controlSize(.small)
                        .disabled(viewModel.isDownloading)
                        .accessibilityLabel("Remove unused speech models, \(DictationSettingsView.totalSize(viewModel.unusedSpeechModels))")
                    }
                }
            }
            if let left = oldFoldersLeft {
                SettingsGroup(title: "Earlier versions") {
                    SettingsRow(title: Self.oldFoldersTitle(left), detail: Self.oldFoldersDetail(left)) {
                        Button("Remove…") {
                            foldersToRemove = left
                            showRemoveFoldersConfirmation = true
                        }
                        .controlSize(.small)
                        .accessibilityLabel("Remove \(Self.oldFoldersTitle(left)), \(Self.size(left))")
                    }
                }
            }
        }
        .task { await refreshOldFolders() }
        .alert("Remove \(foldersToRemove.map(Self.oldFoldersTitle) ?? "")?", isPresented: $showRemoveFoldersConfirmation) {
            Button("Remove \(foldersToRemove.map(Self.size) ?? "")", role: .destructive) { removeOldFolders() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(foldersToRemove.map(Self.oldFoldersWarning) ?? "")
        }
        .alert("The old folders could not be removed", isPresented: Binding(
            get: { removeFoldersError != nil },
            set: { if !$0 { removeFoldersError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(removeFoldersError ?? "")
        }
        .task(id: viewModel.currentSpeechModel) { await viewModel.refreshUnusedSpeechModels() }
        .onChange(of: viewModel.isDownloading) { _, isDownloading in
            if !isDownloading { Task { await viewModel.refreshUnusedSpeechModels() } }
        }
        .alert("Remove Unused Speech Models?", isPresented: $showRemoveModelsConfirmation) {
            Button("Remove \(DictationSettingsView.totalSize(modelsToRemove))", role: .destructive) { removeUnusedModels() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(DictationSettingsView.removalMessage(modelsToRemove))
        }
        .alert("A model could not be removed", isPresented: Binding(
            get: { removeError != nil },
            set: { if !$0 { removeError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(removeError ?? "")
        }
    }

    static func oldFoldersTitle(_ left: OldAppFolders.Leftover) -> String {
        "Old \(left.names) \(left.identifiers.count == 1 ? "folder" : "folders")"
    }

    static func size(_ left: OldAppFolders.Leftover) -> String {
        ByteCountFormatter.string(fromByteCount: left.bytes, countStyle: .file)
    }

    static func oldFoldersDetail(_ left: OldAppFolders.Leftover) -> String {
        left.isCopied
            ? "\(size(left)). Already copied into WorkFlow."
            : "\(size(left)). Not all copied into WorkFlow yet. It goes on the next time WorkFlow opens."
    }

    static func oldFoldersWarning(_ left: OldAppFolders.Leftover) -> String {
        left.isCopied
            ? "WorkFlow keeps its own copy of your History. Recordings you deleted in WorkFlow, or left behind with Start Fresh, may still be in the old files, and go with them."
            : "Not everything in them is copied into WorkFlow yet. Recordings that are only there will be lost."
    }

    private func refreshOldFolders() async {
        let folders = oldFolders
        oldFoldersLeft = await Task.detached { folders.leftover() }.value
    }

    private func removeOldFolders() {
        guard let left = foldersToRemove else { return }
        let folders = oldFolders
        Task {
            do {
                try await Task.detached { try folders.remove(left) }.value
            } catch {
                removeFoldersError = error.localizedDescription
            }
            await refreshOldFolders()
        }
    }

    private func removeUnusedModels() {
        let models = modelsToRemove
        Task {
            do {
                try await viewModel.removeUnusedSpeechModels(models)
            } catch {
                removeError = error.localizedDescription
            }
        }
    }
}
