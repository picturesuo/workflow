import AppKit
import Combine
import XCTest
@testable import OpenSuperWhisper

/// Intent: an open WorkFlow window asks macOS about permissions only while
/// one is missing or the window has just gained focus, announces only real
/// changes, and still sees a permission granted or taken away.
/// macOS's answers are scripted; focus is announced as AppKit announces it,
/// but only to the manager under test: AppKit and windows left by earlier tests
/// listen on the default center, and no window really gained focus.
@MainActor
final class PermissionsManagerTests: XCTestCase {
    private final class ScriptedStatus: @unchecked Sendable {
        private let lock = NSLock()
        private var status = PermissionStatus(microphone: true, accessibility: true, inputMonitoring: true)
        private var reads = 0
        /// Holds each answer back this long after it was read.
        var delay: TimeInterval = 0

        var count: Int { lock.withLock { reads } }

        func set(_ permission: WritableKeyPath<PermissionStatus, Bool>, _ granted: Bool) {
            lock.withLock { status[keyPath: permission] = granted }
        }

        func read() -> PermissionStatus {
            let answer = lock.withLock { reads += 1; return status }
            Thread.sleep(forTimeInterval: delay)
            return answer
        }
    }

    private let answers = ScriptedStatus()
    private let notifications = NotificationCenter()

    private func makeManager() async throws -> PermissionsManager {
        let manager = PermissionsManager(readStatus: answers.read, notifications: notifications)
        try await wait("the first check") { manager.hasCompletedInitialCheck }
        return manager
    }

    private func post(_ name: Notification.Name) {
        notifications.post(name: name, object: nil)
    }

    private func wait(_ what: String, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "Timed out waiting for \(what)")
    }

    func testWithEverythingGrantedEachFocusChecksOnceAndPublishesNothing() async throws {
        let manager = try await makeManager()
        var published = 0
        let subscription = manager.objectWillChange.sink { published += 1 }
        for focus in 1...2 {
            post(NSWindow.didBecomeKeyNotification)
            try await wait("focus \(focus)'s check") { answers.count == 1 + focus }
            // Two and a half seconds would hold two more of the old checks.
            try await Task.sleep(for: .milliseconds(2_500))
            XCTAssertEqual(answers.count, 1 + focus, "Focus \(focus) asks once, then the window rests")
            post(NSWindow.didResignKeyNotification)
        }
        XCTAssertEqual(published, 0, "Nothing changed, so nothing is announced")
        withExtendedLifetime(subscription) {}
    }

    func testAPermissionGrantedWhileTheWindowIsFocusedIsNoticed() async throws {
        answers.set(\.accessibility, false)
        let manager = try await makeManager()
        post(NSWindow.didBecomeKeyNotification)
        try await wait("a second look while one is missing") { answers.count >= 3 }
        XCTAssertFalse(manager.isAccessibilityPermissionGranted)

        answers.set(\.accessibility, true)
        try await wait("the grant") { manager.isAccessibilityPermissionGranted }
        let settled = answers.count
        try await Task.sleep(for: .milliseconds(2_500))
        XCTAssertEqual(answers.count, settled, "Everything is granted, so the checks end")
    }

    func testAPermissionTakenAwayIsNoticedOnReturnAndWatchedAgain() async throws {
        let manager = try await makeManager()
        let permissions: [(WritableKeyPath<PermissionStatus, Bool>, KeyPath<PermissionsManager, Bool>)] = [
            (\.microphone, \.isMicrophonePermissionGranted),
            (\.accessibility, \.isAccessibilityPermissionGranted),
            (\.inputMonitoring, \.isInputMonitoringPermissionGranted),
        ]
        for (answer, shown) in permissions {
            post(NSWindow.didResignKeyNotification)
            answers.set(answer, false)
            post(NSWindow.didBecomeKeyNotification)
            try await wait("the loss") { !manager[keyPath: shown] }
            answers.set(answer, true)
            try await wait("the grant that follows it") { manager[keyPath: shown] }
        }
    }

    /// An answer already on its way when the window gains focus was read
    /// before the person came back, so it cannot end that focus's checks.
    func testAnAnswerReadBeforeFocusDoesNotHideALoss() async throws {
        answers.delay = 0.3
        let manager = PermissionsManager(readStatus: answers.read, notifications: notifications)
        try await wait("the first read") { answers.count == 1 }
        answers.set(\.microphone, false)
        post(NSWindow.didBecomeKeyNotification)
        try await wait("the first answer") { manager.isMicrophonePermissionGranted }
        try await wait("the loss") { !manager.isMicrophonePermissionGranted }
    }

    func testTheCapsuleHoldsTheChecksUntilItHides() async throws {
        let manager = try await makeManager()
        post(.indicatorWindowWillShow)
        answers.set(\.inputMonitoring, false)
        post(NSWindow.didBecomeKeyNotification)
        try await Task.sleep(for: .milliseconds(1_300))
        XCTAssertEqual(answers.count, 1, "Nothing is asked while the capsule shows")
        post(.indicatorWindowDidHide)
        try await wait("the loss once it hides") { !manager.isInputMonitoringPermissionGranted }
    }
}
