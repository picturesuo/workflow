import AppKit
import ApplicationServices

/// What one watch has learned about a pasted dictation, free of
/// Accessibility so that tests can feed it the box's text.
struct RetypeSession {
    let recordingID: UUID
    private(set) var place: PastedPlace
    private(set) var isOver = false
    /// The passage just before a chat box sent it or the app replaced it.
    private var sent: String?
    /// The passage's place could not be followed through a change.
    private var lost = false
    /// The box changed and the change has not been read.
    private var unread = false
    /// UTF-16 units the last change deleted, 0 when it added text.
    private var lastDeletion = 0

    init(recordingID: UUID, place: PastedPlace) {
        self.recordingID = recordingID
        self.place = place
    }

    /// What to save: nil when the passage is gone, its place was lost, or the
    /// box changed in a way that could not be read.
    var kept: String? {
        guard !lost, !unread else { return nil }
        let passage = sent ?? place.passage
        return passage.isEmpty ? nil : passage
    }

    /// Takes one reading of the box after it changed; nil when it could not
    /// be read, which the next change's reading makes good. Two changes end
    /// the watch with the passage before them: a box that empties at once,
    /// as a chat box does when its message is sent, and one change that puts
    /// more than a few characters in place of most of the passage, as an app
    /// does when it fills the box itself.
    mutating func read(_ box: String?, caret: Int? = nil) {
        guard !isOver else { return }
        guard let box else { return unread = true }
        unread = false
        let old = place.box as NSString
        let new = box as NSString
        let (changed, inserted) = Self.change(from: old, to: new)
        let removed = old.trimmingCharacters(in: .whitespacesAndNewlines)
        // Deleting the last word right after deleting a word at once, or its
        // last letters one at a time, is clearing it to say it again.
        let clearsOneWord = !removed.contains(where: \.isWhitespace)
            && (lastDeletion > 1 || (lastDeletion > 0 && (removed as NSString).length <= 2))
        let emptied = new.length < old.length - 1 && box.allSatisfy(\.isWhitespace) && !removed.isEmpty && !clearsOneWord
        let passage = place.range
        let overPassage = NSIntersectionRange(changed, passage).length
        let replaced = inserted > 3 && changed.length > 0 && overPassage * 2 >= max(passage.length, 1)
        if emptied || replaced {
            sent = place.passage
            return isOver = true
        }
        lastDeletion = inserted == 0 ? changed.length : 0
        if !place.update(to: box, caret: caret) {
            lost = true
            isOver = true
        }
    }

    /// The span of `old` one change replaced, and how many UTF-16 units it
    /// put there.
    private static func change(from old: NSString, to new: NSString) -> (NSRange, Int) {
        var prefix = 0
        while prefix < min(old.length, new.length), old.character(at: prefix) == new.character(at: prefix) { prefix += 1 }
        var suffix = 0
        while suffix < min(old.length, new.length) - prefix,
              old.character(at: old.length - 1 - suffix) == new.character(at: new.length - 1 - suffix) { suffix += 1 }
        return (NSRange(location: prefix, length: old.length - suffix - prefix), new.length - suffix - prefix)
    }
}

/// What a dictation tells the watch: its text was pasted into an app's box,
/// or the next dictation has started.
@MainActor
protocol PasteWatching: AnyObject {
    func begin(recordingID: UUID, pasted: String, pid: pid_t, save: @escaping RetypeWatch.Save)
    func finish()
}

/// After a paste, watches the box it went into and keeps the person's version
/// of the dictation with its History row. Reads when the box changes, and
/// once more when focus leaves it, the next dictation starts or
/// `limit` passes. One box is watched at a time.
@MainActor
final class RetypeWatch: PasteWatching {
    static let shared = RetypeWatch()

    /// Seconds a box is watched after its paste.
    let limit: TimeInterval

    init(limit: TimeInterval = 10 * 60) {
        self.limit = limit
    }

    /// A box longer than this, in UTF-16 units, is not read, and nothing is
    /// kept from it.
    static let maximumBoxLength = 100_000

    static let settingHint = "After a paste, rereads that box for up to 10 minutes and saves your version on this Mac. Skips password fields."

    typealias Save = @Sendable (String, UUID) async -> Void

    private final class Watch {
        var session: RetypeSession
        let element: AXUIElement
        let pid: pid_t
        let save: Save
        var observer: AXObserver?
        var tokens: [NSObjectProtocol] = []
        var timer: Timer?
        var readPending = false

        init(session: RetypeSession, element: AXUIElement, pid: pid_t, save: @escaping Save) {
            self.session = session
            self.element = element
            self.pid = pid
            self.save = save
        }
    }

    private var current: Watch?
    /// Bumped by every begin and finish, so a watch still finding its box
    /// gives up once a newer dictation has started.
    private var generation = 0

    /// Starts watching the box `pasted` just went into, in the app `pid`.
    /// The app inserts a paste when it gets to it, and browsers describe
    /// their pages only once asked, so the box is looked at a few times over
    /// about a second before giving up.
    func begin(recordingID: UUID, pasted: String, pid: pid_t, save: @escaping Save) {
        finish()
        guard AppPreferences.shared.keepsRetypedText, PrivacyAccess.allowsReadingOtherApps() else { return }
        generation += 1
        let started = generation
        Self.wake(pid)
        Task { @MainActor in
            for _ in 0..<5 {
                try? await Task.sleep(for: .milliseconds(250))
                guard started == generation else { return }
                switch Self.find(pasted, pid: pid) {
                case (.password, _):
                    return
                case (.notYet, _):
                    continue
                case (.found(let place), let element?):
                    watch(Watch(session: RetypeSession(recordingID: recordingID, place: place), element: element, pid: pid, save: save))
                    return
                case (.found, nil):
                    return
                }
            }
        }
    }

    /// Reads the watched box once more, saves what it holds and stops.
    func finish() {
        generation += 1
        guard let watch = current else { return }
        current = nil
        let text = Self.text(of: watch.element)
        // A box that is gone after its last change was read still has that
        // reading; one whose last change was never read has none.
        if text != nil || watch.readPending { watch.session.read(text, caret: text.flatMap { _ in Self.caret(of: watch.element) }) }
        stop(watch)
        // Turning the switch off while a box is watched keeps nothing.
        guard AppPreferences.shared.keepsRetypedText, let kept = watch.session.kept else { return }
        let (id, save) = (watch.session.recordingID, watch.save)
        Task { await save(kept, id) }
    }

    enum Found: Equatable {
        case found(PastedPlace)
        /// A password field is never read.
        case password
        /// The box, its text or the paste in it is not there yet.
        case notYet
    }

    /// What the focused box of the pasted app says about the paste. `box`
    /// is read only once the field has said it is not a password field.
    nonisolated static func decide(focus: PasswordField.Focus, box: () -> String?, caret: () -> Int?, pasted: String) -> Found {
        guard case .element(let subrole) = focus else { return .notYet }
        if subrole == kAXSecureTextFieldSubrole { return .password }
        guard let box = box() else { return .notYet }
        return PastedPlace.locate(pasted, in: box, caret: caret()).map(Found.found) ?? .notYet
    }

    /// Apps built on Electron, such as Slack and the Claude and ChatGPT apps,
    /// build their Accessibility text only once an assistive app asks for it.
    /// Other apps refuse the request, which changes nothing.
    private static func wake(_ pid: pid_t) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, WindowTitleReader.timeoutSeconds)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    private static func find(_ pasted: String, pid: pid_t) -> (Found, AXUIElement?) {
        let (focus, element) = PasswordField.focused(in: pid)
        guard let element else { return (.notYet, nil) }
        let found = decide(focus: focus, box: { text(of: element) }, caret: { caret(of: element) }, pasted: pasted)
        return (found, element)
    }

    private func watch(_ watch: Watch) {
        current = watch
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let watcher = Unmanaged<RetypeWatch>.fromOpaque(refcon).takeUnretainedValue()
            let name = notification as String
            MainActor.assumeIsolated { watcher.notice(name, element: element) }
        }
        if AXObserverCreate(watch.pid, callback, &observer) == .success, let observer {
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            AXObserverAddNotification(observer, watch.element, kAXValueChangedNotification as CFString, refcon)
            AXObserverAddNotification(observer, watch.element, kAXUIElementDestroyedNotification as CFString, refcon)
            AXObserverAddNotification(
                observer, AXUIElementCreateApplication(watch.pid), kAXFocusedUIElementChangedNotification as CFString, refcon
            )
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
            watch.observer = observer
        }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            watch.tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let pid = app?.processIdentifier
                let terminated = name == NSWorkspace.didTerminateApplicationNotification
                MainActor.assumeIsolated {
                    guard let self, self.current === watch else { return }
                    // Another app in front means focus left the box.
                    if terminated ? pid == watch.pid : pid != watch.pid { self.finish() }
                }
            })
        }
        watch.timer = Timer.scheduledTimer(withTimeInterval: limit, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.current === watch else { return }
                self.finish()
            }
        }
    }

    private func notice(_ notification: String, element: AXUIElement) {
        guard let watch = current else { return }
        switch notification {
        case kAXFocusedUIElementChangedNotification:
            let focused: AXUIElement? = Self.value(kAXFocusedUIElementAttribute, of: AXUIElementCreateApplication(watch.pid))
            if focused.map({ !CFEqual($0, watch.element) }) ?? true { finish() }
        case kAXUIElementDestroyedNotification:
            finish()
        default:
            // A burst of changes from one keystroke is read once.
            guard !watch.readPending else { return }
            watch.readPending = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.current === watch else { return }
                watch.readPending = false
                let text = Self.text(of: watch.element)
                watch.session.read(text, caret: text.flatMap { _ in Self.caret(of: watch.element) })
                if watch.session.isOver { self.finish() }
            }
        }
    }

    private func stop(_ watch: Watch) {
        if let observer = watch.observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        watch.observer = nil
        watch.tokens.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        watch.tokens = []
        watch.timer?.invalidate()
    }

    // MARK: Accessibility

    private static func value<T>(_ attribute: String, of element: AXUIElement) -> T? {
        guard let value = PasswordField.read(attribute, of: element).value else { return nil }
        // Core Foundation types cast without checking, so their kind is asked.
        if T.self == AXUIElement.self {
            return CFGetTypeID(value) == AXUIElementGetTypeID() ? (value as! T) : nil
        }
        if T.self == AXValue.self {
            return CFGetTypeID(value) == AXValueGetTypeID() ? (value as! T) : nil
        }
        return value as? T
    }

    /// The box's whole text. Some apps leave the value empty and answer
    /// only a request for a range of characters. Runs on the main thread, so
    /// the first call an app leaves unanswered ends the read: a frozen app
    /// holds WorkFlow for one time limit, not three.
    private static func text(of element: AXUIElement) -> String? {
        let count = PasswordField.read(kAXNumberOfCharactersAttribute, of: element)
        guard count.error != .cannotComplete else { return nil }
        let length = count.value as? Int
        if let length, length > maximumBoxLength { return nil }
        let whole = PasswordField.read(kAXValueAttribute, of: element)
        guard whole.error != .cannotComplete else { return nil }
        let text = whole.value as? String
        guard text?.isEmpty ?? true, let length, length > 0 else { return text }
        var range = CFRange(location: 0, length: length)
        guard let all = AXValueCreate(.cfRange, &range) else { return nil }
        var part: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXStringForRangeParameterizedAttribute as CFString, all, &part
        ) == .success else { return nil }
        return part as? String
    }

    /// Where the selection ends, in UTF-16 units.
    private static func caret(of element: AXUIElement) -> Int? {
        guard let selection: AXValue = value(kAXSelectedTextRangeAttribute, of: element) else { return nil }
        var range = CFRange()
        guard AXValueGetValue(selection, .cfRange, &range) else { return nil }
        return range.location + range.length
    }
}
