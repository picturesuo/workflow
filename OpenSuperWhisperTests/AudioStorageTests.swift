import AppKit
import AVFoundation
import CryptoKit
import FluidAudio
import GRDB
import os
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

// Intent, from the owner's storage plan: WorkFlow keeps recordings as AAC by
// itself, older ones included, without ever changing a transcript; each copy
// is verified before its original is removed, an interrupted pass resumes,
// and on a History shaped like a real one every recording still plays and
// its row is unchanged. Unused speech models are removed with their size.

/// The checkout's public fixtures. A test bundle run away from the machine
/// that built it is given its checkout in `TEST_RUNNER_WF_REPO_ROOT`.
let repositoryRoot = ProcessInfo.processInfo.environment["WF_REPO_ROOT"].map { URL(fileURLWithPath: $0) }
    ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

/// The Parakeet model real-model tests load: a complete private copy named in
/// `TEST_RUNNER_WF_PARAKEET_DIR`, so FluidAudio's shared cache is neither read
/// nor written, or, only on a disposable machine that sets
/// `TEST_RUNNER_WF_PARAKEET_DOWNLOAD=1`, that machine's own download. Without
/// either the tests skip. With `TEST_RUNNER_WF_REQUIRE_PARAKEET=1` a missing
/// or incomplete model fails instead, so a run meant to prove a real-model
/// result cannot pass empty.
enum ParakeetFixture {
    private static var environment: [String: String] { ProcessInfo.processInfo.environment }

    static var directory: URL? {
        environment["WF_PARAKEET_DIR"].map { URL(fileURLWithPath: $0) }
    }

    static func requireV3() throws {
        if let directory {
            guard AsrModels.modelsExist(at: directory, version: .v3) else {
                throw CocoaError(.fileNoSuchFile, userInfo: [
                    NSLocalizedDescriptionKey: "WF_PARAKEET_DIR is not a complete Parakeet v3 copy"
                ])
            }
            return
        }
        if environment["WF_PARAKEET_DOWNLOAD"] == "1" { return }
        let reason = "Needs a private Parakeet v3 copy (WF_PARAKEET_DIR) or a disposable machine (WF_PARAKEET_DOWNLOAD=1)"
        if environment["WF_REQUIRE_PARAKEET"] == "1" {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: reason])
        }
        throw XCTSkip(reason)
    }

    /// For tests that load FluidAudio's shared cache through the app's engine.
    /// A download under way or cut short already has the model's folder, and
    /// the engine would fetch the rest, so the files themselves decide.
    static func skipUnlessV3IsCached() throws {
        try XCTSkipUnless(
            AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: .v3), version: .v3),
            "The complete cached Parakeet v3 model is required"
        )
    }

    /// Parakeet v3 from files already on this Mac, read in place.
    static func engineAlreadyOnThisMac() async throws -> FluidAudioEngine {
        let directory = directory ?? AsrModels.defaultCacheDirectory(for: .v3)
        try XCTSkipUnless(
            AsrModels.modelsExist(at: directory, version: .v3),
            "Parakeet v3 must already be on this Mac; this test never downloads it"
        )
        let engine = FluidAudioEngine(modelVersion: "v3", booster: nil)
        try await engine.load(try AsrModels.loadLocal(from: directory, version: .v3))
        return engine
    }
}

/// The repository's public 11 s, 16 kHz mono speech sample: 176,000 frames.
private let jfk = repositoryRoot.appendingPathComponent("jfk.wav")

/// Says what `jfk.wav` says, but only for a file whose decoded audio is that
/// whole recording, so a queue that reads the wrong or a damaged file fails.
private final class JFKListener: TranscriptionEngine {
    private let reference: URL
    let isModelLoaded = true
    let engineName = "JFKListener"

    init(reference: URL) { self.reference = reference }

    func initialize() async throws {}
    func cancelTranscription() {}
    func getSupportedLanguages() -> [String] { ["en"] }

    func transcribeAudio(url: URL, settings: OpenSuperWhisper.Settings) async throws -> String {
        guard let expected = try await SpeechAudioReader.samples(of: reference),
              let heard = try await SpeechAudioReader.samples(of: url) else { return "" }
        guard abs(heard.count - expected.count) < 160 else { return "\(heard.count) samples, not \(expected.count)" }
        var dot: Float = 0, a: Float = 0, b: Float = 0
        for (x, y) in zip(heard, expected) { dot += x * y; a += x * x; b += y * y }
        // AAC changes the samples slightly; another recording correlates near 0.
        guard dot > 0.95 * (a * b).squareRoot() else { return "Other audio" }
        return "And so my fellow Americans, ask not what your country can do for you, ask what you can do for your country."
    }
}

final class RecordingAudioCompressorTests: XCTestCase {
    /// A 16-bit mono 16 kHz WAV with only the 44-byte canonical header, as
    /// many apps and recorders write it. AVAudioFile instead reserves about
    /// 4 kB of header, so its short files are larger than their AAC copies.
    static func canonicalWAV(frames: Int, to url: URL) throws -> URL {
        func le<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        let dataBytes = UInt32(frames * 2)
        var wav = Data("RIFF".utf8) + le(36 + dataBytes) + Data("WAVEfmt ".utf8)
        wav += le(UInt32(16)) + le(UInt16(1)) + le(UInt16(1)) + le(UInt32(16_000)) + le(UInt32(32_000)) + le(UInt16(2)) + le(UInt16(16))
        wav += Data("data".utf8) + le(dataBytes)
        for _ in 0..<frames { wav += le(Int16(3_277)) }
        try wav.write(to: url)
        return url
    }

    /// The voice of jfk.wav as a 16-bit WAV at `rate`, which macOS's own
    /// converter writes, as an import from a phone call (8 kHz) or a field
    /// recorder (96 kHz) is kept.
    static func speech(at rate: Int, channels: Int, to url: URL) throws -> URL {
        let converter = Process()
        converter.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        converter.arguments = ["-f", "WAVE", "-d", "LEI16@\(rate)", "-c", "\(channels)", jfk.path, url.path]
        try converter.run()
        converter.waitUntilExit()
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.fileFormat.sampleRate, Double(rate))
        XCTAssertEqual(file.fileFormat.channelCount, AVAudioChannelCount(channels))
        XCTAssertEqual(Double(file.length) / Double(rate), 11, accuracy: 0.01)
        return url
    }

    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowCompressor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testSpeechBecomesAACAboutAFifthOfTheSizeWithEverySampleFrame() throws {
        let source = folder.appendingPathComponent("take.wav")
        try FileManager.default.copyItem(at: jfk, to: source)
        let destination = folder.appendingPathComponent("take.m4a")

        let outcome = try RecordingAudioCompressor.compress(source, to: destination)

        guard case .compressed(let before, let after) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(before, 352_078)
        // 11 s at 48 kbps is 66,000 bytes of audio, plus the container.
        XCTAssertLessThan(after, 72_000)
        let written = try AVAudioFile(forReading: destination)
        XCTAssertEqual(written.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatMPEG4AAC)
        XCTAssertEqual(written.length, 176_000)
        XCTAssertEqual(written.fileFormat.sampleRate, 16_000)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "The caller removes the WAV, not the compressor")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["take.m4a", "take.wav"])
    }

    /// Every sample rate WorkFlow compresses, mono and stereo: the copy keeps
    /// the rate, the channels and every sample frame.
    func testSpeechAtACompressedSampleRateKeepsEverySampleFrame() throws {
        for rate in [8_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000] {
            for channels in [1, 2] {
                let name = "\(rate)-\(channels)"
                let source = try Self.speech(at: rate, channels: channels, to: folder.appendingPathComponent("\(name).wav"))
                let destination = folder.appendingPathComponent("\(name).m4a")

                guard case .compressed(let before, let after) = try RecordingAudioCompressor.compress(source, to: destination) else {
                    XCTFail("\(name) was not compressed"); continue
                }

                XCTAssertLessThan(after * 4, before, name)
                let written = try AVAudioFile(forReading: destination)
                XCTAssertEqual(written.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatMPEG4AAC, name)
                XCTAssertEqual(written.fileFormat.sampleRate, Double(rate), name)
                XCTAssertEqual(written.fileFormat.channelCount, AVAudioChannelCount(channels), name)
                XCTAssertEqual(written.length, try AVAudioFile(forReading: source).length, name)
            }
        }
    }

    /// Skipped, which a pass remembers, rather than failed, which every later
    /// pass would try again. macOS's AAC encoder refuses these sample rates
    /// but 11.025 and 12 kHz, where AAC cost Parakeet v3 word errors.
    func testSpeechAtAnyOtherSampleRateStaysWAV() throws {
        for rate in [6_000, 11_025, 12_000, 37_800, 64_000, 88_200, 96_000, 192_000] {
            for channels in [1, 2] {
                let name = "\(rate)-\(channels).wav"
                let source = try Self.speech(at: rate, channels: channels, to: folder.appendingPathComponent(name))
                let bytes = try Data(contentsOf: source)

                XCTAssertEqual(try RecordingAudioCompressor.compress(source, to: folder.appendingPathComponent("copy.m4a")), .skipped, name)

                XCTAssertEqual(try Data(contentsOf: source), bytes, name)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [name])
                try FileManager.default.removeItem(at: source)
            }
        }
    }

    func testAudioThatIsAlreadyCompressedIsLeftAlone() throws {
        let source = repositoryRoot.appendingPathComponent("OpenSuperWhisperTests/test_audio.m4a")
        let destination = folder.appendingPathComponent("again.m4a")
        XCTAssertEqual(try RecordingAudioCompressor.compress(source, to: destination), .skipped)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testUnreadableAudioLeavesTheOriginalAndNoPartialFile() throws {
        let source = folder.appendingPathComponent("broken.wav")
        let bytes = Data("RIFF\u{0}\u{0}\u{0}\u{0}WAVEnot audio at all".utf8)
        try bytes.write(to: source)
        let destination = folder.appendingPathComponent("broken.m4a")

        XCTAssertEqual(try RecordingAudioCompressor.compress(source, to: destination), .skipped)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["broken.wav"])
    }

    func testRecordingsWithMoreThanTwoChannelsStayUncompressed() throws {
        let source = folder.appendingPathComponent("four.wav")
        // AVAudioFormat has no default layout above two channels, so the
        // file names one, as a multichannel interface's recording does.
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 4))
        do {
            let file = try AVAudioFile(forWriting: source, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 4,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                AVChannelLayoutKey: Data(bytes: layout.layout, count: MemoryLayout<AudioChannelLayout>.size),
            ], commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000))
            buffer.frameLength = 16_000
            try file.write(from: buffer)
        }
        XCTAssertEqual(try AVAudioFile(forReading: source).fileFormat.channelCount, 4)
        XCTAssertEqual(try RecordingAudioCompressor.compress(source, to: folder.appendingPathComponent("four.m4a")), .skipped)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["four.wav"])
    }

    func testAFileTooShortForAACToBeSmallerStaysWAV() throws {
        // A twentieth of a second: 1,644 bytes of WAV.
        let source = try Self.canonicalWAV(frames: 800, to: folder.appendingPathComponent("blip.wav"))
        XCTAssertEqual(RecordingAudioCompressor.fileSize(source), 1_644)
        let destination = folder.appendingPathComponent("blip.m4a")

        XCTAssertEqual(try RecordingAudioCompressor.compress(source, to: destination), .skipped)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["blip.wav"])
    }

    /// The encoder here stops a second early, as one cut off would.
    func testACopyMissingSampleFramesIsRefusedAndLeavesOnlyTheWAV() throws {
        let source = folder.appendingPathComponent("take.wav")
        try FileManager.default.copyItem(at: jfk, to: source)
        let voice = try SpeechAudioReaderTests.voiceSamples()
        let tenSeconds = try SpeechAudioReaderTests.write([Array(voice.prefix(160_000))], to: folder.appendingPathComponent("ten.wav"))

        XCTAssertThrowsError(try RecordingAudioCompressor.compress(source, to: folder.appendingPathComponent("take.m4a")) { _, copy in
            try RecordingAudioCompressor.encode(try AVAudioFile(forReading: tenSeconds), to: copy)
        }) { error in
            XCTAssertTrue(error is RecordingAudioCompressor.VerificationFailed, "\(error)")
        }

        XCTAssertEqual(try Data(contentsOf: source), try Data(contentsOf: jfk))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["take.wav", "ten.wav"])
    }

    func testAStereoRecordingKeepsBothChannelsAndWhereTheVoiceIs() throws {
        let voice = try SpeechAudioReaderTests.voiceSamples()
        let source = try SpeechAudioReaderTests.write(
            [[Float](repeating: 0, count: voice.count), voice], to: folder.appendingPathComponent("stereo.wav")
        )
        let destination = folder.appendingPathComponent("stereo.m4a")

        guard case .compressed(let before, let after) = try RecordingAudioCompressor.compress(source, to: destination) else {
            return XCTFail("not compressed")
        }

        XCTAssertLessThan(after * 5, before)
        let written = try AVAudioFile(forReading: destination)
        XCTAssertEqual(written.fileFormat.channelCount, 2)
        XCTAssertEqual(written.length, AVAudioFramePosition(voice.count))
        let measurement = try SpeechAudioReader.measure(destination)
        XCTAssertLessThan(measurement.channelEnergy[0] * 1_000, measurement.channelEnergy[1], "The voice stays on the second input")
    }

    /// Meetings over 20 minutes take FluidAudio's long-form path, which reads
    /// the file's length and channels from disk.
    func testAMeetingOverTwentyMinutesKeepsItsLengthAndChannels() throws {
        let voice = try SpeechAudioReaderTests.voiceSamples()
        let frames = Int(FluidAudioEngine.segmentedLimitSeconds * 16_000) + 30 * 16_000
        var second = [Float](repeating: 0, count: frames)
        second.replaceSubrange(0..<voice.count, with: voice)
        second.replaceSubrange((frames - voice.count)..<frames, with: voice)
        let source = try SpeechAudioReaderTests.write(
            [[Float](repeating: 0, count: frames), second], to: folder.appendingPathComponent("meeting.wav")
        )
        let destination = folder.appendingPathComponent("meeting.m4a")

        guard case .compressed = try RecordingAudioCompressor.compress(source, to: destination) else {
            return XCTFail("not compressed")
        }

        let written = try AVAudioFile(forReading: destination)
        XCTAssertEqual(written.length, AVAudioFramePosition(frames))
        XCTAssertGreaterThan(Double(written.length) / written.fileFormat.sampleRate, FluidAudioEngine.segmentedLimitSeconds)
        XCTAssertEqual(written.fileFormat.channelCount, 2)
        XCTAssertNotNil(try SpeechAudioReader.channelPlan(for: destination), "Its channels are mixed before the long-form path")
    }
}

/// The long-form path with the real model, on an AAC meeting over 20
/// minutes. Runs only where `ParakeetFixture.requireV3` allows.
final class CompressedMeetingRecognitionTests: XCTestCase {
    func testParakeetHearsTheStartAndEndOfALongAACMeeting() async throws {
        try ParakeetFixture.requireV3()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowLongAAC-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let voice = try SpeechAudioReaderTests.voiceSamples()
        let frames = Int(FluidAudioEngine.segmentedLimitSeconds * 16_000) + 30 * 16_000
        var second = [Float](repeating: 0, count: frames)
        second.replaceSubrange(0..<voice.count, with: voice)
        second.replaceSubrange((frames - voice.count)..<frames, with: voice)
        let source = try SpeechAudioReaderTests.write(
            [[Float](repeating: 0, count: frames), second], to: folder.appendingPathComponent("meeting.wav")
        )
        let meeting = folder.appendingPathComponent("meeting.m4a")
        _ = try RecordingAudioCompressor.compress(source, to: meeting)

        let prefs = AppPreferences.shared
        let saved = prefs.whisperLanguage
        defer { prefs.whisperLanguage = saved }
        prefs.whisperLanguage = "en"
        let engine = FluidAudioEngine(modelVersion: "v3", modelDirectory: ParakeetFixture.directory)
        try await engine.initialize()

        let text = try await engine.transcribeAudio(url: meeting, settings: Settings()).lowercased()

        // Each copy's last words, once per copy, so a long-form path that
        // dropped the meeting's final window fails. "do for you" alone would
        // also match inside "do for your country".
        XCTAssertEqual(text.components(separatedBy: "do for your country").count - 1, 2, text)
    }
}

/// Holds a compression after its copy is written and checked, before the row
/// is repointed, so a test can act inside that window.
private final class SwapGate: @unchecked Sendable {
    struct NotReached: Error {}

    private let lock = NSLock()
    private var armed = false
    private var held = false
    private var release: CheckedContinuation<Void, Never>?
    private var opened = false

    /// Makes the next compression, and only that one, wait in the window.
    func arm() {
        lock.withLock { armed = true }
    }

    func holdIfArmed() async {
        await withCheckedContinuation { continuation in
            let passThrough: Bool = lock.withLock {
                guard armed, !opened else { return true }
                armed = false
                held = true
                release = continuation
                return false
            }
            if passThrough { continuation.resume() }
        }
    }

    /// Returns once a compression waits in the window, or throws after
    /// `seconds` when none got there, as when its encoding failed first.
    func waitUntilHeld(seconds: Double = 30) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !lock.withLock({ held }) {
            guard ContinuousClock.now < deadline else { throw NotReached() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Lets the held compression go on; any later one passes straight through.
    func open() {
        let released: CheckedContinuation<Void, Never>? = lock.withLock {
            opened = true
            defer { release = nil }
            return release
        }
        released?.resume()
    }
}

/// A History as it stands on disk, for comparing before and after its audio
/// is compressed: every stored column of every row, read as SQLite holds it
/// rather than through `Recording`, and what the audio each row plays holds.
struct HistoryAudit: Equatable {
    struct Audio: Equatable {
        var fileName: String
        var bytes: Int64
        /// SHA-256 of the file's bytes.
        var digest: String
        /// Sample frames the file says it holds, and how many decoded from
        /// start to end; nil when it is not audio.
        var length: Int64?
        var decoded: Int64?
        var sampleRate: Double?
        /// The codec the file says its audio is in, as Core Audio numbers it.
        var formatID: UInt32?
        /// The length the system audio player, which History's play button
        /// uses, gives the file; nil when the player does not open it.
        var playerSeconds: Double?

        init(reading url: URL) throws {
            fileName = url.lastPathComponent
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            bytes = Int64(data.count)
            digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard let file = try? AVAudioFile(forReading: url),
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536) else { return }
            var frames: Int64 = 0
            while frames < file.length, (try? file.read(into: buffer)) != nil, buffer.frameLength > 0 {
                frames += Int64(buffer.frameLength)
            }
            length = file.length
            decoded = frames
            sampleRate = file.fileFormat.sampleRate
            formatID = file.fileFormat.streamDescription.pointee.mFormatID
            playerSeconds = (try? AVAudioPlayer(contentsOf: url))?.duration
        }
    }

    /// Rows of `recordings` by id and of `dictation_sources` by recording
    /// id: each column's name and SQLite's value for it, written as text.
    var recordings: [String: [String: String]] = [:]
    var sources: [String: [String: String]] = [:]
    /// The audio History plays for each row, by row id; a row with no audio
    /// on disk has none.
    var audio: [String: Audio] = [:]

    private static func columns(_ row: Row) -> [String: String] {
        Dictionary(uniqueKeysWithValues: row.columnNames.map { name -> (String, String) in
            let value: DatabaseValue = row[name]
            switch value.storage {
            case .null: return (name, "NULL")
            case .int64(let number): return (name, "\(number)")
            case .double(let number): return (name, "\(number)")
            case .string(let text): return (name, "'\(text)'")
            case .blob(let data): return (name, "x" + data.map { String(format: "%02x", $0) }.joined())
            }
        })
    }

    /// Each row's audio is the file `store` hands the player for it.
    @MainActor
    static func read(_ database: DatabaseQueue, store: RecordingStore) throws -> HistoryAudit {
        var audit = HistoryAudit()
        var ids: [UUID] = []
        try database.read { db in
            for row in try Row.fetchAll(db, sql: "SELECT * FROM recordings") {
                let id: UUID = row["id"]
                ids.append(id)
                audit.recordings[id.uuidString] = columns(row)
            }
            for row in try Row.fetchAll(db, sql: "SELECT * FROM dictation_sources") {
                let id: UUID = row["recordingID"]
                audit.sources[id.uuidString] = columns(row)
            }
        }
        for id in ids {
            guard let url = store.committedPlayableAudioURL(for: id) else { continue }
            audit.audio[id.uuidString] = try Audio(reading: url)
        }
        return audit
    }

    /// What is wrong with `self`, read after a pass, if only the audio of
    /// the `rewritten` rows may have changed since `before`: each of those
    /// rows names its AAC file and nothing else differs, the file holds AAC,
    /// opens in the player and decodes to its end at the length and playing
    /// time the WAV had, every other row and file is as it was, and `files`,
    /// the audio folder's names for these rows, holds nothing but the files
    /// the rows play.
    func problems(since before: HistoryAudit, rewritten: Set<String>, directory: URL, files: [String]) -> [String] {
        var problems: [String] = []
        if Set(recordings.keys) != Set(before.recordings.keys) {
            problems.append("rows added or removed: \(Set(recordings.keys).symmetricDifference(before.recordings.keys).sorted().prefix(5))")
        }
        for (id, source) in before.sources where sources[id] != source {
            problems.append("\(id): its dictation evidence changed")
        }
        if sources.count != before.sources.count { problems.append("dictation evidence rows added or removed") }
        for (id, row) in before.recordings {
            var expected = row
            if rewritten.contains(id) {
                expected["fileName"] = "'\(id).m4a'"
                if row["sourceFileURL"] == "'\(directory.appendingPathComponent("\(id).wav").path)'" {
                    expected["sourceFileURL"] = "'\(directory.appendingPathComponent("\(id).m4a").path)'"
                }
            }
            let now = recordings[id] ?? [:]
            for column in Set(expected.keys).union(now.keys).sorted() where expected[column] != now[column] {
                problems.append("\(id) \(column): \(now[column] ?? "absent"), expected \(expected[column] ?? "absent")")
            }
            let was = before.audio[id]
            let playing = audio[id]
            guard rewritten.contains(id) else {
                if playing != was { problems.append("\(id): audio that was to stay changed") }
                continue
            }
            guard let was, let playing, let length = was.length, let rate = was.sampleRate else {
                problems.append("\(id): no audio to play")
                continue
            }
            if playing.fileName != "\(id).m4a" { problems.append("\(id): plays \(playing.fileName)") }
            if playing.formatID != kAudioFormatMPEG4AAC {
                problems.append("\(id): its audio is in Core Audio format \(playing.formatID ?? 0), not AAC")
            }
            if playing.length != length || playing.decoded != length {
                problems.append("\(id): AAC holds \(playing.length ?? -1) frames and decodes \(playing.decoded ?? -1), the WAV held \(length)")
            }
            if abs((playing.playerSeconds ?? -1) - Double(length) / rate) > 0.01 {
                problems.append("\(id): the player gives \(playing.playerSeconds ?? -1) s for \(Double(length) / rate) s of audio")
            }
        }
        let stray = Set(files).subtracting(audio.values.map(\.fileName))
        if !stray.isEmpty { problems.append("left behind: \(stray.sorted().prefix(5))") }
        return problems
    }

    /// The rows whose audio does not play whole, leaving out the `broken`
    /// ones a fixture made unplayable on purpose: each other row has a file
    /// the player opens, that decodes to its end, and whose playing time is
    /// what its frames and rate give.
    func unplayable(except broken: Set<String>) -> [String] {
        recordings.keys.sorted().filter { !broken.contains($0) }.compactMap { id in
            guard let audio = audio[id] else { return "\(id): no audio on disk" }
            guard let length = audio.length, let rate = audio.sampleRate, let seconds = audio.playerSeconds else {
                return "\(id): \(audio.fileName) does not open"
            }
            guard audio.decoded == length else {
                return "\(id): \(audio.fileName) decodes \(audio.decoded ?? -1) of \(length) frames"
            }
            guard abs(seconds - Double(length) / rate) <= 0.01 else {
                return "\(id): the player gives \(audio.fileName) \(seconds) s for \(Double(length) / rate) s of audio"
            }
            return nil
        }
    }
}

/// A disposable History in the shape of a real one, built from the
/// repository's public speech sample: dictations of several lengths over
/// four months with their cleanup and evidence columns filled in, meetings
/// on two channels, recordings compressed earlier, and the few a pass must
/// leave alone.
enum RealShapedHistory {
    enum Kind {
        /// A finished dictation kept as WAV.
        case dictation
        /// A finished two-channel meeting kept as WAV.
        case meeting
        /// An imported phone call, at 8 kHz.
        case phoneCall
        /// An import at 96 kHz, a sample rate macOS's AAC encoder refuses.
        case fieldRecording
        /// A dictation whose transcription failed; its WAV is settled.
        case failed
        /// Compressed earlier: its row names an AAC file.
        case compressed
        /// A WAV with a 44-byte header, too short for AAC to be smaller.
        case short
        /// A file named .wav that is not audio.
        case unreadable
        /// Still waiting to be transcribed.
        case queued
        /// A row whose audio file is no longer on disk.
        case missing

        /// A pass rewrites this kind's WAV as AAC.
        var isRewritten: Bool { self == .dictation || self == .meeting || self == .phoneCall || self == .failed }
        /// A pass reads this kind's WAV and leaves it as it is.
        var staysWAV: Bool { self == .fieldRecording || self == .short || self == .unreadable }
        /// This kind's row has audio that plays.
        var isPlayable: Bool { self != .unreadable && self != .missing }
    }

    /// Every kind, oldest first, with dictations between them.
    static let small: [Kind] = [
        .dictation, .unreadable, .dictation, .meeting, .failed, .short, .dictation,
        .compressed, .dictation, .missing, .compressed, .dictation, .queued, .phoneCall, .fieldRecording,
    ]

    private static let sentence = "And so my fellow Americans, ask not what your country can do for you, ask what you can do for your country."

    /// Adds one row per entry of `kinds` to `store`, the last dated `now`
    /// and the first 120 days before, with its audio in `directory`, and
    /// returns each row's kind by id. jfk.wav is 11 s; `lengths` says how
    /// many times each recording in turn repeats it.
    @MainActor
    static func build(
        _ kinds: [Kind], lengths: [Int], in store: RecordingStore, directory: URL, scratch: URL, now: Date = Date()
    ) async throws -> [String: Kind] {
        let voice = try SpeechAudioReaderTests.voiceSamples()
        let templates = scratch.appendingPathComponent("history-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: templates, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: templates) }
        var made: [String: URL] = [:]
        func speech(_ count: Int, channels: Int) throws -> URL {
            let name = "speech-\(channels)-\(count).wav"
            if let url = made[name] { return url }
            let samples = (0..<count).flatMap { _ in voice }
            // A meeting's second input carries the voice, the first is quiet.
            let url = try SpeechAudioReaderTests.write(
                channels == 1 ? [samples] : [[Float](repeating: 0, count: samples.count), samples],
                to: templates.appendingPathComponent(name)
            )
            made[name] = url
            return url
        }
        func compressed(_ count: Int) throws -> URL {
            let name = "speech-\(count).m4a"
            if let url = made[name] { return url }
            let url = templates.appendingPathComponent(name)
            _ = try RecordingAudioCompressor.compress(try speech(count, channels: 1), to: url)
            made[name] = url
            return url
        }

        let modes: [CleanupMode] = [.homework, .homework, .everyday, .homework, .writing, .technical]
        var built: [String: Kind] = [:]
        for (index, kind) in kinds.enumerated() {
            let id = UUID()
            // An import's audio is jfk.wav once, whatever its place in the list.
            let isImport = kind == .phoneCall || kind == .fieldRecording
            let count = isImport ? 1 : lengths[index % lengths.count]
            let age = Double(kinds.count - 1 - index) / Double(max(kinds.count - 1, 1)) * 120 * 86_400
            let timestamp = now.addingTimeInterval(-age)
            let text = Array(repeating: sentence, count: count).joined(separator: " ")
            let fileName = kind == .compressed ? "\(id.uuidString).m4a" : AudioRecorder.recordingFileName(id: id)
            let file = directory.appendingPathComponent(fileName)
            var recording = Recording(
                id: id, timestamp: timestamp, fileName: fileName, transcription: text,
                duration: 11 * Double(count), status: .completed, progress: 1,
                sourceFileURL: index % 2 == 0 ? file.path : nil
            )
            var source: DictationSource?
            switch kind {
            case .meeting:
                recording.mode = .meeting
                recording.title = "Weekly review"
                recording.cleanupSource = .disabled
            case .failed, .queued:
                recording.status = kind == .failed ? .failed : .pending
                recording.transcription = ""
                recording.progress = 0
            case .phoneCall, .fieldRecording:
                recording.cleanupSource = .disabled
                source = DictationSource(
                    recordingID: id, recognizerText: text, disposition: .pending, filter: .builtIn(.everyday),
                    captureOrigin: .imported
                )
            default:
                let mode = modes[index % modes.count]
                let kept = index % 7 == 3
                recording.cleanupRequested = true
                recording.cleanupMode = mode
                recording.targetBundleID = "com.google.Chrome"
                recording.cleanupSource = kept ? .rawFallback : .bedrock
                recording.rawTokenEstimate = 95 * count
                recording.finalTokenEstimate = 91 * count
                if !kept {
                    recording.cleanupModelID = "us.amazon.nova-micro-v1:0"
                    recording.cleanupInputTokens = 474 * count
                    recording.cleanupOutputTokens = 54 * count
                    recording.cleanupDisposition = CleanupDisposition(chunks: 1, failedChunks: 0, retries: 0, reason: nil)
                }
                var evidence = DictationSource(
                    recordingID: id, capturedAt: timestamp, recordingStartedAt: timestamp.addingTimeInterval(-recording.duration),
                    recognizerText: text.lowercased(), emittedText: text, insertedText: text,
                    disposition: .pasteSent, filter: .builtIn(mode), cleanupSource: recording.cleanupSource,
                    captureOrigin: .live, processingSeconds: 1.4, speechActivity: .measured
                )
                evidence.activeSpeechSeconds = 9.6 * Double(count)
                evidence.speechDetector = "silero-v5.1.2/whisper.cpp-default"
                source = evidence
            }
            switch kind {
            case .dictation, .failed, .queued:
                try FileManager.default.copyItem(at: try speech(count, channels: 1), to: file)
            case .meeting:
                try FileManager.default.copyItem(at: try speech(count, channels: 2), to: file)
            case .phoneCall:
                _ = try RecordingAudioCompressorTests.speech(at: 8_000, channels: 1, to: file)
            case .fieldRecording:
                _ = try RecordingAudioCompressorTests.speech(at: 96_000, channels: 2, to: file)
            case .compressed:
                try FileManager.default.copyItem(at: try compressed(count), to: file)
                try RecordingAudioCompressor.markCopy(file, of: directory.appendingPathComponent(AudioRecorder.recordingFileName(id: id)))
            case .short:
                _ = try RecordingAudioCompressorTests.canonicalWAV(frames: 800, to: file)
            case .unreadable:
                try Data("RIFF\u{0}\u{0}\u{0}\u{0}WAVEnot audio".utf8).write(to: file)
            case .missing:
                break
            }
            if let source {
                try await store.addRecordingSync(recording, source: source)
            } else {
                try await store.addRecordingSync(recording)
            }
            built[id.uuidString] = kind
        }
        return built
    }
}

/// A private on-disk History whose audio lives in the test host's own
/// recordings folder, the folder `Recording.url` and playback read, so the
/// production paths are exercised. Playback goes through a real
/// `AudioRecorder` on scripted hardware, wired to History as the app wires
/// it. Each test removes only the files of the rows it made.
@MainActor
final class RecordingCompressionStoreTests: XCTestCase {
    private var folder: URL!
    private var store: RecordingStore!
    private var database: DatabaseQueue!
    private let gate = SwapGate()
    private let hardware = ScriptedRecordingHardware()
    private var recorder: AudioRecorder!
    private var ids: [UUID] = []
    private var queues: [TranscriptionQueue] = []
    private var directory: URL { Recording.recordingsDirectory }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowCompressionHistory-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        recorder = AudioRecorder(hardware: hardware, temporaryDirectory: folder.appendingPathComponent("capture"), stopTail: 0.05)
        store = try makeStore()
    }

    override func tearDown() async throws {
        gate.open()
        recorder?.stopPlaying()
        // A queue still recognizing would write into the next test's History
        // after this one's is deleted, and its detector would slow that test.
        for queue in queues {
            let stopped = try await eventually(600) { () async -> Bool in
                if let current = queue.currentRecordingId { queue.cancelRecording(current) }
                return !queue.isProcessing
            }
            XCTAssertTrue(stopped, "The test's queue stopped before its History was removed")
        }
        queues = []
        store = nil
        database = nil
        recorder = nil
        for file in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where ids.contains(where: { file.hasPrefix($0.uuidString) }) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(file))
        }
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeStore() throws -> RecordingStore {
        let gate = gate
        let recorder = recorder!
        database = try DatabaseQueue(path: folder.appendingPathComponent("history.sqlite").path)
        return try RecordingStore(
            database: database,
            recordingsDirectory: directory,
            cancelQueuedRecording: { _ in },
            stopPlayback: { _ in },
            isPlaying: { recorder.currentlyPlayingURL?.standardizedFileURL == $0.standardizedFileURL },
            beforeCompressionSwap: { await gate.holdIfArmed() }
        )
    }

    @discardableResult
    private func addRow(
        _ text: String,
        status: RecordingStatus = .completed,
        daysAgo: Double = 0,
        audio: URL = jfk,
        measuring: Bool = false,
        source: String? = nil
    ) async throws -> Recording {
        let id = UUID()
        ids.append(id)
        let fileName = AudioRecorder.recordingFileName(id: id)
        try FileManager.default.copyItem(at: audio, to: directory.appendingPathComponent(fileName))
        let recording = Recording(
            id: id, timestamp: Date().addingTimeInterval(-daysAgo * 86_400), fileName: fileName,
            transcription: text, duration: 11, status: status, progress: status == .completed ? 1 : 0,
            sourceFileURL: source ?? directory.appendingPathComponent(fileName).path
        )
        try await store.addRecordingSync(recording, source: DictationSource(
            recordingID: id, disposition: .pending, filter: .builtIn(.everyday),
            captureOrigin: .live, speechActivity: measuring ? .measuring : nil
        ))
        return recording
    }

    private func rows() async throws -> [Recording] {
        try await store.fetchRecordings(limit: 100, offset: 0)
    }

    /// This test's audio files in the recordings folder.
    private func files() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { file in ids.contains { file.hasPrefix($0.uuidString) } }.sorted()
    }

    private func aac(_ recording: Recording) -> String { "\(recording.id.uuidString).m4a" }

    /// Waits for a condition the app reaches on its own schedule, failing
    /// after `seconds` instead of hanging.
    private func eventually(_ seconds: Double = 20, _ condition: () async throws -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try await condition()
    }

    func testCompressingKeepsTheTranscriptAndPointsTheRowAtTheAACFile() async throws {
        let recording = try await addRow("And so my fellow Americans, ask not what your country can do for you.")

        let outcome = await store.compressAudio(of: recording)

        guard case .compressed = outcome else { return XCTFail("\(String(describing: outcome))") }
        let current = try await rows().first
        let row = try XCTUnwrap(current)
        XCTAssertEqual(row.transcription, "And so my fellow Americans, ask not what your country can do for you.")
        XCTAssertEqual(row.fileName, aac(recording))
        XCTAssertEqual(row.sourceFileURL, row.url.path)
        XCTAssertEqual(try files(), [aac(recording)])
        XCTAssertEqual(try AVAudioFile(forReading: row.url).length, 176_000)
    }

    func testQueuedMeasuredOrPlayingRecordingsAreNotRewritten() async throws {
        let queued = try await addRow("queued", status: .pending)
        let measuring = try await addRow("measuring", measuring: true)
        let playingRow = try await addRow("playing")
        recorder.playHistoryRecording(playingRow, in: store)

        let candidates = try await store.compressibleFiles()
        XCTAssertEqual(candidates, [RecordingStore.CompressionCandidate(id: playingRow.id, fileName: playingRow.fileName)])
        let playingOutcome = await store.compressAudio(of: playingRow)
        XCTAssertNil(playingOutcome)
        let queuedOutcome = await store.compressAudio(of: queued)
        XCTAssertNil(queuedOutcome, "A queued row's audio is about to be transcribed")
        XCTAssertEqual(try files(), [queued.fileName, measuring.fileName, playingRow.fileName].sorted())
        let current = try await rows().map(\.fileName).sorted()
        XCTAssertEqual(current, [queued.fileName, measuring.fileName, playingRow.fileName].sorted())
    }

    func testPlaybackStartedWhileTheCopyIsWrittenKeepsTheWAV() async throws {
        let recording = try await addRow("play me")
        gate.arm()
        let compression = Task { await store.compressAudio(of: recording) }
        try await gate.waitUntilHeld()

        // The row's play button is pressed after the encoder's first check
        // of the player.
        recorder.playHistoryRecording(recording, in: store)
        gate.open()

        let outcome = await compression.value
        XCTAssertNil(outcome)
        XCTAssertEqual(hardware.playbacks.last?.url.lastPathComponent, recording.fileName)
        XCTAssertEqual(try files(), [recording.fileName])
        let current = try await rows().first?.fileName
        XCTAssertEqual(current, recording.fileName)
    }

    func testACopyLostAfterStagingLeavesTheRowAndWAV() async throws {
        let recording = try await addRow("keep me")
        gate.arm()
        let compression = Task { await store.compressAudio(of: recording) }
        try await gate.waitUntilHeld()

        try FileManager.default.removeItem(at: directory.appendingPathComponent(aac(recording)))
        gate.open()

        let outcome = await compression.value
        XCTAssertNil(outcome)
        XCTAssertEqual(try files(), [recording.fileName])
        let current = try await rows().first
        let row = try XCTUnwrap(current)
        XCTAssertEqual(row.fileName, recording.fileName)
        XCTAssertEqual(row.transcription, "keep me")
    }

    func testARowDrawnBeforeCompressionPlaysTheAACCopy() async throws {
        let recording = try await addRow("drawn earlier")
        _ = await store.compressAudio(of: recording)

        // `recording` is the copy History drew before compression; its play
        // button is pressed now.
        recorder.playHistoryRecording(recording, in: store)

        XCTAssertNil(recording.playableAudioURL, "Its own paths name the removed WAV")
        XCTAssertEqual(hardware.playbacks.last?.url.lastPathComponent, aac(recording))
        XCTAssertTrue(recorder.isPlaying)
    }

    func testARecordingLeftAloneWhilePlayingIsCompressedWhenPlaybackEnds() async throws {
        let preferences = AppPreferences.shared
        let saved = preferences.compressRecordings
        defer { preferences.compressRecordings = saved }
        preferences.compressRecordings = true
        let recording = try await addRow("the last dictation")
        recorder.playHistoryRecording(recording, in: store)
        let compaction = RecordingCompaction(store: store, preferences: preferences, settleDelay: .milliseconds(100))

        await compaction.start()
        try await Task.sleep(for: .seconds(1))
        let current = try await rows().first?.fileName
        XCTAssertEqual(current, recording.fileName, "Not rewritten while it plays")

        // It plays to its end; nothing else in History changes.
        hardware.playbacks.last?.finishPlaying()

        let compressed = try await eventually { try await self.rows().first?.fileName == self.aac(recording) }
        XCTAssertTrue(compressed, "Compressed once playback released it")
        XCTAssertEqual(try files(), [aac(recording)])
    }

    // Regenerate and import, through the real queue. Which file is read,
    // and that its audio is whole, is what these check, so the engine
    // stands in for recognition.

    private func makeQueue() throws -> TranscriptionQueue {
        let engine = JFKListener(reference: repositoryRoot.appendingPathComponent("jfk.wav"))
        let queue = TranscriptionQueue(
            transcriptionService: TranscriptionService(engine: engine),
            recordingStore: store,
            cleanupPipeline: TranscriptCleanupPipeline(
                isEnabled: { false },
                providerResolver: { throw CleanupProviderError.missingCredential("none") },
                vocabularyProvider: { [] },
                bedrockBudgetProvider: { nil },
                filterProvider: { .builtIn(.everyday) },
                failureRecorder: { _ in }
            )
        )
        queues.append(queue)
        return queue
    }

    private func settled(_ id: UUID, queue: TranscriptionQueue) async throws -> Recording {
        let finished = try await eventually(60) { () async throws -> Bool in
            guard let row = try await self.store.recording(id) else { return false }
            return !row.isPending && !queue.isProcessing
        }
        XCTAssertTrue(finished, "Recognition finished")
        let stored = try await store.recording(id)
        return try XCTUnwrap(stored)
    }

    private func assertHeardJFK(_ row: Recording, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(row.status, .completed, file: file, line: line)
        XCTAssertTrue(row.transcription.lowercased().contains("ask not what your country can do for you"), row.transcription, file: file, line: line)
    }

    /// Regenerate claims the row while the AAC copy waits to replace its WAV.
    func testRegenerateClaimedBeforeTheSwapKeepsTheWAVAndRecognizesIt() async throws {
        let recording = try await addRow("before regeneration")
        let queue = try makeQueue()
        gate.arm()
        let compression = Task { await store.compressAudio(of: recording) }
        try await gate.waitUntilHeld()

        await queue.requeueRecording(recording)
        let stored = try await store.recording(recording.id)?.sourceFileURL
        XCTAssertEqual(stored, directory.appendingPathComponent(recording.fileName).path,
                       "Claimed with the file it resolved")
        gate.open()

        let outcome = await compression.value
        XCTAssertNil(outcome, "A row claimed for Regenerate is not repointed")
        let row = try await settled(recording.id, queue: queue)
        assertHeardJFK(row)
        XCTAssertEqual(row.fileName, recording.fileName)
        XCTAssertEqual(try files(), [recording.fileName])
    }

    /// The swap commits after History drew the row and before Regenerate is
    /// pressed on that drawn copy, which still names the removed WAV.
    func testRegenerateAfterTheSwapFromTheRowAsDrawnRecognizesTheAAC() async throws {
        let recording = try await addRow("before regeneration")
        let queue = try makeQueue()
        gate.arm()
        let compression = Task { await store.compressAudio(of: recording) }
        try await gate.waitUntilHeld()
        gate.open()
        _ = await compression.value

        await queue.requeueRecording(recording)

        let stored = try await store.recording(recording.id)?.sourceFileURL
        XCTAssertEqual(stored, directory.appendingPathComponent(aac(recording)).path)
        let row = try await settled(recording.id, queue: queue)
        assertHeardJFK(row)
        XCTAssertEqual(row.fileName, aac(recording))
        XCTAssertEqual(try files(), [aac(recording)])
    }

    func testImportingAHistoryRecordingTakesItsOwnCopyBeforeTheOriginalIsCompressed() async throws {
        let original = try await addRow("the original")
        let queue = try makeQueue()
        let importGate = SwapGate()
        importGate.arm()
        queue.beforeImportCopy = { await importGate.holdIfArmed() }

        let importing = Task { await queue.addFileToQueue(url: directory.appendingPathComponent(original.fileName)) }
        try await importGate.waitUntilHeld()
        // While the import has yet to copy the original, compression keeps it.
        let refused = await store.compressAudio(of: original)
        XCTAssertNil(refused)
        XCTAssertEqual(try files(), [original.fileName])
        let stored = try await store.recording(original.id)?.fileName
        XCTAssertEqual(stored, original.fileName)
        importGate.open()
        _ = await importing.value
        let outcome = await store.compressAudio(of: original)

        guard case .compressed = outcome else { return XCTFail("\(String(describing: outcome))") }
        let current = try await rows().first { $0.id != original.id }
        let imported = try XCTUnwrap(current)
        ids.append(imported.id)
        XCTAssertEqual(imported.fileName, "\(imported.id.uuidString).wav")
        let row = try await settled(imported.id, queue: queue)
        assertHeardJFK(row)
        XCTAssertTrue(FileManager.default.fileExists(atPath: row.url.path))
        XCTAssertEqual(try files(), [aac(original), imported.fileName].sorted())
    }

    func testAWAVAnotherRowStillReadsIsNotReplaced() async throws {
        let recording = try await addRow("shared audio")
        let reader = try await addRow("reads it", status: .pending, source: directory.appendingPathComponent(recording.fileName).path)

        let outcome = await store.compressAudio(of: recording)

        XCTAssertNil(outcome)
        XCTAssertEqual(try files(), [recording.fileName, reader.fileName].sorted())
        let stored = try await store.recording(recording.id)?.fileName
        XCTAssertEqual(stored, recording.fileName)
    }

    func testAFileAlreadyAtTheCopysNameIsLeftAsItIs() async throws {
        let recording = try await addRow("someone else's m4a")
        let existing = directory.appendingPathComponent(aac(recording))
        try Data("not this compression's".utf8).write(to: existing)

        let outcome = await store.compressAudio(of: recording)

        XCTAssertNil(outcome)
        XCTAssertEqual(try Data(contentsOf: existing), Data("not this compression's".utf8))
        XCTAssertEqual(try files(), [recording.fileName, aac(recording)].sorted())
        let stored = try await store.recording(recording.id)?.fileName
        XCTAssertEqual(stored, recording.fileName)
    }

    // A quit in the middle of a compression.

    private func writeAAC(for recording: Recording) throws {
        let staging = folder.appendingPathComponent("staging.m4a")
        _ = try RecordingAudioCompressor.compress(jfk, to: staging)
        let copy = directory.appendingPathComponent(aac(recording))
        try FileManager.default.moveItem(at: staging, to: copy)
        try RecordingAudioCompressor.markCopy(copy, of: directory.appendingPathComponent(recording.fileName))
    }

    func testAQuitBeforeTheRowIsRepointedKeepsTheWAV() async throws {
        let recording = try await addRow("quit before repointing")
        try writeAAC(for: recording)

        await store.reconcileInterruptedCompressions()

        XCTAssertEqual(try files(), [recording.fileName])
        let current = try await rows().first?.fileName
        XCTAssertEqual(current, recording.fileName)
    }

    func testAQuitBeforeTheWAVIsRemovedKeepsTheAAC() async throws {
        let recording = try await addRow("quit before removing")
        _ = await store.compressAudio(of: recording)
        // The WAV as it was when the row was repointed and the app quit.
        try FileManager.default.copyItem(at: jfk, to: directory.appendingPathComponent(recording.fileName))

        await store.reconcileInterruptedCompressions()

        XCTAssertEqual(try files(), [aac(recording)])
    }

    func testACommittedCopyThatDoesNotReadBackPointsTheRowBackAtItsWAV() async throws {
        let recording = try await addRow("unverified copy")
        _ = await store.compressAudio(of: recording)
        let wav = directory.appendingPathComponent(recording.fileName)
        try FileManager.default.copyItem(at: jfk, to: wav)
        // A copy cut short: it opens as audio but holds only part of the WAV.
        let partial = try SpeechAudioReaderTests.write([[Float](repeating: 0.1, count: 16_000)], to: folder.appendingPathComponent("part.wav"))
        let copy = directory.appendingPathComponent(aac(recording))
        try FileManager.default.removeItem(at: copy)
        _ = try RecordingAudioCompressor.compress(partial, to: copy)
        try RecordingAudioCompressor.markCopy(copy, of: wav)

        await store.reconcileInterruptedCompressions()

        XCTAssertEqual(try files(), [recording.fileName])
        let row = try await store.recording(recording.id)
        XCTAssertEqual(row?.fileName, recording.fileName)
        XCTAssertEqual(row?.transcription, "unverified copy")
        XCTAssertEqual(try Data(contentsOf: wav), try Data(contentsOf: jfk))
    }

    func testAnM4AThisAppDidNotMakeSurvivesRecoveryAndDeletion() async throws {
        // Same stem as the row's WAV, but no compression wrote it.
        let recording = try await addRow("someone else's m4a")
        let foreign = directory.appendingPathComponent(aac(recording))
        _ = try RecordingAudioCompressor.compress(jfk, to: foreign)

        await store.reconcileInterruptedCompressions()
        XCTAssertEqual(try files(), [recording.fileName, aac(recording)].sorted())

        try await store.deleteRecordingSync(recording)
        XCTAssertEqual(try files(), [aac(recording)])
    }

    func testFilesAnotherRowNamesAsItsSourceSurviveRecovery() async throws {
        // Row A still uses its WAV; its M4A is the audio row B's queued work reads.
        let a = try await addRow("uses the wav")
        try writeAAC(for: a)
        let b = try await addRow("reads a's m4a", status: .pending, source: directory.appendingPathComponent(aac(a)).path)
        // Row C uses its M4A; its WAV is the audio row D's queued work reads.
        let c = try await addRow("uses the m4a")
        _ = await store.compressAudio(of: c)
        try FileManager.default.copyItem(at: jfk, to: directory.appendingPathComponent(c.fileName))
        let d = try await addRow("reads c's wav", status: .pending, source: directory.appendingPathComponent(c.fileName).path)

        await store.reconcileInterruptedCompressions()

        XCTAssertEqual(try files(), [a.fileName, aac(a), b.fileName, c.fileName, aac(c), d.fileName].sorted())
    }

    func testAPairNoRowPointsAtAndHalfWrittenCopies() async throws {
        let orphan = UUID()
        ids.append(orphan)
        try FileManager.default.copyItem(at: jfk, to: directory.appendingPathComponent("\(orphan.uuidString).wav"))
        try FileManager.default.copyItem(at: jfk, to: directory.appendingPathComponent("\(orphan.uuidString).m4a"))
        try Data([1, 2, 3]).write(to: directory.appendingPathComponent(orphan.uuidString + RecordingAudioCompressor.partialSuffix))

        await store.reconcileInterruptedCompressions()

        XCTAssertEqual(try files(), ["\(orphan.uuidString).m4a", "\(orphan.uuidString).wav"])
    }

    func testDeletingARowRemovesALeftoverCopyOfItsAudio() async throws {
        let recording = try await addRow("delete me")
        try writeAAC(for: recording)

        try await store.deleteRecordingSync(recording)

        XCTAssertEqual(try files(), [])
    }

    func testDeletingARowKeepsACopyAnotherRowStillReads() async throws {
        let recording = try await addRow("delete me")
        try writeAAC(for: recording)
        let reader = try await addRow("reads the m4a", status: .pending, source: directory.appendingPathComponent(aac(recording)).path)

        try await store.deleteRecordingSync(recording)

        XCTAssertEqual(try files(), [aac(recording), reader.fileName].sorted())
    }

    // Automatic compression.

    /// This test's audio files, by the row ids a fixture made.
    private func files(of rows: [String: RealShapedHistory.Kind]) throws -> [String] {
        ids += rows.keys.compactMap(UUID.init(uuidString:))
        return try files()
    }

    /// The launch pass, with nothing pressed, over every kind of row a real
    /// History holds, the oldest 120 days old. The install is one updating
    /// from the version that compressed only from a saved date: its switch
    /// was never touched, and the date it saved is an hour old, later than
    /// every finished recording.
    func testAHistoryShapedLikeARealOneIsCompressedByItselfAndOnlyItsAudioFilesChange() async throws {
        let preferences = AppPreferences.shared
        let defaults = UserDefaults.standard
        let savedSwitch = defaults.object(forKey: "compressRecordings")
        let savedCutoff = defaults.object(forKey: "compressRecordingsSince")
        defer {
            defaults.set(savedSwitch, forKey: "compressRecordings")
            defaults.set(savedCutoff, forKey: "compressRecordingsSince")
        }
        defaults.removeObject(forKey: "compressRecordings")
        defaults.set(Date().addingTimeInterval(-3_600), forKey: "compressRecordingsSince")
        XCTAssertTrue(preferences.compressRecordings, "On unless it was turned off")
        let rows = try await RealShapedHistory.build(RealShapedHistory.small, lengths: [1, 2, 4], in: store, directory: directory, scratch: folder)
        _ = try files(of: rows)
        let broken = Set(rows.filter { !$0.value.isPlayable }.keys)
        let before = try HistoryAudit.read(database, store: store)
        XCTAssertEqual(before.audio.count, 14, "Every row but the one whose file is gone has audio on disk")
        XCTAssertEqual(before.unplayable(except: broken), [])
        let compaction = RecordingCompaction(store: store, preferences: preferences, settleDelay: .milliseconds(100))

        await compaction.start()

        let staying = Set(rows.filter { $0.value.staysWAV }.map { "\($0.key).wav" })
        XCTAssertEqual(staying.count, 3, "The unreadable, the too-short and the 96 kHz recording")
        // The newest recording stays WAV, so a pass still has it to read when
        // the last WAV it rewrites is gone.
        let finished = try await eventually(120) {
            let stillWAV = Set(try await self.store.compressibleFiles().map(\.fileName))
            return stillWAV == staying && compaction.staysUncompressed == staying
        }
        XCTAssertTrue(finished, "Nothing a pass rewrites is still WAV, and it has read the rest")
        let after = try HistoryAudit.read(database, store: store)
        let rewritten = Set(rows.filter { $0.value.isRewritten }.keys)
        XCTAssertEqual(rewritten.count, 8, "Five dictations, the meeting, the failed dictation and the phone call")
        XCTAssertEqual(after.problems(since: before, rewritten: rewritten, directory: directory, files: try files()), [])
        XCTAssertEqual(after.unplayable(except: broken), [])
        XCTAssertEqual(after.audio.values.filter { $0.formatID == kAudioFormatMPEG4AAC }.count, 10, "The eight and the two compressed earlier")
        XCTAssertEqual(compaction.staysUncompressed, staying, "Read once and remembered, so later passes leave them")
    }

    /// Intent: compressing cannot be undone, so a Mac where an earlier version
    /// turned it off keeps its recordings, although no switch shows it now.
    func testNothingIsCompressedWhereAnEarlierVersionTurnedItOff() async throws {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: "compressRecordings")
        defer { defaults.set(saved, forKey: "compressRecordings") }
        defaults.set(false, forKey: "compressRecordings")
        let old = try await addRow("from last month", daysAgo: 30)
        let compaction = RecordingCompaction(store: store, preferences: .shared, settleDelay: .milliseconds(100))

        await compaction.start()
        await compaction.compressRecordings()
        XCTAssertEqual(try files(), [old.fileName], "Its WAV stays after a launch and a whole pass")
        XCTAssertEqual(defaults.object(forKey: "compressRecordings") as? Bool, false, "The saved choice stays")

        defaults.set(true, forKey: "compressRecordings")
        compaction.schedulePass()
        let compressed = try await eventually(60) { try self.files() == [self.aac(old)] }
        XCTAssertTrue(compressed, "The same recording is compressed where it was left on")
    }

    /// The quit is stood in for by turning the setting off under a running
    /// pass, which stops it after the recording it is on, and by leaving in
    /// the folder what a quit at each step of one compression leaves. The
    /// next launch is a new History store and compressor on the same
    /// database and folder.
    func testAPassCutShortCarriesOnAtTheNextLaunchWithNothingLost() async throws {
        let preferences = AppPreferences.shared
        let saved = preferences.compressRecordings
        defer { preferences.compressRecordings = saved }
        preferences.compressRecordings = true
        var rows: [Recording] = []
        for index in 0..<4 {
            rows.append(try await addRow("dictation \(index)", daysAgo: Double(40 - index)))
        }
        let before = try HistoryAudit.read(database, store: store)
        XCTAssertEqual(before.unplayable(except: []), [])

        do {
            let first = RecordingCompaction(store: store, preferences: preferences)
            gate.arm()
            let pass = Task { await first.compressRecordings() }
            try await gate.waitUntilHeld()
            preferences.compressRecordings = false
            gate.open()
            await pass.value
        }
        XCTAssertEqual(try files(), [aac(rows[0]), rows[1].fileName, rows[2].fileName, rows[3].fileName].sorted(),
                       "Cut short after the oldest recording")
        // The oldest: its row was repointed and its WAV not yet removed.
        try FileManager.default.copyItem(at: jfk, to: directory.appendingPathComponent(rows[0].fileName))
        // The second: half of its copy was written.
        let copy = try Data(contentsOf: directory.appendingPathComponent(aac(rows[0])))
        try copy.prefix(copy.count / 2).write(to: directory.appendingPathComponent(rows[1].id.uuidString + RecordingAudioCompressor.partialSuffix))
        // The third: its copy was finished and its row not yet repointed.
        try writeAAC(for: rows[2])

        preferences.compressRecordings = true
        store = try makeStore()
        let second = RecordingCompaction(store: store, preferences: preferences, settleDelay: .milliseconds(100))
        await second.start()

        let finished = try await eventually(60) { try self.files() == rows.map { self.aac($0) }.sorted() }
        let left = try files()
        XCTAssertTrue(finished, "\(left)")
        let after = try HistoryAudit.read(database, store: store)
        XCTAssertEqual(after.problems(since: before, rewritten: Set(rows.map(\.id.uuidString)), directory: directory, files: left), [])
        XCTAssertEqual(after.unplayable(except: []), [])
    }

    /// From this change's review: History reads its rows and totals again,
    /// and Settings measures the folder, on every update, so a pass over
    /// thousands of recordings must not post one per recording.
    func testAPassTellsHistoryOnceAfterItsLastRecordingNotAfterEachOne() async throws {
        let preferences = AppPreferences.shared
        let saved = preferences.compressRecordings
        defer { preferences.compressRecordings = saved }
        preferences.compressRecordings = true
        var rows: [Recording] = []
        for index in 0..<3 {
            rows.append(try await addRow("dictation \(index)", daysAgo: Double(3 - index)))
        }
        let compaction = RecordingCompaction(store: store, preferences: preferences, announceEvery: .seconds(3_600))
        // The rows' audio files as each History update found them.
        let filesAtEachUpdate = OSAllocatedUnfairLock(initialState: [[String]]())
        let stems = rows.map(\.id.uuidString)
        let path = directory.path
        let observer = NotificationCenter.default.addObserver(
            forName: RecordingStore.recordingsDidUpdateNotification, object: nil, queue: nil
        ) { _ in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
            let own = names.filter { name in stems.contains { name.hasPrefix($0) } }.sorted()
            filesAtEachUpdate.withLock { $0.append(own) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        await compaction.compressRecordings()

        XCTAssertEqual(filesAtEachUpdate.withLock { $0 }, [rows.map { aac($0) }.sorted()], "One update, with all three already AAC")
    }
}

final class SpeechModelStorageTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowModels-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func write(_ bytes: Int, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: url)
    }

    /// A file that starts with whisper.cpp's model magic, as the models
    /// WorkFlow downloaded for its retired Whisper engine do.
    private func writeWhisper(_ bytes: Int, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (Data("lmgg".utf8) + Data(repeating: 7, count: bytes - 4)).write(to: url)
    }

    func testOnlyModelsOtherThanTheOneInUseAreOfferedWithTheirSize() throws {
        let v2 = folder.appendingPathComponent("parakeet-v2")
        let v3 = folder.appendingPathComponent("parakeet-v3")
        try write(3_000_000, to: v2.appendingPathComponent("Encoder.mlmodelc/weights/weight.bin"))
        try write(1_000_000, to: v2.appendingPathComponent("Decoder.mlmodelc/weights/weight.bin"))
        try write(2_000_000, to: v3.appendingPathComponent("Encoder.mlmodelc/weights/weight.bin"))
        let whisper = folder.appendingPathComponent("whisper")
        try writeWhisper(500_000, to: whisper.appendingPathComponent("ggml-tiny.en.bin"))
        try writeWhisper(1_500_000, to: whisper.appendingPathComponent("ggml-large-v3-turbo-q5_0.bin"))

        let unused = SpeechModelStorage.unusedModels(
            current: .parakeet(version: "v3"),
            parakeetFolders: [("v3", "Parakeet v3", v3), ("v2", "Parakeet v2", v2)],
            whisperDirectory: whisper
        )

        XCTAssertEqual(unused.map(\.name), ["Parakeet v2", "ggml-large-v3-turbo-q5_0.bin", "ggml-tiny.en.bin"])
        // Allocated sizes round up to whole disk blocks.
        XCTAssertGreaterThanOrEqual(unused[0].bytes, 4_000_000)
        XCTAssertLessThan(unused[0].bytes, 4_100_000)
        XCTAssertGreaterThanOrEqual(unused[1].bytes, 1_500_000)
    }

    func testRemovingDeletesOnlyThatModel() throws {
        let v2 = folder.appendingPathComponent("parakeet-v2")
        let v3 = folder.appendingPathComponent("parakeet-v3")
        try write(1_000, to: v2.appendingPathComponent("a.bin"))
        try write(1_000, to: v3.appendingPathComponent("a.bin"))
        let unused = SpeechModelStorage.unusedModels(
            current: .parakeet(version: "v3"),
            parakeetFolders: [("v3", "Parakeet v3", v3), ("v2", "Parakeet v2", v2)],
            whisperDirectory: folder.appendingPathComponent("none")
        )

        try SpeechModelStorage.remove(try XCTUnwrap(unused.first), in: roots([("v3", "Parakeet v3", v3), ("v2", "Parakeet v2", v2)]))

        XCTAssertFalse(FileManager.default.fileExists(atPath: v2.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: v3.appendingPathComponent("a.bin").path))
    }

    func testOnlyRealWhisperModelFilesAreOfferedOrRemoved() throws {
        let whisper = folder.appendingPathComponent("whisper")
        let model = whisper.appendingPathComponent("ggml-base.en.bin")
        try writeWhisper(10_000, to: model)
        // A folder named like a model, a file that is not one, and a link to a model.
        try write(10_000, to: whisper.appendingPathComponent("archive.bin/inside.txt"))
        try write(10_000, to: whisper.appendingPathComponent("notes.bin"))
        let outside = folder.appendingPathComponent("elsewhere/ggml-small.bin")
        try writeWhisper(10_000, to: outside)
        try FileManager.default.createSymbolicLink(at: whisper.appendingPathComponent("ggml-small.bin"), withDestinationURL: outside)

        let unused = SpeechModelStorage.unusedModels(
            current: .parakeet(version: "v3"), parakeetFolders: [], whisperDirectory: whisper
        )
        XCTAssertEqual(unused.map(\.name), ["ggml-base.en.bin"])

        let folderPosingAsModel = SpeechModelStorage.InstalledModel(
            choice: .retiredWhisper(filename: "archive.bin"), name: "archive.bin",
            location: whisper.appendingPathComponent("archive.bin"), bytes: 10_000
        )
        XCTAssertThrowsError(try SpeechModelStorage.remove(folderPosingAsModel, in: roots(whisper: whisper)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: whisper.appendingPathComponent("archive.bin/inside.txt").path))
        let unknownFolder = SpeechModelStorage.InstalledModel(
            choice: .parakeet(version: "v2"), name: "Parakeet v2", location: whisper, bytes: 10_000
        )
        XCTAssertThrowsError(try SpeechModelStorage.remove(unknownFolder, in: roots([("v2", "Parakeet v2", folder.appendingPathComponent("parakeet-v2"))], whisper: whisper)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: model.path))

        try SpeechModelStorage.remove(try XCTUnwrap(unused.first), in: roots(whisper: whisper))
        XCTAssertFalse(FileManager.default.fileExists(atPath: model.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
    }

    private func roots(_ parakeet: [(version: String, name: String, folder: URL)] = [], whisper: URL? = nil) -> SpeechModelStorage.Roots {
        SpeechModelStorage.Roots(parakeetFolders: parakeet, whisperDirectory: whisper ?? folder.appendingPathComponent("none"))
    }

    /// Settings' Remove, as its confirmation calls it, over scratch model
    /// folders: what it lists, what it removes, and what it refuses.
    @MainActor
    func testSettingsRemovesOnlyConfirmedModelsThatAreStillUnusedAndUnchanged() async throws {
        let v2 = folder.appendingPathComponent("parakeet-v2")
        let v3 = folder.appendingPathComponent("parakeet-v3")
        try write(2_000_000, to: v2.appendingPathComponent("Encoder.mlmodelc/weights/weight.bin"))
        try write(1_000_000, to: v3.appendingPathComponent("Encoder.mlmodelc/weights/weight.bin"))
        let whisper = folder.appendingPathComponent("whisper")
        let base = whisper.appendingPathComponent("ggml-base.en.bin")
        let small = whisper.appendingPathComponent("ggml-small.en.bin")
        let turbo = whisper.appendingPathComponent("ggml-large-v3-turbo.bin")
        try writeWhisper(300_000, to: base)
        try writeWhisper(200_000, to: small)
        try writeWhisper(100_000, to: turbo)
        let prefs = AppPreferences.shared
        let saved = prefs.fluidAudioModelVersion
        defer { prefs.fluidAudioModelVersion = saved }
        // Versions of their own: the host app's shared engine may hold the
        // real v3 for the whole run, which rightly hides it from the list.
        prefs.fluidAudioModelVersion = "scratch-v3"
        let settings = SettingsViewModel(
            credentials: StoredCredentialStatus(bedrock: { false }, cleanup: { _ in false }),
            speechModelRoots: roots([("scratch-v3", "Parakeet v3", v3), ("scratch-v2", "Parakeet v2", v2)], whisper: whisper)
        )

        await settings.refreshUnusedSpeechModels()
        let confirmed = settings.unusedSpeechModels
        XCTAssertEqual(Set(confirmed.map(\.choice)), [
            .parakeet(version: "scratch-v2"), .retiredWhisper(filename: base.lastPathComponent),
            .retiredWhisper(filename: small.lastPathComponent), .retiredWhisper(filename: turbo.lastPathComponent)
        ], "Everything but the selected Parakeet v3")

        // While the confirmation is open: the small model starts a download,
        // the turbo file is replaced by another at the same path, and another
        // window switches Parakeet to v2.
        let smallInUse = SpeechModelChoice.retiredWhisper(filename: small.lastPathComponent)
        SpeechModelStorage.beginUse(smallInUse)
        defer { SpeechModelStorage.endUse(smallInUse) }
        try FileManager.default.removeItem(at: turbo)
        try writeWhisper(100_000, to: turbo)
        prefs.fluidAudioModelVersion = "scratch-v2"

        var thrown: Error?
        do { try await settings.removeUnusedSpeechModels(confirmed) } catch { thrown = error }

        let kept = try XCTUnwrap(thrown as? SettingsViewModel.ModelsKept, "\(String(describing: thrown))").kept
        XCTAssertEqual(Set(kept.map { "\($0.choice) \($0.reason)" }), [
            "\(smallInUse) \(SettingsViewModel.ModelsKept.Reason.inUse)",
            "\(SpeechModelChoice.retiredWhisper(filename: turbo.lastPathComponent)) \(SettingsViewModel.ModelsKept.Reason.changed)",
            "\(SpeechModelChoice.parakeet(version: "scratch-v2")) \(SettingsViewModel.ModelsKept.Reason.selected)"
        ], "Each refused model is reported with why, and only those")
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.path), "Unused and unchanged, so removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: small.path), "In use")
        XCTAssertTrue(FileManager.default.fileExists(atPath: turbo.path), "Not the file that was confirmed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: v2.path), "Selected since the list was shown")
        XCTAssertTrue(FileManager.default.fileExists(atPath: v3.path))
        XCTAssertEqual(Set(settings.unusedSpeechModels.map(\.choice)), [
            .parakeet(version: "scratch-v3"), .retiredWhisper(filename: turbo.lastPathComponent)
        ], "Listed again after removal: v3 is unused now, the busy model is hidden")
    }

    /// A model the user confirmed and then selected in another window is
    /// kept and named, with nothing else refused.
    @MainActor
    func testAModelSelectedAfterConfirmationIsKeptAndSaidSo() async throws {
        let v2 = folder.appendingPathComponent("parakeet-v2")
        let v3 = folder.appendingPathComponent("parakeet-v3")
        try write(1_000_000, to: v2.appendingPathComponent("Encoder.mlmodelc/weights/weight.bin"))
        try write(1_000_000, to: v3.appendingPathComponent("Encoder.mlmodelc/weights/weight.bin"))
        let prefs = AppPreferences.shared
        let saved = prefs.fluidAudioModelVersion
        defer { prefs.fluidAudioModelVersion = saved }
        // Versions of their own: the host app's shared engine may hold the
        // real v3 for the whole run, which rightly hides it from the list.
        prefs.fluidAudioModelVersion = "scratch-v3"
        let settings = SettingsViewModel(
            credentials: StoredCredentialStatus(bedrock: { false }, cleanup: { _ in false }),
            speechModelRoots: roots([("scratch-v3", "Parakeet v3", v3), ("scratch-v2", "Parakeet v2", v2)])
        )
        await settings.refreshUnusedSpeechModels()
        let confirmed = settings.unusedSpeechModels
        XCTAssertEqual(confirmed.map(\.choice), [.parakeet(version: "scratch-v2")])

        prefs.fluidAudioModelVersion = "scratch-v2"
        var thrown: Error?
        do { try await settings.removeUnusedSpeechModels(confirmed) } catch { thrown = error }

        XCTAssertEqual(thrown as? SettingsViewModel.ModelsKept, SettingsViewModel.ModelsKept(kept: [
            .init(choice: .parakeet(version: "scratch-v2"), name: "Parakeet v2", reason: .selected)
        ]))
        XCTAssertEqual(thrown?.localizedDescription, "Parakeet v2 is now the selected model, so it was kept.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: v2.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: v3.path))
        XCTAssertEqual(settings.unusedSpeechModels.map(\.choice), [.parakeet(version: "scratch-v3")])
    }

    @MainActor
    func testAModelStaysInUseUntilTheLastOverlappingWorkEnds() {
        let model = SpeechModelChoice.retiredWhisper(filename: "ggml-in-use-test.bin")
        SpeechModelStorage.beginUse(model)
        SpeechModelStorage.beginUse(model)
        SpeechModelStorage.endUse(model)
        XCTAssertTrue(SpeechModelStorage.isInUse(model), "A cancelled download still unwinding keeps it")
        SpeechModelStorage.endUse(model)
        XCTAssertFalse(SpeechModelStorage.isInUse(model))
    }

    /// Intent: Parakeet v3 is the only model now, so the confirmation must not
    /// promise a download WorkFlow no longer offers.
    @MainActor
    func testTheConfirmationSaysARemovedModelCannotComeBack() {
        let one = SpeechModelStorage.InstalledModel(
            choice: .parakeet(version: "v2"), name: "Parakeet v2", location: folder, bytes: 443_000_000
        )
        let another = SpeechModelStorage.InstalledModel(
            choice: .retiredWhisper(filename: "ggml-my-own.bin"), name: "My own", location: folder, bytes: 100_000_000
        )

        XCTAssertTrue(StorageSettingsSection.removalMessage([one]).hasSuffix(
            "WorkFlow no longer uses this one and cannot download it again."), StorageSettingsSection.removalMessage([one]))
        XCTAssertTrue(StorageSettingsSection.removalMessage([one, another]).hasSuffix(
            "WorkFlow no longer uses these and cannot download them again."), StorageSettingsSection.removalMessage([one, another]))
    }
}

/// Renders the Storage group offscreen, so the rows Settings shows can be
/// read back.
@MainActor
final class StorageSettingsRenderTests: XCTestCase {
    private var folder: URL!
    private var store: RecordingStore?

    /// History's database is closed, by releasing its store, before its
    /// folder is removed; SQLite reports a file unlinked while open otherwise.
    override func tearDown() async throws {
        store = nil
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    /// Compression needs no button, so Storage has neither a switch for it nor
    /// anything to convert. Not async: the page reads the folder's size on the
    /// main actor, which an async test holds until its first await.
    func testStorageShowsRecordingsAndDeletionWithNothingAboutCompression() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowStorageRender-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = try RecordingStore(
            database: DatabaseQueue(path: folder.appendingPathComponent("history.sqlite").path),
            recordingsDirectory: folder, cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        self.store = store
        let model = SettingsViewModel(
            credentials: StoredCredentialStatus(bedrock: { false }, cleanup: { _ in false }),
            speechModelRoots: SpeechModelStorage.Roots(parakeetFolders: [], whisperDirectory: folder.appendingPathComponent("whisper"))
        )
        let view = StorageSettingsSection(viewModel: model, store: store)
            .frame(width: 560)
            .padding(20)

        for scheme in [ColorScheme.light, .dark] {
            try render(view, scheme: scheme)
        }
    }

    /// Synchronous because it turns the run loop, which an async test may not.
    /// SwiftUI builds its accessibility tree for views made while a client is
    /// attached, so the view is made and read inside it. Text is read from
    /// every element's label, title and value, as MainWindowPolishTests does:
    /// on the hosted runner no element answered as static text with a label.
    private func render<V: View>(_ view: V, scheme: ColorScheme) throws {
        let size = CGSize(width: 600, height: 330)
        func isFolderSize(_ text: String) -> Bool { text.hasSuffix(" on this Mac") }
        let (host, window, texts) = AccessibilityTree.withSwiftUITree { () -> (NSView, NSWindow, [String]) in
            let host = NSHostingView(rootView: view
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ThemePalette.contentBackground(scheme))
                .environment(\.colorScheme, scheme))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            window.contentView = host
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            var texts: [String] = []
            for _ in 0..<200 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                host.layoutSubtreeIfNeeded()
                texts = MainWindowPolishTests.spokenText(in: host)
                if texts.contains("Delete old recordings"), texts.contains(where: isFolderSize) { break }
            }
            return (host, window, texts)
        }
        defer { window.contentView = nil }
        for row in ["Recordings", "Delete old recordings"] {
            XCTAssertTrue(texts.contains(row), "\(row) in \(texts)")
        }
        XCTAssertTrue(texts.contains(where: isFolderSize), "The recordings folder's size in \(texts)")
        XCTAssertEqual(texts.filter { $0.localizedCaseInsensitiveContains("convert") || $0.localizedCaseInsensitiveContains("compress") }, [])
        XCTAssertFalse(window.isVisible)
        if let directory = ProcessInfo.processInfo.environment["WORKFLOW_RENDER_DIR"] {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("history-storage-\(scheme == .dark ? "dark" : "light").png"))
        }
    }
}
