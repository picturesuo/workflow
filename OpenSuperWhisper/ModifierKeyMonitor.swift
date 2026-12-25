import AppKit
import Carbon
import Foundation

enum ModifierKey: String, CaseIterable, Identifiable, Codable {
    case none = "none"
    case leftCommand = "leftCommand"
    case rightCommand = "rightCommand"
    case leftOption = "leftOption"
    case rightOption = "rightOption"
    case leftShift = "leftShift"
    case rightShift = "rightShift"
    case leftControl = "leftControl"
    case rightControl = "rightControl"
    case fn = "fn"
    
    var id: String { rawValue }
    
    var displayName: String {
        switch self {
        case .none: return "None"
        case .leftCommand: return "Left ⌘ Command"
        case .rightCommand: return "Right ⌘ Command"
        case .leftOption: return "Left ⌥ Option"
        case .rightOption: return "Right ⌥ Option"
        case .leftShift: return "Left ⇧ Shift"
        case .rightShift: return "Right ⇧ Shift"
        case .leftControl: return "Left ⌃ Control"
        case .rightControl: return "Right ⌃ Control"
        case .fn: return "Fn"
        }
    }
    
    var shortSymbol: String {
        switch self {
        case .none: return ""
        case .leftCommand: return "⌘"
        case .rightCommand: return "⌘"
        case .leftOption: return "⌥"
        case .rightOption: return "⌥"
        case .leftShift: return "⇧"
        case .rightShift: return "⇧"
        case .leftControl: return "⌃"
        case .rightControl: return "⌃"
        case .fn: return "fn"
        }
    }
    
    var keyCode: UInt16 {
        switch self {
        case .none: return 0
        case .leftCommand: return 55
        case .rightCommand: return 54
        case .leftOption: return 58
        case .rightOption: return 61
        case .leftShift: return 56
        case .rightShift: return 60
        case .leftControl: return 59
        case .rightControl: return 62
        case .fn: return 63
        }
    }
    
    var cgEventFlag: CGEventFlags {
        switch self {
        case .none: return []
        case .leftCommand, .rightCommand: return .maskCommand
        case .leftOption, .rightOption: return .maskAlternate
        case .leftShift, .rightShift: return .maskShift
        case .leftControl, .rightControl: return .maskControl
        case .fn: return .maskSecondaryFn
        }
    }

    /// Both flag types use the same bits.
    var eventModifier: NSEvent.ModifierFlags { .init(rawValue: UInt(cgEventFlag.rawValue)) }
}

/// Pure press/release tracking for one or more trigger modifier keys.
///
/// Any configured key can start a press. While that key is held, the other
/// configured keys are ignored so a second key cannot inject a spurious
/// key-up or key-down in the middle of a hold-to-record gesture.
struct ModifierKeyTriggerState {
    enum Transition: Equatable {
        case keyDown(ModifierKey)
        case keyUp(ModifierKey)
        /// A regular key or mouse button was used while the trigger key was
        /// held, so the press was a shortcut chord (e.g. ⌃C), not dictation.
        case chord(ModifierKey)
    }

    let modifierKeys: [ModifierKey]
    private(set) var pressedKey: ModifierKey?
    private(set) var chordDetected = false

    init(modifierKeys: [ModifierKey]) {
        var unique: [ModifierKey] = []
        for key in modifierKeys where key != .none && !unique.contains(key) {
            unique.append(key)
        }
        self.modifierKeys = unique
    }

    var isEmpty: Bool { modifierKeys.isEmpty }

    mutating func handleFlagsChanged(keyCode: UInt16, flags: CGEventFlags) -> Transition? {
        guard let key = modifierKeys.first(where: { $0.keyCode == keyCode }) else { return nil }

        let isPressed = flags.contains(key.cgEventFlag)

        if isPressed {
            guard pressedKey == nil else { return nil }
            pressedKey = key
            chordDetected = false
            return .keyDown(key)
        }

        guard pressedKey == key else { return nil }
        pressedKey = nil
        let wasChord = chordDetected
        chordDetected = false
        return wasChord ? nil : .keyUp(key)
    }

    /// Whether another key or click would change anything now.
    var awaitsOtherInput: Bool { pressedKey != nil && !chordDetected }

    /// Call for any non-modifier input (key down, mouse down) observed while
    /// monitoring. Returns `.chord` the first time it happens during a press.
    mutating func handleOtherInput() -> Transition? {
        guard let key = pressedKey, !chordDetected else { return nil }
        chordDetected = true
        return .chord(key)
    }

    mutating func reset() {
        pressedKey = nil
        chordDetected = false
    }
}

/// A two-key shortcut that starts dictation only while both keys are held.
enum ModifierChord: String, CaseIterable, Identifiable {
    case none = "none"
    case controlFn = "controlFn"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .none: return "None"
        case .controlFn: return "Control + Fn (hold both)"
        }
    }

    var shortSymbol: String {
        switch self {
        case .none: return ""
        case .controlFn: return "⌃ + fn"
        }
    }
}

/// Pure press/release tracking for the Control+Fn chord.
///
/// Dictation starts only when Control (either side) and the physical Fn key
/// are both held with no other modifier, key, or click since the first of
/// them went down, in either order. Releasing either key finishes. Fn or
/// Control alone never starts anything. Fn is tracked only from its own
/// key code: arrow and function keys also carry the Fn flag.
struct ModifierChordTriggerState {
    enum Transition: Equatable {
        case keyDown
        case keyUp
        /// Another modifier, key, or click joined the held chord, so it was a
        /// shortcut (⌃⇧ fn, ⌃ fn ←), not dictation.
        case chord
    }

    private static let fnKeyCode = ModifierKey.fn.keyCode
    static let otherModifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskShift]

    private(set) var isControlDown = false
    private(set) var isFnDown = false
    private(set) var isActive = false
    /// Set once anything else happens while a chord key is held. Cleared only
    /// when both keys are up, so a stray press can't turn into dictation.
    private(set) var isSpoiled = false

    mutating func handleFlagsChanged(keyCode: UInt16, flags: CGEventFlags) -> Transition? {
        isControlDown = flags.contains(.maskControl)
        if keyCode == Self.fnKeyCode {
            isFnDown = flags.contains(.maskSecondaryFn)
        } else if !flags.contains(.maskSecondaryFn) {
            isFnDown = false
        }

        guard isControlDown || isFnDown else {
            let wasActive = isActive
            reset()
            return wasActive ? .keyUp : nil
        }

        let hasOtherModifier = !flags.intersection(Self.otherModifiers).isEmpty
        if isActive {
            if hasOtherModifier {
                isActive = false
                isSpoiled = true
                return .chord
            }
            if !(isControlDown && isFnDown) {
                isActive = false
                isSpoiled = true
                return .keyUp
            }
            return nil
        }

        if hasOtherModifier {
            isSpoiled = true
            return nil
        }
        guard isControlDown, isFnDown, !isSpoiled else { return nil }
        isActive = true
        return .keyDown
    }

    /// Whether another key or click would change anything now.
    var awaitsOtherInput: Bool { (isControlDown || isFnDown) && !isSpoiled }

    /// Call for any non-modifier input (key down, mouse down) observed while
    /// monitoring. Returns `.chord` when it cancels an active chord.
    mutating func handleOtherInput() -> Transition? {
        guard isControlDown || isFnDown else { return nil }
        isSpoiled = true
        guard isActive else { return nil }
        isActive = false
        return .chord
    }

    mutating func reset() {
        isControlDown = false
        isFnDown = false
        isActive = false
        isSpoiled = false
    }
}

class ModifierKeyMonitor {
    static let shared = ModifierKeyMonitor()
    
    /// Modifier keys, always; other keys and clicks, only while they can
    /// still make the press a shortcut, so typing never wakes the app.
    private var modifierTap: Tap?
    private var inputTap: Tap?
    private var trigger = Trigger.keys(ModifierKeyTriggerState(modifierKeys: []))

    /// What the tap listens for: any one of several keys, or a held chord.
    enum Trigger {
        case keys(ModifierKeyTriggerState)
        case chord(ModifierChordTriggerState)

        var awaitsOtherInput: Bool {
            switch self {
            case .keys(let state): state.awaitsOtherInput
            case .chord(let state): state.awaitsOtherInput
            }
        }
    }

    private struct Tap {
        let port: CFMachPort
        let source: CFRunLoopSource
    }

    /// Only that one happened matters: key codes are never read or stored.
    static let otherInput: [CGEventType] = [.keyDown] + clicks
    private static let clicks: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    /// Runs the taps apart from the main thread, which drawing can hold for
    /// long enough that a shortcut's key would be gone before it was listened for.
    private static let keyLoop: CFRunLoop = {
        var loop: CFRunLoop!
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread {
            loop = CFRunLoopGetCurrent()
            // A run loop with nothing to wait for ends.
            RunLoop.current.add(NSMachPort(), forMode: .common)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "com.picturesuo.WorkFlow.keyMonitor"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        return loop
    }()
    private static let drainMode = CFRunLoopMode("com.picturesuo.WorkFlow.keyMonitor" as CFString)

    /// How long after a press another key or a click still makes it a shortcut,
    /// in the nanoseconds macOS stamps on events. Long enough for a slow ⌃C,
    /// short enough that cancelling costs at most a second of speech.
    static let shortcutWindow: CGEventTimestamp = 1_000_000_000
    /// When the press under way began, nil once it finished or was cancelled.
    private var pressedAt: CGEventTimestamp?
    private(set) var listensForOtherInput = false
    /// macOS is asked only for input after this: the press, and nothing once
    /// any was judged. The tap hears the rest, and macOS never gives the same
    /// key quite the same time twice.
    private var judgedUntil: CGEventTimestamp = 0
    /// Seen while turning the tap on, with a modifier change maybe still to
    /// come. Kept, since macOS remembers only the last key.
    private var missedAtPress: ClosedRange<CGEventTimestamp>?
    private var arrived: [(type: CGEventType, event: CGEvent)] = []
    private var isDraining = false
    /// When macOS last saw one of these events.
    private let lastEvent: ([CGEventType]) -> ClosedRange<CGEventTimestamp>

    var onKeyDown: (() -> Void)?
    var onKeyUp: (() -> Void)?
    /// Fired when the held trigger key turns out to be part of a shortcut
    /// chord, within `shortcutWindow` of its press.
    var onChord: (() -> Void)?
    /// Whether a key pressed in that window leaves the press a dictation.
    /// Asked on the key thread.
    var ignoresKey: () -> Bool = { false }

    /// Tests drive their own instance; the app uses `shared`.
    init(lastEvent: @escaping ([CGEventType]) -> ClosedRange<CGEventTimestamp> = ModifierKeyMonitor.lastEventTime) {
        self.lastEvent = lastEvent
    }

    /// macOS answers with an age, so the time is only known to within the call.
    static func lastEventTime(of types: [CGEventType]) -> ClosedRange<CGEventTimestamp> {
        let before = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let age = types.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? .infinity
        let after = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let nanoseconds = CGEventTimestamp(min(max(age, 0) * 1_000_000_000, Double(before)))
        return (before - min(nanoseconds, before))...(after - min(nanoseconds, after))
    }

    /// Monitors every key in `modifierKeys`; any of them toggles recording.
    func start(modifierKeys: [ModifierKey]) {
        let state = ModifierKeyTriggerState(modifierKeys: modifierKeys)
        guard !state.isEmpty else {
            stop()
            return
        }
        start(.keys(state), description: state.modifierKeys.map(\.displayName).joined(separator: ", "))
    }

    /// Monitors a chord; only holding all of its keys toggles recording.
    func start(chord: ModifierChord) {
        guard chord != .none else {
            stop()
            return
        }
        start(.chord(ModifierChordTriggerState()), description: chord.displayName)
    }

    private func start(_ newTrigger: Trigger, description: String) {
        stop()

        guard PrivacyAccess.allowsEventTap(.listenOnly), let modifiers = makeTap(for: [.flagsChanged]) else {
            print("ModifierKeyMonitor: Failed to create event tap. Check accessibility permissions.")
            return
        }
        modifierTap = modifiers
        inputTap = makeTap(for: Self.otherInput)
        if let inputTap { CGEvent.tapEnable(tap: inputTap.port, enable: false) }
        onKeyThread {
            self.trigger = newTrigger
            for tap in [self.modifierTap, self.inputTap].compactMap({ $0 }) {
                CFRunLoopAddSource(Self.keyLoop, tap.source, .commonModes)
                CFRunLoopAddSource(Self.keyLoop, tap.source, Self.drainMode)
            }
        }
        print("ModifierKeyMonitor: Started monitoring for \(description)")
    }

    /// What decides a press belongs to the key thread while the taps are on.
    /// That thread never waits for the caller's, so waiting for it is safe.
    private func onKeyThread(_ work: @escaping () -> Void) {
        let done = DispatchSemaphore(value: 0)
        CFRunLoopPerformBlock(Self.keyLoop, CFRunLoopMode.commonModes.rawValue) {
            work()
            done.signal()
        }
        CFRunLoopWakeUp(Self.keyLoop)
        done.wait()
    }

    private func makeTap(for types: [CGEventType]) -> Tap? {
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: types.reduce(0) { $0 | CGEventMask(1 << $1.rawValue) },
            callback: { (_, type, event, refcon) -> Unmanaged<CGEvent>? in
                if let refcon {
                    autoreleasepool {
                        Unmanaged<ModifierKeyMonitor>.fromOpaque(refcon).takeUnretainedValue().receive(type: type, event: event)
                    }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else { return nil }
        return Tap(port: port, source: source)
    }

    func stop() {
        guard modifierTap != nil else { return }
        onKeyThread {
            for tap in [self.modifierTap, self.inputTap].compactMap({ $0 }) {
                CGEvent.tapEnable(tap: tap.port, enable: false)
                CFRunLoopRemoveSource(Self.keyLoop, tap.source, .commonModes)
                CFRunLoopRemoveSource(Self.keyLoop, tap.source, Self.drainMode)
            }
            self.pressedAt = nil
            self.listensForOtherInput = false
        }
        modifierTap = nil
        inputTap = nil
        print("ModifierKeyMonitor: Stopped")
    }

    /// The two taps deliver through two ports in no order between them, so
    /// what has arrived is handled in the order it was typed. A modifier goes
    /// first in a tie, since releasing Fn can type a key of its own.
    private func receive(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let modifierTap { CGEvent.tapEnable(tap: modifierTap.port, enable: true) }
            if let inputTap, listensForOtherInput { CGEvent.tapEnable(tap: inputTap.port, enable: true) }
            return
        }
        arrived.append((type, event))
        guard !isDraining else { return }
        if listensForOtherInput {
            isDraining = true
            while CFRunLoopRunInMode(Self.drainMode, 0, true) == .handledSource {}
            isDraining = false
        }
        let events = arrived.sorted {
            ($0.event.timestamp, $0.type == .flagsChanged ? 0 : 1) < ($1.event.timestamp, $1.type == .flagsChanged ? 0 : 1)
        }
        arrived = []
        for (type, event) in events { handle(type: type, event: event) }
    }

    /// Installs a trigger without an event tap, so tests can feed events to
    /// `handle(type:event:)` without asking macOS for Input Monitoring.
    func configureForTesting(_ newTrigger: Trigger) {
        trigger = newTrigger
    }

    /// A modifier change, or any other key or click that may turn the held
    /// trigger into a shortcut chord. Past the shortcut window the press is a
    /// dictation, which only its release ends.
    func handle(type: CGEventType, event: CGEvent) {
        let time = event.timestamp
        if type == .flagsChanged {
            if let missed = missedAtPress ?? unjudgedInput(), missed.upperBound < time { handleMissedInput(missed) }
            var flags = event.flags
            if isDictation(at: time), case .chord = trigger { flags.subtract(ModifierChordTriggerState.otherModifiers) }
            handleFlagsChanged(
                keyCode: UInt16(event.getIntegerValueField(.keyboardEventKeycode)), flags: flags, at: time)
        } else {
            handleOtherInput(isKey: type == .keyDown, at: time)
        }
        updateInputTap(at: time)
    }

    private func isDictation(at time: CGEventTimestamp) -> Bool {
        pressedAt.map { time > $0 + Self.shortcutWindow } ?? false
    }

    private func updateInputTap(at time: CGEventTimestamp) {
        let listens = trigger.awaitsOtherInput && !isDictation(at: time)
        guard listens != listensForOtherInput else { return }
        listensForOtherInput = listens
        if let inputTap { CGEvent.tapEnable(tap: inputTap.port, enable: listens) }
        missedAtPress = nil
        guard listens else { return }
        judgedUntil = time
        // A very fast shortcut's key lands before its tap is on, so macOS is
        // asked once. With a modifier change still to come, that one judges: it
        // may be the release, and only a key before it makes a shortcut. An
        // ignored key is judged now, while it is still down.
        guard let missed = unjudgedInput() else { return }
        if ignores(isKey: isKey(missed)) || lastEvent([.flagsChanged]).lowerBound <= time {
            handleMissedInput(missed)
            updateInputTap(at: missed.lowerBound)
        } else {
            missedAtPress = missed
        }
    }

    private func unjudgedInput() -> ClosedRange<CGEventTimestamp>? {
        guard listensForOtherInput else { return nil }
        let last = lastEvent(Self.otherInput)
        return last.lowerBound > judgedUntil ? last : nil
    }

    private func handleMissedInput(_ missed: ClosedRange<CGEventTimestamp>) {
        handleOtherInput(isKey: isKey(missed), at: missed.lowerBound)
    }

    private func isKey(_ missed: ClosedRange<CGEventTimestamp>) -> Bool {
        lastEvent(Self.clicks).upperBound < missed.lowerBound
    }

    private func ignores(isKey: Bool) -> Bool { isKey && pressedAt != nil && ignoresKey() }

    private enum Output {
        case keyDown, keyUp, chord
    }

    private func handleFlagsChanged(keyCode: UInt16, flags: CGEventFlags, at time: CGEventTimestamp) {
        switch trigger {
        case .keys(var state):
            let transition = state.handleFlagsChanged(keyCode: keyCode, flags: flags)
            trigger = .keys(state)
            switch transition {
            case .keyDown:
                pressedAt = time
                emit(.keyDown)
            case .keyUp: emit(.keyUp)
            case .chord, nil: break
            }
        case .chord(var state):
            let transition = state.handleFlagsChanged(keyCode: keyCode, flags: flags)
            trigger = .chord(state)
            switch transition {
            case .keyDown:
                pressedAt = time
                emit(.keyDown)
            case .keyUp: emit(.keyUp)
            case .chord: emit(.chord)
            case nil: break
            }
        }
    }

    private func handleOtherInput(isKey: Bool, at time: CGEventTimestamp) {
        // An ignored key counts as judged too: by the release it may be up
        // again, and would then no longer be ignored.
        judgedUntil = .max
        missedAtPress = nil
        guard !isDictation(at: time), !ignores(isKey: isKey) else { return }
        switch trigger {
        case .keys(var state):
            let transition = state.handleOtherInput()
            trigger = .keys(state)
            if case .chord = transition { emit(.chord) }
        case .chord(var state):
            let transition = state.handleOtherInput()
            trigger = .chord(state)
            if case .chord = transition { emit(.chord) }
        }
    }

    private func emit(_ output: Output) {
        if output != .keyDown { pressedAt = nil }
        DispatchQueue.main.async {
            switch output {
            case .keyDown: self.onKeyDown?()
            case .keyUp: self.onKeyUp?()
            case .chord: self.onChord?()
            }
        }
    }
}
