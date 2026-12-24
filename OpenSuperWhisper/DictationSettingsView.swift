import AppKit
import FluidAudio
import KeyboardShortcuts
import SwiftUI

/// The basics: how dictation starts, what hears it, and where the text goes.
/// Everything else waits behind More options.
struct DictationSettingsView: View {
    @ObservedObject var viewModel: SettingsViewModel
    @ObservedObject var permissionsManager: PermissionsManager
    @State private var showsModels = false
    @State private var showsMoreOptions = false
    @State private var downloadError: String?
    @State private var meetingCleanupEnabled = AppPreferences.shared.meetingCleanupEnabled

    private enum ShortcutChoice: Hashable {
        case modifier(ModifierKey)
        case chord(ModifierChord)
        case keyCombination
        case mouseButton
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsPaneHeader(
                title: "Dictation",
                subtitle: "Press a shortcut, speak, and your words appear where you’re typing."
            )
            shortcutGroup
            recordingGroup
            speechGroup
            afterDictationGroup
            RecordingCapsuleSettingsGroup()
            SpeakingSettingsGroup(viewModel: viewModel)
            moreOptions
        }
        .alert("Download failed", isPresented: Binding(
            get: { downloadError != nil },
            set: { if !$0 { downloadError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(downloadError ?? "")
        }
    }

    // MARK: Shortcut

    private var shortcutChoice: ShortcutChoice {
        switch RecordingTriggerConfiguration(
            mouseButton: viewModel.mouseButtonHotkey,
            chord: viewModel.modifierChordHotkey,
            modifierKey: viewModel.modifierOnlyHotkey,
            secondaryModifierKey: viewModel.secondaryModifierOnlyHotkey
        ) {
        case .mouseButton: return .mouseButton
        case .chord(let chord): return .chord(chord)
        case .modifierKeys(let primary, _): return .modifier(primary)
        case .keyCombination: return .keyCombination
        }
    }

    private var shortcutBinding: Binding<ShortcutChoice> {
        Binding(
            get: { shortcutChoice },
            set: { choice in
                switch choice {
                case .modifier(let key):
                    viewModel.mouseButtonHotkey = .none
                    viewModel.modifierChordHotkey = .none
                    viewModel.modifierOnlyHotkey = key
                    if viewModel.secondaryModifierOnlyHotkey == key {
                        viewModel.secondaryModifierOnlyHotkey = .none
                    }
                case .chord(let chord):
                    // The modifier keys stay stored so choosing them again restores them.
                    viewModel.mouseButtonHotkey = .none
                    viewModel.modifierChordHotkey = chord
                case .keyCombination:
                    viewModel.mouseButtonHotkey = .none
                    viewModel.modifierChordHotkey = .none
                    viewModel.modifierOnlyHotkey = .none
                case .mouseButton:
                    viewModel.modifierChordHotkey = .none
                    viewModel.modifierOnlyHotkey = .none
                    if viewModel.mouseButtonHotkey == .none {
                        viewModel.mouseButtonHotkey = .middle
                    }
                }
            }
        )
    }

    private var shortcutGroup: some View {
        SettingsGroup(title: "Shortcut") {
            SettingsRow(title: "Start dictation") {
                Picker("Shortcut that starts dictation", selection: shortcutBinding) {
                    Section("Modifier key") {
                        ForEach(ModifierKey.allCases.filter { $0 != .none }) { key in
                            Text(key.displayName).tag(ShortcutChoice.modifier(key))
                        }
                    }
                    Section("Two keys") {
                        ForEach(ModifierChord.allCases.filter { $0 != .none }) { chord in
                            Text(chord.displayName).tag(ShortcutChoice.chord(chord))
                        }
                    }
                    Section("Other") {
                        Text("Key combination").tag(ShortcutChoice.keyCombination)
                        Text("Mouse button").tag(ShortcutChoice.mouseButton)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }

            switch shortcutChoice {
            case .modifier(let primary):
                SettingsDivider()
                SettingsRow(
                    title: "Second key",
                    detail: "Either key starts dictation, for example Control on a keyboard without Fn."
                ) {
                    Picker("Second key that also starts dictation", selection: $viewModel.secondaryModifierOnlyHotkey) {
                        ForEach(ModifierKey.allCases.filter { $0 != primary }) { key in
                            Text(key.displayName).tag(key)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                }
                inputMonitoringNotice(holding: "\(primary.displayName) while you hold it")
            case .chord:
                SettingsDivider()
                SettingsRow(
                    title: "Control and Fn together",
                    detail: Self.chordHelp
                ) {
                    EmptyView()
                }
                inputMonitoringNotice(holding: "Control and Fn while you hold them")
            case .keyCombination:
                SettingsDivider()
                SettingsRow(title: "Key combination", detail: "Works without extra permissions.") {
                    KeyboardShortcuts.Recorder("", name: .toggleRecord)
                        .fixedSize()
                        .accessibilityLabel("Record a key combination")
                }
            case .mouseButton:
                SettingsDivider()
                SettingsRow(
                    title: "Mouse button",
                    detail: "Left and right are reserved; pick the middle or a thumb button."
                ) {
                    Picker("Mouse button", selection: $viewModel.mouseButtonHotkey) {
                        ForEach(MouseButton.allCases.filter { $0 != .none }) { button in
                            Text(button.displayName).tag(button)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                }
                if permissionsManager.hasCompletedInitialCheck && !permissionsManager.isAccessibilityPermissionGranted {
                    SettingsDivider()
                    SettingsNotice(
                        title: "Turn on Accessibility",
                        detail: "macOS needs it to use a mouse button as a shortcut. Only the selected button is intercepted."
                    ) {
                        Button("Grant…") {
                            permissionsManager.requestAccessibilityPermissionOrOpenSystemPreferences()
                        }
                        .controlSize(.small)
                        .accessibilityLabel("Grant Accessibility")
                    }
                }
            }
        }
    }

    static let chordHelp = "Let go of either key to finish. Fn or Control alone does nothing. If the emoji picker, an input source switch, or macOS Dictation also opens, set System Settings › Keyboard › Press 🌐 key to Do Nothing. No Fn key? Use a key combination."

    @ViewBuilder
    private func inputMonitoringNotice(holding: String) -> some View {
        if permissionsManager.hasCompletedInitialCheck && !permissionsManager.isInputMonitoringPermissionGranted {
            SettingsDivider()
            SettingsNotice(
                title: "Turn on Input Monitoring",
                detail: "macOS needs it to notice \(holding). Until then this shortcut is off. WorkFlow reads only modifier keys and whether another key is pressed, never what you type."
            ) {
                Button("Grant…") {
                    permissionsManager.requestInputMonitoringPermissionOrOpenSystemPreferences()
                }
                .controlSize(.small)
                .accessibilityLabel("Grant Input Monitoring")
            }
        }
    }

    // MARK: Recording

    private static let silenceMinutes = Int(LongSilenceWatch.standardLimit / 60)

    private var recordingGroup: some View {
        SettingsGroup(title: "Recording") {
            SettingsRow(
                title: viewModel.holdToRecord ? "Hold to talk" : "Tap to start and stop",
                detail: viewModel.holdToRecord
                    ? "Hold the shortcut while you speak and let go to finish. A quick tap keeps listening until you press it again, the Mac sleeps or locks, or \(Self.silenceMinutes) minutes pass without speech."
                    : "Press the shortcut once to start and again to finish. It also stops when the Mac sleeps or locks, or after \(Self.silenceMinutes) minutes without speech."
            ) {
                Picker("How the shortcut records", selection: $viewModel.holdToRecord) {
                    Text("Hold").tag(true)
                    Text("Tap").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityValue(viewModel.holdToRecord ? "Hold to talk" : "Tap to start and stop")
            }
            SettingsDivider()
            SettingsToggleRow(
                title: "Reduce background audio",
                detail: Self.backgroundAudioHelp,
                isOn: $viewModel.reduceBackgroundAudio
            )
            BackgroundAudioReductionNotice(isOn: viewModel.reduceBackgroundAudio)
        }
    }

    static let backgroundAudioHelp = "Uses macOS voice processing, which may reduce music and other sound from this Mac’s speakers, plus steady noise. Sound from other devices and nearby voices can still come through."

    // MARK: Speech

    private var speechGroup: some View {
        SettingsGroup(title: "Speech") {
            SettingsRow(title: "Speech model", detail: viewModel.speechModelDetail(viewModel.currentSpeechModel)) {
                Picker("Speech model", selection: Binding(
                    get: { viewModel.currentSpeechModel },
                    set: { viewModel.useSpeechModel($0) }
                )) {
                    let options = viewModel.speechModelOptions
                    let parakeet = options.filter { if case .parakeet = $0.choice { return true } else { return false } }
                    let whisper = options.filter { if case .whisper = $0.choice { return true } else { return false } }
                    if !parakeet.isEmpty {
                        Section("Parakeet") {
                            ForEach(parakeet) { Text($0.name).tag($0.choice) }
                        }
                    }
                    if !whisper.isEmpty {
                        Section("Whisper") {
                            ForEach(whisper) { Text($0.name).tag($0.choice) }
                        }
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .disabled(viewModel.isDownloading)
            }
            SettingsDivider()
            SettingsRow(title: "Language") {
                Picker("Dictation language", selection: $viewModel.selectedLanguage) {
                    ForEach(viewModel.supportedLanguages, id: \.self) { code in
                        Text(LanguageUtil.languageNames[code] ?? code).tag(code)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }
            if Settings.asianLanguages.contains(viewModel.selectedLanguage) {
                SettingsDivider()
                SettingsToggleRow(
                    title: "Asian autocorrect",
                    detail: "Fixes spacing and punctuation for Chinese, Japanese, and Korean.",
                    isOn: $viewModel.useAsianAutocorrect
                )
            }
            SettingsDivider()
            SettingsDisclosureRow(
                title: "Download models",
                detail: viewModel.isDownloading
                    ? "Downloading \(viewModel.downloadingModelName ?? "a model")…"
                    : "Every model runs on this Mac.",
                isExpanded: $showsModels
            )
            if showsModels {
                ForEach(viewModel.downloadableFluidAudioModels) { model in
                    SettingsDivider()
                    modelRow(
                        name: model.name,
                        description: model.description,
                        size: model.sizeString,
                        choice: .parakeet(version: model.version),
                        isDownloaded: model.isDownloaded,
                        progress: model.downloadProgress,
                        source: nil
                    ) { download(model) }
                }
                ForEach(viewModel.downloadableModels.filter {
                    SettingsDownloadableModels.isVisible($0,
                        selectedLanguage: viewModel.selectedLanguage,
                        systemLanguage: LanguageUtil.getSystemLanguage())
                }) { model in
                    SettingsDivider()
                    modelRow(
                        name: "Whisper \(model.name)",
                        description: model.description,
                        size: model.sizeString,
                        choice: .whisper(filename: model.filename),
                        isDownloaded: model.isDownloaded,
                        progress: model.downloadProgress,
                        source: model.huggingFacePageURL
                    ) { download(model) }
                }
                SettingsDivider()
                SettingsRow(title: "Model files") {
                    HStack(spacing: WFSpace.sm) {
                        Button("Parakeet Folder") {
                            NSWorkspace.shared.open(AsrModels.defaultCacheDirectory(for: .v3).deletingLastPathComponent())
                        }
                        Button("Whisper Folder") {
                            NSWorkspace.shared.open(WhisperModelManager.shared.modelsDirectory)
                        }
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    static func totalSize(_ models: [SpeechModelStorage.InstalledModel]) -> String {
        ByteCountFormatter.string(fromByteCount: models.reduce(0) { $0 + $1.bytes }, countStyle: .file)
    }

    static func modelList(_ models: [SpeechModelStorage.InstalledModel]) -> String {
        models
            .map { "\($0.name), \(ByteCountFormatter.string(fromByteCount: $0.bytes, countStyle: .file))" }
            .joined(separator: " · ")
    }

    /// Says which removed models WorkFlow can download again and which it
    /// cannot, such as a Whisper file added by hand.
    static func removalMessage(_ models: [SpeechModelStorage.InstalledModel]) -> String {
        let again = models.filter { SpeechModelStorage.canDownloadAgain($0.choice) }
        let lost = models.filter { !SpeechModelStorage.canDownloadAgain($0.choice) }
        var parts = ["\(modelList(models)) will be deleted from this Mac. The model in use stays."]
        if !again.isEmpty {
            parts.append(lost.isEmpty
                ? "You can download them again under Dictation, Download models."
                : "\(again.map(\.name).joined(separator: ", ")) can be downloaded again under Dictation, Download models.")
        }
        if !lost.isEmpty {
            parts.append("\(lost.map(\.name).joined(separator: ", ")) cannot be downloaded again from WorkFlow.")
        }
        return parts.joined(separator: " ")
    }

    private func modelRow(
        name: String,
        description: String,
        size: String,
        choice: SpeechModelChoice,
        isDownloaded: Bool,
        progress: Double,
        source: URL?,
        download: @escaping () -> Void
    ) -> some View {
        let isDownloadingThis = viewModel.isDownloading && viewModel.downloadingModelName == nameForDownload(choice)
        return SettingsRow(title: name, detail: description) {
            if let source, let owner = huggingFaceOwner(fromPageURL: source) {
                SettingsWebLink(owner, destination: source)
                    .accessibilityLabel("\(name) on Hugging Face, by \(owner)")
            }
            if isDownloadingThis {
                HStack(spacing: WFSpace.sm) {
                    ProgressView(value: progress)
                        .frame(width: 80)
                        .accessibilityLabel("Downloading \(name)")
                        .accessibilityValue("\(Int(progress * 100)) percent")
                    Button("Cancel") { viewModel.cancelDownload() }
                        .controlSize(.small)
                }
            } else if isDownloaded {
                if viewModel.currentSpeechModel == choice {
                    Label("In use", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.medium))
                        .labelStyle(.titleAndIcon)
                        .foregroundStyle(.secondary)
                } else {
                    Button("Use") { viewModel.useSpeechModel(choice) }
                        .controlSize(.small)
                        .accessibilityLabel("Use \(name)")
                }
            } else {
                HStack(spacing: WFSpace.sm) {
                    Text(size)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button("Download", action: download)
                        .controlSize(.small)
                        .disabled(viewModel.isDownloading)
                        .accessibilityLabel("Download \(name), \(size)")
                }
            }
        }
    }

    private func nameForDownload(_ choice: SpeechModelChoice) -> String? {
        switch choice {
        case .parakeet(let version):
            viewModel.downloadableFluidAudioModels.first { $0.version == version }?.name
        case .whisper(let filename):
            viewModel.downloadableModels.first { $0.filename == filename }?.name
        }
    }

    /// A finished download becomes the model in use, as it always has.
    private func download(_ model: SettingsFluidAudioModel) {
        Task {
            do {
                try await viewModel.downloadFluidAudioModel(model)
                if viewModel.downloadableFluidAudioModels.first(where: { $0.version == model.version })?.isDownloaded == true {
                    viewModel.useSpeechModel(.parakeet(version: model.version))
                }
            } catch is CancellationError {
            } catch {
                downloadError = error.localizedDescription
            }
        }
    }

    private func download(_ model: SettingsDownloadableModel) {
        Task {
            do {
                try await viewModel.downloadModel(model)
                if viewModel.downloadableModels.first(where: { $0.filename == model.filename })?.isDownloaded == true {
                    viewModel.useSpeechModel(.whisper(filename: model.filename))
                }
            } catch is CancellationError {
            } catch {
                downloadError = error.localizedDescription
            }
        }
    }

    // MARK: After dictating

    private var afterDictationGroup: some View {
        SettingsGroup(title: "After dictating") {
            SettingsToggleRow(
                title: "Paste where you’re typing",
                detail: "Into the app that was in front when you started.",
                isOn: $viewModel.autoPasteTranscription
            )
            SettingsDivider()
            SettingsToggleRow(
                title: "Keep it on the clipboard",
                detail: clipboardDetail,
                isOn: $viewModel.autoCopyToClipboard
            )
        }
    }

    private var clipboardDetail: String {
        switch (viewModel.autoPasteTranscription, viewModel.autoCopyToClipboard) {
        case (true, true): "The newest dictation stays on the clipboard, ready to paste again."
        case (true, false): "Your previous clipboard comes back after pasting."
        case (false, true): "Dictations are copied to the clipboard, not pasted."
        case (false, false): "Dictations are saved to History only."
        }
    }

    // MARK: More options

    @ViewBuilder
    private var moreOptions: some View {
        SettingsGroup {
            SettingsDisclosureRow(
                title: "More options",
                detail: viewModel.selectedEngine == "whisper"
                    ? "Sounds, Escape, startup, meetings, and Whisper decoding."
                    : "Sounds, Escape, startup, and meetings.",
                isExpanded: $showsMoreOptions
            )
        }
        if showsMoreOptions {
            SettingsGroup(title: "While recording") {
                SettingsToggleRow(
                    title: "Play a sound when recording starts",
                    isOn: $viewModel.playSoundOnRecordStart
                )
                if case .modifier = shortcutChoice {
                    SettingsDivider()
                    SettingsToggleRow(
                        title: "Require a double tap",
                        detail: "Two quick taps start dictation, so a stray press never does.",
                        isOn: $viewModel.doublePressToTrigger
                    )
                }
                SettingsDivider()
                SettingsToggleRow(
                    title: "Ignore Esc while recording",
                    detail: "Esc can’t delete a dictation that’s still recording; finish with your shortcut.",
                    isOn: $viewModel.ignoreEscWhileRecording
                )
                SettingsDivider()
                SettingsToggleRow(
                    title: "Cancel without confirmation",
                    detail: "Skip the second Esc for recordings longer than 10 seconds.",
                    isOn: $viewModel.escCancelWithoutConfirmation
                )
                .disabled(viewModel.ignoreEscWhileRecording)
                .opacity(viewModel.ignoreEscWhileRecording ? 0.5 : 1)
                SettingsDivider()
                SettingsToggleRow(
                    title: "Add a space after sentences",
                    detail: "When the text ends with punctuation.",
                    isOn: $viewModel.addSpaceAfterSentence
                )
            }
            SettingsGroup(title: "Startup") {
                SettingsToggleRow(
                    title: "Launch at login",
                    isOn: $viewModel.launchAtLogin
                )
                SettingsDivider()
                SettingsToggleRow(
                    title: "Start in the menu bar",
                    detail: "Open without the main window; the menu bar icon brings it back.",
                    isOn: $viewModel.startHiddenInMenuBar
                )
            }
            SettingsGroup(
                title: "Meetings",
                footer: "Start a meeting recording with Start meeting at the top of Meetings in the main window; More (⋯) and the menu bar open it there. Meetings record the microphone as is and never paste."
            ) {
                SettingsToggleRow(
                    title: "Clean up meeting transcripts",
                    detail: "Off keeps long meetings on this Mac and free.",
                    isOn: $meetingCleanupEnabled
                )
            }
            .onChange(of: meetingCleanupEnabled) { _, value in AppPreferences.shared.meetingCleanupEnabled = value }
            if viewModel.selectedEngine == "whisper" {
                whisperOptions
            }
        }
    }

    private var whisperOptions: some View {
        SettingsGroup(title: "Whisper decoding", footer: "These apply only to Whisper models.") {
            SettingsToggleRow(title: "Show timestamps", isOn: $viewModel.showTimestamps)
            SettingsDivider()
            SettingsToggleRow(title: "Suppress blank audio", isOn: $viewModel.suppressBlankAudio)
            SettingsDivider()
            VStack(alignment: .leading, spacing: 6) {
                Text("Initial prompt")
                    .font(.system(size: 13))
                TextEditor(text: $viewModel.initialPrompt)
                    .font(.callout)
                    .frame(height: 52)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(Color(.textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                    .accessibilityLabel("Initial prompt")
                Text("Optional words that guide Whisper, such as names it should expect.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .settingsRowPadding()
            SettingsDivider()
            SettingsToggleRow(
                title: "Beam search",
                detail: "Can be more accurate, but slower.",
                isOn: $viewModel.useBeamSearch
            )
            if viewModel.useBeamSearch {
                SettingsDivider()
                SettingsRow(title: "Beam size") {
                    Stepper("\(viewModel.beamSize)", value: $viewModel.beamSize, in: 1...10)
                        .fixedSize()
                        .accessibilityLabel("Beam size")
                        .accessibilityValue("\(viewModel.beamSize)")
                }
            }
            SettingsDivider()
            sliderRow(title: "Temperature", detail: "Higher values vary the wording more.", value: $viewModel.temperature)
            SettingsDivider()
            sliderRow(title: "No-speech threshold", detail: "How sure Whisper must be that a pause is silence.", value: $viewModel.noSpeechThreshold)
        }
    }

    private func sliderRow(title: String, detail: String, value: Binding<Double>) -> some View {
        SettingsRow(title: title, detail: detail) {
            HStack(spacing: WFSpace.sm) {
                Slider(value: value, in: 0...1, step: 0.1)
                    .frame(width: 140)
                    .accessibilityLabel(title)
                Text(String(format: "%.1f", value.wrappedValue))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 24, alignment: .trailing)
            }
        }
    }
}

/// Says when the latest dictation couldn't use voice processing, so the
/// switch never implies processing that did not run.
struct BackgroundAudioReductionNotice: View {
    let isOn: Bool
    @ObservedObject private var monitor = BackgroundAudioReductionMonitor.shared

    var body: some View {
        if isOn, let notice = monitor.status.notice {
            SettingsDivider()
            SettingsNotice(title: notice.title, detail: notice.detail) {
                EmptyView()
            }
        }
    }
}

/// History retention: disk use, compression, automatic deletion, and the folder.
struct RecordingStorageSettingsView: View {
    var store: RecordingStore = .shared
    var compaction: RecordingCompaction = .shared
    @State private var compressRecordings = AppPreferences.shared.compressRecordings
    @State private var autoDeleteEnabled = AppPreferences.shared.autoDeleteRecordingsEnabled
    @State private var retentionDays = AppPreferences.shared.autoDeleteRecordingsAfterDays
    @State private var diskUsage: Int64 = 0
    @State private var diskUsageRead: Task<Void, Never>?
    @State private var showConfirmation = false
    @State private var pendingDays = 0
    @State private var pendingCount = 0
    @State private var pendingOldestDate: Date?

    private let dayOptions = [1, 7, 14, 30, 90]

    var body: some View {
        VStack(spacing: 0) {
            SettingsRow(title: "Recordings on disk") {
                HStack(spacing: WFSpace.sm) {
                    Text(ByteCountFormatter.string(fromByteCount: diskUsage, countStyle: .file))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button("Show in Finder") {
                        NSWorkspace.shared.open(Recording.recordingsDirectory)
                    }
                    .controlSize(.small)
                }
            }
            SettingsDivider()
            SettingsToggleRow(
                title: "Compress recordings",
                detail: "Keeps recordings as AAC where it can, about a fifth of the size: new ones once transcribed, older ones in the background. Transcripts are never changed.",
                isOn: Binding(
                    get: { compressRecordings },
                    set: { value in
                        compressRecordings = value
                        compaction.setCompressRecordings(value)
                    }
                )
            )
            SettingsDivider()
            SettingsRow(
                title: "Delete old recordings",
                detail: "Removes the audio and its transcript from History."
            ) {
                HStack(spacing: WFSpace.sm) {
                    Picker("Delete recordings older than", selection: Binding(
                        get: { retentionDays },
                        set: { newValue in
                            if autoDeleteEnabled {
                                requestAutoDelete(days: newValue)
                            } else {
                                retentionDays = newValue
                                AppPreferences.shared.autoDeleteRecordingsAfterDays = newValue
                            }
                        }
                    )) {
                        ForEach(dayOptions, id: \.self) { days in
                            Text("After \(countLabel(days, singular: "day", plural: "days"))").tag(days)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    Toggle("Delete old recordings", isOn: Binding(
                        get: { autoDeleteEnabled },
                        set: { newValue in
                            if newValue {
                                requestAutoDelete(days: retentionDays)
                            } else {
                                autoDeleteEnabled = false
                                AppPreferences.shared.autoDeleteRecordingsEnabled = false
                            }
                        }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .accessibilityLabel("Automatically delete old recordings")
                }
            }
        }
        .onAppear {
            refreshDiskUsage()
        }
        // Background compression shrinks the folder while this pane is open.
        .onReceive(NotificationCenter.default.publisher(for: RecordingStore.recordingsDidUpdateNotification)) { _ in
            refreshDiskUsage()
        }
        .alert("Delete Old Recordings?", isPresented: $showConfirmation) {
            Button("Delete", role: .destructive) {
                confirmAutoDelete()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(countLabel(pendingCount, singular: "recording", plural: "recordings")) with \(pendingCount == 1 ? "its transcription" : "their transcriptions") starting from \(formattedDate(pendingOldestDate)) will be deleted.")
        }
    }

    private func requestAutoDelete(days: Int) {
        Task { @MainActor in
            let result: (count: Int, oldestDate: Date?) = (try? await RecordingStore.shared.recordingsOlderThan(days: days)) ?? (count: 0, oldestDate: nil)
            if result.count > 0 {
                pendingDays = days
                pendingCount = result.count
                pendingOldestDate = result.oldestDate
                showConfirmation = true
            } else {
                applyAutoDelete(days: days)
            }
        }
    }

    private func confirmAutoDelete() {
        applyAutoDelete(days: pendingDays)
    }

    private func applyAutoDelete(days: Int) {
        retentionDays = days
        autoDeleteEnabled = true
        AppPreferences.shared.autoDeleteRecordingsAfterDays = days
        AppPreferences.shared.autoDeleteRecordingsEnabled = true
        Task { @MainActor in
            try? await RecordingStore.shared.deleteRecordings(olderThanDays: days)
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

    private func formattedDate(_ date: Date?) -> String {
        guard let date else { return "-" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}
