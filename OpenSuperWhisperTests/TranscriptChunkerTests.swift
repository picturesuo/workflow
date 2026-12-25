import XCTest
@testable import OpenSuperWhisper

/// Goal: a long dictation is cut into short parts where cleanup loses
/// nothing by reading them apart.
final class TranscriptChunkerTests: XCTestCase {
    /// The parts, after checking that they give back the text and fit the limit.
    private func parts(_ text: String, limit: Int, line: UInt = #line) -> [String] {
        let chunks = TranscriptChunker.chunks(text, characterLimit: limit)
        XCTAssertEqual(chunks.map { $0.text + $0.separatorAfter }.joined(), text, line: line)
        XCTAssertTrue(chunks.allSatisfy { !$0.text.isEmpty && $0.text.count <= limit }, line: line)
        return chunks.map(\.text)
    }

    private func sentences(_ count: Int) -> String {
        (0..<count).map { "The team looked at item \($0) and wrote down the plan." }.joined(separator: " ")
    }

    func testTextWithinTheLimitStaysOnePart() {
        let text = sentences(10)
        XCTAssertEqual(parts(text, limit: text.count), [text])
        XCTAssertEqual(parts(text, limit: text.count - 1).count, 2)
    }

    func testPartsEndAtSentenceEndsAndAreAboutEqual() throws {
        for count in [25, 40, 90] {
            let parts = parts(sentences(count), limit: 600)
            XCTAssertTrue(parts.allSatisfy { $0.hasPrefix("The team") && $0.hasSuffix("plan.") }, "\(count) sentences")
            let lengths = parts.map(\.count)
            XCTAssertGreaterThan(try XCTUnwrap(lengths.min()) * 3, try XCTUnwrap(lengths.max()) * 2, "\(lengths)")
        }
    }

    /// The even cut falls between these two sentences, and cleanup needs
    /// both to write one: it drops what was corrected or said twice, and
    /// joins a sentence that a pause cut in two.
    func testSentencesThatBelongTogetherStayInOnePart() {
        let filler = sentences(8)
        for (first, second) in [
            ("Let's meet on Friday.", "No, Monday works better."),
            ("Let's meet on Friday.", "Um, sorry, Monday."),
            ("Let's meet on Friday. No, wait.", "Monday works better."),
            ("The draft costs forty dollars.", "I mean fifty dollars."),
            ("I can't.", "I can't make it this week."),
            ("What's the?", "Uh, what's the status of the launch?"),
            ("Then we walked to the.", "Store on the corner."),
            ("We stayed in because.", "It rained all day."),
            ("We can ship it today.", "But only after the review."),
            ("We can ship it today.", "once the review is done."),
        ] {
            let text = "\(filler) \(first) \(second) \(filler)"
            let parts = parts(text, limit: text.count * 2 / 3)
            XCTAssertEqual(parts.count, 2)
            XCTAssertTrue(parts.contains { $0.contains("\(first) \(second)") }, "Cut between “\(first)” and “\(second)”")
            XCTAssertTrue(".?".contains(parts[0].last!), "Still cut at a sentence end")
        }
    }

    /// With no complete sentence end in reach, a cut between two sentences
    /// still beats one inside a sentence.
    func testAnySentenceEndBeatsTheMiddleOfASentence() {
        let text = (0..<30).map { "And then the team looked at item \($0)." }.joined(separator: " ")
        XCTAssertTrue(parts(text, limit: 300).allSatisfy { $0.hasPrefix("And then") && $0.hasSuffix(".") })
    }

    func testTextWithoutSentenceEndsIsCutBetweenWords() {
        let words = (0..<900).map { "word\($0)" }
        let parts = parts(words.joined(separator: " "), limit: 600)
        XCTAssertGreaterThan(parts.count, 10)
        XCTAssertEqual(parts.flatMap { $0.split(separator: " ").map(String.init) }, words)
    }

    func testParagraphBreaksSurviveTheCut() {
        let paragraph = sentences(5)
        let chunks = TranscriptChunker.chunks([paragraph, paragraph, paragraph].joined(separator: "\n\n"), characterLimit: paragraph.count + 20)
        XCTAssertEqual(chunks.map(\.text), [paragraph, paragraph, paragraph])
        XCTAssertEqual(chunks.map(\.separatorAfter), ["\n\n", "\n\n", ""])
    }

    func testChineseIsCutAtItsSentenceEndsOrAnywhereWithoutThem() {
        let sentence = "我们明天上午开会讨论发布计划。"
        let punctuated = parts(String(repeating: sentence, count: 60), limit: 300)
        XCTAssertGreaterThan(punctuated.count, 2)
        XCTAssertTrue(punctuated.allSatisfy { $0.hasPrefix("我们") && $0.hasSuffix("。") })
        XCTAssertGreaterThan(parts(String(repeating: "我们明天上午开会", count: 200), limit: 300).count, 5)
    }
}
