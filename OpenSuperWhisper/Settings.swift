import AppKit
import Combine
import Foundation
import SwiftUI

/// Keys typed in Settings and not saved yet. The window keeps them, in memory
/// only, so leaving the Settings page and coming back finds them where they
/// were. A key leaves here once it is saved, or when the window closes.
final class UnsavedKeys: ObservableObject {
    /// A key saved to or removed from Keychain. `account` is nil for Bedrock.
    struct Change {
        let account: CleanupCredentialAccount?
        let isStored: Bool
        var server: String?
    }

    @Published var bedrock = ""
    @Published var cleanup: [CleanupCredentialAccount: String] = [:]
    /// Tells the page on screen what a test that began on an earlier visit
    /// saved after the person had left.
    let changes = PassthroughSubject<Change, Never>()

    /// Forgets `key` once it is saved, but keeps what was typed since.
    func forget(_ key: String, for account: CleanupCredentialAccount?) {
        func isSaved(_ typed: String) -> Bool { typed.trimmingCharacters(in: .whitespacesAndNewlines) == key }
        if let account {
            if isSaved(cleanup[account] ?? "") { cleanup[account] = nil }
        } else if isSaved(bedrock) {
            bedrock = ""
        }
    }
}

class SettingsViewModel: ObservableObject {
    /// Downloaded speech models WorkFlow no longer uses; see
    /// `refreshUnusedSpeechModels`.
    @Published private(set) var unusedSpeechModels: [SpeechModelStorage.InstalledModel] = []
    /// Where the unused models and Remove look for models.
    let speechModelRoots: SpeechModelStorage.Roots

    @Published var selectedLanguage: String {
        didSet {
            AppPreferences.shared.whisperLanguage = selectedLanguage
            NotificationCenter.default.post(name: .appPreferencesLanguageChanged, object: nil)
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

    @Published var ignoreEscWhileRecording: Bool {
        didSet { AppPreferences.shared.ignoreEscWhileRecording = ignoreEscWhileRecording }
    }

    @Published var startHiddenInMenuBar: Bool {
        didSet { AppPreferences.shared.startHiddenInMenuBar = startHiddenInMenuBar }
    }

    @Published var autoCopyToClipboard: Bool {
        didSet { AppPreferences.shared.autoCopyToClipboard = autoCopyToClipboard }
    }

    @Published var autoPasteTranscription: Bool {
        didSet { AppPreferences.shared.autoPasteTranscription = autoPasteTranscription }
    }

    @Published var bedrockCleanupEnabled: Bool {
        didSet { AppPreferences.shared.bedrockCleanupEnabled = bedrockCleanupEnabled }
    }

    @Published var monthlyStop: MonthlyStop {
        didSet {
            AppPreferences.shared.bedrockMonthlyBudgetEnabled = monthlyStop.isOn
            AppPreferences.shared.bedrockMonthlyBudgetUSD = monthlyStop.amount
        }
    }

    @Published var launchAtLogin: Bool {
        didSet {
            AppPreferences.shared.launchAtLogin = launchAtLogin
            LaunchAtLoginManager.reconcile(enabled: launchAtLogin)
        }
    }

    let unsavedKeys: UnsavedKeys
    @Published private(set) var hasBedrockAPIKey = false
    /// Which provider keys besides Bedrock's are stored.
    @Published private(set) var storedCleanupKeys: Set<CleanupCredentialAccount>
    /// The server each of those keys is for, where the person types it.
    @Published private(set) var cleanupKeyServers: [CleanupCredentialAccount: String] = [:]
    let cleanupKeychain: CleanupKeychain
    let chatGPTPlanAccount: ChatGPTPlanAccount
    @Published private(set) var bedrockStatus = ""
    @Published private(set) var isTestingBedrock = false
    @Published private(set) var bedrockUsageSummary = BedrockUsageSummary()
    /// This month's speaking-versus-typing totals, for the This month row.
    @Published private(set) var speakingSummary = SpeakingSummary.empty
    @Published private(set) var bedrockLastErrorMessage: String?
    @Published private(set) var bedrockLastErrorDate: Date?
    private var keyChanges: AnyCancellable?

    init(
        credentials: StoredCredentialStatus = .keychain,
        unsavedKeys: UnsavedKeys = UnsavedKeys(),
        speechModelRoots: SpeechModelStorage.Roots = .standard
    ) {
        self.speechModelRoots = speechModelRoots
        self.unsavedKeys = unsavedKeys
        let prefs = AppPreferences.shared
        self.selectedLanguage = prefs.whisperLanguage
        self.modifierOnlyHotkey = ModifierKey(rawValue: prefs.modifierOnlyHotkey) ?? .none
        self.secondaryModifierOnlyHotkey = ModifierKey(rawValue: prefs.secondaryModifierOnlyHotkey) ?? .none
        self.ignoreEscWhileRecording = prefs.ignoreEscWhileRecording
        self.startHiddenInMenuBar = prefs.startHiddenInMenuBar
        self.autoCopyToClipboard = prefs.autoCopyToClipboard
        self.autoPasteTranscription = prefs.autoPasteTranscription
        self.bedrockCleanupEnabled = prefs.bedrockCleanupEnabled
        self.monthlyStop = MonthlyStop(isOn: prefs.bedrockMonthlyBudgetEnabled, amount: prefs.bedrockMonthlyBudgetUSD)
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

        keyChanges = unsavedKeys.changes.sink { [weak self] in self?.apply($0) }

        if !supportedLanguages.contains(selectedLanguage) {
            selectedLanguage = LanguageUtil.fallbackLanguage
            AppPreferences.shared.whisperLanguage = selectedLanguage
            NotificationCenter.default.post(name: .appPreferencesLanguageChanged, object: nil)
        }
    }

    var supportedLanguages: [String] {
        LanguageUtil.supportedLanguages(fluidAudioModelVersion: AppPreferences.shared.fluidAudioModelVersion)
    }

    /// Records a key change where every Settings page of this window hears it.
    func keyDidChange(_ account: CleanupCredentialAccount?, isStored: Bool, server: String? = nil) {
        unsavedKeys.changes.send(UnsavedKeys.Change(account: account, isStored: isStored, server: server))
    }

    private func apply(_ change: UnsavedKeys.Change) {
        guard let account = change.account else {
            hasBedrockAPIKey = change.isStored
            return
        }
        cleanupKeyServers[account] = change.server
        if change.isStored {
            storedCleanupKeys.insert(account)
        } else {
            storedCleanupKeys.remove(account)
        }
    }

    @MainActor
    func saveAndTestBedrock() async {
        isTestingBedrock = true
        defer { isTestingBedrock = false }

        do {
            let enteredKey = unsavedKeys.bedrock.trimmingCharacters(in: .whitespacesAndNewlines)
            let storedKey = try BedrockCredentialStore.loadAPIKey()
            guard let token = enteredKey.isEmpty ? storedKey : enteredKey, !token.isEmpty else {
                keyDidChange(nil, isStored: false)
                bedrockStatus = "Enter a Bedrock API key first."
                return
            }

            let prefs = AppPreferences.shared
            let modelID = prefs.bedrockModelID
            let result = try await BedrockCleanupService(
                apiKey: token,
                configuration: BedrockCleanupConfiguration(
                    region: prefs.bedrockRegion,
                    modelID: modelID,
                    timeout: prefs.bedrockTimeoutSeconds
                )
            ).clean(
                transcript: "Um, this is a \(AppIdentity.productName) connection test.",
                systemPrompt: CleanupPromptBuilder.baseSystemPrompt
            )
            if !enteredKey.isEmpty {
                try BedrockCredentialStore.saveAPIKey(enteredKey)
                unsavedKeys.forget(enteredKey, for: nil)
            }
            keyDidChange(nil, isStored: true)
            AppPreferences.shared.bedrockLastErrorMessage = nil
            AppPreferences.shared.bedrockLastErrorDate = nil
            bedrockLastErrorMessage = nil
            bedrockLastErrorDate = nil
            let estimate = BedrockPricing.estimateUSD(
                modelID: modelID,
                inputTokens: result.inputTokens,
                outputTokens: result.outputTokens
            ).map { " · ~\(BedrockPricing.formatUSD($0))" } ?? ""
            bedrockStatus = "Connected · \(result.inputTokens ?? 0) in / \(result.outputTokens ?? 0) out\(estimate) for this test."
        } catch {
            keyDidChange(nil, isStored: ((try? BedrockCredentialStore.loadAPIKey()) ?? nil) != nil)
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

    func clearBedrockCredential() {
        do {
            try BedrockCredentialStore.deleteAPIKey()
            keyDidChange(nil, isStored: false)
            bedrockStatus = "Bedrock API key removed from Keychain."
            AppPreferences.shared.bedrockLastErrorMessage = nil
            AppPreferences.shared.bedrockLastErrorDate = nil
            bedrockLastErrorMessage = nil
            bedrockLastErrorDate = nil
        } catch {
            bedrockStatus = error.localizedDescription
        }
    }
}

/// The estimated cost at which Bedrock requests pause until next month.
struct MonthlyStop: Hashable {
    var isOn: Bool
    /// Dollars. Kept while the stop is off, as the last amount in use.
    var amount: Double

    static let offered: [Double] = [0.25, 0.5, 1, 2, 5]

    /// Never, then every offered amount and the saved one, smallest first.
    /// Earlier versions stepped the amount by $0.05, so a saved one can sit a
    /// rounding error away from an offered one; it then takes that one's place
    /// instead of showing the same dollars twice. Never keeps the amount.
    var choices: [MonthlyStop] {
        let others = Self.offered.filter { abs($0 - amount) >= 0.005 }
        return [MonthlyStop(isOn: false, amount: amount)]
            + (others + [amount]).sorted().map { MonthlyStop(isOn: true, amount: $0) }
    }

    var title: String {
        guard isOn else { return "Never" }
        let isWhole = abs(amount - amount.rounded()) < 0.005
        return String(format: isWhole ? "$%.0f" : "$%.2f", amount)
    }
}

enum SpeechModelChoice: Hashable {
    /// A Parakeet version, downloaded by FluidAudio.
    case parakeet(version: String)
    /// A model file left from when WorkFlow had the Whisper engine. It can
    /// only be removed.
    case retiredWhisper(filename: String)
}

extension SettingsViewModel {
    /// Measures the unused models off the main thread; sizing a Parakeet
    /// folder walks a few hundred files. A model in use by a load or a
    /// recognition is not offered.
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
    /// then lists again what is left.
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
        OnboardingUnifiedModel(name: "Parakeet v3", description: "Fastest processing and accurate", version: "v3")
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
