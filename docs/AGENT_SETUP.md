# Agent setup runbook

This runbook lets a local coding agent install and verify WorkFlow without receiving or printing the user's secrets.

## Security boundary

- Never ask the user to paste an AWS or other provider key into chat, a terminal command, an environment variable, a source file, or a GitHub secret for normal app use.
- Never read or print WorkFlow Keychain items.
- The agent may navigate to WorkFlow's **Settings → AI**; the user types the key into the secure field and selects **Save & Test**, or chooses **Continue with ChatGPT** and signs in in their own browser.
- Never read, print, or copy the ChatGPT sign-in, the browser's sign-in reply, or the loopback callback address it opens.
- Apple-account, Keychain, Microphone, Accessibility, and Input Monitoring dialogs remain user-confirmed steps.

## Agent procedure

1. Verify the machine is Apple Silicon with macOS 14 or newer and that `git`, `xcodebuild`, and Homebrew are available.
2. Clone with submodules and install build dependencies:

   ```bash
   git clone --recurse-submodules https://github.com/picturesuo/WorkFlow.git
   cd WorkFlow
   brew install cmake libomp rust
   ```

3. Run the focused deterministic tests before installation. The test host runs under its own per-run bundle identifier, so the tests never read or change WorkFlow's preferences, concurrent runs never share one preferences domain, and no run adds a row to Accessibility or Input Monitoring:

   ```bash
   WORKFLOW_TEST_BUNDLE_ID="com.picturesuo.WorkFlow.fmtest.run$$"
   DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
   xcodebuild test \
     -scheme OpenSuperWhisper \
     -derivedDataPath build \
     -destination 'platform=macOS,arch=arm64' \
     CODE_SIGNING_ALLOWED=NO \
     PRODUCT_BUNDLE_IDENTIFIER="$WORKFLOW_TEST_BUNDLE_ID" \
     -only-testing:OpenSuperWhisperTests/RenamedAppMigrationTests \
     -only-testing:OpenSuperWhisperTests/LatestDictationGateTests \
     -only-testing:OpenSuperWhisperTests/LatestDictationDeliveryTests \
     -only-testing:OpenSuperWhisperTests/DictationBesideQueueTests \
     -only-testing:OpenSuperWhisperTests/DictationEndsOnItsOwnTests \
     -only-testing:OpenSuperWhisperTests/DictationFailureRecoveryTests \
     -only-testing:OpenSuperWhisperTests/ShortcutPressTests \
     -only-testing:OpenSuperWhisperTests/QueuedAudioRetentionTests \
     -only-testing:OpenSuperWhisperTests/RecordingRecoveryTests \
     -only-testing:OpenSuperWhisperTests/SettingsRequestTests \
     -only-testing:OpenSuperWhisperTests/SettingsLayoutTests \
     -only-testing:OpenSuperWhisperTests/ClipboardRestoreTests \
     -only-testing:OpenSuperWhisperTests/StyledPasteTests \
     -only-testing:OpenSuperWhisperTests/OnboardingShortcutOptionTests \
     -only-testing:OpenSuperWhisperTests/ModifierChordTriggerStateTests \
     -only-testing:OpenSuperWhisperTests/ModifierKeyMonitorChordBoundaryTests \
     -only-testing:OpenSuperWhisperTests/RecordingTriggerConfigurationTests \
     -only-testing:OpenSuperWhisperTests/PrivacyAccessTests \
     -only-testing:OpenSuperWhisperTests/EscapeCancelConfirmationTests \
     -only-testing:OpenSuperWhisperTests/StopTailRecorderTests \
     -only-testing:OpenSuperWhisperTests/StopTailRuleTests \
     -only-testing:OpenSuperWhisperTests/StopTailGateTests \
     -only-testing:OpenSuperWhisperTests/CleanupConnectionWarmerTests \
     -only-testing:OpenSuperWhisperTests/CleanupRetryTransportTests \
     -only-testing:OpenSuperWhisperTests/ChatGPTPlanRetryTests \
     -only-testing:OpenSuperWhisperTests/CleanupRetryDeadlineTests \
     -only-testing:OpenSuperWhisperTests/CleanupChunkFallbackTests \
     -only-testing:OpenSuperWhisperTests/OllamaKeepAliveTests \
     -only-testing:OpenSuperWhisperTests/CleanupDispositionHistoryTests \
     -only-testing:OpenSuperWhisperTests/BedrockCleanupServiceTests \
     -only-testing:OpenSuperWhisperTests/ProviderPipelineTests \
     -only-testing:OpenSuperWhisperTests/VocabularyTermsTests \
     -only-testing:OpenSuperWhisperTests/NameLookupTests \
     -only-testing:OpenSuperWhisperTests/NameFinderTests \
     -only-testing:OpenSuperWhisperTests/VocabularyPromptTests \
     -only-testing:OpenSuperWhisperTests/VocabularyCleanupTransportTests \
     -only-testing:OpenSuperWhisperTests/VocabularyBoosterTests \
     -only-testing:OpenSuperWhisperTests/VocabularyBoostingSettingTests \
     -only-testing:OpenSuperWhisperTests/OpenAIDirectTransportTests \
     -only-testing:OpenSuperWhisperTests/AnthropicTransportTests \
     -only-testing:OpenSuperWhisperTests/ProviderErrorTextTests \
     -only-testing:OpenSuperWhisperTests/DirectProviderFactoryTests \
     -only-testing:OpenSuperWhisperTests/ChatGPTPlanSignInTests \
     -only-testing:OpenSuperWhisperTests/ChatGPTPlanTokenTests \
     -only-testing:OpenSuperWhisperTests/ChatGPTPlanTransportTests \
     -only-testing:OpenSuperWhisperTests/CustomCleanupFilterStoreTests \
     -only-testing:OpenSuperWhisperTests/CustomCleanupPromptTests \
     -only-testing:OpenSuperWhisperTests/FilterInsightTests \
     -only-testing:OpenSuperWhisperTests/CustomFilterNumberGuardTests \
     -only-testing:OpenSuperWhisperTests/CustomFilterPipelineTests \
     -only-testing:OpenSuperWhisperTests/CustomFilterProviderTransportTests \
     -only-testing:OpenSuperWhisperTests/FilterAssistantPromptTests \
     -only-testing:OpenSuperWhisperTests/FilterAssistantTransportTests \
     -only-testing:OpenSuperWhisperTests/FilterAssistantSessionTests \
     -only-testing:OpenSuperWhisperTests/FilterAssistantMathCleanupTests \
     -only-testing:OpenSuperWhisperTests/FilterAssistantVoiceInputTests \
     -only-testing:OpenSuperWhisperTests/FilterAssistantLayoutTests \
     -only-testing:OpenSuperWhisperTests/FilterHomeTests \
     -only-testing:OpenSuperWhisperTests/AutoTrialTests \
     -only-testing:OpenSuperWhisperTests/FilterTrainingSessionTests \
     -only-testing:OpenSuperWhisperTests/FilterTrainingPromptTests \
     -only-testing:OpenSuperWhisperTests/TypedRuleTests \
     -only-testing:OpenSuperWhisperTests/FilterUseRuleTests \
     -only-testing:OpenSuperWhisperTests/FilterUseInSelectorTests \
     -only-testing:OpenSuperWhisperTests/FilterAutoQueueAndHistoryTests \
     -only-testing:OpenSuperWhisperTests/FilterAutoSelectorTests \
     -only-testing:OpenSuperWhisperTests/FilterCollectionStoreTests \
     -only-testing:OpenSuperWhisperTests/HesitationFilterTests \
     -only-testing:OpenSuperWhisperTests/FilterAutoPipelineTests \
     -only-testing:OpenSuperWhisperTests/SubjectSignalsTests \
     -only-testing:OpenSuperWhisperTests/SubjectAutoTests \
     -only-testing:OpenSuperWhisperTests/MathDigitsTests \
     -only-testing:OpenSuperWhisperTests/SubjectSettingsRenderTests \
     -only-testing:OpenSuperWhisperTests/SubjectSignalsRecognizedSpeechTests \
     -only-testing:OpenSuperWhisperTests/SubjectSettingsBindingTests \
     -only-testing:OpenSuperWhisperTests/SubjectRegenerationTests \
     -only-testing:OpenSuperWhisperTests/SubjectNotationTransportTests \
     -only-testing:OpenSuperWhisperTests/FilterAssistantTriggerTests \
     -only-testing:OpenSuperWhisperTests/BrandPaletteTests \
     -only-testing:OpenSuperWhisperTests/BrandLayoutTests \
     -only-testing:OpenSuperWhisperTests/MainWindowLayoutTests \
     -only-testing:OpenSuperWhisperTests/RecordControlTests \
     -only-testing:OpenSuperWhisperTests/IndicatorPlacementTests \
     -only-testing:OpenSuperWhisperTests/CapsuleColorTests \
     -only-testing:OpenSuperWhisperTests/CapsuleColorRenderTests \
     -only-testing:OpenSuperWhisperTests/ShareReadyRenderTests \
     -only-testing:OpenSuperWhisperTests/MeaningPreservationGuardTests \
     -only-testing:OpenSuperWhisperTests/CleanupReplyCompletenessTransportTests \
     -only-testing:OpenSuperWhisperTests/RecognizerToCleanupTraceTests \
     -only-testing:OpenSuperWhisperTests/RepeatedTakeGuardTests \
     -only-testing:OpenSuperWhisperTests/RepeatedTakeDictationTests \
     -only-testing:OpenSuperWhisperTests/CustomFilterHistoryTests \
     -only-testing:OpenSuperWhisperTests/SpeakingEfficiencyTests \
     -only-testing:OpenSuperWhisperTests/SpeakingEfficiencyStoreTests \
     -only-testing:OpenSuperWhisperTests/SpeechActivityTests \
     -only-testing:OpenSuperWhisperTests/SileroStopTailTests \
     -only-testing:OpenSuperWhisperTests/SpeakingLayoutTests \
     -only-testing:OpenSuperWhisperTests/CustomFilterImmediacyTests \
     -only-testing:OpenSuperWhisperTests/CustomFilterDigitsChoiceTests \
     -only-testing:OpenSuperWhisperTests/RewriteOnlyContractTests \
     -only-testing:OpenSuperWhisperTests/RewriteOnlyGuardTests \
     -only-testing:OpenSuperWhisperTests/NumericPreservationGuardTests \
     -only-testing:OpenSuperWhisperTests/HomeworkNumberFormattingTests \
     -only-testing:OpenSuperWhisperTests/DictationSourceEvidenceTests \
     -only-testing:OpenSuperWhisperTests/CorrectionAlignerTests \
     -only-testing:OpenSuperWhisperTests/CorrectionPreferenceValidationTests \
     -only-testing:OpenSuperWhisperTests/LearnedPreferenceStoreTests \
     -only-testing:OpenSuperWhisperTests/LearnedPreferenceScopeTests \
     -only-testing:OpenSuperWhisperTests/CorrectionLearningSessionTests \
     -only-testing:OpenSuperWhisperTests/LearnedWordChangeTests \
     -only-testing:OpenSuperWhisperTests/PreferenceLearningFlowTests \
     -only-testing:OpenSuperWhisperTests/FinishedFolderMatchTests \
     -only-testing:OpenSuperWhisperTests/FinishedFolderSessionTests \
     -only-testing:OpenSuperWhisperTests/AutoWordSuggesterTests \
     -only-testing:OpenSuperWhisperTests/DocumentTextExtractorTests \
     -only-testing:OpenSuperWhisperTests/DocumentTypeLookupTests \
     -only-testing:OpenSuperWhisperTests/AutocorrectBindingTests \
     -only-testing:OpenSuperWhisperTests/CoreAudioDeviceLookupTests \
     -only-testing:OpenSuperWhisperTests/BackgroundAudioReductionTests \
     -only-testing:OpenSuperWhisperTests/WhisperConversionFingerprintTests \
     -only-testing:OpenSuperWhisperTests/WhisperProgressCallbackTests \
     -only-testing:OpenSuperWhisperTests/DictationLearningFlowTests \
     -only-testing:OpenSuperWhisperTests/UpgradeChainPressureTests \
     -only-testing:OpenSuperWhisperTests/NativeProviderJourneyTests \
     -only-testing:OpenSuperWhisperTests/BurstAndLateReplyPressureTests \
     -only-testing:OpenSuperWhisperTests/SpeechSegmenterTests \
     -only-testing:OpenSuperWhisperTests/SegmentedTranscriberTests \
     -only-testing:OpenSuperWhisperTests/GrowingWAVReaderTests \
     -only-testing:OpenSuperWhisperTests/LiveTranscriptionTests \
     -only-testing:OpenSuperWhisperTests/LiveTranscriptionServiceTests \
     -only-testing:OpenSuperWhisperTests/SpeechAudioReaderTests \
     -only-testing:OpenSuperWhisperTests/MultichannelRecognitionTests \
     -only-testing:OpenSuperWhisperTests/RecorderLifecycleTests \
     -only-testing:OpenSuperWhisperTests/MeetingLifecycleTests \
     -only-testing:OpenSuperWhisperTests/MeetingStartHeaderTests \
     -only-testing:OpenSuperWhisperTests/RecordingMeterCostTests \
     -only-testing:OpenSuperWhisperTests/RecordingAudioCompressorTests \
     -only-testing:OpenSuperWhisperTests/RecordingCompressionStoreTests \
     -only-testing:OpenSuperWhisperTests/StorageSettingsRenderTests \
     -only-testing:OpenSuperWhisperTests/SpeechModelStorageTests \
     -skip-testing:OpenSuperWhisperTests/ClipboardRestoreTests/testMissingTargetDoesNotRedirectPasteAndKeepsTranscriptOnClipboard
   ```

   The skipped `ClipboardRestoreTests` case writes the system clipboard, so run it only by hand in an interactive session; the other `ClipboardRestoreTests` use private named pasteboards. `RecognizerToCleanupTraceTests` skips itself unless the Parakeet v3 model is already cached. `DictationBesideQueueTests` holds a meeting in the transcription queue on a scripted engine and drives the capsule on a scripted recorder; `DictationBesideMeetingModelTests` does the same with the repository's tiny Whisper model and, when it is already cached, Parakeet v3. Both read pasting at the capsule's delivery call and take audio from files, so they prove a dictation is recognized and delivered while a meeting is transcribed, not a real microphone or a paste into another app. `DictationEndsOnItsOwnTests` posts the notifications macOS sends before it sleeps and when another user takes over, and a stand-in for the screen lock's, while the capsule records on a scripted recorder, and `RecorderLifecycleTests` runs the bundled speech detector on `jfk.wav` followed by silence in recordings of one, two and four channels, so together they prove a dictation ends on sleep, a lock, a user switch and after a long silence with its audio and words kept, and a meeting does not, not that a real lid close or user switch posts its notification, that macOS posts `com.apple.screenIsLocked` on a real lock, what `AVAudioRecorder` writes for a real multi-input device, or how a real room's noise scores. `ShortcutPressTests` presses through the shortcut's own handlers with an invisible capsule on a scripted recorder, so it proves which presses start, stop or cancel a dictation while the capsule shows a notice, not that macOS delivers a real key or how a real microphone opens. `BackgroundAudioReductionTests` drives the capture with a scripted engine and the repository's tiny Whisper model, so it proves the setting, format conversion, and device-change handling, not how much music macOS voice processing removes. `CapsuleColorTests` checks the Recording capsule color setting's tones and contrast with a palette model, and `CapsuleColorRenderTests` draws the charcoal capsule in every color offscreen, so together they prove the stored setting, the tones, and the charcoal drawing, not how colored Liquid Glass looks on screen; `CapsuleColorOnScreenTests` photographs the real panel and the Settings sample on colored glass and skips itself unless `WF_CAPSULE_COLOR_ONSCREEN_OUT` names an output folder. `RecordControlTests` and `ShareReadyRenderTests` render the record control, the main window's toolbar, and floating indicator offscreen with synthetic levels and History, so they prove colors, sizes, contrast, and Reduce Motion behavior, not how a real microphone sounds; set `TEST_RUNNER_WF_RENDER_DIR` to keep their PNGs. On macOS 26 the floating indicator's Liquid Glass is drawn only on screen, so its glass contrast check is a palette model and the renders show the charcoal fallback or the words without the glass; `IndicatorOnScreenCostTests` shows the real panel, measures its CPU and the window server's, and skips itself unless `WF_CAPSULE_ONSCREEN_OUT` names an output folder and `WF_CAPSULE_REVISION` names the revision. `MainWindowFullScreenTests` takes the main window into full screen and back on the display it runs on and photographs its toolbar, and skips itself unless `WF_FULL_SCREEN_OUT` names an output folder. `RecordingMeterCostTests` counts how often SwiftUI lays the toolbar's record control and the main window out while synthetic levels arrive, in windows that are never shown and that report being on or off screen as the test says, so it proves a recording does not redraw a window nobody can see and a silent microphone redraws nothing, not what a window on a real display costs. `SpeechActivityTests` and `SpeakingEfficiencyStoreTests` run the bundled speech detector on the repository's `jfk.wav` and synthetic silence, noise, and tones, so they prove the measurement and its wiring, not how a real microphone and room sound. `DictationLearningFlowTests`, `PreferenceLearningFlowTests`, `CustomFilterImmediacyTests`, `RewriteOnlyContractTests`, and `RepeatedTakeDictationTests` use scripted stand-ins for the recognizer and providers, so they prove the plumbing and the guard, not real provider quality. `FinishedFolderSessionTests` writes finished copies of synthetic dictations into a private temporary folder, lets real file system events find them, and learns through a scripted classifier, so it proves which files are badged, that checking sends nothing, what one Learn sends with the newest copy winning, and what stays pending after a failure, not how a real provider classifies the edits; `AutoWordSuggesterTests` counts words in synthetic History, so it proves which words are offered and that nothing is added without a press. `UpgradeChainPressureTests` takes an older History and preferences through every later migration and three relaunches; `NativeProviderJourneyTests` sends queued dictations, regenerations, provider failures, and Learn through the production provider factory to in-process OpenAI, Anthropic, Bedrock, and OpenAI-compatible replies; and `BurstAndLateReplyPressureTests` holds replies to check that queued bursts keep the filter they captured and a late reply never pastes over a newer dictation. They use scripted speech and placeholder keys, so they prove persistence, request shape, and ordering, not real speech, paste, or provider quality. `SpeechSegmenterTests`, `SegmentedTranscriberTests`, `GrowingWAVReaderTests`, `LiveTranscriptionTests`, and `LiveTranscriptionServiceTests` write recordings with AVAudioFile, the recorder's own file writer, and stand a scripted recognizer in for Parakeet, so they prove that a dictation recognized while it records gets exactly the pieces and text of the finished file and falls back to the file whenever the audio, engine, or language differs, not how a real microphone's file grows or how well Parakeet hears; `Scripts/dictation-benchmark` measures that with the real model. `StopTailRecorderTests` and `StopTailRuleTests` run the real recorder on scripted hardware with a scripted decision, and the stop-tail rule on synthetic levels, so they prove that a stop ends at the earlier of the 0.25 s timer and a decision to skip it, waits for audio delivered before the release to reach the file, and keeps the whole tail for meetings and voice input to the filter assistant, not how a real microphone writes its file; `SileroStopTailTests` runs the bundled speech detector on `jfk.wav`, alone and with steady noise mixed in, so it proves that a word begun just before the release or spoken softly keeps the tail, and that a noisy room keeps it whatever the detector hears, not how a real room sounds. `StopTailGateTests` checks the finished-skip gate the benchmark applies on texts recognized from public LibriSpeech files, and on one written sentence with numbers as digits, so it proves the scoring, not real recognition. `StopTailBenchmarkTests` in `Scripts/dictation-benchmark` checks last words and stop timing on real speech, and the opt-in `LiveMicrophoneStopTailTests` checks the decision with the real microphone, by playing speech aloud or with a person dictating (it plays speech through the speakers and needs microphone access; see that README). `CleanupConnectionWarmerTests` sends the dictation-start warm request to an in-process reply, so it proves where the request goes, what it carries, that it follows no redirect and is not repeated while one is on its way, and when it is sent; it also stalls a warm-up's TLS handshake at a server on this Mac and shows the cleanup request after it on the same session is not held up. It does not show that a real provider keeps the connection; `CleanupWarmLiveTests` measures that. `CleanupRetryTransportTests`, `ChatGPTPlanRetryTests` and `CleanupRetryDeadlineTests` send cleanups through the production factory to in-process replies that fail once with 429 or a 5xx, or stall, so they prove which failures get a second try, that it waits for a Retry-After that fits, and that the whole call never runs past the provider's timeout, not how a real provider recovers; `CleanupChunkFallbackTests` fails one part of a long dictation through a scripted provider, `OllamaKeepAliveTests` reads the keep_alive WorkFlow sends, not what a real Ollama keeps loaded, and `CleanupDispositionHistoryTests` saves outcomes to a History file in a private folder and runs the fallback-rate query from `docs/perf/cleanup-fallback.md` on it. `SubjectSignalsTests` scores the 80 sentences written for the math and science check in `OpenSuperWhisperTests/Fixtures/SubjectSignals` against the frozen prototype's own scores and against what Parakeet v3 and the tiny Whisper model heard when macOS voices spoke the 50 held-out ones, so it proves the rules on synthetic speech, not how a real homework dictation scores. `SubjectAutoTests`, `MathDigitsTests`, `SubjectSettingsBindingTests` and `SubjectRegenerationTests` drive Auto, the digits step, the settings bindings and History's Regenerate with a scripted recognizer and an echoing provider, and `SubjectNotationTransportTests` sends the Math & science starter through the OpenAI-compatible adapter to scripted local replies, so they prove the wiring and the guard, not real provider quality; `SubjectSignalsRecognizedSpeechTests` speaks the held-out sentences with macOS voices and sends them through Parakeet v3, the transcription queue, Auto and History, and skips itself unless the complete model is already cached or `TEST_RUNNER_WF_ALLOW_MODEL_DOWNLOAD=1` lets it download the model, and the fixture voices are installed; when `TEST_RUNNER_WF_ALLOW_MODEL_DOWNLOAD=1` or `TEST_RUNNER_WF_SUBJECT_OUT` asks for the run, a missing prerequisite fails it instead. `RecordingRecoveryTests` writes synthetic tones into a private folder that stands in for the temporary recordings folder and uses a private in-memory History, so it proves which leftover recordings a launch adopts, how an unfinished header is repaired, and that nothing is deleted. Its unfinished files copy what a killed `AVAudioFile` writer was seen to leave; what a killed `AVAudioRecorder` leaves was not observed. `SpeechAudioReaderTests` writes recordings with two to sixteen channels in the recorder's own settings, with the repository's `jfk.wav` as the voice, so it proves which channels reach Parakeet and Whisper and at what level, not what `AVAudioRecorder` writes for a real multi-input device; `MultichannelRecognitionTests` sends the same recordings through Parakeet v3 and skips itself unless that model is already cached. `RecorderLifecycleTests` and `MeetingLifecycleTests` run the real recorder and meeting controller on scripted hardware that writes synthetic tones, so they prove what the recorder asks of the hardware, publishes, and leaves on disk across starts, stops, cancels, a capture that dies, and overlapping sessions, not how `AVAudioRecorder`, a Bluetooth microphone, or a device that is unplugged behaves. `RecordingAudioCompressorTests` and `RecordingCompressionStoreTests` compress the repository's `jfk.wav` into a private on-disk History and recognize the result with the tiny Whisper model, so they prove the AAC file, that a copy missing sample frames is refused, that a launch compresses older recordings with nothing pressed and changes nothing of a row but its audio file, that a pass cut short carries on at the next launch, that transcripts stay, and that a requeued, playing, or unreadable recording keeps its WAV, not how long a real History takes; `Scripts/dictation-benchmark`'s `segmented-aac` variant compares Parakeet's word error on AAC copies. `StorageSettingsRenderTests` draws Settings' History storage group offscreen and reads its rows back, so it proves which rows are shown, not how the Settings window looks on a display. When compaction changes, also run `RecordingCompactionRealShapeTests` alone, with `TEST_RUNNER_WF_COMPACTION_PROBE_DIR` set to an empty folder and `TEST_RUNNER_WF_TEST_RECORDINGS_DIR` to a `recordings` folder inside it, so its audio is out of reach of other test runs: it builds a History of a few thousand recordings there, several gigabytes, kills the test host mid-pass when `TEST_RUNNER_WF_COMPACTION_PROBE_KILL_AFTER` is set, and on the next run checks every row and that every recording plays, then writes its report. `SpeechModelStorageTests` sizes and removes stand-in model folders in a private folder, never the real model caches.

4. Install the app. The WorkFlow wave icon is already included in the repository:

   ```bash
   ./Scripts/install-local.sh
   open /Applications/WorkFlow.app
   ```

5. On macOS 26 or newer, the installer may reuse the exact trusted signer from a working WorkFlow or earlier Chat installation. If it reports no acceptable identity, direct the user to Xcode → Settings → Accounts → Manage Certificates → `+` → Apple Development. Retry only after the user completes that step.
6. Ask the user to approve WorkFlow under Microphone and Accessibility. Input Monitoring is also required when the user selects `Fn`, `Control`+`Fn`, or another single-modifier shortcut. Upgrades must re-grant these permissions because macOS ties them to the old app identity. Do not automate privacy approval.
7. Verify `WorkFlow.app` is running, its visible version is current, and its bundle identifier is `com.picturesuo.WorkFlow`. For an upgrade, confirm preferences and History were copied from the legacy identity; never delete the legacy data automatically.
8. Have the user perform one short dictation with their selected shortcut in a disposable text field. Confirm the newest spoken text appears and History contains the same result.
9. Set **Technical** in the WorkFlow menu-bar menu and have the user dictate a verbose technical request. Confirm History labels it Technical and, once its active speech is measured, shows its time saved and how many times faster than the assumed typing speed. Repeat with Homework only when the user wants to validate long-form behavior; do not fabricate samples in their History.
10. To use a ChatGPT plan, open **Settings → AI**, let the user choose **Continue with ChatGPT**, sign in, and select **Test**. For Claude plan credits, Bedrock, OpenAI, Anthropic, or Azure OpenAI, open **Settings → AI**, let the user enter the key, then let the user choose **Save & Test**. For Azure, the user also enters the resource endpoint and deployment name. Confirm a successful status with token counts. Leave the key field blank in all captured logs and screenshots.
11. To verify Writing mode or learning, let the user select **Writing** (or another mode), dictate into a disposable document, edit it, then paste the whole finished document into **Learn** in the main window's sidebar, pick that mode or filter next to **For**, and select **Suggest rules**. Review the destination before sending. Confirm any suggested rules appear for **Keep** or **Skip**, and that the learned preferences and kept rules are listed on that mode's or filter's page under **Filters**. Do not fabricate samples in their History.
12. To verify custom filters, let the user create one with **New filter** on the **Filters** overview (for example the **Everyday with digits** starter, which turns on **Write quantities as digits**), select it in the menu bar's **Filter** menu without restarting, and dictate a sentence with a spoken quantity such as "fifteen percent". Confirm the result shows 15% and History labels it with the filter name. Do not fabricate samples in their History. To verify AI drafting, let the user type a request on the New filter page (and optionally add a sample file), choose **Draft**, review the draft, try a sentence, and choose **Save filter**.

## Definition of done

- `/Applications/WorkFlow.app` launches and remains available in the menu bar.
- The app has Microphone and Accessibility permissions, plus Input Monitoring when a single-modifier or `Control`+`Fn` shortcut is selected.
- A short hold/release with the selected shortcut produces the newest transcript in the original target.
- The same transcript appears in History and remains available on the clipboard.
- The dictation filter is selectable from the main window's toolbar and the menu bar; new dictations show time saved and how many times faster than the assumed typing speed, by estimated active speech, never token ratios.
- If remote cleanup is requested, the in-app connection test passes and the $0.25 monthly estimated-cost stop is enabled.
- No credential appears in shell history, process arguments, source control, logs, or agent conversation.
