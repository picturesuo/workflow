import AppKit
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// What VoiceOver reads and what the main window's smaller components say,
/// rendered offscreen without opening devices or touching History.
@MainActor
final class MainWindowPolishTests: XCTestCase {
    // MARK: History load error

    func testCompactLoadErrorBarSpeaksItsTextAndRetry() {
        let spoken = AccessibilityTree.withSwiftUITree {
            let bar = OffscreenHost(
                HistoryLoadError(message: "History couldn’t load. Try again.", onRetry: {}, compact: true),
                size: CGSize(width: 440, height: 40)
            )
            return Self.spokenText(in: bar.host)
        }
        XCTAssertTrue(spoken.contains("Couldn’t load more history"), "\(spoken)")
        XCTAssertTrue(spoken.contains("Try Again"), "\(spoken)")
    }

    // MARK: Record control status detail

    func testRecordStatusDetailStringsAreUnchanged() {
        let shortcut = "⌃ / fn"
        let expected: [(DictationStatus, String)] = [
            (.ready, "Press ⌃ / fn to dictate anywhere"),
            (.recording(7), "0:07 · Stop when you’re finished"),
            (.meeting(3_725), "1:02:05 · Stop to save it to History"),
            (.connecting, "Your microphone is getting ready"),
            (.meetingConnecting, "The meeting starts when your microphone is ready"),
            (.transcribing, "You can keep browsing your history"),
            (.loadingModel, "You can keep browsing your history"),
            (.processingQueue, "You can keep browsing your history"),
            (.savingMeeting, "You can keep browsing your history"),
            (.noMicrophone, "Connect a microphone to start dictating"),
        ]
        for (status, detail) in expected {
            XCTAssertEqual(status.detail(shortcut: shortcut), detail, "\(status)")
        }
        XCTAssertEqual(DictationStatus.ready.detail(shortcut: ""), "Click the microphone to start")
    }

    /// The live row says what is happening in words VoiceOver reads.
    func testLiveRowSpeaksItsState() {
        for (phase, title) in [(LiveDictation.Phase.connecting, "Connecting microphone…"),
                               (.listening(since: Date()), "Listening"), (.transcribing, "Transcribing…")] {
            let spoken = AccessibilityTree.withSwiftUITree {
                let row = OffscreenHost(LiveDictationRow(phase: phase), size: CGSize(width: 480, height: 70))
                return Self.spokenText(in: row.host)
            }
            XCTAssertTrue(spoken.contains(title), "\(title): \(spoken)")
        }
    }

    // MARK: History rows

    func testFailureDetailStripsOnlyTheKnownPrefix() {
        XCTAssertEqual(HistoryRow.failureDetail("Failed to transcribe: The speech model could not process the audio."),
                       "The speech model could not process the audio.")
        XCTAssertEqual(HistoryRow.failureDetail("The speech model could not process the audio."),
                       "The speech model could not process the audio.")
        XCTAssertEqual(HistoryRow.failureDetail(""), "")
        XCTAssertEqual(HistoryRow.failureDetail("Failed to transcribe: "), "")
        XCTAssertEqual(HistoryRow.failureDetail("Retry: Failed to transcribe: the file"), "Retry: Failed to transcribe: the file")
        XCTAssertEqual(HistoryRow.failureDetail("Failed to transcribe:no space"), "Failed to transcribe:no space")
    }

    // MARK: Permissions

    func testPermissionNoticesSpeakWhatEachPermissionIsForAndItsButton() {
        let spoken = AccessibilityTree.withSwiftUITree {
            let notices = OffscreenHost(
                VStack(spacing: 0) {
                    PermissionNotices(
                        permissions: PermissionsManager(microphone: false, accessibility: false, inputMonitoring: false),
                        inputMonitoringShortcut: "fn"
                    )
                },
                size: CGSize(width: 480, height: 160)
            )
            return Self.spokenText(in: notices.host)
        }
        for text in ["Enable Microphone to record.", "Enable Microphone",
                     "Enable Accessibility to paste into other apps.", "Enable Accessibility",
                     "Enable Input Monitoring to use fn.", "Enable Input Monitoring"] {
            XCTAssertTrue(spoken.contains(text), "\(text): \(spoken)")
        }
    }

    // MARK: Helpers

    /// Every label, title and string value VoiceOver can read below
    /// `element`, in tree order. SwiftUI's own elements are not
    /// `NSAccessibilityProtocol` values in Swift, so each is read through
    /// its Objective-C accessibility getters.
    static func spokenText(in element: Any, depth: Int = 0) -> [String] {
        guard depth < 60, let node = element as? NSObject else { return [] }
        func read(_ getter: String) -> Any? {
            let selector = NSSelectorFromString(getter)
            guard node.responds(to: selector) else { return nil }
            return node.perform(selector)?.takeUnretainedValue()
        }
        var text: [String] = []
        for getter in ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"] {
            switch read(getter) {
            case let string as String where !string.isEmpty: text.append(string)
            case let attributed as NSAttributedString where attributed.length > 0: text.append(attributed.string)
            default: break
            }
        }
        for child in read("accessibilityChildren") as? [Any] ?? [] {
            text += spokenText(in: child, depth: depth + 1)
        }
        return text
    }
}
