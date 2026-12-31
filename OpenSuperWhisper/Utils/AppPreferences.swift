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

/// Settings the Settings page no longer offers, each at the one value every
/// Mac now uses. They are never read from saved preferences, so a value saved
/// by an earlier version stays in the preferences file and changes nothing.
struct FixedSettings {
    // Shortcut: hold to talk, while a quick tap keeps listening.
    var holdToRecord = true
    var doublePressToTrigger = false
    var mouseButtonHotkey = "none"
    var modifierChordHotkey = "none"

    // Recording and text
    var fluidAudioModelVersion = "v3"
    var playSoundOnRecordStart = false
    /// Apple voice processing for dictation; off records the microphone as is.
    var reduceBackgroundAudio = false
    var escCancelWithoutConfirmation = false
    var addSpaceAfterSentence = true
    var meetingCleanupEnabled = false

    // AI providers. Timeouts are in seconds.
    var bedrockRegion = BedrockCleanupConfiguration.defaultRegion
    var bedrockModelID = BedrockCleanupConfiguration.defaultModelID
    var bedrockTimeoutSeconds = BedrockCleanupConfiguration.defaultTimeout
    var ollamaBaseURL = "http://localhost:11434"
    var ollamaTimeoutSeconds = 15.0
    var openAICompatibleTimeoutSeconds = 10.0
    var azureOpenAITimeoutSeconds = 10.0
    var openAIModelID = OpenAIChatCleanupService.recommendedOpenAIModelID
    var openAIReasoningEffort = OpenAIReasoningEffort.none.rawValue
    var openAITimeoutSeconds = 10.0
    var anthropicModelID = AnthropicCleanupService.recommendedModelID
    var anthropicTimeoutSeconds = 10.0
    var chatGPTPlanReasoningEffort = OpenAIReasoningEffort.none.rawValue
    var chatGPTPlanTimeoutSeconds = 10.0
    var claudePlanModelID = AnthropicCleanupService.recommendedModelID
    var claudePlanTimeoutSeconds = 10.0
}

@dynamicMemberLookup
final class AppPreferences {
    static let shared = AppPreferences()

    /// Held in memory only. Nothing in the app changes it; a test that needs a
    /// short timeout or an off switch sets it, then puts back `FixedSettings()`.
    var fixed = FixedSettings()

    subscript<Value>(dynamicMember setting: WritableKeyPath<FixedSettings, Value>) -> Value {
        get { fixed[keyPath: setting] }
        set { fixed[keyPath: setting] = newValue }
    }

    private init() {
        // Tests run under their own bundle and never read the earlier app
        // names' preferences, which belong to the person's real install.
        RenamedAppMigration.migratePreferences(legacyDomains: OpenSuperWhisperApp.isRunningTests ? [] : nil)
        Self.migrateOldPreferences()
    }
    
    static func migrateOldPreferences(in defaults: UserDefaults = .standard) {
        // A language only Whisper knew, chosen before WorkFlow dropped it.
        if let language = defaults.string(forKey: "whisperLanguage"),
           !LanguageUtil.parakeetV3Languages.contains(language) {
            defaults.set(LanguageUtil.fallbackLanguage, forKey: "whisperLanguage")
        }

        RemovedAppRules.migrate(in: defaults)

        // Set at launch: a start set by the first reply would be later than
        // its own dictation, which History would then count again.
        if defaults.object(forKey: ProviderUsageStore.cleanupStartKey) == nil {
            defaults.set(Date(), forKey: ProviderUsageStore.cleanupStartKey)
        }
    }
    
    /// The dictation language, under the key it had when Whisper used it.
    @UserDefault(key: "whisperLanguage", defaultValue: "en")
    var whisperLanguage: String
    
    @UserDefault(key: "hasCompletedOnboarding", defaultValue: false)
    var hasCompletedOnboarding: Bool
    
    @OptionalUserDefault(key: "selectedMicrophoneData")
    var selectedMicrophoneData: Data?
    
    @UserDefault(key: "modifierOnlyHotkey", defaultValue: "fn")
    var modifierOnlyHotkey: String
    
    /// Optional second modifier key that also toggles recording in Single
    /// Modifier Key mode, e.g. Fn on the built-in keyboard and Control on an
    /// external keyboard without an Fn key. "none" disables it.
    @UserDefault(key: "secondaryModifierOnlyHotkey", defaultValue: "none")
    var secondaryModifierOnlyHotkey: String
    

    // Clipboard settings
    @UserDefault(key: "autoCopyToClipboard", defaultValue: true)
    var autoCopyToClipboard: Bool

    @UserDefault(key: "autoPasteTranscription", defaultValue: true)
    var autoPasteTranscription: Bool

    /// Rereads the box a dictation was pasted into, keeps the person's
    /// version of it with the dictation, and learns and makes the small fixes
    /// they repeat. Off until the person turns it on.
    @UserDefault(key: AppPreferences.keepsRetypedTextKey, defaultValue: false)
    var keepsRetypedText: Bool
    static let keepsRetypedTextKey = "keepsRetypedText"

    // Bedrock cleanup settings. The API key is stored separately in Keychain.
    @UserDefault(key: "bedrockCleanupEnabled", defaultValue: true)
    var bedrockCleanupEnabled: Bool

    @UserDefault(key: "bedrockMonthlyBudgetEnabled", defaultValue: true)
    var bedrockMonthlyBudgetEnabled: Bool

    @UserDefault(key: "bedrockMonthlyBudgetUSD", defaultValue: 0.25)
    var bedrockMonthlyBudgetUSD: Double

    @UserDefault(key: "cleanupProviderID", defaultValue: CleanupProviderID.bedrock.rawValue)
    var cleanupProviderID: String

    /// The cleanup provider whose key last brought back a cleaned part, kept
    /// across launches so a dictation start can open a connection early
    /// without reading the Keychain and never to a provider whose key has not
    /// worked.
    @OptionalUserDefault(key: "cleanupProviderWithWorkingKey")
    var cleanupProviderWithWorkingKey: String?

    @UserDefault(key: "cleanupMode", defaultValue: CleanupMode.everyday.rawValue)
    var cleanupMode: String

    @UserDefault(key: "ollamaModelID", defaultValue: "llama3.2:3b")
    var ollamaModelID: String

    @UserDefault(key: "openAICompatibleBaseURL", defaultValue: "https://api.openai.com/v1")
    var openAICompatibleBaseURL: String

    // No implicit model: the old default, gpt-4.1-nano, was shut down by
    // OpenAI. A model the user saved is kept as is; a new configuration
    // names its own model, and direct OpenAI has a verified default.
    @UserDefault(key: "openAICompatibleModelID", defaultValue: "")
    var openAICompatibleModelID: String

    // Azure OpenAI v1 settings. The API key is stored separately in Keychain.
    @UserDefault(key: "azureOpenAIEndpoint", defaultValue: "")
    var azureOpenAIEndpoint: String

    @UserDefault(key: "azureOpenAIDeployment", defaultValue: "")
    var azureOpenAIDeployment: String

    @UserDefault(key: "azureOpenAIReasoningDeployment", defaultValue: false)
    var azureOpenAIReasoningDeployment: Bool

    // ChatGPT plan settings. The sign-in is kept in Keychain; the model is
    // one the signed-in account lists, chosen after sign-in.
    @UserDefault(key: "chatGPTPlanModelID", defaultValue: "")
    var chatGPTPlanModelID: String

    @OptionalUserDefault(key: VocabularyStore.dataKey)
    var personalVocabularyData: Data?

    /// Whether Parakeet also uses the vocabulary while it recognizes. Off by
    /// default: see docs/perf/vocabulary-boosting.md for the measurement
    /// that decided it.
    @UserDefault(key: "vocabularyBoostingEnabled", defaultValue: false)
    var vocabularyBoostingEnabled: Bool

    /// Whether a name WorkFlow does not know is looked up on the web after
    /// the paste. Off by default: it sends the name's sentence to Anthropic
    /// and each lookup costs money.
    @UserDefault(key: "nameLookupEnabled", defaultValue: false)
    var nameLookupEnabled: Bool

    @OptionalUserDefault(key: "bedrockLastErrorMessage")
    var bedrockLastErrorMessage: String?

    @OptionalUserDefault(key: "bedrockLastErrorDate")
    var bedrockLastErrorDate: Date?

    @UserDefault(key: "launchAtLogin", defaultValue: true)
    var launchAtLogin: Bool

    @UserDefault(key: "ignoreEscWhileRecording", defaultValue: false)
    var ignoreEscWhileRecording: Bool

    @UserDefault(key: "startHiddenInMenuBar", defaultValue: true)
    var startHiddenInMenuBar: Bool

    @UserDefault(key: "autoDeleteRecordingsEnabled", defaultValue: false)
    var autoDeleteRecordingsEnabled: Bool

    @UserDefault(key: "autoDeleteRecordingsAfterDays", defaultValue: 30)
    var autoDeleteRecordingsAfterDays: Int

    /// Rewrites History recordings as AAC once they are transcribed;
    /// `RecordingAudioCompressor.Outcome.skipped` says which stay WAV.
    /// No control changes it: it is read only because the rewrite cannot be
    /// undone, so a Mac where an earlier version turned it off keeps its WAVs.
    @UserDefault(key: "compressRecordings", defaultValue: true)
    var compressRecordings: Bool

}
