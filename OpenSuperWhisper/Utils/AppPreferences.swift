import Foundation

@propertyWrapper
struct UserDefault<T> {
    let key: String
    let defaultValue: T
    
    var wrappedValue: T {
        get { UserDefaults.standard.object(forKey: key) as? T ?? defaultValue }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

@propertyWrapper
struct OptionalUserDefault<T> {
    let key: String
    
    var wrappedValue: T? {
        get { UserDefaults.standard.object(forKey: key) as? T }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

final class AppPreferences {
    static let shared = AppPreferences()
    private init() {
        // Tests run under their own bundle and never read the earlier app
        // names' preferences, which belong to the person's real install.
        RenamedAppMigration.migratePreferences(legacyDomains: OpenSuperWhisperApp.isRunningTests ? [] : nil)
        Self.migrateOldPreferences()
    }
    
    static func migrateOldPreferences(in defaults: UserDefaults = .standard) {
        if let oldPath = defaults.string(forKey: "selectedModelPath"),
           defaults.string(forKey: "selectedWhisperModelPath") == nil {
            defaults.set(oldPath, forKey: "selectedWhisperModelPath")
        }

        if defaults.string(forKey: "bedrockModelID") == BedrockCleanupConfiguration.legacyOnDemandModelID {
            defaults.set(BedrockCleanupConfiguration.defaultModelID, forKey: "bedrockModelID")
        }
    }
    
    // Engine settings
    @UserDefault(key: "selectedEngine", defaultValue: "fluidaudio")
    var selectedEngine: String
    
    // Model settings
    var selectedModelPath: String? {
        get {
            if selectedEngine == "whisper" {
                return selectedWhisperModelPath
            }
            return nil
        }
        set {
            if selectedEngine == "whisper" {
                selectedWhisperModelPath = newValue
            }
        }
    }
    
    @OptionalUserDefault(key: "selectedWhisperModelPath")
    var selectedWhisperModelPath: String?
    
    @UserDefault(key: "fluidAudioModelVersion", defaultValue: "v3")
    var fluidAudioModelVersion: String
    
    @UserDefault(key: "qwen3Variant", defaultValue: "f32")
    var qwen3Variant: String
    
    @UserDefault(key: "whisperLanguage", defaultValue: "en")
    var whisperLanguage: String
    
    // Transcription settings
    @UserDefault(key: "suppressBlankAudio", defaultValue: true)
    var suppressBlankAudio: Bool
    
    @UserDefault(key: "showTimestamps", defaultValue: false)
    var showTimestamps: Bool
    
    @UserDefault(key: "temperature", defaultValue: 0.0)
    var temperature: Double
    
    @UserDefault(key: "noSpeechThreshold", defaultValue: 0.6)
    var noSpeechThreshold: Double
    
    @UserDefault(key: "initialPrompt", defaultValue: "")
    var initialPrompt: String
    
    @UserDefault(key: "useBeamSearch", defaultValue: false)
    var useBeamSearch: Bool
    
    @UserDefault(key: "beamSize", defaultValue: 5)
    var beamSize: Int
    
    @UserDefault(key: "debugMode", defaultValue: false)
    var debugMode: Bool
    
    @UserDefault(key: "playSoundOnRecordStart", defaultValue: false)
    var playSoundOnRecordStart: Bool
    
    /// Opt-in Apple voice processing for dictation; off records the
    /// microphone as is.
    @UserDefault(key: "reduceBackgroundAudio", defaultValue: false)
    var reduceBackgroundAudio: Bool

    /// The assumed typing speed that speaking-versus-typing estimates use.
    @UserDefault(key: SpeakingEfficiency.typingWPMKey, defaultValue: SpeakingEfficiency.defaultTypingWPM)
    var typingBaselineWPM: Double

    @UserDefault(key: "hasCompletedOnboarding", defaultValue: false)
    var hasCompletedOnboarding: Bool
    
    @UserDefault(key: "useAsianAutocorrect", defaultValue: true)
    var useAsianAutocorrect: Bool
    
    @OptionalUserDefault(key: "selectedMicrophoneData")
    var selectedMicrophoneData: Data?
    
    @UserDefault(key: "modifierOnlyHotkey", defaultValue: "fn")
    var modifierOnlyHotkey: String
    
    /// Last non-none modifier key, used to restore the user's choice
    /// when switching back to Single Modifier Key mode.
    @UserDefault(key: "lastModifierOnlyHotkey", defaultValue: "fn")
    var lastModifierOnlyHotkey: String

    /// Optional second modifier key that also toggles recording in Single
    /// Modifier Key mode, e.g. Fn on the built-in keyboard and Control on an
    /// external keyboard without an Fn key. "none" disables it.
    @UserDefault(key: "secondaryModifierOnlyHotkey", defaultValue: "none")
    var secondaryModifierOnlyHotkey: String
    
    @UserDefault(key: "mouseButtonHotkey", defaultValue: "none")
    var mouseButtonHotkey: String

    /// Opt-in two-key chord ("none" or "controlFn"). Choosing it leaves the
    /// modifier keys above untouched, so switching back restores them.
    @UserDefault(key: "modifierChordHotkey", defaultValue: "none")
    var modifierChordHotkey: String


    @UserDefault(key: "holdToRecord", defaultValue: true)
    var holdToRecord: Bool

    @UserDefault(key: "doublePressToTrigger", defaultValue: false)
    var doublePressToTrigger: Bool
    
    @UserDefault(key: "addSpaceAfterSentence", defaultValue: true)
    var addSpaceAfterSentence: Bool

    // Clipboard settings
    @UserDefault(key: "autoCopyToClipboard", defaultValue: true)
    var autoCopyToClipboard: Bool

    @UserDefault(key: "autoPasteTranscription", defaultValue: true)
    var autoPasteTranscription: Bool

    // Bedrock cleanup settings. The API key is stored separately in Keychain.
    @UserDefault(key: "bedrockCleanupEnabled", defaultValue: true)
    var bedrockCleanupEnabled: Bool

    @UserDefault(key: "bedrockRegion", defaultValue: BedrockCleanupConfiguration.defaultRegion)
    var bedrockRegion: String

    @UserDefault(key: "bedrockModelID", defaultValue: BedrockCleanupConfiguration.defaultModelID)
    var bedrockModelID: String

    @UserDefault(key: "bedrockTimeoutSeconds", defaultValue: BedrockCleanupConfiguration.defaultTimeout)
    var bedrockTimeoutSeconds: Double

    @UserDefault(key: "bedrockMonthlyBudgetEnabled", defaultValue: true)
    var bedrockMonthlyBudgetEnabled: Bool

    @UserDefault(key: "bedrockMonthlyBudgetUSD", defaultValue: 0.25)
    var bedrockMonthlyBudgetUSD: Double

    @UserDefault(key: "cleanupProviderID", defaultValue: CleanupProviderID.bedrock.rawValue)
    var cleanupProviderID: String

    @UserDefault(key: "cleanupMode", defaultValue: CleanupMode.everyday.rawValue)
    var cleanupMode: String

    @UserDefault(key: "ollamaBaseURL", defaultValue: "http://localhost:11434")
    var ollamaBaseURL: String

    @UserDefault(key: "ollamaModelID", defaultValue: "llama3.2:3b")
    var ollamaModelID: String

    @UserDefault(key: "ollamaTimeoutSeconds", defaultValue: 15.0)
    var ollamaTimeoutSeconds: Double

    @UserDefault(key: "openAICompatibleBaseURL", defaultValue: "https://api.openai.com/v1")
    var openAICompatibleBaseURL: String

    // No implicit model: the old default, gpt-4.1-nano, was shut down by
    // OpenAI. A model the user saved is kept as is; a new configuration
    // names its own model, and direct OpenAI has a verified default.
    @UserDefault(key: "openAICompatibleModelID", defaultValue: "")
    var openAICompatibleModelID: String

    @UserDefault(key: "openAICompatibleTimeoutSeconds", defaultValue: 10.0)
    var openAICompatibleTimeoutSeconds: Double

    // Azure OpenAI v1 settings. The API key is stored separately in Keychain.
    @UserDefault(key: "azureOpenAIEndpoint", defaultValue: "")
    var azureOpenAIEndpoint: String

    @UserDefault(key: "azureOpenAIDeployment", defaultValue: "")
    var azureOpenAIDeployment: String

    @UserDefault(key: "azureOpenAITimeoutSeconds", defaultValue: 10.0)
    var azureOpenAITimeoutSeconds: Double

    @UserDefault(key: "azureOpenAIReasoningDeployment", defaultValue: false)
    var azureOpenAIReasoningDeployment: Bool

    // Direct OpenAI and Anthropic settings. Each key is stored separately in
    // Keychain. Default models were checked against each provider's model
    // documentation; both stay editable.
    @UserDefault(key: "openAIModelID", defaultValue: OpenAIChatCleanupService.recommendedOpenAIModelID)
    var openAIModelID: String

    @UserDefault(key: "openAIReasoningEffort", defaultValue: OpenAIReasoningEffort.none.rawValue)
    var openAIReasoningEffort: String

    @UserDefault(key: "openAITimeoutSeconds", defaultValue: 10.0)
    var openAITimeoutSeconds: Double

    @UserDefault(key: "anthropicModelID", defaultValue: AnthropicCleanupService.recommendedModelID)
    var anthropicModelID: String

    @UserDefault(key: "anthropicTimeoutSeconds", defaultValue: 10.0)
    var anthropicTimeoutSeconds: Double

    // ChatGPT plan settings. The sign-in is kept in Keychain; the model is
    // one the signed-in account lists, chosen after sign-in.
    @UserDefault(key: "chatGPTPlanModelID", defaultValue: "")
    var chatGPTPlanModelID: String

    @UserDefault(key: "chatGPTPlanReasoningEffort", defaultValue: OpenAIReasoningEffort.none.rawValue)
    var chatGPTPlanReasoningEffort: String

    @UserDefault(key: "chatGPTPlanTimeoutSeconds", defaultValue: 10.0)
    var chatGPTPlanTimeoutSeconds: Double

    // Claude plan credits: Anthropic's API with a key from the Console
    // organization linked to the plan, kept in Keychain.
    @UserDefault(key: "claudePlanModelID", defaultValue: AnthropicCleanupService.recommendedModelID)
    var claudePlanModelID: String

    @UserDefault(key: "claudePlanTimeoutSeconds", defaultValue: 10.0)
    var claudePlanTimeoutSeconds: Double

    @OptionalUserDefault(key: "personalVocabularyData")
    var personalVocabularyData: Data?

    /// Whether Parakeet also uses the vocabulary while it recognizes. Off by
    /// default: see docs/perf/vocabulary-boosting.md for the measurement
    /// that decided it.
    @UserDefault(key: "vocabularyBoostingEnabled", defaultValue: false)
    var vocabularyBoostingEnabled: Bool

    @OptionalUserDefault(key: "targetAppRulesData")
    var targetAppRulesData: Data?

    @UserDefault(key: "meetingCleanupEnabled", defaultValue: false)
    var meetingCleanupEnabled: Bool

    @OptionalUserDefault(key: "bedrockLastErrorMessage")
    var bedrockLastErrorMessage: String?

    @OptionalUserDefault(key: "bedrockLastErrorDate")
    var bedrockLastErrorDate: Date?

    @UserDefault(key: "launchAtLogin", defaultValue: true)
    var launchAtLogin: Bool

    @UserDefault(key: "escCancelWithoutConfirmation", defaultValue: false)
    var escCancelWithoutConfirmation: Bool

    @UserDefault(key: "ignoreEscWhileRecording", defaultValue: false)
    var ignoreEscWhileRecording: Bool

    @UserDefault(key: "startHiddenInMenuBar", defaultValue: true)
    var startHiddenInMenuBar: Bool

    @UserDefault(key: "autoDeleteRecordingsEnabled", defaultValue: false)
    var autoDeleteRecordingsEnabled: Bool

    @UserDefault(key: "autoDeleteRecordingsAfterDays", defaultValue: 30)
    var autoDeleteRecordingsAfterDays: Int

    /// Rewrites each new History recording as AAC once it is transcribed.
    @UserDefault(key: "compressRecordings", defaultValue: true)
    var compressRecordings: Bool

    /// Recordings from this date on are compressed on their own; older ones
    /// only when the user converts them in Settings. Set when compression
    /// first runs or is turned back on.
    @OptionalUserDefault(key: "compressRecordingsSince")
    var compressRecordingsSince: Date?
}
