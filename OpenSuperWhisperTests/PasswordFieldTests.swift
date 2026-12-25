import XCTest
@testable import OpenSuperWhisper

/// Intent (goal): only a focused field whose subrole is AXSecureTextField
/// counts as a password field; the Mac-wide secure typing flag alone never
/// does, no answer means dictate as today, and with the flag off no app is
/// asked.
final class PasswordFieldTests: XCTestCase {
    func testOnlyANamedPasswordFieldUnderSecureTypingCounts() {
        // What real apps answered on macOS, and no answer.
        let answers: [String?] = [nil, "", "AXSecureTextField", "AXSearchField", "AXUnknown", "AXStandardWindow", "AXDialog"]
        var refused: [String] = []
        for secureTyping in [true, false] {
            for pid in [nil, pid_t(4242)] {
                for answer in answers {
                    var asked: [pid_t] = []
                    let counts = PasswordField.hasFocus(in: pid, secureTyping: { secureTyping }, focusedSubrole: { asked.append($0); return answer })
                    if counts { refused.append("secure typing \(secureTyping), app \(pid ?? 0), \(answer ?? "no answer")") }
                    if !secureTyping { XCTAssertEqual(asked, [], "No app is asked while secure typing is off") }
                }
            }
        }
        XCTAssertEqual(refused, ["secure typing true, app 4242, AXSecureTextField"])
    }
}
