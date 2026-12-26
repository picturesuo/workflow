import AVFoundation
import AppKit
import Foundation
import IOKit.hid

enum Permission {
    case microphone
    case accessibility
    case inputMonitoring
}

struct PermissionStatus {
    var microphone: Bool
    var accessibility: Bool
    var inputMonitoring: Bool

    var allGranted: Bool { microphone && accessibility && inputMonitoring }

    static func system() -> PermissionStatus {
        PermissionStatus(
            microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            accessibility: PrivacyAccess.hasAccessibility(),
            inputMonitoring: IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        )
    }
}

class PermissionsManager: ObservableObject {
    @Published var isMicrophonePermissionGranted = false
    @Published var isAccessibilityPermissionGranted = false
    @Published var isInputMonitoringPermissionGranted = false
    /// False until the first async TCC check completes; the UI must not show
    /// "permission missing" warnings while the actual status is still unknown,
    /// otherwise they flash on every settings screen open.
    @Published private(set) var hasCompletedInitialCheck = false

    // TCC status queries (AVCaptureDevice.authorizationStatus, IOHIDCheckAccess)
    // are synchronous XPC round-trips to tccd taking 40-100 ms — they must
    // never run on the main thread (traces showed them dropping animation
    // frames every second while the polling timer was active).
    private let checkQueue = DispatchQueue(label: "com.opensuperwhisper.permissions", qos: .utility)
    private var isCheckInFlight = false
    private var readStatus = PermissionStatus.system
    private var notifications = NotificationCenter.default

    private var permissionCheckTimer: Timer?
    private var windowObservers: [NSObjectProtocol] = []
    /// Polling is paused for the whole indicator session (prepare → hidden):
    /// every millisecond of the main runloop there belongs to the animation.
    private var isIndicatorSessionActive = false

    init(
        readStatus: @escaping () -> PermissionStatus = PermissionStatus.system,
        notifications: NotificationCenter = .default
    ) {
        self.readStatus = readStatus
        self.notifications = notifications
        checkAllPermissions()

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(accessibilityPermissionChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )

        setupWindowObservers()
    }

    /// Fixed answers that never query TCC or poll, for offscreen rendering.
    init(microphone: Bool, accessibility: Bool, inputMonitoring: Bool) {
        isMicrophonePermissionGranted = microphone
        isAccessibilityPermissionGranted = accessibility
        isInputMonitoringPermissionGranted = inputMonitoring
        hasCompletedInitialCheck = true
    }

    deinit {
        stopPermissionChecking()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        for observer in windowObservers {
            notifications.removeObserver(observer)
        }
    }

    private func setupWindowObservers() {
        let showObserver = notifications.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.startPermissionChecking()
        }

        let closeObserver = notifications.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.stopPermissionChecking()
        }

        let hideObserver = notifications.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.stopPermissionChecking()
        }

        let indicatorShowObserver = notifications.addObserver(
            forName: .indicatorWindowWillShow,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.isIndicatorSessionActive = true
        }

        let indicatorHideObserver = notifications.addObserver(
            forName: .indicatorWindowDidHide,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.isIndicatorSessionActive = false
        }

        windowObservers = [showObserver, closeObserver, hideObserver,
                           indicatorShowObserver, indicatorHideObserver]

        if let window = NSApplication.shared.mainWindow, window.isKeyWindow {
            startPermissionChecking()
        }
    }

    /// Checks each second from the moment a window gains focus until every
    /// permission is granted. macOS sends no notice when one changes, but
    /// taking one away means leaving the window, so the next focus sees it.
    private func startPermissionChecking() {
        guard permissionCheckTimer == nil else { return }
        permissionCheckTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.checkAllPermissions()
        }
        checkAllPermissions()
    }

    private func stopPermissionChecking() {
        permissionCheckTimer?.invalidate()
        permissionCheckTimer = nil
    }

    private func checkAllPermissions() {
        guard !isCheckInFlight, !isIndicatorSessionActive else { return }
        isCheckInFlight = true
        let timer = permissionCheckTimer

        checkQueue.async { [weak self, readStatus] in
            let status = readStatus()

            DispatchQueue.main.async {
                guard let self = self else { return }
                let inputMonitoringWasGranted = self.isInputMonitoringPermissionGranted
                self.isCheckInFlight = false
                self.publish(status.microphone, to: \.isMicrophonePermissionGranted)
                self.publish(status.accessibility, to: \.isAccessibilityPermissionGranted)
                self.publish(status.inputMonitoring, to: \.isInputMonitoringPermissionGranted)
                self.publish(true, to: \.hasCompletedInitialCheck)
                if status.inputMonitoring && !inputMonitoringWasGranted {
                    self.notifications.post(name: .hotkeySettingsChanged, object: nil)
                }
                // An answer read before the window gained focus may already
                // be out of date, so it does not end that focus's checking.
                if status.allGranted, timer === self.permissionCheckTimer {
                    self.stopPermissionChecking()
                }
            }
        }
    }

    /// @Published announces every write, even of the same value, and each
    /// announcement re-evaluates the main window.
    private func publish(_ value: Bool, to property: ReferenceWritableKeyPath<PermissionsManager, Bool>) {
        guard self[keyPath: property] != value else { return }
        self[keyPath: property] = value
    }

    func checkAccessibilityPermission() {
        checkQueue.async { [weak self] in
            let granted = PrivacyAccess.hasAccessibility()
            DispatchQueue.main.async {
                self?.publish(granted, to: \.isAccessibilityPermissionGranted)
            }
        }
    }

    /// Adds the row under every identifier: the person pressed a grant button,
    /// and System Settings needs a row for them to switch on.
    func requestAccessibilityPermissionOrOpenSystemPreferences() {
        PrivacyAccess.grantPressed = true
        if PrivacyAccess.hasAccessibility() {
            isAccessibilityPermissionGranted = true
        } else {
            openSystemPreferences(for: .accessibility)
        }
    }

    /// Shows the system Input Monitoring prompt if it hasn't been decided yet,
    /// otherwise opens System Settings so the user can grant it manually.
    func requestInputMonitoringPermissionOrOpenSystemPreferences() {
        PrivacyAccess.grantPressed = true
        switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
        case kIOHIDAccessTypeGranted:
            if !isInputMonitoringPermissionGranted {
                isInputMonitoringPermissionGranted = true
                NotificationCenter.default.post(name: .hotkeySettingsChanged, object: nil)
            }
        case kIOHIDAccessTypeUnknown:
            let granted = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let wasGranted = self.isInputMonitoringPermissionGranted
                self.isInputMonitoringPermissionGranted = granted
                if granted && !wasGranted {
                    NotificationCenter.default.post(name: .hotkeySettingsChanged, object: nil)
                }
            }
        default:
            openSystemPreferences(for: .inputMonitoring)
        }
    }

    /// Asks for the microphone when macOS does not allow it, and says so.
    /// Recording without it would save silence, with no error from macOS.
    func asksForMicrophoneInstead() -> Bool {
        guard hasCompletedInitialCheck, !isMicrophonePermissionGranted else { return false }
        requestMicrophonePermissionOrOpenSystemPreferences()
        return !isMicrophonePermissionGranted
    }

    func requestMicrophonePermissionOrOpenSystemPreferences() {

        let status = AVCaptureDevice.authorizationStatus(for: .audio)

        switch status {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    self?.isMicrophonePermissionGranted = granted
                }
            }
        case .authorized:
            self.isMicrophonePermissionGranted = true
        default:
            openSystemPreferences(for: .microphone)
        }
    }

    @objc private func accessibilityPermissionChanged() {
        checkAccessibilityPermission()
    }

    func openSystemPreferences(for permission: Permission) {
        let urlString: String
        switch permission {
        case .microphone:
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        case .accessibility:
            urlString =
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case .inputMonitoring:
            urlString =
                "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
        }

        if let url = URL(string: urlString) {
            DispatchQueue.main.async {
                NSWorkspace.shared.open(url)
            }
        }
    }
}
