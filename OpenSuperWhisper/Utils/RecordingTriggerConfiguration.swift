import AppKit
import KeyboardShortcuts

/// The one shortcut that starts dictation, resolved from the stored
/// preferences. A mouse button wins over the Control+Fn chord, which wins
/// over a modifier key, which wins over the key combination.
enum RecordingTriggerConfiguration: Equatable {
    case mouseButton(MouseButton)
    case chord(ModifierChord)
    case modifierKeys(primary: ModifierKey, secondary: ModifierKey)
    case keyCombination

    init(mouseButton: MouseButton, chord: ModifierChord, modifierKey: ModifierKey, secondaryModifierKey: ModifierKey) {
        if mouseButton != .none {
            self = .mouseButton(mouseButton)
        } else if chord != .none {
            self = .chord(chord)
        } else if modifierKey != .none {
            self = .modifierKeys(primary: modifierKey, secondary: secondaryModifierKey)
        } else {
            self = .keyCombination
        }
    }

    init(preferences: AppPreferences = .shared) {
        self.init(
            mouseButton: MouseButton(rawValue: preferences.mouseButtonHotkey) ?? .none,
            chord: ModifierChord(rawValue: preferences.modifierChordHotkey) ?? .none,
            modifierKey: ModifierKey(rawValue: preferences.modifierOnlyHotkey) ?? .none,
            secondaryModifierKey: ModifierKey(rawValue: preferences.secondaryModifierOnlyHotkey) ?? .none
        )
    }

    /// Modifier keys and chords are read from a listen-only event tap, which
    /// macOS allows only with Input Monitoring. Without it they stay off;
    /// nothing falls back to a single key.
    var requiresInputMonitoring: Bool {
        switch self {
        case .chord, .modifierKeys: return true
        case .mouseButton, .keyCombination: return false
        }
    }

    /// Keycaps for hints, e.g. "⌃ + fn" or "fn / ⌃". Nil for the key
    /// combination, which KeyboardShortcuts describes.
    var symbol: String? {
        switch self {
        case .mouseButton(let button):
            return button.shortSymbol
        case .chord(let chord):
            return chord.shortSymbol
        case .modifierKeys(let primary, let secondary):
            if secondary != .none, secondary != primary {
                return "\(primary.shortSymbol) / \(secondary.shortSymbol)"
            }
            return primary.shortSymbol
        case .keyCombination:
            return nil
        }
    }

    /// The cancel key with the modifiers this shortcut holds down, one for each
    /// way of holding it. macOS fires a hot key only with exactly its own
    /// modifiers held, Fn included, so `escape` alone never covers these.
    /// The key combination itself is left out: macOS would then report one
    /// press as both, and giving it back would turn the dictation shortcut off.
    func heldEscapes(of escape: KeyboardShortcuts.Key, keyCombination: KeyboardShortcuts.Shortcut?) -> [KeyboardShortcuts.Shortcut] {
        let held: [NSEvent.ModifierFlags] = switch self {
        case .mouseButton, .chord(.none): []
        case .chord(.controlFn): [[.control, .function]]
        case .modifierKeys(let primary, let secondary): [primary.eventModifier, secondary.eventModifier]
        // F5 or Home can need Fn held, which a recorded combination leaves out.
        case .keyCombination: keyCombination.map { [$0.modifiers, $0.modifiers.union(.function)] } ?? []
        }
        var escapes: [KeyboardShortcuts.Shortcut] = []
        for modifiers in held where !modifiers.isEmpty {
            let shortcut = KeyboardShortcuts.Shortcut(escape, modifiers: modifiers)
            if shortcut != keyCombination, !escapes.contains(shortcut) { escapes.append(shortcut) }
        }
        return escapes
    }
}
