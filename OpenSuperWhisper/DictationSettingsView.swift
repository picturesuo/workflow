import KeyboardShortcuts
import SwiftUI

/// Which key starts dictation: a modifier key with an optional second one, or
/// a key combination.
struct ShortcutSettingsSection: View {
    @ObservedObject var viewModel: SettingsViewModel
    @ObservedObject var permissionsManager: PermissionsManager

    /// `.none` is the key combination.
    private var dictationKey: Binding<ModifierKey> {
        Binding(
            get: { viewModel.modifierOnlyHotkey },
            set: { key in
                viewModel.modifierOnlyHotkey = key
                if key != .none, viewModel.secondaryModifierOnlyHotkey == key {
                    viewModel.secondaryModifierOnlyHotkey = .none
                }
            }
        )
    }

    /// The second key as it works: one saved equal to the first does nothing.
    private var secondKey: Binding<ModifierKey> {
        Binding(
            get: {
                viewModel.secondaryModifierOnlyHotkey == viewModel.modifierOnlyHotkey ? .none : viewModel.secondaryModifierOnlyHotkey
            },
            set: { viewModel.secondaryModifierOnlyHotkey = $0 }
        )
    }

    var body: some View {
        SettingsPageSection(group: .shortcut) {
            SettingsPagePicker(
                "Dictation key", hint: "Hold to talk. A quick tap keeps listening.", selection: dictationKey
            ) {
                ForEach(ModifierKey.allCases.filter { $0 != .none }) { Text($0.displayName).tag($0) }
                Divider()
                Text("Key combination").tag(ModifierKey.none)
            }
            if viewModel.modifierOnlyHotkey == .none {
                SettingsPageRow("Key combination", hint: "Needs no extra permission.") {
                    KeyboardShortcuts.Recorder("", name: .toggleRecord)
                        .fixedSize()
                        .accessibilityLabel("Record a key combination")
                }
            } else {
                SettingsPagePicker("Second key", hint: "Either key starts dictation.", selection: secondKey) {
                    ForEach(ModifierKey.allCases.filter { $0 != viewModel.modifierOnlyHotkey }) {
                        Text($0.displayName).tag($0)
                    }
                }
                if permissionsManager.hasCompletedInitialCheck, !permissionsManager.isInputMonitoringPermissionGranted {
                    SettingsPageNotice(
                        title: "Turn on Input Monitoring",
                        detail: "Until then this shortcut is off. WorkFlow reads only modifier keys and whether another key is pressed, never what you type."
                    ) {
                        Button("Grant…") { permissionsManager.requestInputMonitoringPermissionOrOpenSystemPreferences() }
                            .accessibilityLabel("Grant Input Monitoring")
                    }
                }
            }
        }
    }
}

struct DictationSettingsSection: View {
    @ObservedObject var viewModel: SettingsViewModel

    var body: some View {
        SettingsPageSection(group: .dictation) {
            SettingsPagePicker("Language", selection: $viewModel.selectedLanguage) {
                ForEach(viewModel.supportedLanguages, id: \.self) { code in
                    Text(LanguageUtil.languageNames[code] ?? code).tag(code)
                }
            }
            SettingsPageToggle("Paste where you’re typing", isOn: $viewModel.autoPasteTranscription)
            SettingsPageToggle("Keep it on the clipboard", hint: clipboardHint, isOn: $viewModel.autoCopyToClipboard)
            SettingsPageToggle(
                "Ignore Esc while recording", hint: "Esc can’t delete a dictation in progress.",
                isOn: $viewModel.ignoreEscWhileRecording
            )
        }
    }

    private var clipboardHint: String {
        switch (viewModel.autoPasteTranscription, viewModel.autoCopyToClipboard) {
        case (true, true): "The newest dictation stays on the clipboard."
        case (true, false): "Your previous clipboard comes back after pasting."
        case (false, true): "Dictations are copied, not pasted."
        case (false, false): "Dictations are saved to History only."
        }
    }
}

struct StartupSettingsSection: View {
    @ObservedObject var viewModel: SettingsViewModel

    var body: some View {
        SettingsPageSection(group: .startup) {
            SettingsPageToggle("Launch at login", isOn: $viewModel.launchAtLogin)
            SettingsPageToggle(
                "Start in the menu bar", hint: "Opens without the main window.", isOn: $viewModel.startHiddenInMenuBar
            )
        }
    }
}
