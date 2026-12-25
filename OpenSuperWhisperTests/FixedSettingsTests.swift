import AVFoundation
import XCTest
@testable import OpenSuperWhisper

/// Intent: the approved plan for one Settings page fixes the settings that
/// lost their control. A value an earlier version saved for one of them stays
/// in the preferences file and no longer changes what WorkFlow does.
///
/// Each test saves the opposite of the fixed value and watches the behavior.
/// Compression's is in `RecordingCompressionStoreTests`' History pass.
@MainActor
final class FixedSettingsTests: XCTestCase {
    private var saved: [String: Any] = [:]
    private var touched: [String] = []

    override func tearDown() async throws {
        for key in touched {
            if let value = saved[key] { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        AppPreferences.shared.fixed = FixedSettings()
    }

    /// Saves what an earlier version would have.
    private func save(_ value: Any, for key: String) {
        if !touched.contains(key) {
            touched.append(key)
            saved[key] = UserDefaults.standard.object(forKey: key)
        }
        UserDefaults.standard.set(value, forKey: key)
    }

    // MARK: Shortcut

    func testAHeldKeyStillRecordsUntilItsReleaseWithHoldToTalkSavedOff() async throws {
        let app = try ShortcutPressFixture()
        save(false, for: "holdToRecord")
        await app.press()
        let capture = try await app.recording(1)
        capture.feed(seconds: 1)
        await app.passHoldThreshold()
        await app.release()
        await app.wait("the release to stop it") { capture.finishCount == 1 }
        try await app.tearDown()
    }

    func testOnePressStartsWithDoublePressSavedOn() async throws {
        let app = try ShortcutPressFixture()
        save(true, for: "doublePressToTrigger")
        await app.tap()
        try await app.recording(1)
        try await app.tearDown()
    }

    func testASavedMouseButtonOrControlFnLeavesTheKeysInCharge() {
        save(ModifierKey.leftControl.rawValue, for: "modifierOnlyHotkey")
        save(ModifierKey.fn.rawValue, for: "secondaryModifierOnlyHotkey")
        save(MouseButton.middle.rawValue, for: "mouseButtonHotkey")
        save(ModifierChord.controlFn.rawValue, for: "modifierChordHotkey")
        XCTAssertEqual(RecordingTriggerConfiguration(), .modifierKeys(primary: .leftControl, secondary: .fn))

        save(ModifierKey.none.rawValue, for: "modifierOnlyHotkey")
        XCTAssertEqual(RecordingTriggerConfiguration(), .keyCombination)
    }

    // MARK: Recording and text

    func testADictationRecordsTheMicrophoneAsItIsWithNoiseReductionSavedOn() {
        save(true, for: "reduceBackgroundAudio")
        XCTAssertEqual(MicrophoneCaptureConfiguration.forNextRecording(.dictation), .standard)
    }

    func testNoStartSoundPlaysWithItSavedOn() async throws {
        save(true, for: "playSoundOnRecordStart")
        let hardware = ScriptedRecordingHardware()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-fixed-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = AudioRecorder(hardware: hardware, temporaryDirectory: folder, stopTail: 0.05)
        let id = UUID()
        XCTAssertTrue(recorder.startRecording(sessionID: id))
        try await wait("the recording to start") { recorder.isRecording }
        XCTAssertEqual(hardware.captures.count, 1)
        XCTAssertFalse(hardware.events.contains("playStartSound"))
        recorder.cancelRecording(sessionID: id)
        try await wait("the recording to go") { !recorder.isRecording }
    }

    func testParakeetV3IsTheModelWithV2Saved() {
        save("v2", for: "fluidAudioModelVersion")
        XCTAssertEqual(SpeechModelStorage.engineChoice(), .parakeet(version: "v3"))
        let model = SettingsViewModel(credentials: StoredCredentialStatus(
            bedrock: { false }, cleanup: { _ in false }, chatGPTPlan: ChatGPTPlanStandIn.account()))
        XCTAssertTrue(model.supportedLanguages.contains("de"), "v3 speaks 25 languages; v2 only English")
    }

    func testEscAsksBeforeDeletingALongDictationWithTheQuestionSavedOff() {
        save(false, for: "ignoreEscWhileRecording")
        save(true, for: "escCancelWithoutConfirmation")
        let dictation = IndicatorViewModel()
        dictation.state = .recording
        dictation.recordingStartedAt = Date().addingTimeInterval(-15)
        defer { dictation.cleanup() }
        XCTAssertFalse(dictation.handleCancelRequest())
        XCTAssertTrue(dictation.isConfirmingCancel)
    }

    func testASentenceStillEndsWithASpaceWithTheSpaceSavedOff() {
        save(false, for: "addSpaceAfterSentence")
        XCTAssertEqual(IndicatorViewModel.applyPostProcessing("Send the report."), "Send the report. ")
    }

    func testAMeetingIsKeptAsHeardWithMeetingCleanupSavedOn() async throws {
        save(true, for: "meetingCleanupEnabled")
        let hardware = ScriptedRecordingHardware()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-fixed-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = AudioRecorder(hardware: hardware, temporaryDirectory: folder, stopTail: 0.05)
        var cleanup: [Bool] = []
        let meeting = MeetingSessionController(recorder: recorder) { _, _, asked in cleanup.append(asked) }
        XCTAssertTrue(meeting.start(title: "Weekly review"))
        try await wait("the meeting to record") { recorder.isMeetingRecording }
        hardware.captures.first?.feed(seconds: 2)
        await meeting.stop()
        XCTAssertEqual(cleanup, [false])
    }

    func testTimeSavedIsAgainstFortyWordsAMinuteWithAnotherSpeedSaved() {
        save(100.0, for: "typingBaselineWPM")
        // 120 words at 40 words a minute = 180 s of typing; 45 s of speech.
        let row = HistoryRow(
            recording: Recording(
                id: UUID(), timestamp: Date(), fileName: "badge.wav", transcription: "synthetic",
                duration: 60, status: .completed, progress: 1, cleanupSource: .disabled, cleanupMode: .technical,
                speaking: .eligible(SpeakingSample(recordingSeconds: 60, activeSpeechSeconds: 45, spokenWords: 120,
                                                   producedWords: 120, processingSeconds: 1))
            ),
            searchQuery: "", isPlaying: false, onPlay: {}, onCopy: {}, onDelete: {}, onRegenerate: {}
        )
        XCTAssertEqual(row.speakingBadgeLabel, "≈2.3 min saved · 4.0× faster")
    }

    // MARK: AI providers

    /// Region, model and timeout of a Bedrock request, as sent.
    func testBedrockRunsNovaMicroInVirginiaForThreeSecondsWithOthersSaved() async throws {
        save("eu-west-1", for: "bedrockRegion")
        save("custom.model-profile", for: "bedrockModelID")
        save(20.0, for: "bedrockTimeoutSeconds")
        let sent = try await request(of: .bedrock)
        XCTAssertEqual(sent.request.url?.absoluteString,
                       "https://bedrock-runtime.us-east-1.amazonaws.com/model/us.amazon.nova-micro-v1%3A0/converse")
        XCTAssertEqual(sent.request.timeoutInterval, 3)
    }

    func testTheOtherProvidersKeepTheirModelEffortServerAndTimeoutWithOthersSaved() async throws {
        for key in ["openAITimeoutSeconds", "anthropicTimeoutSeconds", "claudePlanTimeoutSeconds", "ollamaTimeoutSeconds",
                    "openAICompatibleTimeoutSeconds", "azureOpenAITimeoutSeconds"] { save(45.0, for: key) }
        save("gpt-6.1-terra", for: "openAIModelID")
        save("high", for: "openAIReasoningEffort")
        save("claude-sonnet-5-5", for: "anthropicModelID")
        save("claude-sonnet-5-5", for: "claudePlanModelID")
        save("http://localhost:22434", for: "ollamaBaseURL")
        save("https://compatible.example/v1", for: "openAICompatibleBaseURL")
        save("fixture-model", for: "openAICompatibleModelID")
        save("https://fixture.openai.azure.com", for: "azureOpenAIEndpoint")
        save("fixture-deployment", for: "azureOpenAIDeployment")

        let openAI = try await request(of: .openAI)
        XCTAssertEqual(ProviderFixtureProtocol.json(openAI.body)["model"] as? String, "gpt-6-luna")
        XCTAssertEqual(ProviderFixtureProtocol.json(openAI.body)["reasoning_effort"] as? String, "none")
        XCTAssertEqual(openAI.request.timeoutInterval, 10)
        for provider in [CleanupProviderID.anthropic, .claudePlan] {
            let claude = try await request(of: provider)
            XCTAssertEqual(ProviderFixtureProtocol.json(claude.body)["model"] as? String, "claude-haiku-5-5", "\(provider)")
            XCTAssertEqual(claude.request.timeoutInterval, 10, "\(provider)")
        }
        let ollama = try await request(of: .ollama)
        XCTAssertEqual(ollama.request.url?.port, 11434)
        XCTAssertEqual(ollama.request.timeoutInterval, 15)
        for provider in [CleanupProviderID.openAICompatible, .azureOpenAI] {
            let sent = try await request(of: provider)
            XCTAssertEqual(sent.request.timeoutInterval, 10, "\(provider)")
        }
    }

    /// What `provider`, built by the app's factory with a made-up key, sends.
    /// No request leaves this process.
    private func request(of provider: CleanupProviderID) async throws -> (request: URLRequest, body: Data) {
        ProviderFixtureProtocol.reset()
        defer { ProviderFixtureProtocol.reset() }
        let session = ProviderFixtureProtocol.session()
        defer { session.invalidateAndCancel() }
        ProviderFixtureProtocol.handler = { _, _ in .http(status: 400, body: "{}") }
        let chat = try CleanupProviderFactory.make(provider, environment: CleanupProviderFactory.Environment(
            loadBedrockKey: { "made-up" },
            loadCleanupKey: { SavedCleanupKey(value: "made-up", server: CleanupProviderFactory.server(for: $0)) },
            session: session, bedrockService: BedrockCleanupService(session: session)
        ))
        _ = try? await chat.complete(ProviderChatRequest(
            systemPrompt: "Clean this up.", messages: [.init(role: .user, content: "um send the report")], maxOutputTokens: 50))
        return try XCTUnwrap(ProviderFixtureProtocol.requests.first, "\(provider) sent nothing")
    }

    // MARK: Every fixed setting

    /// Rule: whatever an earlier version saved for a fixed setting, WorkFlow
    /// reads the fixed value and leaves the saved one where it is. Checked for
    /// every fixed setting with every value below, wrong types included.
    func testNoSavedValueReachesAFixedSetting() {
        let prefs = AppPreferences.shared
        let read: [String: () -> Any] = [
            "holdToRecord": { prefs.holdToRecord }, "doublePressToTrigger": { prefs.doublePressToTrigger },
            "mouseButtonHotkey": { prefs.mouseButtonHotkey }, "modifierChordHotkey": { prefs.modifierChordHotkey },
            "fluidAudioModelVersion": { prefs.fluidAudioModelVersion }, "playSoundOnRecordStart": { prefs.playSoundOnRecordStart },
            "reduceBackgroundAudio": { prefs.reduceBackgroundAudio },
            "escCancelWithoutConfirmation": { prefs.escCancelWithoutConfirmation },
            "addSpaceAfterSentence": { prefs.addSpaceAfterSentence }, "meetingCleanupEnabled": { prefs.meetingCleanupEnabled },
            "compressRecordings": { prefs.compressRecordings }, "bedrockRegion": { prefs.bedrockRegion },
            "bedrockModelID": { prefs.bedrockModelID }, "bedrockTimeoutSeconds": { prefs.bedrockTimeoutSeconds },
            "ollamaBaseURL": { prefs.ollamaBaseURL }, "ollamaTimeoutSeconds": { prefs.ollamaTimeoutSeconds },
            "openAICompatibleTimeoutSeconds": { prefs.openAICompatibleTimeoutSeconds },
            "azureOpenAITimeoutSeconds": { prefs.azureOpenAITimeoutSeconds }, "openAIModelID": { prefs.openAIModelID },
            "openAIReasoningEffort": { prefs.openAIReasoningEffort }, "openAITimeoutSeconds": { prefs.openAITimeoutSeconds },
            "anthropicModelID": { prefs.anthropicModelID }, "anthropicTimeoutSeconds": { prefs.anthropicTimeoutSeconds },
            "chatGPTPlanReasoningEffort": { prefs.chatGPTPlanReasoningEffort },
            "chatGPTPlanTimeoutSeconds": { prefs.chatGPTPlanTimeoutSeconds },
            "claudePlanModelID": { prefs.claudePlanModelID }, "claudePlanTimeoutSeconds": { prefs.claudePlanTimeoutSeconds },
        ]
        let fixed = [
            "holdToRecord": "true", "doublePressToTrigger": "false", "mouseButtonHotkey": "none", "modifierChordHotkey": "none",
            "fluidAudioModelVersion": "v3", "playSoundOnRecordStart": "false", "reduceBackgroundAudio": "false",
            "escCancelWithoutConfirmation": "false", "addSpaceAfterSentence": "true", "meetingCleanupEnabled": "false",
            "compressRecordings": "true", "bedrockRegion": "us-east-1", "bedrockModelID": "us.amazon.nova-micro-v1:0",
            "bedrockTimeoutSeconds": "3.0", "ollamaBaseURL": "http://localhost:11434", "ollamaTimeoutSeconds": "15.0",
            "openAICompatibleTimeoutSeconds": "10.0", "azureOpenAITimeoutSeconds": "10.0", "openAIModelID": "gpt-6-luna",
            "openAIReasoningEffort": "none", "openAITimeoutSeconds": "10.0", "anthropicModelID": "claude-haiku-5-5",
            "anthropicTimeoutSeconds": "10.0", "chatGPTPlanReasoningEffort": "none", "chatGPTPlanTimeoutSeconds": "10.0",
            "claudePlanModelID": "claude-haiku-5-5", "claudePlanTimeoutSeconds": "10.0",
        ]
        let names = Set(Mirror(reflecting: FixedSettings()).children.compactMap(\.label))
        XCTAssertEqual(Set(read.keys), names, "Every fixed setting is checked")
        XCTAssertEqual(Set(fixed.keys), names, "Every fixed setting has its value here")

        let values: [Any] = [true, false, "", "none", "v2", "middle", "controlFn", "high", "eu-west-1", "http://localhost:22434",
                             0, 1, 0.5, 45.0, -1, Data([1]), ["a"]]
        for (key, value) in read {
            for candidate in values {
                save(candidate, for: key)
                XCTAssertEqual("\(value())", fixed[key], "\(key) with \(candidate) saved")
                XCTAssertEqual(UserDefaults.standard.object(forKey: key) as? NSObject, candidate as? NSObject, "\(key) stays saved")
            }
        }
    }

    private func wait(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), "Timed out waiting for \(what)")
    }
}
