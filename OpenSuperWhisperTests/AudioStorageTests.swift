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
}

/// The repository's public 11 s, 16 kHz mono speech sample: 176,000 frames.
private let jfk = repositoryRoot.appendingPathComponent("jfk.wav")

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
struct HistoryAudit: Codable, Equatable {
    struct Audio: Codable, Equatable {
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

    /// Each row's audio is the file `store` hands the player for it. Files
    /// are decoded three at a time: a History of real size holds tens of
    /// hours, and a probe run declares how many processors it uses.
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
        let files = ids.compactMap { id in store.committedPlayableAudioURL(for: id).map { (id, $0) } }
        let lock = NSLock()
        var audio: [String: Audio] = [:]
        var failure: Error?
        let workers = 3
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            for index in stride(from: worker, to: files.count, by: workers) {
                let (id, url) = files[index]
                do {
                    let read = try Audio(reading: url)
                    lock.withLock { audio[id.uuidString] = read }
                } catch {
                    lock.withLock { failure = error }
                }
            }
        }
        if let failure { throw failure }
        audit.audio = audio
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
    enum Kind: String, Codable {
        /// A finished dictation kept as WAV.
        case dictation
        /// A finished two-channel meeting kept as WAV.
        case meeting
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
        var isRewritten: Bool { self == .dictation || self == .meeting || self == .failed }
        /// A pass reads this kind's WAV and leaves it as it is.
        var staysWAV: Bool { self == .short || self == .unreadable }
        /// This kind's row has audio that plays.
        var isPlayable: Bool { self != .unreadable && self != .missing }
    }

    /// Every kind, oldest first, with dictations between them.
    static let small: [Kind] = [
        .dictation, .unreadable, .dictation, .meeting, .failed, .short, .dictation,
        .compressed, .dictation, .missing, .compressed, .dictation, .queued,
    ]

    /// `wavs` recordings kept as WAV and `aacs` compressed earlier, oldest
    /// first. The compressed ones alternate with the newest WAVs, as in a
    /// History whose compression was turned on a few weeks ago. About one
    /// recording in 300 is a meeting and one in 500 too short to shrink.
    static func realSize(wavs: Int, aacs: Int) -> [Kind] {
        let kept = (0..<wavs).map { index -> Kind in
            switch index {
            case 1: return .unreadable
            case 2: return .failed
            case 3: return .missing
            case wavs - 1: return .queued
            default: return index % 315 == 157 ? .meeting : index % 500 == 250 ? .short : .dictation
            }
        }
        let recent = min(aacs, wavs)
        var kinds = Array(kept.prefix(wavs - recent))
        for index in 0..<max(aacs, recent) {
            if index < aacs { kinds.append(.compressed) }
            if index < recent { kinds.append(kept[wavs - recent + index]) }
        }
        return kinds
    }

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
            let count = lengths[index % lengths.count]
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

    // Regenerate and import, through the real queue and the bundled tiny
    // Whisper model.

    private func makeQueue() throws -> TranscriptionQueue {
        let engine = WhisperEngine()
        try engine.load(modelPath: repositoryRoot.appendingPathComponent("ggml-tiny.en.bin").path)
        let queue = TranscriptionQueue(
            transcriptionService: TranscriptionService(engine: engine),
            recordingStore: store,
            cleanupPipeline: TranscriptCleanupPipeline(
                isEnabled: { false },
                providerResolver: { throw CleanupProviderError.missingCredential("none") },
                vocabularyProvider: { [] },
                appRuleProvider: { _ in nil },
                bedrockBudgetProvider: { nil },
                filterProvider: { .builtIn(.everyday) },
                failureRecorder: { _ in }
            )
        )
        queues.append(queue)
        return queue
    }

    private func settled(_ id: UUID, queue: TranscriptionQueue) async throws -> Recording {
        // On a hosted runner the bundled detector in a Debug build made one
        // recognition of jfk.wav take 110 s; locally it takes a few seconds.
        let finished = try await eventually(600) { () async throws -> Bool in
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
        await importing.value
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
        XCTAssertEqual(before.audio.count, 12, "Every row but the one whose file is gone has audio on disk")
        XCTAssertEqual(before.unplayable(except: broken), [])
        let compaction = RecordingCompaction(store: store, preferences: preferences, settleDelay: .milliseconds(100))

        await compaction.start()

        let staying = Set(rows.filter { $0.value.staysWAV }.map { "\($0.key).wav" })
        XCTAssertEqual(staying.count, 2, "The unreadable and the too-short recording")
        let finished = try await eventually(120) {
            Set(try await self.store.compressibleFiles().map(\.fileName)) == staying
        }
        XCTAssertTrue(finished, "Nothing a pass rewrites is still WAV")
        let after = try HistoryAudit.read(database, store: store)
        let rewritten = Set(rows.filter { $0.value.isRewritten }.keys)
        XCTAssertEqual(rewritten.count, 7, "Five dictations, the meeting and the failed dictation")
        XCTAssertEqual(after.problems(since: before, rewritten: rewritten, directory: directory, files: try files()), [])
        XCTAssertEqual(after.unplayable(except: broken), [])
        XCTAssertEqual(after.audio.values.filter { $0.formatID == kAudioFormatMPEG4AAC }.count, 9, "The seven and the two compressed earlier")
        XCTAssertEqual(compaction.staysUncompressed, staying, "Read once and remembered, so later passes leave them")
    }

    func testNothingIsCompressedWhileTheSettingIsOffAndOlderRecordingsAreOnceItIsOn() async throws {
        let preferences = AppPreferences.shared
        let saved = preferences.compressRecordings
        defer { preferences.compressRecordings = saved }
        preferences.compressRecordings = false
        let old = try await addRow("from last month", daysAgo: 30)
        let compaction = RecordingCompaction(store: store, preferences: preferences, settleDelay: .milliseconds(100))

        await compaction.compressRecordings()
        XCTAssertEqual(try files(), [old.fileName])

        // The Settings switch, as its binding calls it.
        compaction.setCompressRecordings(true)

        let compressed = try await eventually { try self.files() == [self.aac(old)] }
        XCTAssertTrue(compressed, "A recording from before the switch was on is compressed too")
        XCTAssertTrue(preferences.compressRecordings)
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

    /// A file that starts like a whisper.cpp model, as the repository's own
    /// ggml-tiny.en.bin does.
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
        try writeWhisper(500_000, to: whisper.appendingPathComponent(SpeechModelStorage.bundledWhisperFilename))
        try writeWhisper(1_500_000, to: whisper.appendingPathComponent("ggml-large-v3-turbo-q5_0.bin"))

        let unused = SpeechModelStorage.unusedModels(
            current: .parakeet(version: "v3"),
            parakeetFolders: [("v3", "Parakeet v3", v3), ("v2", "Parakeet v2", v2)],
            whisperDirectory: whisper,
            whisperName: { _ in "Whisper Turbo V3 small" }
        )

        XCTAssertEqual(unused.map(\.name), ["Parakeet v2", "Whisper Turbo V3 small"])
        // Allocated sizes round up to whole disk blocks.
        XCTAssertGreaterThanOrEqual(unused[0].bytes, 4_000_000)
        XCTAssertLessThan(unused[0].bytes, 4_100_000)
        XCTAssertGreaterThanOrEqual(unused[1].bytes, 1_500_000)

        let inUseWhisper = SpeechModelStorage.unusedModels(
            current: .whisper(filename: "ggml-large-v3-turbo-q5_0.bin"),
            parakeetFolders: [("v3", "Parakeet v3", v3), ("v2", "Parakeet v2", v2)],
            whisperDirectory: whisper,
            whisperName: { $0 }
        )
        XCTAssertEqual(Set(inUseWhisper.map(\.choice)), [.parakeet(version: "v2"), .parakeet(version: "v3")])
    }

    func testRemovingDeletesOnlyThatModel() throws {
        let v2 = folder.appendingPathComponent("parakeet-v2")
        let v3 = folder.appendingPathComponent("parakeet-v3")
        try write(1_000, to: v2.appendingPathComponent("a.bin"))
        try write(1_000, to: v3.appendingPathComponent("a.bin"))
        let unused = SpeechModelStorage.unusedModels(
            current: .parakeet(version: "v3"),
            parakeetFolders: [("v3", "Parakeet v3", v3), ("v2", "Parakeet v2", v2)],
            whisperDirectory: folder.appendingPathComponent("none"),
            whisperName: { $0 }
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
            current: .parakeet(version: "v3"), parakeetFolders: [], whisperDirectory: whisper, whisperName: { $0 }
        )
        XCTAssertEqual(unused.map(\.name), ["ggml-base.en.bin"])

        let folderPosingAsModel = SpeechModelStorage.InstalledModel(
            choice: .whisper(filename: "archive.bin"), name: "archive.bin",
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
        let saved = (prefs.selectedEngine, prefs.fluidAudioModelVersion, prefs.selectedWhisperModelPath)
        defer { (prefs.selectedEngine, prefs.fluidAudioModelVersion, prefs.selectedWhisperModelPath) = saved }
        prefs.selectedEngine = "fluidaudio"
        // Versions of their own: the host app's shared engine may hold the
        // real v3 for the whole run, which rightly hides it from the list.
        prefs.fluidAudioModelVersion = "scratch-v3"
        prefs.selectedWhisperModelPath = base.path
        let settings = SettingsViewModel(
            credentials: StoredCredentialStatus(bedrock: { false }, cleanup: { _ in false }),
            speechModelRoots: roots([("scratch-v3", "Parakeet v3", v3), ("scratch-v2", "Parakeet v2", v2)], whisper: whisper)
        )

        await settings.refreshUnusedSpeechModels()
        let confirmed = settings.unusedSpeechModels
        XCTAssertEqual(Set(confirmed.map(\.choice)), [
            .parakeet(version: "scratch-v2"), .whisper(filename: base.lastPathComponent),
            .whisper(filename: small.lastPathComponent), .whisper(filename: turbo.lastPathComponent)
        ], "Everything but the selected Parakeet v3")

        // While the confirmation is open: the small model starts a download,
        // the turbo file is replaced by another at the same path, and another
        // window switches Parakeet to v2.
        let smallInUse = SpeechModelChoice.whisper(filename: small.lastPathComponent)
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
            "\(SpeechModelChoice.whisper(filename: turbo.lastPathComponent)) \(SettingsViewModel.ModelsKept.Reason.changed)",
            "\(SpeechModelChoice.parakeet(version: "scratch-v2")) \(SettingsViewModel.ModelsKept.Reason.selected)"
        ], "Each refused model is reported with why, and only those")
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.path), "Unused and unchanged, so removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: small.path), "In use")
        XCTAssertTrue(FileManager.default.fileExists(atPath: turbo.path), "Not the file that was confirmed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: v2.path), "Selected since the list was shown")
        XCTAssertTrue(FileManager.default.fileExists(atPath: v3.path))
        XCTAssertEqual(prefs.selectedWhisperModelPath, whisper.appendingPathComponent(SpeechModelStorage.bundledWhisperFilename).path,
                       "The remembered Whisper model was the removed file, so it falls back to the bundled one")
        XCTAssertEqual(Set(settings.unusedSpeechModels.map(\.choice)), [
            .parakeet(version: "scratch-v3"), .whisper(filename: turbo.lastPathComponent)
        ], "Listed again after removal: v3 is unused now, the busy model is hidden")
        XCTAssertEqual(settings.availableModels.map(\.lastPathComponent), [small, turbo].map(\.lastPathComponent).sorted(),
                       "The Whisper picker lists the same folder and no longer offers the removed file")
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
        let saved = (prefs.selectedEngine, prefs.fluidAudioModelVersion)
        defer { (prefs.selectedEngine, prefs.fluidAudioModelVersion) = saved }
        prefs.selectedEngine = "fluidaudio"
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
    func testRemovingAnotherWhisperModelKeepsTheRememberedOne() async throws {
        let whisper = folder.appendingPathComponent("whisper")
        let remembered = whisper.appendingPathComponent("ggml-base.en.bin")
        let other = whisper.appendingPathComponent("ggml-small.en.bin")
        try writeWhisper(20_000, to: remembered)
        try writeWhisper(20_000, to: other)
        let prefs = AppPreferences.shared
        let saved = (prefs.selectedEngine, prefs.fluidAudioModelVersion, prefs.selectedWhisperModelPath)
        defer { (prefs.selectedEngine, prefs.fluidAudioModelVersion, prefs.selectedWhisperModelPath) = saved }
        prefs.selectedEngine = "fluidaudio"
        prefs.fluidAudioModelVersion = "v3"
        prefs.selectedWhisperModelPath = remembered.path
        let settings = SettingsViewModel(
            credentials: StoredCredentialStatus(bedrock: { false }, cleanup: { _ in false }),
            speechModelRoots: roots(whisper: whisper)
        )
        await settings.refreshUnusedSpeechModels()

        try await settings.removeUnusedSpeechModels(settings.unusedSpeechModels.filter { $0.choice == .whisper(filename: other.lastPathComponent) })

        XCTAssertFalse(FileManager.default.fileExists(atPath: other.path))
        XCTAssertEqual(prefs.selectedWhisperModelPath, remembered.path)
    }

    @MainActor
    func testAModelStaysInUseUntilTheLastOverlappingWorkEnds() {
        let model = SpeechModelChoice.whisper(filename: "ggml-in-use-test.bin")
        SpeechModelStorage.beginUse(model)
        SpeechModelStorage.beginUse(model)
        SpeechModelStorage.endUse(model)
        XCTAssertTrue(SpeechModelStorage.isInUse(model), "A cancelled download still unwinding keeps it")
        SpeechModelStorage.endUse(model)
        XCTAssertFalse(SpeechModelStorage.isInUse(model))
    }

    @MainActor
    func testTheConfirmationSaysWhichModelsCanBeDownloadedAgain() {
        let listed = SpeechModelStorage.InstalledModel(
            choice: .parakeet(version: "v2"), name: "Parakeet v2", location: folder, bytes: 443_000_000
        )
        let added = SpeechModelStorage.InstalledModel(
            choice: .whisper(filename: "ggml-my-own.bin"), name: "My own", location: folder, bytes: 100_000_000
        )

        let message = DictationSettingsView.removalMessage([listed, added])

        XCTAssertTrue(message.contains("Parakeet v2 can be downloaded again under Dictation, Download models."), message)
        XCTAssertTrue(message.contains("My own cannot be downloaded again from WorkFlow."), message)
    }
}

/// Opt-in probe of the approved plan's idle-memory bar (the installed app
/// idled at 98 MB before this work, and it must not grow): History
/// compression's observer, after a burst of History updates, holds no more
/// memory and does no work while nothing changes. Footprint and CPU time can
/// move without a code change, so it runs alone when compaction changes:
/// pass `TEST_RUNNER_WF_IDLE_PROBE=1` and `-only-testing` this class.
@MainActor
final class RecordingCompactionIdleTests: XCTestCase {
    private func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    /// Seconds since this test host process started.
    static func processAge() -> TimeInterval {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0 else { return 0 }
        let started = info.kp_proc.p_starttime
        return Date().timeIntervalSince1970 - (Double(started.tv_sec) + Double(started.tv_usec) / 1_000_000)
    }

    func testABurstOfHistoryUpdatesLeavesNoGrowthAndNoWorkAtIdle() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WF_IDLE_PROBE"] == "1", "Set TEST_RUNNER_WF_IDLE_PROBE=1")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowIdle-\(UUID().uuidString)")
        let directory = folder.appendingPathComponent("recordings")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try RecordingStore(
            database: DatabaseQueue(path: folder.appendingPathComponent("history.sqlite").path),
            recordingsDirectory: directory, cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        // Settled recordings too short to shrink: every pass must decide
        // again whether to read them, the costliest idle History there is.
        func addShortRecording() async throws -> Recording {
            let id = UUID()
            let fileName = AudioRecorder.recordingFileName(id: id)
            _ = try RecordingAudioCompressorTests.canonicalWAV(frames: 800, to: directory.appendingPathComponent(fileName))
            let recording = Recording(
                id: id, timestamp: Date(), fileName: fileName,
                transcription: "short", duration: 0.05, status: .completed, progress: 1
            )
            try await store.addRecordingSync(recording)
            return recording
        }
        var history: [Recording] = []
        for _ in 0..<50 { history.append(try await addShortRecording()) }
        let preferences = AppPreferences.shared
        let saved = preferences.compressRecordings
        defer { preferences.compressRecordings = saved }
        preferences.compressRecordings = true
        // This test host idle, before any compaction exists. With no test
        // code running, the host's footprint rose about 6.8 MB between 15 and
        // 18 s after launch on an M-series Mac; a baseline taken before that
        // charged it to compaction. It is taken once the host is 30 s old
        // and three readings 3 s apart agree within 256 KB.
        var readings: [UInt64] = []
        var hostSettled = false
        let settleDeadline = Date().addingTimeInterval(120)
        while !hostSettled, Date() < settleDeadline {
            try await Task.sleep(for: .seconds(3))
            readings = Array((readings + [FootprintSampler.footprint()]).suffix(3))
            hostSettled = Self.processAge() >= 30 && readings.count == 3
                && readings.max()! - readings.min()! < 256 * 1024
        }
        XCTAssertTrue(hostSettled, "The host's footprint held steady before the baseline")
        let baseline = readings.last!
        let quietStart = cpuSeconds()
        try await Task.sleep(for: .seconds(10))
        let quietCPU = cpuSeconds() - quietStart

        let compaction = RecordingCompaction(store: store, preferences: preferences, settleDelay: .milliseconds(200))
        await compaction.start()
        // A burst of History updates: half of History is deleted and replaced.
        for index in 0..<1_000 {
            if index % 40 == 0, history.count > 25 {
                try await store.deleteRecordingSync(history.removeFirst())
                history.append(try await addShortRecording())
            }
            NotificationCenter.default.post(name: RecordingStore.recordingsDidUpdateNotification, object: nil)
        }
        try await Task.sleep(for: .seconds(3))
        let idleStart = cpuSeconds()
        try await Task.sleep(for: .seconds(10))
        let idleCPU = cpuSeconds() - idleStart
        let after = FootprintSampler.footprint()

        let growth = Int64(after) - Int64(baseline)
        print("idle probe: footprint \(baseline) -> \(after) bytes (\(growth)); CPU over 10 s idle \(quietCPU) s before compaction, \(idleCPU) s after")
        XCTAssertLessThan(growth, 2_000_000, "Footprint after the burst, in bytes over the host before compaction existed")
        XCTAssertLessThan(idleCPU, quietCPU + 0.1, "CPU seconds over 10 s of idle, against the same idle before compaction existed")
        XCTAssertEqual(history.count, 50)
        XCTAssertEqual(compaction.staysUncompressed, Set(history.map(\.fileName)), "The skip list holds only recordings still in History")
    }
}

/// Opt-in probe of automatic compression on a History of real size: the pass
/// a launch starts, with nothing pressed, leaves every row as it was but for
/// its audio file, and every recording opens in the player and decodes to its
/// end at its old length, across a quit in the middle. It writes gigabytes
/// and takes minutes, so it runs alone when compaction changes: pass
/// `TEST_RUNNER_WF_COMPACTION_PROBE_DIR=<an empty folder>` and `-only-testing`
/// this class. `TEST_RUNNER_WF_COMPACTION_PROBE_WAVS` and `..._AACS` set how
/// many recordings are WAV and how many were compressed earlier.
///
/// The audio goes in that folder too, not in the folder this Mac's test runs
/// share, where another run's launch reconciliation would remove this one's
/// half-written copies: also pass
/// `TEST_RUNNER_WF_TEST_RECORDINGS_DIR=<that folder>/recordings`.
///
/// With `TEST_RUNNER_WF_COMPACTION_PROBE_KILL_AFTER=<n>` the test host kills
/// itself with SIGKILL once n recordings are compressed, as a crash or a
/// forced quit would end WorkFlow, and the run ends there, killed, having
/// written nothing. Run it again on the same folder without that variable:
/// it finds the History the first run left, finishes it and checks it
/// against the rows and audio recorded before the first pass. A run that
/// reaches the end leaves `report-<n>.json` in the folder, which says what it
/// found on starting: how many recordings the killed run had compressed and
/// what its kill left. A run that passes removes the History and its audio.
@MainActor
final class RecordingCompactionRealShapeTests: XCTestCase {
    private struct Manifest: Codable {
        var kinds: [String: RealShapedHistory.Kind]
        var before: HistoryAudit
    }

    private struct Report: Codable {
        var recordings: Int
        var audioBytesBefore: Int64
        /// What this run found on starting: recordings compressed by a run
        /// before it, and what its quit left in the folder.
        var compressedAtStart: Int
        var halfWrittenCopiesAtStart: Int
        var copiesBesideTheirWAVAtStart: Int
        var compressedByThisRun: Int
        var secondsUntilNothingWasLeft: Double
        var audioBytesAfter: Int64
        var problems: [String]
    }

    func testAHistoryOfRealSizeKeepsEveryRowAndPlaysEveryRecordingAcrossAQuit() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["WF_COMPACTION_PROBE_DIR"] else {
            throw XCTSkip("Set TEST_RUNNER_WF_COMPACTION_PROBE_DIR")
        }
        let folder = URL(fileURLWithPath: path)
        let directory = Recording.recordingsDirectory
        let ownDirectory = folder.appendingPathComponent("recordings")
        guard directory.standardizedFileURL.path == ownDirectory.standardizedFileURL.path else {
            return XCTFail("Set TEST_RUNNER_WF_TEST_RECORDINGS_DIR=\(ownDirectory.path) as well: the audio was going to \(directory.path)")
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try DatabaseQueue(path: folder.appendingPathComponent("history.sqlite").path)
        let store = try RecordingStore(
            database: database, recordingsDirectory: directory, cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        let manifestURL = folder.appendingPathComponent("manifest.json")
        let manifest: Manifest
        if let saved = try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL)) {
            manifest = saved
        } else {
            // A few months of daily dictation.
            let kinds = RealShapedHistory.realSize(
                wavs: environment["WF_COMPACTION_PROBE_WAVS"].flatMap(Int.init) ?? 3_000,
                aacs: environment["WF_COMPACTION_PROBE_AACS"].flatMap(Int.init) ?? 400
            )
            let built = try await RealShapedHistory.build(
                kinds, lengths: [1, 2, 3, 4, 5, 6, 8], in: store, directory: directory, scratch: folder
            )
            manifest = Manifest(kinds: built, before: try HistoryAudit.read(database, store: store))
            try JSONEncoder().encode(manifest).write(to: manifestURL, options: .atomic)
        }
        func files() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: directory.path)
                .filter { manifest.kinds[String($0.prefix(36))] != nil }
        }
        func compressed(_ names: [String]) -> [String] {
            names.filter { $0.hasSuffix(".m4a") && !$0.hasSuffix(RecordingAudioCompressor.partialSuffix) }
        }
        let rewritten = Set(manifest.kinds.filter { $0.value.isRewritten }.keys)
        let broken = Set(manifest.kinds.filter { !$0.value.isPlayable }.keys)
        XCTAssertEqual(Array(manifest.before.unplayable(except: broken).prefix(10)), [], "Before the first pass")
        let earlier = manifest.kinds.values.filter { $0 == .compressed }.count
        let found = try files()
        var report = Report(
            recordings: manifest.kinds.count,
            audioBytesBefore: manifest.before.audio.values.map(\.bytes).reduce(0, +),
            compressedAtStart: compressed(found).count - earlier,
            halfWrittenCopiesAtStart: found.filter { $0.hasSuffix(RecordingAudioCompressor.partialSuffix) }.count,
            copiesBesideTheirWAVAtStart: compressed(found).filter { found.contains(String($0.dropLast(3)) + "wav") }.count,
            compressedByThisRun: 0, secondsUntilNothingWasLeft: 0, audioBytesAfter: 0, problems: []
        )
        if let count = environment["WF_COMPACTION_PROBE_KILL_AFTER"].flatMap(Int.init) {
            let target = compressed(found).count + count
            Thread.detachNewThread {
                while true {
                    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
                    let done = names.filter {
                        manifest.kinds[String($0.prefix(36))] != nil && $0.hasSuffix(".m4a")
                            && !$0.hasSuffix(RecordingAudioCompressor.partialSuffix)
                    }.count
                    if done >= target {
                        // Into the next recording's encoding, wherever that is.
                        usleep(40_000)
                        kill(getpid(), SIGKILL)
                    }
                    usleep(20_000)
                }
            }
        }
        let preferences = AppPreferences.shared
        let saved = preferences.compressRecordings
        defer { preferences.compressRecordings = saved }
        preferences.compressRecordings = true
        let staying = Set(manifest.kinds.filter { $0.value.staysWAV }.map { "\($0.key).wav" })
        let started = ContinuousClock.now
        let compaction = RecordingCompaction(store: store, preferences: preferences)

        await compaction.start()

        let deadline = started + .seconds(3 * 3_600)
        while Set(try await store.compressibleFiles().map(\.fileName)) != staying {
            guard ContinuousClock.now < deadline else { return XCTFail("Recordings a pass rewrites were still WAV after three hours") }
            try await Task.sleep(for: .seconds(1))
        }
        let elapsed = ContinuousClock.now - started
        report.secondsUntilNothingWasLeft = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let after = try HistoryAudit.read(database, store: store)
        let left = try files()
        report.compressedByThisRun = compressed(left).count - compressed(found).count
        report.audioBytesAfter = left.map { RecordingAudioCompressor.fileSize(directory.appendingPathComponent($0)) }.reduce(0, +)
        report.problems = after.problems(since: manifest.before, rewritten: rewritten, directory: directory, files: left)
            + after.unplayable(except: broken)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let earlierReports = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("report-") }.count
        try encoder.encode(report).write(to: folder.appendingPathComponent("report-\(earlierReports + 1).json"))

        XCTAssertEqual(Array(report.problems.prefix(10)), [])
        XCTAssertEqual(compressed(left).count, rewritten.count + earlier, "Every finished recording is AAC")
        guard report.problems.isEmpty else { return }
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.removeItem(at: manifestURL)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("history.sqlite"))
    }
}

/// Renders History storage offscreen, so the rows Settings shows can be read
/// back.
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

    /// Compression needs no button: the Uncompressed recordings row and its
    /// Convert… button are gone.
    func testHistoryStorageShowsCompressionAsOneSwitchWithNothingToConvert() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowStorageRender-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = try RecordingStore(
            database: DatabaseQueue(path: folder.appendingPathComponent("history.sqlite").path),
            recordingsDirectory: folder, cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        self.store = store
        let view = SettingsGroup(title: "History storage") {
            RecordingStorageSettingsView(store: store, compaction: RecordingCompaction(store: store, preferences: .shared))
        }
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
        let (host, window, texts) = AccessibilityTree.withSwiftUITree { () -> (NSView, NSWindow, [String]) in
            let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme))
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
                if texts.contains("Delete old recordings") { break }
            }
            return (host, window, texts)
        }
        defer { window.contentView = nil }
        for row in ["Recordings on disk", "Compress recordings", "Delete old recordings"] {
            XCTAssertTrue(texts.contains(row), "\(row) in \(texts)")
        }
        XCTAssertEqual(texts.filter { $0.localizedCaseInsensitiveContains("convert") || $0.localizedCaseInsensitiveContains("uncompressed") }, [])
        XCTAssertFalse(window.isVisible)
        if let directory = ProcessInfo.processInfo.environment["WORKFLOW_RENDER_DIR"] {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("history-storage-\(scheme == .dark ? "dark" : "light").png"))
        }
    }
}
