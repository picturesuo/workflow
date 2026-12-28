import XCTest
@testable import OpenSuperWhisper

/// Words the app shows outside the Settings page: vocabulary rows' VoiceOver
/// names, History's wording, and that nothing says "fallback".
@MainActor
final class SettingsLayoutTests: XCTestCase {
    func testVocabularyRowsKeepAVoiceOverNameWhenEmpty() {
        XCTAssertEqual(WordsPage.accessibilityName(index: 0, entry: VocabularyEntry(spoken: "", replacement: "")),
                       "replacement 1")
        XCTAssertEqual(WordsPage.accessibilityName(index: 2, entry: VocabularyEntry(spoken: "note book", replacement: "notebook")),
                       "replacement from note book to notebook")
    }

    // MARK: History wording

    func testHistoryNamesTheOriginalTranscriptInsteadOfAFallback() {
        func card(_ source: TranscriptCleanupOutcome.Source, hasAudio: Bool = true) -> HistoryRow {
            HistoryRow(
                recording: Recording(id: UUID(), timestamp: Date(), fileName: "fixture.wav", transcription: "Fixture words.",
                                     duration: 3, status: .completed, progress: 1, cleanupSource: source),
                searchQuery: "", isPlaying: false, hasAudio: hasAudio,
                onPlay: {}, onCopy: {}, onDelete: {}, onRegenerate: {}
            )
        }
        XCTAssertEqual(card(.rawFallback).cleanupBadgeLabel, "Original transcript")
        XCTAssertTrue(card(.rawFallback).cleanupBadgeHelp.contains("didn’t finish"))
        XCTAssertTrue(card(.rawFallback).cleanupBadgeHelp.contains("Regenerate"))
        XCTAssertFalse(card(.rawFallback, hasAudio: false).cleanupBadgeHelp.contains("Regenerate"), "No Regenerate without audio")
        XCTAssertEqual(card(.budgetLimited).cleanupBadgeLabel, "Cost stop reached")
        XCTAssertEqual(card(.disabled).cleanupBadgeLabel, "Cleanup off")
        XCTAssertEqual(card(.shortSkipped).cleanupBadgeLabel, "Short · AI skipped")
        XCTAssertTrue(card(.shortSkipped).cleanupBadgeHelp.contains("8 words or fewer"))
        XCTAssertFalse(card(.shortSkipped).cleanupBadgeHelp.contains("um and uh"), "Removed only in English")
        XCTAssertTrue(card(.shortSkipped).cleanupBadgeHelp.contains("Regenerate cleans it up while AI cleanup is on."))
        XCTAssertFalse(card(.shortSkipped, hasAudio: false).cleanupBadgeHelp.contains("Regenerate"), "No Regenerate without audio")
        XCTAssertEqual(card(.bedrock).cleanupBadgeLabel, "Bedrock")
        for source in [TranscriptCleanupOutcome.Source.rawFallback, .budgetLimited, .shortSkipped, .disabled] {
            XCTAssertFalse(card(source).cleanupBadgeHelp.localizedCaseInsensitiveContains("fallback"))
            XCTAssertFalse(card(source).cleanupBadgeHelp.contains("cleaned by"), "Never claims AI cleaned the original")
        }
    }

    func testAppTextNeverSaysFallback() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("OpenSuperWhisper")
        let literal = try NSRegularExpression(pattern: #""[^"\n]*fallback[^"\n]*""#, options: [.caseInsensitive])
        var hits: [String] = []
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        let interpolation = try NSRegularExpression(pattern: #"\\\([^()]*\)"#)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let text = interpolation.stringByReplacingMatches(in: source, range: NSRange(source.startIndex..., in: source), withTemplate: "")
            for match in literal.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                hits.append("\(file.lastPathComponent): \(Range(match.range, in: text).map { String(text[$0]) } ?? "")")
            }
        }
        XCTAssertEqual(hits, [], "Say what happened, e.g. “original transcript”")
    }
}
