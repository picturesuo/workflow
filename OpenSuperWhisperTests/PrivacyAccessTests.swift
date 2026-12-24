import CoreGraphics
import XCTest
@testable import OpenSuperWhisper

/// Intent: a WorkFlow copy under another identifier adds no Accessibility or
/// Input Monitoring row and shows no prompt, while the installed app still
/// gets its row on first use.
final class PrivacyAccessTests: XCTestCase {
    private let copies: [String?] = ["com.picturesuo.WorkFlow.fmtest.run4821", "com.picturesuo.WorkFlow.lab197", "com.example.MyFork", nil]

    private func calls(identifier: String?) -> [String] {
        var calls: [String] = []
        _ = PrivacyAccess.hasAccessibility(identifier: identifier,
                                           readAndAddRow: { calls.append("adds a row"); return false },
                                           readOnly: { calls.append("reads only"); return false })
        return calls
    }

    func testACopyChecksAccessibilityWithoutAddingARow() {
        for copy in copies {
            XCTAssertEqual(calls(identifier: copy), ["reads only"], copy ?? "no identifier")
        }
    }

    func testTheInstalledAppAsksMacOSForItsRow() {
        XCTAssertEqual(calls(identifier: "com.picturesuo.WorkFlow"), ["adds a row"])
    }

    func testACopyMakesOnlyTheEventTapsItIsAllowed() {
        for copy in copies {
            func allows(_ options: CGEventTapOptions, listen: Bool, post: Bool) -> Bool {
                PrivacyAccess.allowsEventTap(options, identifier: copy, canListen: { listen }, canPost: { post })
            }
            XCTAssertFalse(allows(.listenOnly, listen: false, post: false))
            XCTAssertFalse(allows(.defaultTap, listen: false, post: false))
            XCTAssertTrue(allows(.listenOnly, listen: true, post: false), "Input Monitoring is enough to listen")
            XCTAssertFalse(allows(.defaultTap, listen: true, post: false), "Swallowing a button needs Accessibility")
            XCTAssertTrue(allows(.defaultTap, listen: false, post: true))
        }
    }

    func testTheInstalledAppAlwaysTriesItsEventTap() {
        for options in [CGEventTapOptions.listenOnly, .defaultTap] {
            XCTAssertTrue(PrivacyAccess.allowsEventTap(options, identifier: "com.picturesuo.WorkFlow",
                                                       canListen: { false }, canPost: { false }),
                          "The refused tap is what puts WorkFlow in Input Monitoring")
        }
    }
}
