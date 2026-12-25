import AppKit
import ApplicationServices
import Carbon
import Cocoa
import Foundation
import KeyboardShortcuts
import SwiftUI

extension KeyboardShortcuts.Name {
    static let toggleRecord = Self("toggleRecord", default: .init(.backtick, modifiers: .option))
    static let escape = Self("escape", default: .init(.escape))
    /// `escape` with the dictation shortcut held. Two, since either of two
    /// modifier keys can start a dictation.
    static let heldEscapes = [Self("heldEscape"), Self("secondHeldEscape")]
}

extension KeyboardShortcuts {
    /// Takes these from other apps, and gives back any taken before.
    @MainActor
    static func takeHeldEscapes(_ shortcuts: [Shortcut]) {
        for (index, name) in Name.heldEscapes.enumerated() {
            setShortcut(shortcuts.indices.contains(index) ? shortcuts[index] : nil, for: name)
        }
    }
}

class ShortcutManager {
    /// Main-actor only: registering, enabling, and disabling shortcuts is
    /// main-thread work, and KeyboardShortcuts 3 requires the main actor for
    /// it. The app creates the manager at launch, and every
    /// `.hotkeySettingsChanged` post is made on the main thread.
    @MainActor static let shared: ShortcutManager = {
        let manager = ShortcutManager(indicator: .shared)
        manager.listenForTriggers()
        return manager
    }()

    private let indicator: IndicatorWindowManager
    private let passwordFieldHasFocus: (pid_t?) -> Bool
    private var holdWorkItem: DispatchWorkItem?
    private let holdThreshold: TimeInterval = 0.3
    private var holdMode = false
    private var useModifierOnlyHotkey = false
    private var useMouseButtonHotkey = false
    private var lastPressDownTime: CFAbsoluteTime = 0
    private var pressConsumed = false
    private var pressStartedRecording = false

    /// Registers no trigger: tests press through `handleKeyDown` without
    /// taking a shortcut from the person using the Mac.
    @MainActor
    init(
        indicator: IndicatorWindowManager,
        passwordFieldHasFocus: @escaping (pid_t?) -> Bool = { PasswordField.hasFocus(in: $0) }
    ) {
        self.indicator = indicator
        self.passwordFieldHasFocus = passwordFieldHasFocus
    }

    @MainActor
    private func listenForTriggers() {
        setupKeyboardShortcuts()
        setupRecordingTrigger()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(hotkeySettingsChanged),
            name: .hotkeySettingsChanged,
            object: nil
        )
    }

    /// Whether a press stops a dictation instead of starting one. Asked of
    /// the capsule's dictation at each press: a copy kept here stayed set
    /// while the capsule only showed a notice, and swallowed the next press.
    @MainActor
    private var isCapturing: Bool { indicator.viewModel?.isCapturing == true }
    
    @MainActor
    @objc private func hotkeySettingsChanged() {
        setupRecordingTrigger()
    }
    
    @MainActor
    private func setupKeyboardShortcuts() {
        KeyboardShortcuts.onKeyDown(for: .toggleRecord) { [weak self] in
            self?.handleKeyDown()
        }

        KeyboardShortcuts.onKeyUp(for: .toggleRecord) { [weak self] in
            self?.handleKeyUp()
        }

        for name in [.escape] + KeyboardShortcuts.Name.heldEscapes {
            KeyboardShortcuts.onKeyUp(for: name) { [weak self] in
                Task { @MainActor in self?.handleEscape() }
            }
        }
        KeyboardShortcuts.disable(.escape)
        // Stored while a capsule is up, so a crash can leave them behind.
        KeyboardShortcuts.takeHeldEscapes([])
    }

    @MainActor
    func handleEscape() {
        guard Self.escapeCancels(activeRecording: isCapturing, indicatorState: indicator.viewModel?.state) else { return }
        indicator.requestCancel()
    }
    
    /// Whether Esc reaches the indicator's cancel: a recording, a stopped
    /// dictation still transcribing, or a notice that no words were recorded,
    /// that the recording ended early or that the disk is full.
    static func escapeCancels(activeRecording: Bool, indicatorState: RecordingState?) -> Bool {
        switch indicatorState {
        case .decoding, .busy, .noMicrophone, .passwordField, .recordingFailed, .recordingCutShort, .diskFull: true
        default: activeRecording
        }
    }

    @MainActor
    private func setupRecordingTrigger() {
        // The trigger modes are mutually exclusive. Tear all of them down
        // first, then enable exactly the one the preferences resolve to.
        ModifierKeyMonitor.shared.stop()
        MouseButtonMonitor.shared.stop()

        switch RecordingTriggerConfiguration() {
        case .mouseButton(let mouseButton):
            useMouseButtonHotkey = true
            useModifierOnlyHotkey = false
            KeyboardShortcuts.disable(.toggleRecord)

            MouseButtonMonitor.shared.onButtonDown = { [weak self] in
                self?.handleKeyDown()
            }

            MouseButtonMonitor.shared.onButtonUp = { [weak self] in
                self?.handleKeyUp()
            }

            MouseButtonMonitor.shared.start(mouseButton: mouseButton)
            print("ShortcutManager: Using mouse-button hotkey: \(mouseButton.displayName)")
        case .chord(let chord):
            prepareModifierKeyMonitor()
            ModifierKeyMonitor.shared.start(chord: chord)
            print("ShortcutManager: Using chord hotkey: \(chord.displayName) (double-press: \(AppPreferences.shared.doublePressToTrigger))")
        case .modifierKeys(let modifierKey, let secondaryModifierKey):
            prepareModifierKeyMonitor()
            ModifierKeyMonitor.shared.start(modifierKeys: [modifierKey, secondaryModifierKey])
            let secondaryDescription = secondaryModifierKey == .none ? "" : " or \(secondaryModifierKey.displayName)"
            print("ShortcutManager: Using modifier-only hotkey: \(modifierKey.displayName)\(secondaryDescription) (double-press: \(AppPreferences.shared.doublePressToTrigger))")
        case .keyCombination:
            useMouseButtonHotkey = false
            useModifierOnlyHotkey = false
            KeyboardShortcuts.enable(.toggleRecord)
            print("ShortcutManager: Using regular keyboard shortcut")
        }
    }

    /// Modifier keys and chords share the event tap and the same press
    /// handling as every other trigger.
    @MainActor
    private func prepareModifierKeyMonitor() {
        useMouseButtonHotkey = false
        useModifierOnlyHotkey = true
        KeyboardShortcuts.disable(.toggleRecord)

        ModifierKeyMonitor.shared.onKeyDown = { [weak self] in
            self?.handleKeyDown()
        }

        ModifierKeyMonitor.shared.onKeyUp = { [weak self] in
            self?.handleKeyUp()
        }

        ModifierKeyMonitor.shared.onChord = { [weak self] in
            self?.handleChord()
        }

        // Asks macOS only whether Esc is down: which key was pressed is never read.
        ModifierKeyMonitor.shared.ignoresKey = {
            AppPreferences.shared.ignoreEscWhileRecording
                && CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(kVK_Escape))
        }

        lastPressDownTime = 0
        pressConsumed = false
    }
    
    /// Also the perf harness entry point.
    func handleKeyDown() {
        PerfSignpost.begin(.triggerToMicLive)
        PerfSignpost.begin(.triggerToIndicatorVisible)
        // All trigger sources enter the same serial main-queue state machine.
        // This guarantees a fast Fn release cannot overtake its press while
        // the first indicator view is being prepared.
        DispatchQueue.main.async { [weak self] in
            self?.handleKeyDownOnMain()
        }
    }

    @MainActor
    private func handleKeyDownOnMain() {
        holdWorkItem?.cancel()
        holdMode = false

        // Require a double-tap only when starting a new recording. Once recording is
        // active, a single press stops it so the user isn't forced to double-tap again.
        let isStartingRecording = !isCapturing
        if AppPreferences.shared.doublePressToTrigger && isStartingRecording {
            let now = CFAbsoluteTimeGetCurrent()
            let threshold = NSEvent.doubleClickInterval
            if lastPressDownTime > 0 && now - lastPressDownTime <= threshold {
                lastPressDownTime = 0
            } else {
                lastPressDownTime = now
                pressConsumed = false
                Self.endTriggerFlows(outcome: "not_a_start")
                return
            }
        }
        pressConsumed = true

        let holdToRecordEnabled = AppPreferences.shared.holdToRecord
        pressStartedRecording = isStartingRecording
        let pasteTarget = isStartingRecording ? PasteTarget.captureFrontmost() : nil

        if isStartingRecording {
            // Asked before anything opens the microphone or warms up the AI
            // provider's connection.
            let isPasswordField = passwordFieldHasFocus(pasteTarget?.pid)
            // Recording starts before the capsule is drawn, so the first words
            // are not lost to it.
            let vm = indicator.prepare(pasteTarget: pasteTarget)
            if isPasswordField {
                vm.refusePasswordField()
            } else {
                vm.startRecording()
            }
            indicator.presentWindow(for: vm)
            takeHeldEscapes(for: vm)
        } else {
            Self.endTriggerFlows(outcome: "not_a_start")
            indicator.stopRecording()
        }

        // Arm hold mode only when this press starts a recording. Arming it on the
        // stopping press would trigger a second stop on key-up.
        if holdToRecordEnabled && isStartingRecording {
            let workItem = DispatchWorkItem { [weak self] in
                self?.holdMode = true
            }
            holdWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + holdThreshold, execute: workItem)
        }
    }

    /// Makes Esc work with the shortcut held, until the capsule goes. While a
    /// press of a modifier key can still turn out to be another shortcut, Esc
    /// stays with the app in front, as the C of ⌃C does.
    @MainActor
    private func takeHeldEscapes(for dictation: IndicatorViewModel) {
        KeyboardShortcuts.takeHeldEscapes([])
        guard let escape = KeyboardShortcuts.getShortcut(for: .escape)?.key else { return }
        let trigger = RecordingTriggerConfiguration()
        let escapes = trigger.heldEscapes(of: escape, keyCombination: KeyboardShortcuts.getShortcut(for: .toggleRecord))
        guard trigger.requiresInputMonitoring else { return KeyboardShortcuts.takeHeldEscapes(escapes) }
        DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(ModifierKeyMonitor.shortcutWindow))) { [weak indicator] in
            guard indicator?.viewModel === dictation else { return }
            KeyboardShortcuts.takeHeldEscapes(escapes)
        }
    }

    /// Ends the trigger intervals begun by a press that started no recording.
    static func endTriggerFlows(outcome: String) {
        PerfSignpost.end(.triggerToMicLive, outcome: outcome)
        PerfSignpost.end(.triggerToIndicatorVisible, outcome: outcome)
    }

    /// The trigger modifier was used as part of a shortcut (⌃C, ⌃-click,
    /// Fn+arrow). Undo whatever this press did so stray recordings never start.
    func handleChord() {
        DispatchQueue.main.async { [weak self] in
            self?.handleChordOnMain()
        }
    }

    @MainActor
    private func handleChordOnMain() {
        holdWorkItem?.cancel()
        holdWorkItem = nil
        holdMode = false
        lastPressDownTime = 0

        guard pressConsumed else { return }
        pressConsumed = false

        if pressStartedRecording {
            indicator.stopForce()
        }
        pressStartedRecording = false
    }

    /// Also the perf harness entry point.
    func handleKeyUp() {
        DispatchQueue.main.async { [weak self] in
            self?.handleKeyUpOnMain()
        }
    }

    @MainActor
    private func handleKeyUpOnMain() {
        holdWorkItem?.cancel()
        holdWorkItem = nil

        guard pressConsumed else { return }
        pressConsumed = false
        pressStartedRecording = false

        let holdToRecordEnabled = AppPreferences.shared.holdToRecord

        if holdToRecordEnabled && holdMode {
            indicator.stopRecording()
        }
        holdMode = false
    }
}
