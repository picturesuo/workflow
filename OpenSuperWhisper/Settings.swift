import AppKit
import Combine
import Foundation
import SwiftUI
import FluidAudio

class SettingsViewModel: ObservableObject {
    @Published var fluidAudioModelVersion: String {
        didSet {
            AppPreferences.shared.fluidAudioModelVersion = fluidAudioModelVersion
            Task { @MainActor in
                TranscriptionService.shared.reloadEngine()
            }
            initializeFluidAudioModels()
            resetLanguageIfUnsupported()
        }
    }
    
    var supportedLanguages: [String] {
        LanguageUtil.supportedLanguages(fluidAudioModelVersion: fluidAudioModelVersion)
    }
    
    private func resetLanguageIfUnsupported() {
        if !supportedLanguages.contains(selectedLanguage) {
            selectedLanguage = LanguageUtil.fallbackLanguage
        } else {
            NotificationCenter.default.post(name: .appPreferencesLanguageChanged, object: nil)
        }
    }
    
    /// Downloaded speech models the selected one does not use; see
    /// `refreshUnusedSpeechModels`.
    @Published private(set) var unusedSpeechModels: [SpeechModelStorage.InstalledModel] = []
    /// Where the download list, the unused models and Remove look for models.
    let speechModelRoots: SpeechModelStorage.Roots
    
    @Published var downloadableFluidAudioModels: [SettingsFluidAudioModel] = []
    @Published var isDownloading: Bool = false
    @Published var downloadProgress: Double = 0.0
    @Published var downloadingModelName: String?
    private var downloadTask: Task<Void, Error>?
    
    @Published var selectedLanguage: String {
        didSet {
            AppPreferences.shared.whisperLanguage = selectedLanguage
            NotificationCenter.default.post(name: .appPreferencesLanguageChanged, object: nil)
        }
    }

    @Published var playSoundOnRecordStart: Bool {
        didSet {
            AppPreferences.shared.playSoundOnRecordStart = playSoundOnRecordStart
        }
    }
    
    @Published var reduceBackgroundAudio: Bool {
        didSet {
            AppPreferences.shared.reduceBackgroundAudio = reduceBackgroundAudio
        }
    }

    @Published var modifierOnlyHotkey: ModifierKey {
        didSet {
            AppPreferences.shared.modifierOnlyHotkey = modifierOnlyHotkey.rawValue
            NotificationCenter.default.post(name: .hotkeySettingsChanged, object: nil)
        }
    }

    @Published var secondaryModifierOnlyHotkey: ModifierKey {
        didSet {
            AppPreferences.shared.secondaryModifierOnlyHotkey = secondaryModifierOnlyHotkey.rawValue
            NotificationCenter.default.post(name: .hotkeySettingsChanged, object: nil)
        }
    }

    @Published var mouseButtonHotkey: MouseButton {
        didSet {
            AppPreferences.shared.mouseButtonHotkey = mouseButtonHotkey.rawValue
            NotificationCenter.default.post(name: .hotkeySettingsChanged, object: nil)
        }
    }

    @Published var modifierChordHotkey: ModifierChord {
        didSet {
            AppPreferences.shared.modifierChordHotkey = modifierChordHotkey.rawValue
            NotificationCenter.default.post(name: .hotkeySettingsChanged, object: nil)
        }
    }
    
    @Published var holdToRecord: Bool {
        didSet {
            AppPreferences.shared.holdToRecord = holdToRecord
        }
    }

    @Published var doublePressToTrigger: Bool {
        didSet {
            AppPreferences.shared.doublePressToTrigger = doublePressToTrigger
            NotificationCenter.default.post(name: .hotkeySettingsChanged, object: nil)
        }
    }
    
    @Published var escCancelWithoutConfirmation: Bool {
        didSet {
            AppPreferences.shared.escCancelWithoutConfirmation = escCancelWithoutConfirmation
        }
    }

    @Published var ignoreEscWhileRecording: Bool {
        didSet {
            AppPreferences.shared.ignoreEscWhileRecording = ignoreEscWhileRecording
        }
    }

    @Published var startHiddenInMenuBar: Bool {
        didSet {
            AppPreferences.shared.startHiddenInMenuBar = startHiddenInMenuBar
        }
    }
    
    @Published var addSpaceAfterSentence: Bool {
        didSet {
            AppPreferences.shared.addSpaceAfterSentence = addSpaceAfterSentence
        }
    }

    @Published var autoCopyToClipboard: Bool {
        didSet {
            AppPreferences.shared.autoCopyToClipboard = autoCopyToClipboard
        }
    }

    @Published var autoPasteTranscription: Bool {
        didSet {
            AppPreferences.shared.autoPasteTranscription = autoPasteTranscription
        }
    }

    @Published var bedrockCleanupEnabled: Bool {
        didSet {
            AppPreferences.shared.bedrockCleanupEnabled = bedrockCleanupEnabled
        }
    }

    @Published var bedrockRegion: String {
        didSet {
            AppPreferences.shared.bedrockRegion = bedrockRegion
        }
    }

    @Published var bedrockModelID: String {
        didSet {
            AppPreferences.shared.bedrockModelID = bedrockModelID
        }
    }

    @Published var bedrockTimeoutSeconds: Double {
        didSet {
            AppPreferences.shared.bedrockTimeoutSeconds = bedrockTimeoutSeconds
        }
    }

    @Published var bedrockMonthlyBudgetEnabled: Bool {
        didSet {
            AppPreferences.shared.bedrockMonthlyBudgetEnabled = bedrockMonthlyBudgetEnabled
        }
    }

    @Published var bedrockMonthlyBudgetUSD: Double {
        didSet {
            // Reassigning a @Published value re-enters didSet, so only an
            // out-of-range value is replaced; the nested call then saves it.
            let clamped = max(0.05, bedrockMonthlyBudgetUSD)
            guard clamped == bedrockMonthlyBudgetUSD else {
                bedrockMonthlyBudgetUSD = clamped
                return
            }
            AppPreferences.shared.bedrockMonthlyBudgetUSD = clamped
        }
    }

    @Published var launchAtLogin: Bool {
        didSet {
            AppPreferences.shared.launchAtLogin = launchAtLogin
            LaunchAtLoginManager.reconcile(enabled: launchAtLogin)
        }
    }

    @Published var bedrockAPIKeyInput = ""
    @Published private(set) var hasBedrockAPIKey = false
    /// Which provider keys besides Bedrock's are stored; the provider pane
    /// updates this after it saves or removes one.
    @Published var storedCleanupKeys: Set<CleanupCredentialAccount>
    /// The server each of those keys is for, where the person types it.
    @Published var cleanupKeyServers: [CleanupCredentialAccount: String] = [:]
    let cleanupKeychain: CleanupKeychain
    let chatGPTPlanAccount: ChatGPTPlanAccount
    @Published private(set) var bedrockStatus = ""
    @Published private(set) var isTestingBedrock = false
    @Published private(set) var bedrockUsageSummary = BedrockUsageSummary()
    /// This month's speaking-versus-typing totals; Settings → Dictation shows them.
    @Published private(set) var speakingSummary = SpeakingSummary.empty
    @Published var typingBaselineWPM: Double {
        didSet {
            let clamped = SpeakingEfficiency.clampedTypingWPM(typingBaselineWPM)
            guard clamped == typingBaselineWPM else {
                typingBaselineWPM = clamped
                return
            }
            AppPreferences.shared.typingBaselineWPM = clamped
        }
    }
    @Published private(set) var bedrockLastErrorMessage: String?
    @Published private(set) var bedrockLastErrorDate: Date?

    init(credentials: StoredCredentialStatus = .keychain, speechModelRoots: SpeechModelStorage.Roots = .standard) {
        self.speechModelRoots = speechModelRoots
        let prefs = AppPreferences.shared
        self.fluidAudioModelVersion = prefs.fluidAudioModelVersion
        self.selectedLanguage = prefs.whisperLanguage
        self.playSoundOnRecordStart = prefs.playSoundOnRecordStart
        self.reduceBackgroundAudio = prefs.reduceBackgroundAudio
        self.modifierOnlyHotkey = ModifierKey(rawValue: prefs.modifierOnlyHotkey) ?? .none
        self.secondaryModifierOnlyHotkey = ModifierKey(rawValue: prefs.secondaryModifierOnlyHotkey) ?? .none
        self.mouseButtonHotkey = MouseButton(rawValue: prefs.mouseButtonHotkey) ?? .none
        self.modifierChordHotkey = ModifierChord(rawValue: prefs.modifierChordHotkey) ?? .none
        self.holdToRecord = prefs.holdToRecord
        self.doublePressToTrigger = prefs.doublePressToTrigger
        self.escCancelWithoutConfirmation = prefs.escCancelWithoutConfirmation
        self.ignoreEscWhileRecording = prefs.ignoreEscWhileRecording
        self.startHiddenInMenuBar = prefs.startHiddenInMenuBar
        self.addSpaceAfterSentence = prefs.addSpaceAfterSentence
        self.autoCopyToClipboard = prefs.autoCopyToClipboard
        self.autoPasteTranscription = prefs.autoPasteTranscription
        self.bedrockCleanupEnabled = prefs.bedrockCleanupEnabled
        self.bedrockRegion = prefs.bedrockRegion
        self.bedrockModelID = prefs.bedrockModelID
        self.bedrockTimeoutSeconds = prefs.bedrockTimeoutSeconds
        self.bedrockMonthlyBudgetEnabled = prefs.bedrockMonthlyBudgetEnabled
        self.bedrockMonthlyBudgetUSD = prefs.bedrockMonthlyBudgetUSD
        self.typingBaselineWPM = SpeakingEfficiency.clampedTypingWPM(prefs.typingBaselineWPM)
        self.launchAtLogin = prefs.launchAtLogin
        self.bedrockLastErrorMessage = prefs.bedrockLastErrorMessage
        self.bedrockLastErrorDate = prefs.bedrockLastErrorDate
        self.storedCleanupKeys = Set(CleanupCredentialAccount.allCases.filter(credentials.cleanup))
        self.chatGPTPlanAccount = credentials.chatGPTPlan
        self.cleanupKeychain = credentials.cleanupKeychain
        for account in storedCleanupKeys where account.hasTypedServer {
            cleanupKeyServers[account] = credentials.cleanupServer(account)
        }

        do {
            self.hasBedrockAPIKey = try credentials.bedrock()
        } catch {
            self.bedrockStatus = error.localizedDescription
        }

        initializeFluidAudioModels()
        
        if !supportedLanguages.contains(selectedLanguage) {
            selectedLanguage = LanguageUtil.fallbackLanguage
            AppPreferences.shared.whisperLanguage = selectedLanguage
            NotificationCenter.default.post(name: .appPreferencesLanguageChanged, object: nil)
        }
    }

    @MainActor
    func saveAndTestBedrock() async {
        isTestingBedrock = true
        defer { isTestingBedrock = false }

        do {
            let enteredKey = bedrockAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            let storedKey = try BedrockCredentialStore.loadAPIKey()
            guard let token = enteredKey.isEmpty ? storedKey : enteredKey, !token.isEmpty else {
                hasBedrockAPIKey = false
                bedrockStatus = "Enter a Bedrock API key first."
                return
            }

            let result = try await BedrockCleanupService(
                apiKey: token,
                configuration: BedrockCleanupConfiguration(
                    region: bedrockRegion,
                    modelID: bedrockModelID,
                    timeout: bedrockTimeoutSeconds
                )
            ).clean(
                transcript: "Um, this is a \(AppIdentity.productName) connection test.",
                systemPrompt: CleanupPromptBuilder.baseSystemPrompt
            )
            if !enteredKey.isEmpty {
                try BedrockCredentialStore.saveAPIKey(enteredKey)
                bedrockAPIKeyInput = ""
            }
            hasBedrockAPIKey = true
            AppPreferences.shared.bedrockLastErrorMessage = nil
            AppPreferences.shared.bedrockLastErrorDate = nil
            bedrockLastErrorMessage = nil
            bedrockLastErrorDate = nil
            let estimate = BedrockPricing.estimateUSD(
                modelID: bedrockModelID,
                inputTokens: result.inputTokens,
                outputTokens: result.outputTokens
            ).map { " · ~\(BedrockPricing.formatUSD($0))" } ?? ""
            bedrockStatus = "Connected · \(result.inputTokens ?? 0) in / \(result.outputTokens ?? 0) out\(estimate) for this test."
        } catch {
            hasBedrockAPIKey = ((try? BedrockCredentialStore.loadAPIKey()) ?? nil) != nil
            bedrockStatus = "Connection failed: \(error.localizedDescription)"
            AppPreferences.shared.bedrockLastErrorMessage = error.localizedDescription
            AppPreferences.shared.bedrockLastErrorDate = Date()
            bedrockLastErrorMessage = error.localizedDescription
            bedrockLastErrorDate = AppPreferences.shared.bedrockLastErrorDate
        }
    }

    @MainActor
    func refreshBedrockUsage() async {
        let now = Date()
        let components = Calendar.current.dateComponents([.year, .month], from: now)
        let monthStart = Calendar.current.date(from: components) ?? now
        var usage = (try? await RecordingStore.shared.bedrockUsage(since: monthStart))
            ?? BedrockUsageSummary()
        usage.add(FilterAssistantUsageStore.usage(since: monthStart))
        bedrockUsageSummary = usage
        bedrockLastErrorMessage = AppPreferences.shared.bedrockLastErrorMessage
        bedrockLastErrorDate = AppPreferences.shared.bedrockLastErrorDate
    }

    @MainActor
    func refreshSpeakingSummary(store: RecordingStore? = nil, now: Date = Date()) async {
        let store = store ?? .shared
        let monthStart = Calendar.current.dateInterval(of: .month, for: now)?.start ?? now
        speakingSummary = (try? await store.speakingSummary(since: monthStart)) ?? .empty
    }

    func restoreBedrockDefaults() {
        bedrockRegion = BedrockCleanupConfiguration.defaultRegion
        bedrockModelID = BedrockCleanupConfiguration.defaultModelID
        bedrockTimeoutSeconds = BedrockCleanupConfiguration.defaultTimeout
    }

    func clearBedrockCredential() {
        do {
            try BedrockCredentialStore.deleteAPIKey()
            bedrockAPIKeyInput = ""
            hasBedrockAPIKey = false
            bedrockStatus = "Bedrock API key removed from Keychain."
            AppPreferences.shared.bedrockLastErrorMessage = nil
            AppPreferences.shared.bedrockLastErrorDate = nil
            bedrockLastErrorMessage = nil
            bedrockLastErrorDate = nil
        } catch {
            bedrockStatus = error.localizedDescription
        }
    }
    
    func initializeFluidAudioModels() {
        downloadableFluidAudioModels = SettingsFluidAudioModels.availableModels.map { model in
            var updatedModel = model
            updatedModel.isDownloaded = isFluidAudioModelDownloaded(version: model.version)
            return updatedModel
        }
    }
    
    func isFluidAudioModelDownloaded(version: String) -> Bool {
        let asrVersion: AsrModelVersion = version == "v2" ? .v2 : .v3
        guard let folder = speechModelRoots.parakeetFolders.first(where: { $0.version == version })?.folder else { return false }
        return AsrModels.modelsExist(at: folder, version: asrVersion)
    }
    
    func cancelDownload() {
        downloadTask?.cancel()
        if let modelName = downloadingModelName {
            // Reset progress for the downloading model
            if let index = downloadableFluidAudioModels.firstIndex(where: { $0.name == modelName }) {
                downloadableFluidAudioModels[index].downloadProgress = 0.0
            }
        }
        isDownloading = false
        downloadingModelName = nil
        downloadProgress = 0.0
    }
    
    @MainActor
    func downloadFluidAudioModel(_ model: SettingsFluidAudioModel) async throws {
        guard !isDownloading else { return }
        try DiskSpaceUtil.ensureEnoughFreeSpaceForModelDownload()
        
        isDownloading = true
        downloadingModelName = model.name
        downloadProgress = 0.0
        
        if let index = downloadableFluidAudioModels.firstIndex(where: { $0.id == model.id }) {
            downloadableFluidAudioModels[index].downloadProgress = 0.0
        }
        
        var wasCancelled = false
        
        let modelInUse = SpeechModelChoice.parakeet(version: model.version)
        SpeechModelStorage.beginUse(modelInUse)
        downloadTask = Task { [self] in
            // Held through download and load, until they return.
            defer { SpeechModelStorage.endUse(modelInUse) }
            do {
                let version: AsrModelVersion = model.version == "v2" ? .v2 : .v3
                
                guard !Task.isCancelled else {
                    await MainActor.run {
                        self.isDownloading = false
                        self.downloadingModelName = nil
                        self.downloadProgress = 0.0
                        if let index = self.downloadableFluidAudioModels.firstIndex(where: { $0.id == model.id }) {
                            self.downloadableFluidAudioModels[index].downloadProgress = 0.0
                        }
                    }
                    throw CancellationError()
                }
                
                let modelId = model.id
                let models = try await AsrModels.downloadAndLoad(version: version) { [weak self] progress in
                    print("[ParakeetProgress] fraction=\(progress.fractionCompleted) phase=\(progress.phase)")
                    Task { @MainActor [weak self] in
                        guard let self = self, !Task.isCancelled else { return }
                        guard let task = self.downloadTask, !task.isCancelled else { return }
                        self.downloadProgress = progress.fractionCompleted
                        if let index = self.downloadableFluidAudioModels.firstIndex(where: { $0.id == modelId }) {
                            self.downloadableFluidAudioModels[index].downloadProgress = progress.fractionCompleted
                        }
                    }
                }
                
                guard !Task.isCancelled else {
                    await MainActor.run {
                        self.isDownloading = false
                        self.downloadingModelName = nil
                        self.downloadProgress = 0.0
                        if let index = self.downloadableFluidAudioModels.firstIndex(where: { $0.id == model.id }) {
                            self.downloadableFluidAudioModels[index].downloadProgress = 0.0
                        }
                    }
                    throw CancellationError()
                }
                
                let manager = AsrManager(config: .default)
                try await manager.loadModels(models)
                
                await MainActor.run {
                    if let index = downloadableFluidAudioModels.firstIndex(where: { $0.id == model.id }) {
                        downloadableFluidAudioModels[index].isDownloaded = true
                        downloadableFluidAudioModels[index].downloadProgress = 1.0
                    }
                    fluidAudioModelVersion = model.version
                    isDownloading = false
                    downloadingModelName = nil
                    downloadProgress = 1.0
                    
                    Task { @MainActor in
                        TranscriptionService.shared.reloadEngine()
                    }
                }
            } catch is CancellationError {
                wasCancelled = true
                await MainActor.run {
                    isDownloading = false
                    downloadingModelName = nil
                    downloadProgress = 0.0
                    if let index = downloadableFluidAudioModels.firstIndex(where: { $0.id == model.id }) {
                        downloadableFluidAudioModels[index].downloadProgress = 0.0
                    }
                }
                // Don't re-throw CancellationError - it's a manual cancellation
            } catch {
                // Check if we were cancelled before the error occurred
                if Task.isCancelled {
                    wasCancelled = true
                    await MainActor.run {
                        isDownloading = false
                        downloadingModelName = nil
                        downloadProgress = 0.0
                        if let index = downloadableFluidAudioModels.firstIndex(where: { $0.id == model.id }) {
                            downloadableFluidAudioModels[index].downloadProgress = 0.0
                        }
                    }
                } else {
                    await MainActor.run {
                        isDownloading = false
                        downloadingModelName = nil
                        downloadProgress = 0.0
                        if let index = downloadableFluidAudioModels.firstIndex(where: { $0.id == model.id }) {
                            downloadableFluidAudioModels[index].downloadProgress = 0.0
                        }
                    }
                    throw error
                }
            }
        }
        
        // Handle cancellation gracefully - don't throw if cancelled
        do {
            try await downloadTask?.value
        } catch is CancellationError {
            // Already handled in catch block above, just consume the error
            wasCancelled = true
        } catch {
            // If we were cancelled, don't throw
            if !wasCancelled {
                throw error
            }
        }
    }
    
    @MainActor
    func downloadFluidAudioModel() async throws {
        let versionString = AppPreferences.shared.fluidAudioModelVersion
        if let model = downloadableFluidAudioModels.first(where: { $0.version == versionString }) {
            try await downloadFluidAudioModel(model)
        }
    }
}

enum SpeechModelChoice: Hashable {
    /// A model the picker can select.
    case parakeet(version: String)
    /// A model file left from when WorkFlow had the Whisper engine. It can
    /// only be removed.
    case retiredWhisper(filename: String)
}

struct SpeechModelOption: Identifiable, Hashable {
    let version: String
    let name: String
    var id: String { version }
}

extension SettingsViewModel {
    var currentSpeechModel: SpeechModelChoice {
        .parakeet(version: fluidAudioModelVersion)
    }

    /// Downloaded models, plus the current one even when its files are
    /// missing, so the picker always shows what is selected.
    var speechModelOptions: [SpeechModelOption] {
        var options = downloadableFluidAudioModels
            .filter(\.isDownloaded)
            .map { SpeechModelOption(version: $0.version, name: $0.name) }
        let current = fluidAudioModelVersion
        if !options.contains(where: { $0.version == current }) {
            options.insert(SpeechModelOption(version: current, name: "\(speechModelName) (not downloaded)"), at: 0)
        }
        return options
    }

    private var speechModelName: String {
        SettingsFluidAudioModels.availableModels.first { $0.version == fluidAudioModelVersion }?.name ?? "Parakeet \(fluidAudioModelVersion)"
    }

    var currentSpeechModelDetail: String {
        let description = SettingsFluidAudioModels.availableModels.first { $0.version == fluidAudioModelVersion }?.description
        return [description, "Runs on this Mac"].compactMap { $0 }.joined(separator: " · ")
    }

    /// Measures the unused models off the main thread; sizing a Parakeet
    /// folder walks a few hundred files. The current model is the saved
    /// preference, which every Settings window shares, and a model in use
    /// by a download, a load or a recognition is not offered.
    @MainActor
    func refreshUnusedSpeechModels() async {
        let current = SpeechModelStorage.engineChoice()
        let folders = speechModelRoots.parakeetFolders
        let whisperDirectory = speechModelRoots.whisperDirectory
        let measured = await Task.detached(priority: .utility) {
            SpeechModelStorage.unusedModels(current: current, parakeetFolders: folders, whisperDirectory: whisperDirectory)
        }.value
        // The selection or a model's work may have changed while it measured.
        let selected = SpeechModelStorage.engineChoice()
        unusedSpeechModels = measured.filter { $0.choice != selected && !SpeechModelStorage.isInUse($0.choice) }
    }

    /// Every confirmed model that Remove kept, each with why.
    struct ModelsKept: LocalizedError, Equatable {
        enum Reason: Equatable {
            case inUse
            case selected
            case changed
            case failed(String)
        }

        struct Kept: Equatable {
            let choice: SpeechModelChoice
            let name: String
            let reason: Reason
        }

        let kept: [Kept]

        var errorDescription: String? {
            kept.map { item in
                switch item.reason {
                case .inUse: "\(item.name) is in use or downloading, so it was kept. Try again when it has finished."
                case .selected: "\(item.name) is now the selected model, so it was kept."
                case .changed: "\(item.name) is no longer the file that was listed, so it was kept."
                case .failed(let reason): "\(item.name) could not be removed: \(reason)"
                }
            }.joined(separator: " ")
        }
    }

    /// Removes the models the user confirmed, each only if it is not the
    /// saved current model, not in use by a download, an engine load or a
    /// recognition, and still listed as the same file at the same place,
    /// then refreshes what the picker and the download list show.
    @MainActor
    func removeUnusedSpeechModels(_ confirmed: [SpeechModelStorage.InstalledModel]) async throws {
        await refreshUnusedSpeechModels()
        let stillUnused = unusedSpeechModels
        let current = SpeechModelStorage.engineChoice()
        var kept: [ModelsKept.Kept] = []
        for model in confirmed {
            func keep(_ reason: ModelsKept.Reason) {
                kept.append(ModelsKept.Kept(choice: model.choice, name: model.name, reason: reason))
            }
            guard model.choice != current else {
                keep(.selected)
                continue
            }
            guard !SpeechModelStorage.isInUse(model.choice) else {
                keep(.inUse)
                continue
            }
            guard stillUnused.contains(where: {
                $0.choice == model.choice && $0.location == model.location && $0.fileNumber == model.fileNumber
            }) else {
                keep(.changed)
                continue
            }
            do {
                try SpeechModelStorage.remove(model, in: speechModelRoots)
            } catch {
                keep(.failed(error.localizedDescription))
                continue
            }
        }
        initializeFluidAudioModels()
        await refreshUnusedSpeechModels()
        if !kept.isEmpty { throw ModelsKept(kept: kept) }
    }
}

func countLabel(_ count: Int, singular: String, plural: String) -> String {
    count == 1 ? "\(count) \(singular)" : "\(count) \(plural)"
}

func formatModelSize(megabytes: Int) -> String {
    let formatter = ByteCountFormatter()
    formatter.allowedUnits = [.useMB, .useGB]
    formatter.countStyle = .file
    formatter.includesUnit = true
    formatter.isAdaptive = true
    return formatter.string(fromByteCount: Int64(megabytes) * 1000000)
}

/// The Hugging Face owner (user / organization) from a model page URL,
/// e.g. https://huggingface.co/FluidInference/parakeet-... -> "FluidInference".
func huggingFaceOwner(fromPageURL url: URL) -> String? {
    url.pathComponents.first { $0 != "/" }
}

/// What one recognition runs with, read when it is asked for.
struct Settings {
    var selectedLanguage = AppPreferences.shared.whisperLanguage
}

struct SettingsFluidAudioModel: Identifiable {
    let id = UUID()
    let name: String
    let version: String
    var isDownloaded: Bool
    let description: String
    let size: Int
    var downloadProgress: Double = 0.0

    var sizeString: String {
        formatModelSize(megabytes: size)
    }
}

struct SettingsFluidAudioModels {
    static let availableModels = [
        SettingsFluidAudioModel(
            name: "Parakeet v3",
            version: "v3",
            isDownloaded: false,
            description: "Multilingual, 25 languages",
            size: 483
        ),
        SettingsFluidAudioModel(
            name: "Parakeet v2",
            version: "v2",
            isDownloaded: false,
            description: "English-only, higher recall",
            size: 464
        )
    ]
}

struct OnboardingUnifiedModel: Identifiable {
    let id = UUID()
    let name: String
    var isDownloaded = false
    let description: String
    let version: String
    var downloadProgress: Double = 0.0

    var sizeString: String {
        guard let model = SettingsFluidAudioModels.availableModels.first(where: { $0.version == version }) else { return "Size unknown" }
        return model.sizeString
    }

    var huggingFacePageURL: URL? {
        let repo = version == "v2" ? "parakeet-tdt-0.6b-v2-coreml" : "parakeet-tdt-0.6b-v3-coreml"
        return URL(string: "https://huggingface.co/FluidInference/\(repo)")
    }
}

struct OnboardingUnifiedModels {
    static let availableModels = [
        OnboardingUnifiedModel(name: "Parakeet v3", description: "Fastest processing and accurate", version: "v3"),
        OnboardingUnifiedModel(name: "Parakeet v2", description: "Fastest processing and English-only, higher recall", version: "v2")
    ]
}

extension SettingsViewModel {
    /// Whether the provider's own key is stored. Ollama needs none.
    func hasStoredKey(for providerID: CleanupProviderID) -> Bool {
        switch providerID {
        case .bedrock: hasBedrockAPIKey
        case .ollama: true
        case .chatGPTPlan: chatGPTPlanAccount.isSignedIn
        case .openAICompatible, .azureOpenAI, .openAI, .anthropic, .claudePlan:
            providerID.credentialAccount.map(storedCleanupKeys.contains) ?? false
        }
    }
}
