import Cocoa
import ApplicationServices
import Carbon

class ClipboardUtil {

    typealias PasteboardContents = ([NSPasteboard.PasteboardType: Any], [NSPasteboard.PasteboardType])

    /// Slow consumers (browsers, Electron apps) can service the synthesized
    /// Cmd+V long after the event is posted. Restoring the original clipboard
    /// earlier makes them paste the old contents instead of the transcription.
    static let clipboardRestoreDelay: TimeInterval = 1.5

    /// Copies text to clipboard without pasting or restoring
    static func copyToClipboard(_ payload: ClipboardPayload, pasteboard: NSPasteboard = .general) {
        write(payload, to: pasteboard)
    }

    /// Leaves this text on the pasteboard for good: a paste still waiting to
    /// restore the user's clipboard no longer does. Text already there is not
    /// written again, since the app being pasted into may still be reading it.
    static func keepOnClipboard(_ payload: ClipboardPayload, pasteboard: NSPasteboard) {
        if pendingRestore?.pasteboard == pasteboard.name { pendingRestore = nil }
        guard pasteboard.string(forType: .string) != payload.plain else { return }
        write(payload, to: pasteboard)
    }

    /// Puts the plain text on the pasteboard, with the styled RTF and HTML
    /// beside it when the payload has them. RTF is declared before HTML:
    /// Word and Pages read the first rich type they know, and their RTF
    /// import keeps the font exactly, while Chrome reads only HTML.
    @discardableResult
    static func write(_ payload: ClipboardPayload, to pasteboard: NSPasteboard) -> Bool {
        var types: [NSPasteboard.PasteboardType] = []
        if payload.rtf != nil { types.append(.rtf) }
        if payload.html != nil { types.append(.html) }
        types.append(.string)
        pasteboard.declareTypes(types, owner: nil)
        guard pasteboard.setString(payload.plain, forType: .string) else { return false }
        if let rtf = payload.rtf { pasteboard.setData(rtf, forType: .rtf) }
        if let html = payload.html { pasteboard.setString(html, forType: .html) }
        return true
    }

    /// Pastes text and keeps it in clipboard (does not restore original clipboard)
    @discardableResult
    static func insertTextAndKeepInClipboard(_ payload: ClipboardPayload, targetPID: pid_t? = nil) -> Bool {
        guard write(payload, to: .general) else { return false }
        return simulatePaste(targetPID: targetPID)
    }

    /// Pastes text and restores original clipboard (legacy behavior)
    @discardableResult
    static func insertText(
        _ text: String,
        targetPID: pid_t? = nil,
        pasteboard: NSPasteboard = .general,
        restoreDelay: TimeInterval = clipboardRestoreDelay,
        paste: ((pid_t?) -> Bool)? = nil
    ) -> Bool {
        insertText(.plain(text), targetPID: targetPID, pasteboard: pasteboard, restoreDelay: restoreDelay, paste: paste)
    }

    @discardableResult
    static func insertText(
        _ payload: ClipboardPayload,
        targetPID: pid_t? = nil,
        pasteboard: NSPasteboard = .general,
        restoreDelay: TimeInterval = clipboardRestoreDelay,
        paste: ((pid_t?) -> Bool)? = nil
    ) -> Bool {
        // Save current pasteboard contents. A paste still waiting to restore
        // the user's clipboard left its transcript there, so a paste that
        // starts before then keeps the user's contents, not that transcript.
        let savedContents: PasteboardContents?
        if let pending = pendingRestore,
           pending.pasteboard == pasteboard.name,
           pending.changeCount == pasteboard.changeCount {
            savedContents = pending.contents
        } else {
            savedContents = saveCurrentPasteboardContents(from: pasteboard)
        }
        pendingRestore = nil

        guard write(payload, to: pasteboard) else { return false }
        let changeCountAfterCopy = pasteboard.changeCount

        // Simulate Cmd+V using layout-aware keycode resolution
        guard (paste ?? simulatePaste(targetPID:))(targetPID) else {
            // Keep the newest transcript available for a manual Cmd+V. In
            // particular, do not restore stale clipboard contents on failure.
            return false
        }

        // Restore original contents only after the target app had a chance to
        // process the paste, and only if the pasteboard still holds our text:
        // a different changeCount means the user (or another app) took over
        // the clipboard and restoring would clobber their data.
        if let contents = savedContents {
            pendingRestore = (pasteboard.name, contents, changeCountAfterCopy)
            DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) {
                // A newer paste took over this restore.
                guard pendingRestore?.pasteboard == pasteboard.name,
                      pendingRestore?.changeCount == changeCountAfterCopy else { return }
                pendingRestore = nil
                restoreIfUnchanged(contents, expectedChangeCount: changeCountAfterCopy, pasteboard: pasteboard)
            }
        }
        return true
    }

    /// The user's clipboard a paste will restore, and the change count of the
    /// transcript it put there. Pastes run on the main thread.
    private static var pendingRestore: (
        pasteboard: NSPasteboard.Name,
        contents: PasteboardContents,
        changeCount: Int
    )?

    @discardableResult
    static func restoreIfUnchanged(_ contents: PasteboardContents,
                                   expectedChangeCount: Int,
                                   pasteboard: NSPasteboard = .general) -> Bool {
        guard pasteboard.changeCount == expectedChangeCount else { return false }
        restorePasteboardContents(contents, to: pasteboard)
        return true
    }
    
    private static func simulatePaste(targetPID: pid_t?) -> Bool {
        sendCmdV(targetPID: targetPID)
    }
    
    private static func sendCmdV(targetPID: pid_t?) -> Bool {
        // Never redirect a finished dictation into whichever app happens to
        // be focused if its original target closed while transcription ran.
        if let targetPID, NSRunningApplication(processIdentifier: targetPID) == nil {
            return false
        }
        guard PrivacyAccess.hasAccessibility() else { return false }

        // QWERTY keycode for V
        let qwertyKeyCodeV: CGKeyCode = 9
        
        // Determine the correct keycode for Cmd+V
        let keyCodeV: CGKeyCode
        
        if isQwertyCommandLayout() {
            // For layouts like "Dvorak - QWERTY ⌘" that use QWERTY for Command shortcuts
            keyCodeV = qwertyKeyCodeV
        } else if let foundKeycode = findKeycodeForCharacter("v") {
            // For layouts where shortcuts follow the layout (Dvorak Left/Right Hand)
            keyCodeV = foundKeycode
        } else {
            // Fallback for non-Latin layouts (Russian, etc.) - use QWERTY keycode
            keyCodeV = qwertyKeyCodeV
        }
        
        guard let source = CGEventSource(stateID: .combinedSessionState),
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCodeV, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCodeV, keyDown: false)
        else { return false }
        
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        
        if let targetPID {
            keyDown.postToPid(targetPID)
            keyUp.postToPid(targetPID)
        } else {
            keyDown.post(tap: .cghidEventTap)
            keyUp.post(tap: .cghidEventTap)
        }
        return true
    }
    
    static func isQwertyCommandLayout() -> Bool {
        guard let inputSource = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let idPtr = TISGetInputSourceProperty(inputSource, kTISPropertyInputSourceID)
        else { return false }
        
        let sourceID = Unmanaged<CFString>.fromOpaque(idPtr).takeUnretainedValue() as String
        
        // "Dvorak - QWERTY ⌘" uses QWERTY positions for Command shortcuts
        // Its ID contains "DVORAK-QWERTY" or similar patterns
        // Also standard QWERTY, ABC, US layouts use keycode 9 for V
        let qwertyCommandLayouts = [
            "DVORAK-QWERTY",  // Dvorak - QWERTY ⌘
            "US",             // US QWERTY
            "ABC",            // ABC
            "Australian",     // Australian
            "British",        // British
            "Canadian",       // Canadian
            "USInternational" // US International
        ]
        
        let upperID = sourceID.uppercased()
        return qwertyCommandLayouts.contains { upperID.contains($0.uppercased()) }
    }
    
    static func findKeycodeForCharacter(_ char: Character) -> CGKeyCode? {
        guard let inputSource = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let layoutDataPtr = TISGetInputSourceProperty(inputSource, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        
        let layoutData = unsafeBitCast(layoutDataPtr, to: CFData.self)
        let keyboardLayout = unsafeBitCast(
            CFDataGetBytePtr(layoutData),
            to: UnsafePointer<UCKeyboardLayout>.self
        )
        
        let targetLower = char.lowercased()
        
        // Iterate through common keycodes (0-50 covers all letter keys)
        for keycode: UInt16 in 0...50 {
            var deadKeyState: UInt32 = 0
            var chars = [UniChar](repeating: 0, count: 4)
            var length: Int = 0
            
            let status = UCKeyTranslate(
                keyboardLayout,
                keycode,
                UInt16(kUCKeyActionDisplay),
                0,
                UInt32(LMGetKbdType()),
                UInt32(kUCKeyTranslateNoDeadKeysBit),
                &deadKeyState,
                4,
                &length,
                &chars
            )
            
            if status == noErr && length > 0 {
                let resultChar = Character(UnicodeScalar(chars[0])!)
                if resultChar.lowercased() == targetLower {
                    return CGKeyCode(keycode)
                }
            }
        }
        return nil
    }
    
    /// An empty clipboard is saved as contents with no types, and restoring
    /// it empties the clipboard. Nil when what is there cannot be read.
    static func saveCurrentPasteboardContents(from pasteboard: NSPasteboard = .general) -> PasteboardContents? {
        guard let types = pasteboard.types else { return nil }
        guard !types.isEmpty else { return ([:], []) }
        
        var savedContents: [NSPasteboard.PasteboardType: Any] = [:]
        
        for type in types {
            if let data = pasteboard.data(forType: type) {
                savedContents[type] = data
            } else if let string = pasteboard.string(forType: type) {
                savedContents[type] = string
            } else if let urls = pasteboard.propertyList(forType: type) as? [String] {
                savedContents[type] = urls
            }
        }
        
        return (!savedContents.isEmpty) ? (savedContents, types) : nil
    }
    
    static func restorePasteboardContents(_ contents: PasteboardContents, to pasteboard: NSPasteboard = .general) {
        let (savedContents, types) = contents
        
        pasteboard.declareTypes(types, owner: nil)
        
        for (type, content) in savedContents {
            if let data = content as? Data {
                pasteboard.setData(data, forType: type)
            } else if let string = content as? String {
                pasteboard.setString(string, forType: type)
            } else if let urls = content as? [String] {
                pasteboard.setPropertyList(urls, forType: type)
            }
        }
    }
}
