import SwiftUI

/// The Settings page's Storage group: History's recordings on this Mac, when
/// old ones are deleted, speech models no longer in use, and the folders of
/// WorkFlow's earlier names.
struct StorageSettingsSection: View {
    @ObservedObject var viewModel: SettingsViewModel
    var store: RecordingStore = .shared
    var oldFolders = OldAppFolders.standard
    @State private var isDeleting = AppPreferences.shared.autoDeleteRecordingsEnabled
    @State private var retentionDays = AppPreferences.shared.autoDeleteRecordingsAfterDays
    @State private var diskUsage: Int64?
    @State private var diskUsageRead: Task<Void, Never>?
    @State private var showsDeletion = false
    @State private var pendingDeletion = PendingDeletion()
    @State private var showsModelRemoval = false
    /// The models the confirmation names; Remove acts on exactly these.
    @State private var modelsToRemove: [SpeechModelStorage.InstalledModel] = []
    @State private var oldFoldersLeft: OldAppFolders.Leftover?
    @State private var showsFolderRemoval = false
    /// The folders the confirmation names; Remove acts on exactly these.
    @State private var foldersToRemove: OldAppFolders.Leftover?
    @State private var folderProblem: String?
    @State private var problem: Problem?

    /// What a new choice would delete at once.
    struct PendingDeletion: Equatable {
        var days = 0
        var count = 0
        var oldest: Date?
    }

    private struct Problem {
        let title: String
        let detail: String
    }

    /// The picker's value for never deleting.
    static let never = 0

    /// Never and the offered days, with a saved number of days that is in use
    /// and not among them.
    static func choices(inUse days: Int?) -> [Int] {
        let offered = [1, 7, 14, 30, 90]
        guard let days, !offered.contains(days) else { return [never] + offered }
        return [never] + (offered + [days]).sorted()
    }

    private var deletion: Binding<Int> {
        Binding(get: { isDeleting ? retentionDays : Self.never }, set: { days in
            if days == Self.never {
                isDeleting = false
                AppPreferences.shared.autoDeleteRecordingsEnabled = false
            } else {
                requestDeletion(days: days)
            }
        })
    }

    var body: some View {
        SettingsPageSection(group: .storage) {
            SettingsPageRow("Recordings", hint: diskUsage.map { "\(Self.size($0)) on this Mac" } ?? " ") {
                Button("Show in Finder") { NSWorkspace.shared.open(Recording.recordingsDirectory) }
                    .accessibilityLabel("Show recordings in Finder")
            }
            SettingsPagePicker(
                "Delete old recordings",
                hint: isDeleting ? "Audio and transcript." : "Audio and transcript. Off now.",
                selection: deletion
            ) {
                ForEach(Self.choices(inUse: isDeleting ? retentionDays : nil), id: \.self) { days in
                    Text(days == Self.never ? "Never" : "After \(countLabel(days, singular: "day", plural: "days"))").tag(days)
                }
            }
            if !viewModel.unusedSpeechModels.isEmpty {
                SettingsPageRow("Unused speech models", hint: Self.modelList(viewModel.unusedSpeechModels)) {
                    Button("Remove…") {
                        modelsToRemove = viewModel.unusedSpeechModels
                        showsModelRemoval = true
                    }
                    .accessibilityLabel("Remove unused speech models, \(Self.totalSize(viewModel.unusedSpeechModels))")
                }
            }
            if let left = oldFoldersLeft {
                SettingsPageRow(Self.oldFoldersTitle(left), hint: Self.oldFoldersDetail(left)) {
                    Button("Remove…") {
                        foldersToRemove = left
                        showsFolderRemoval = true
                    }
                    .accessibilityLabel("Remove \(Self.oldFoldersTitle(left)), \(Self.size(left))")
                }
            }
            SettingsPageNote("Audio and speech models stay on this Mac. With cleanup on, transcript text goes to the provider you pick.")
        }
        .task { await viewModel.refreshUnusedSpeechModels() }
        .task { await refreshOldFolders() }
        .onAppear(perform: refreshDiskUsage)
        // Background compression shrinks the folder while this page is open.
        .onReceive(NotificationCenter.default.publisher(for: RecordingStore.recordingsDidUpdateNotification)) { _ in
            refreshDiskUsage()
        }
        .alert("Delete Old Recordings?", isPresented: $showsDeletion, presenting: pendingDeletion) { pending in
            Button("Delete", role: .destructive) { startDeleting(days: pending.days) }
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text("\(countLabel(pending.count, singular: "recording", plural: "recordings")) with \(pending.count == 1 ? "its transcription" : "their transcriptions") starting from \(pending.oldest?.formatted(date: .abbreviated, time: .omitted) ?? "-") will be deleted.")
        }
        .alert("Remove Unused Speech Models?", isPresented: $showsModelRemoval) {
            Button("Remove \(Self.totalSize(modelsToRemove))", role: .destructive) { removeUnusedModels() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(Self.removalMessage(modelsToRemove))
        }
        .alert("Remove \(foldersToRemove.map(Self.oldFoldersTitle) ?? "")?", isPresented: $showsFolderRemoval) {
            Button("Remove \(foldersToRemove.map(Self.size) ?? "")", role: .destructive) { removeOldFolders() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(foldersToRemove.map(Self.oldFoldersWarning) ?? "")
        }
        .alert(
            "The old folders could not be removed",
            isPresented: Binding(get: { folderProblem != nil }, set: { if !$0 { folderProblem = nil } }),
            presenting: folderProblem
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { problem in
            Text(problem)
        }
        .alert(
            problem?.title ?? "",
            isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } }),
            presenting: problem
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { problem in
            Text(problem.detail)
        }
    }

    // MARK: Old recordings

    /// What `days` would delete now, or nil when nothing is that old yet and
    /// there is nothing to ask about.
    static func deletionToConfirm(days: Int, in store: RecordingStore) async throws -> PendingDeletion? {
        let old = try await store.recordingsOlderThan(days: days)
        return old.count > 0 ? PendingDeletion(days: days, count: old.count, oldest: old.oldestDate) : nil
    }

    /// Asks before anything is deleted.
    private func requestDeletion(days: Int) {
        Task { @MainActor in
            do {
                if let pending = try await Self.deletionToConfirm(days: days, in: store) {
                    pendingDeletion = pending
                    showsDeletion = true
                } else {
                    startDeleting(days: days)
                }
            } catch {
                problem = Problem(title: "Old recordings could not be counted", detail: "Nothing was deleted or changed. Please try again.")
            }
        }
    }

    private func startDeleting(days: Int) {
        retentionDays = days
        isDeleting = true
        AppPreferences.shared.autoDeleteRecordingsAfterDays = days
        AppPreferences.shared.autoDeleteRecordingsEnabled = true
        Task { @MainActor in
            try? await store.deleteRecordings(olderThanDays: days)
            refreshDiskUsage()
        }
    }

    /// Reads the folder after any read already running, and a read asked
    /// for again before it starts is dropped, so the total shown is always
    /// the newest and updates in a row never scan the folder side by side.
    private func refreshDiskUsage() {
        let earlier = diskUsageRead
        earlier?.cancel()
        diskUsageRead = Task { @MainActor in
            await earlier?.value
            guard !Task.isCancelled else { return }
            let usage = await Task.detached { RecordingStore.recordingsDiskUsage() }.value
            guard !Task.isCancelled else { return }
            diskUsage = usage
        }
    }

    // MARK: Folders of earlier names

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
                folderProblem = error.localizedDescription
            }
            await refreshOldFolders()
        }
    }

    // MARK: Unused speech models

    private func removeUnusedModels() {
        let models = modelsToRemove
        Task { @MainActor in
            do {
                try await viewModel.removeUnusedSpeechModels(models)
            } catch {
                problem = Problem(title: "A model could not be removed", detail: error.localizedDescription)
            }
        }
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func totalSize(_ models: [SpeechModelStorage.InstalledModel]) -> String {
        size(models.reduce(0) { $0 + $1.bytes })
    }

    static func modelList(_ models: [SpeechModelStorage.InstalledModel]) -> String {
        models.map { "\($0.name), \(size($0.bytes))" }.joined(separator: " · ")
    }

    static func removalMessage(_ models: [SpeechModelStorage.InstalledModel]) -> String {
        "\(modelList(models)) will be deleted from this Mac. The model in use stays. WorkFlow no longer uses \(models.count == 1 ? "this one" : "these") and cannot download \(models.count == 1 ? "it" : "them") again."
    }
}
