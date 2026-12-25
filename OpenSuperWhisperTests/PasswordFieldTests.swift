import XCTest
@testable import OpenSuperWhisper

/// Intent (goal): only a focused field whose subrole is AXSecureTextField
/// counts as a password field; the Mac-wide secure typing flag alone never
/// does, no answer means dictate as today, and with the flag off no app is
/// asked.
final class PasswordFieldTests: XCTestCase {
    func testOnlyANamedPasswordFieldUnderSecureTypingCounts() {
        // Subroles real fields and windows have, none, and no answer.
        let subroles: [String?] = [nil, "", "AXSecureTextField", "AXSearchField", "AXUnknown", "AXStandardWindow", "AXDialog"]
        let answers = subroles.map { ($0 ?? "no subrole", PasswordField.Focus.element(subrole: $0)) } + [("no answer", .noAnswer)]
        var refused: [String] = []
        for secureTyping in [true, false] {
            for pid in [nil, pid_t(4242)] {
                for (name, answer) in answers {
                    var asked: [pid_t] = []
                    if PasswordField.hasFocus(in: pid, secureTyping: { secureTyping }, focus: { asked.append($0); return answer }) {
                        refused.append("secure typing \(secureTyping), app \(pid ?? 0), \(name)")
                    }
                    if !secureTyping { XCTAssertEqual(asked, [], "No app is asked while secure typing is off") }
                }
            }
        }
        XCTAssertEqual(refused, ["secure typing true, app 4242, AXSecureTextField"])
    }

    /// The bug a real run showed: on the first press after Chrome opens, its
    /// first answer names no element, and the field is named 0.1 s later.
    func testAFieldNamedAMomentLaterCounts() {
        var answers: [PasswordField.Focus] = [.nothing, .nothing, .element(subrole: "AXSecureTextField")]
        XCTAssertTrue(PasswordField.hasFocus(in: 4242, secureTyping: { true }, focus: { _ in answers.removeFirst() }))
    }

    /// Intent (goal): the 0.25 s limit.
    func testAnAppWithNothingFocusedDelaysThePressByTheLimitAtMost() {
        let start = ContinuousClock.now
        XCTAssertFalse(PasswordField.hasFocus(in: 4242, secureTyping: { true }, focus: { _ in .nothing }))
        XCTAssertLessThan(start.duration(to: .now), .seconds(1), "A wait without the limit never ends")
    }
}
