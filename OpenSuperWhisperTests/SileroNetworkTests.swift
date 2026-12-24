import XCTest
@testable import OpenSuperWhisper

/// Intent: dropping whisper.cpp leaves the voice detector's answers as they
/// were, since the stop tail and every speaking measurement rest on them.
///
/// `Fixtures/SileroNetwork/jfk-whisper-cpp.txt` is what whisper.cpp f049fff,
/// the last version WorkFlow shipped, gives for the repository's `jfk.wav`
/// with the bundled model on one CPU thread, adding in single precision as
/// the GitHub-built app did: a `p` line with the speech
/// probability of each 32 ms window, then an `s` line with the start and end
/// of each stretch of speech in hundredths of a second.
final class SileroNetworkTests: XCTestCase {
    private static let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

    private func recorded() throws -> (probabilities: [Float], ranges: [[Int]]) {
        let url = Self.tests.appendingPathComponent("Fixtures/SileroNetwork/jfk-whisper-cpp.txt")
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { $0.split(separator: " ") }
        return (
            lines.filter { $0[0] == "p" }.compactMap { Float($0[1]) },
            lines.filter { $0[0] == "s" }.map { $0.dropFirst().compactMap { Int($0) } }
        )
    }

    func testRealSpeechGetsWhisperCppsAnswers() async throws {
        let recorded = try recorded()
        XCTAssertEqual(recorded.probabilities.count, 344, "11 s in windows of 32 ms")
        let converted = try await SpeechAudioReader.samples(of: Self.tests.deletingLastPathComponent().appendingPathComponent("jfk.wav"))
        let samples = try XCTUnwrap(converted)
        let network = try XCTUnwrap(SileroNetwork(path: try XCTUnwrap(SileroSpeechDetector.bundledModelPath)))

        let probabilities = network.probabilities(samples)

        XCTAssertEqual(probabilities.count, recorded.probabilities.count)
        for (index, (heard, expected)) in zip(probabilities, recorded.probabilities).enumerated() {
            XCTAssertEqual(heard, expected, accuracy: 0.01, "Window \(index)")
        }
        let hundredths = SileroNetwork.speechRanges(probabilities).map { range in
            [range.lowerBound, range.upperBound].map { Int((Double($0) / 160).rounded()) }
        }
        XCTAssertEqual(hundredths, recorded.ranges)
    }

    /// A file cut short must say it did not load rather than hear silence.
    func testADamagedModelFileIsRefused() throws {
        let path = try XCTUnwrap(SileroSpeechDetector.bundledModelPath)
        let whole = try Data(contentsOf: URL(fileURLWithPath: path))
        let cut = FileManager.default.temporaryDirectory.appendingPathComponent("silero-cut-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: cut) }
        try whole.prefix(whole.count / 2).write(to: cut)
        XCTAssertNil(SileroNetwork(path: cut.path))
    }
}
