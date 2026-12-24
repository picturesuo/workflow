import SwiftUI

/// Storage: what WorkFlow keeps on this Mac - History's recordings and the
/// speech models no longer in use.
struct StorageSettingsView: View {
    @ObservedObject var viewModel: SettingsViewModel
    @State private var showRemoveModelsConfirmation = false
    /// The models the confirmation names; Remove acts on exactly these.
    @State private var modelsToRemove: [SpeechModelStorage.InstalledModel] = []
    @State private var removeError: String?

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
