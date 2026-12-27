import AppKit
import ApplicationServices

/// What one watch has learned about a pasted dictation, free of
/// Accessibility so that tests can feed it the box's text.
struct RetypeSession {
    let recordingID: UUID
    let place: PastedPlace
    /// The passage at the last reading that found it.
    private(set) var kept: String
    private(set) var isOver = false
    private var lastLength: Int

    init(recordingID: UUID, place: PastedPlace, box: String) {
        self.recordingID = recordingID
        self.place = place
        kept = place.pasted
        lastLength = (box as NSString).length
    }

    /// Takes one reading of the box; nil when it could not be read. A box
    /// that loses the passage's surroundings, or empties at once as a chat box
    /// does when its message is sent, ends the watch with the reading before.
    /// Deleting one character at a time to say it again does not.
    mutating func read(_ box: String?) {
        guard !isOver else { return }
        guard let box else { return isOver = true }
        let length = (box as NSString).length
        defer { lastLength = length }
        switch place.reading(of: box) {
        case .kept(let passage):
            kept = passage
        case .emptied:
            if box.allSatisfy(\.isWhitespace), lastLength - length > 1 { isOver = true }
        case .lost:
            isOver = true
        }
    }

    mutating func end() { isOver = true }
}

/// After a paste, watches the box it went into and keeps the person's version
/// of the dictation with its History row. Reads when the box changes, and
/// once more when focus leaves it, the next dictation starts or
/// `limit` passes. One box is watched at a time.
@MainActor
final class RetypeWatch {
    static let shared = RetypeWatch()

    /// Seconds a box is watched after its paste.
    let limit: TimeInterval

    init(limit: TimeInterval = 10 * 60) {
        self.limit = limit
    }
    /// A box longer than this, in UTF-16 units, is not read on every change.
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
    /// The app inserts a paste when it gets to it, so the box is looked at
    /// a few times over about a second before giving up.
    func begin(recordingID: UUID, pasted: String, pid: pid_t, save: @escaping Save) {
        finish()
        guard AppPreferences.shared.keepsRetypedText, PrivacyAccess.allowsReadingOtherApps() else { return }
        generation += 1
        let started = generation
        Task { @MainActor in
            for _ in 0..<5 {
                try? await Task.sleep(for: .milliseconds(250))
                guard started == generation else { return }
                switch Self.find(pasted, pid: pid) {
                case (.password, _, _), (.none, _, _):
                    return
                case (.notYet, _, _):
                    continue
                case (.found(let place), let element?, let box?):
                    let session = RetypeSession(recordingID: recordingID, place: place, box: box)
                    watch(Watch(session: session, element: element, pid: pid, save: save))
                    return
                case (.found, _, _):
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
        watch.session.read(Self.text(of: watch.element))
        watch.session.end()
        stop(watch)
        // Turning the switch off while a box is watched keeps nothing.
        guard AppPreferences.shared.keepsRetypedText else { return }
        let (kept, id, save) = (watch.session.kept, watch.session.recordingID, watch.save)
        Task { await save(kept, id) }
    }

    enum Found: Equatable {
        case found(PastedPlace)
        /// A password field is never read.
        case password
        /// The paste is not in the box yet.
        case notYet
        case none
    }

    /// What the focused box of the pasted app says about the paste.
    /// `box` is read only once the field is known not to be a password field.
    nonisolated static func decide(subrole: String?, box: () -> String?, caret: () -> Int?, pasted: String) -> Found {
        if subrole == kAXSecureTextFieldSubrole { return .password }
        guard let box = box() else { return .none }
        return PastedPlace.locate(pasted, in: box, caret: caret()).map(Found.found) ?? .notYet
    }

    private static func find(_ pasted: String, pid: pid_t) -> (Found, AXUIElement?, String?) {
        let app = AXUIElementCreateApplication(pid)
        guard let element: AXUIElement = value(kAXFocusedUIElementAttribute, of: app) else { return (.none, nil, nil) }
        var box: String?
        let found = decide(
            subrole: value(kAXSubroleAttribute, of: element),
            box: { box = text(of: element); return box },
            caret: { caret(of: element) },
            pasted: pasted
        )
        return (found, element, box)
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
                watch.session.read(Self.text(of: watch.element))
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
        AXUIElementSetMessagingTimeout(element, WindowTitleReader.timeoutSeconds)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value else { return nil }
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
    /// only a request for a range of characters.
    private static func text(of element: AXUIElement) -> String? {
        if let count: Int = value(kAXNumberOfCharactersAttribute, of: element), count > maximumBoxLength { return nil }
        if let text: String = value(kAXValueAttribute, of: element), !text.isEmpty { return text }
        guard let count: Int = value(kAXNumberOfCharactersAttribute, of: element), count > 0 else {
            return value(kAXValueAttribute, of: element)
        }
        var range = CFRange(location: 0, length: count)
        guard let whole = AXValueCreate(.cfRange, &range) else { return nil }
        var text: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXStringForRangeParameterizedAttribute as CFString, whole, &text
        ) == .success else { return nil }
        return text as? String
    }

    /// Where the selection ends, in UTF-16 units.
    private static func caret(of element: AXUIElement) -> Int? {
        guard let selection: AXValue = value(kAXSelectedTextRangeAttribute, of: element) else { return nil }
        var range = CFRange()
        guard AXValueGetValue(selection, .cfRange, &range) else { return nil }
        return range.location + range.length
    }
}
