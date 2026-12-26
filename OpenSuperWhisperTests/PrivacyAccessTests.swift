import CoreGraphics
import XCTest
@testable import OpenSuperWhisper

/// Intent: a WorkFlow copy under another identifier adds no Accessibility or
/// Input Monitoring row and shows no prompt, while the installed app still
/// gets its row on first use.
final class PrivacyAccessTests: XCTestCase {
    private let copies: [String?] = ["com.picturesuo.WorkFlow.fmtest.run4821", "com.picturesuo.WorkFlow.lab197", "com.example.MyFork", nil]

    private func calls(identifier: String?, grantPressed: Bool = false) -> [String] {
        var calls: [String] = []
        _ = PrivacyAccess.hasAccessibility(identifier: identifier, grantPressed: grantPressed,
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
                PrivacyAccess.allowsEventTap(options, identifier: copy, grantPressed: false, canListen: { listen }, canPost: { post })
            }
            XCTAssertFalse(allows(.listenOnly, listen: false, post: false))
            XCTAssertFalse(allows(.defaultTap, listen: false, post: false))
            XCTAssertTrue(allows(.listenOnly, listen: true, post: false), "Input Monitoring is enough to listen")
            XCTAssertFalse(allows(.defaultTap, listen: true, post: false), "Swallowing a button needs Accessibility")
            XCTAssertTrue(allows(.defaultTap, listen: false, post: true))
        }
    }

    func testACopyReadsOtherAppsOnlyOnceItIsAllowed() {
        for copy in copies {
            XCTAssertFalse(PrivacyAccess.allowsReadingOtherApps(identifier: copy, grantPressed: false, canPost: { false }))
            XCTAssertTrue(PrivacyAccess.allowsReadingOtherApps(identifier: copy, grantPressed: false, canPost: { true }))
        }
    }

    func testTheInstalledAppAlwaysReadsOtherApps() {
        XCTAssertTrue(PrivacyAccess.allowsReadingOtherApps(identifier: "com.picturesuo.WorkFlow", grantPressed: false, canPost: { false }))
    }

    func testTheInstalledAppAlwaysTriesItsEventTap() {
        for options in [CGEventTapOptions.listenOnly, .defaultTap] {
            XCTAssertTrue(PrivacyAccess.allowsEventTap(options, identifier: "com.picturesuo.WorkFlow", grantPressed: false,
                                                       canListen: { false }, canPost: { false }),
                          "The refused tap is what puts WorkFlow in Input Monitoring")
        }
    }

    /// The read-only calls keep their first answer until the copy quits, so
    /// after Enable it has to ask the way that sees the switch change.
    func testACopyAsksLikeTheInstalledAppOnceAPersonPressesGrant() {
        for copy in copies {
            XCTAssertEqual(calls(identifier: copy, grantPressed: true), ["adds a row"], copy ?? "no identifier")
            XCTAssertTrue(PrivacyAccess.allowsReadingOtherApps(identifier: copy, grantPressed: true, canPost: { false }))
            for options in [CGEventTapOptions.listenOnly, .defaultTap] {
                XCTAssertTrue(PrivacyAccess.allowsEventTap(options, identifier: copy, grantPressed: true,
                                                           canListen: { false }, canPost: { false }))
            }
        }
    }
}
