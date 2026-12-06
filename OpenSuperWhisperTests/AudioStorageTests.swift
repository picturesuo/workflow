import AppKit
import AVFoundation
import GRDB
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

// Intent, from the approved space-saver plan: keep recordings as AAC without
// ever deleting a transcript, convert older recordings with their count and
// size shown, and remove unused speech models with their size.

private let repositoryRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
/// The repository's public 11 s, 16 kHz mono speech sample: 176,000 frames.
private let jfk = repositoryRoot.appendingPathComponent("jfk.wav")

final class RecordingAudioCompressorTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowCompressor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testSpeechBecomesAACAboutASeventhOfTheSizeWithEverySampleFrame() throws {
        let source = folder.appendingPathComponent("take.wav")
        try FileManager.default.copyItem(at: jfk, to: source)
        let destination = folder.appendingPathComponent("take.m4a")

        let outcome = try RecordingAudioCompressor.compress(source, to: destination)

        guard case .compressed(let before, let after) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(before, 352_078)
        // 11 s at 32 kbps is 44,000 bytes of audio, plus the container.
        XCTAssertLessThan(after, 50_000)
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
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 4, interleaved: false)!
        do {
            let file = try AVAudioFile(forWriting: source, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 4,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            ], commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000)!
            buffer.frameLength = 16_000
            try file.write(from: buffer)
        }
        XCTAssertEqual(try RecordingAudioCompressor.compress(source, to: folder.appendingPathComponent("four.m4a")), .skipped)
    }

    func testAFileTooShortForAACToBeSmallerStaysWAV() throws {
        // A twentieth of a second: 1,644 bytes of WAV.
        let source = try SpeechAudioReaderTests.write(
            [[Float](repeating: 0.1, count: 800)], to: folder.appendingPathComponent("blip.wav")
        )
        let destination = folder.appendingPathComponent("blip.m4a")

        XCTAssertEqual(try RecordingAudioCompressor.compress(source, to: destination), .skipped)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["blip.wav"])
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
/// minutes. Skips unless Parakeet v3 is already cached.
final class CompressedMeetingRecognitionTests: XCTestCase {
    func testParakeetHearsTheStartAndEndOfALongAACMeeting() async throws {
        let modelDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models/parakeet-tdt-0.6b-v3")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: modelDirectory.path), "The cached Parakeet v3 model is required")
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
        let saved = (prefs.fluidAudioModelVersion, prefs.whisperLanguage)
        defer { (prefs.fluidAudioModelVersion, prefs.whisperLanguage) = saved }
        prefs.fluidAudioModelVersion = "v3"
        prefs.whisperLanguage = "en"
        let engine = FluidAudioEngine()
        try await engine.initialize()

        let text = try await engine.transcribeAudio(url: meeting, settings: Settings()).lowercased()

        XCTAssertEqual(text.components(separatedBy: "do for you").count - 1, 2, text)
    }
}

/// Holds a compression after its copy is written and checked, before the row
/// is repointed, so a test can act inside that window.
private final class SwapGate: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private var held = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?

    /// Makes the next compression wait in the window.
    func arm() {
        lock.withLock { armed = true }
    }

    func holdIfArmed() async {
        guard lock.withLock({ armed }) else { return }
        await withCheckedContinuation { continuation in
            let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
                release = continuation
                held = true
                defer { waiter = nil }
                return waiter
            }
            waiting?.resume()
        }
    }

    func waitUntilHeld() async {
        await withCheckedContinuation { continuation in
            let ready: Bool = lock.withLock {
                if held { return true }
                waiter = continuation
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func open() {
        let released: CheckedContinuation<Void, Never>? = lock.withLock {
            defer { release = nil }
            return release
        }
        released?.resume()
    }
}

/// A private on-disk History whose audio lives in the test host's own
/// recordings folder, the folder `Recording.url` and playback read, so the
/// production paths are exercised. Each test removes only the files of the
/// rows it made.
@MainActor
final class RecordingCompressionStoreTests: XCTestCase {
    private var folder: URL!
    private var store: RecordingStore!
    private let gate = SwapGate()
    private var playing: Set<String> = []
    private var ids: [UUID] = []
    private var directory: URL { Recording.recordingsDirectory }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowCompressionHistory-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = try makeStore()
    }

    override func tearDown() async throws {
        gate.open()
        store = nil
        for file in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where ids.contains(where: { file.hasPrefix($0.uuidString) }) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(file))
        }
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeStore() throws -> RecordingStore {
        let gate = gate
        return try RecordingStore(
            database: DatabaseQueue(path: folder.appendingPathComponent("history.sqlite").path),
            recordingsDirectory: directory,
            cancelQueuedRecording: { _ in },
            stopPlayback: { _ in },
            isPlaying: { [unowned self] in playing.contains($0.lastPathComponent) },
            beforeCompressionSwap: { await gate.holdIfArmed() }
        )
    }

    @discardableResult
    private func addRow(
        _ text: String,
        status: RecordingStatus = .completed,
        daysAgo: Double = 0,
        audio: URL = jfk,
        measuring: Bool = false
    ) async throws -> Recording {
        let id = UUID()
        ids.append(id)
        let fileName = AudioRecorder.recordingFileName(id: id)
        try FileManager.default.copyItem(at: audio, to: directory.appendingPathComponent(fileName))
        let recording = Recording(
            id: id, timestamp: Date().addingTimeInterval(-daysAgo * 86_400), fileName: fileName,
            transcription: text, duration: 11, status: status, progress: status == .completed ? 1 : 0,
            sourceFileURL: directory.appendingPathComponent(fileName).path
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

    func testCompressingKeepsTheTranscriptAndPointsTheRowAtTheAACFile() async throws {
        let recording = try await addRow("And so my fellow Americans, ask not what your country can do for you.")

        let outcome = await store.compressAudio(of: recording)

        guard case .compressed = outcome else { return XCTFail("\(String(describing: outcome))") }
        let row = try XCTUnwrap(try await rows().first)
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
        playing = [playingRow.fileName]

        let candidates = try await store.compressibleRecordings()
        XCTAssertEqual(candidates.map(\.transcription), ["playing"])
        let playingOutcome = await store.compressAudio(of: playingRow)
        XCTAssertNil(playingOutcome)
        let queuedOutcome = await store.compressAudio(of: queued)
        XCTAssertNil(queuedOutcome, "A queued row's audio is about to be transcribed")
        XCTAssertEqual(try files(), [queued.fileName, measuring.fileName, playingRow.fileName].sorted())
        XCTAssertEqual(try await rows().map(\.fileName).sorted(), [queued.fileName, measuring.fileName, playingRow.fileName].sorted())
    }

    func testPlaybackStartedWhileTheCopyIsWrittenKeepsTheWAV() async throws {
        let recording = try await addRow("play me")
        gate.arm()
        let compression = Task { await store.compressAudio(of: recording) }
        await gate.waitUntilHeld()

        // The row is clicked after the encoder's first check of the player.
        playing = [recording.fileName]
        gate.open()

        let outcome = await compression.value
        XCTAssertNil(outcome)
        XCTAssertEqual(try files(), [recording.fileName])
        XCTAssertEqual(try await rows().first?.fileName, recording.fileName)
    }

    func testACopyLostAfterStagingLeavesTheRowAndWAV() async throws {
        let recording = try await addRow("keep me")
        gate.arm()
        let compression = Task { await store.compressAudio(of: recording) }
        await gate.waitUntilHeld()

        try FileManager.default.removeItem(at: directory.appendingPathComponent(aac(recording)))
        gate.open()

        let outcome = await compression.value
        XCTAssertNil(outcome)
        XCTAssertEqual(try files(), [recording.fileName])
        let row = try XCTUnwrap(try await rows().first)
        XCTAssertEqual(row.fileName, recording.fileName)
        XCTAssertEqual(row.transcription, "keep me")
    }

    func testARowDrawnBeforeCompressionPlaysTheAACCopy() async throws {
        let recording = try await addRow("drawn earlier")
        _ = await store.compressAudio(of: recording)

        // `recording` is the copy History drew before compression.
        XCTAssertNil(recording.playableAudioURL, "Its own paths name the removed WAV")
        XCTAssertEqual(store.committedPlayableAudioURL(for: recording.id)?.lastPathComponent, aac(recording))
    }

    // Regenerate, through the real queue and the bundled tiny Whisper model.

    private func makeQueue() throws -> TranscriptionQueue {
        let engine = WhisperEngine()
        try engine.load(modelPath: repositoryRoot.appendingPathComponent("ggml-tiny.en.bin").path)
        return TranscriptionQueue(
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
    }

    private func settled(_ id: UUID, queue: TranscriptionQueue) async throws -> Recording {
        for _ in 0..<1_000 {
            if let row = try await store.recording(id), !row.isPending, !queue.isProcessing { return row }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return try XCTUnwrap(try await store.recording(id))
    }

    func testRegenerateDuringCompressionKeepsTheWAVAndRecognizesIt() async throws {
        let recording = try await addRow("before regeneration")
        let queue = try makeQueue()
        gate.arm()
        let compression = Task { await store.compressAudio(of: recording) }
        await gate.waitUntilHeld()

        await queue.requeueRecording(recording)
        gate.open()

        let outcome = await compression.value
        XCTAssertNil(outcome, "A row claimed for Regenerate is not repointed")
        let row = try await settled(recording.id, queue: queue)
        XCTAssertEqual(row.status, .completed)
        XCTAssertTrue(row.transcription.lowercased().contains("ask not what your country can do for you"), row.transcription)
        XCTAssertEqual(row.fileName, recording.fileName)
        XCTAssertEqual(try files(), [recording.fileName])
    }

    func testRegenerateFromARowDrawnBeforeCompressionRecognizesTheAAC() async throws {
        let recording = try await addRow("before regeneration")
        let queue = try makeQueue()
        _ = await store.compressAudio(of: recording)

        await queue.requeueRecording(recording)

        let row = try await settled(recording.id, queue: queue)
        XCTAssertEqual(row.status, .completed)
        XCTAssertTrue(row.transcription.lowercased().contains("ask not what your country can do for you"), row.transcription)
        XCTAssertEqual(row.fileName, aac(recording))
        XCTAssertEqual(try files(), [aac(recording)])
    }

    // A quit in the middle of a compression.

    private func writeAAC(for recording: Recording) throws {
        let staging = folder.appendingPathComponent("staging.m4a")
        _ = try RecordingAudioCompressor.compress(jfk, to: staging)
        try FileManager.default.moveItem(at: staging, to: directory.appendingPathComponent(aac(recording)))
    }

    func testAQuitBeforeTheRowIsRepointedKeepsTheWAV() async throws {
        let recording = try await addRow("quit before repointing")
        try writeAAC(for: recording)

        await store.reconcileInterruptedCompressions()

        XCTAssertEqual(try files(), [recording.fileName])
        XCTAssertEqual(try await rows().first?.fileName, recording.fileName)
    }

    func testAQuitBeforeTheWAVIsRemovedKeepsTheAAC() async throws {
        let recording = try await addRow("quit before removing")
        _ = await store.compressAudio(of: recording)
        // The WAV as it was when the row was repointed and the app quit.
        try FileManager.default.copyItem(at: jfk, to: directory.appendingPathComponent(recording.fileName))

        await store.reconcileInterruptedCompressions()

        XCTAssertEqual(try files(), [aac(recording)])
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

    // Automatic compression and conversion.

    func testNewRecordingsAreCompressedAndOlderOnesWaitForConversion() async throws {
        let old = try await addRow("from last month", daysAgo: 30)
        let new = try await addRow("from today")
        let preferences = AppPreferences.shared
        let saved = (preferences.compressRecordings, preferences.compressRecordingsSince)
        defer { (preferences.compressRecordings, preferences.compressRecordingsSince) = saved }
        preferences.compressRecordings = true
        preferences.compressRecordingsSince = Date().addingTimeInterval(-3_600)
        let compaction = RecordingCompaction(store: store, preferences: preferences)

        await compaction.compressNewRecordings()

        let names = Dictionary(uniqueKeysWithValues: try await rows().map { ($0.transcription, $0.fileName) })
        XCTAssertEqual(names["from last month"], old.fileName)
        XCTAssertEqual(names["from today"], aac(new))

        preferences.compressRecordings = false
        let another = try await addRow("while off")
        await compaction.compressNewRecordings()
        XCTAssertTrue(try files().contains(another.fileName))
    }

    func testConvertingRewritesExactlyTheRecordingsShownAndReportsEachOutcome() async throws {
        for index in 0..<3 {
            try await addRow("dictation \(index)", daysAgo: Double(10 + index))
        }
        let broken = folder.appendingPathComponent("broken-source.wav")
        try Data("RIFF\u{0}\u{0}\u{0}\u{0}WAVEnot audio".utf8).write(to: broken)
        let brokenRow = try await addRow("unreadable audio", daysAgo: 5, audio: broken)
        // A twentieth of a second: its WAV (1.6 kB) is smaller than an AAC
        // container alone.
        let short = try SpeechAudioReaderTests.write(
            [[Float](repeating: 0.1, count: 800)], to: folder.appendingPathComponent("short.wav")
        )
        let shortRow = try await addRow("short", daysAgo: 4, audio: short)
        let before = try await rows().map(\.transcription).sorted()

        let estimate = try await store.compressionEstimate()
        XCTAssertEqual(estimate.count, 3)
        XCTAssertEqual(estimate.bytes, 3 * 352_078)
        XCTAssertEqual(estimate.estimatedBytes, 3 * (44_000 + 2_600))
        XCTAssertEqual(estimate.keptUncompressed, 2, "The unreadable and the short recording stay WAV")

        // After the count was shown: one counted row is deleted, one new row arrives.
        let deleted = try XCTUnwrap(estimate.candidates.first)
        try await store.deleteRecordingSync(deleted)
        let arrived = try await addRow("arrived after the count", daysAgo: 1)

        let compaction = RecordingCompaction(store: store, preferences: .shared)
        await compaction.convert(estimate.candidates)

        XCTAssertEqual(compaction.conversion.total, 3)
        XCTAssertEqual(compaction.conversion.done, 3)
        XCTAssertEqual(compaction.conversion.converted, 2)
        XCTAssertEqual(compaction.conversion.unavailable, 1)
        XCTAssertEqual(compaction.conversion.skipped, 0)
        XCTAssertFalse(compaction.conversion.isRunning)
        let after = try await rows()
        XCTAssertEqual(after.map(\.transcription).sorted(), (before.filter { $0 != deleted.transcription } + [arrived.transcription]).sorted())
        XCTAssertEqual(after.filter { $0.fileName.hasSuffix(".m4a") }.count, 2)
        XCTAssertEqual(after.first { $0.id == arrived.id }?.fileName, arrived.fileName, "Not counted, so not converted")
        XCTAssertEqual(after.first { $0.id == brokenRow.id }?.fileName, brokenRow.fileName)
        XCTAssertEqual(after.first { $0.id == shortRow.id }?.fileName, shortRow.fileName)
        for row in after {
            XCTAssertTrue(FileManager.default.fileExists(atPath: row.url.path), row.fileName)
        }
        let saved = 2 * 352_078 - (try after.filter { $0.fileName.hasSuffix(".m4a") }
            .map { Int64(try $0.url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
            .reduce(0, +))
        XCTAssertEqual(compaction.conversion.bytesSaved, saved)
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

        try SpeechModelStorage.remove(try XCTUnwrap(unused.first))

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
        XCTAssertThrowsError(try SpeechModelStorage.remove(folderPosingAsModel, parakeetFolders: []))
        XCTAssertTrue(FileManager.default.fileExists(atPath: whisper.appendingPathComponent("archive.bin/inside.txt").path))
        let unknownFolder = SpeechModelStorage.InstalledModel(
            choice: .parakeet(version: "v2"), name: "Parakeet v2", location: whisper, bytes: 10_000
        )
        XCTAssertThrowsError(try SpeechModelStorage.remove(unknownFolder, parakeetFolders: [("v2", "Parakeet v2", folder.appendingPathComponent("parakeet-v2"))]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: model.path))

        try SpeechModelStorage.remove(try XCTUnwrap(unused.first), parakeetFolders: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: model.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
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

        XCTAssertTrue(message.contains("Parakeet v2 can be downloaded again under Download models."), message)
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
        // 50 settled recordings too short to shrink: every pass must decide
        // again whether to read them, the costliest idle History there is.
        for _ in 0..<50 {
            let id = UUID()
            let fileName = AudioRecorder.recordingFileName(id: id)
            _ = try SpeechAudioReaderTests.write([[Float](repeating: 0.1, count: 800)], to: directory.appendingPathComponent(fileName))
            try await store.addRecordingSync(Recording(
                id: id, timestamp: Date(), fileName: fileName,
                transcription: "short", duration: 0.05, status: .completed, progress: 1
            ))
        }
        let preferences = AppPreferences.shared
        let saved = (preferences.compressRecordings, preferences.compressRecordingsSince)
        defer { (preferences.compressRecordings, preferences.compressRecordingsSince) = saved }
        preferences.compressRecordings = true
        preferences.compressRecordingsSince = .distantPast
        // What this test host spends idle with no compaction running.
        let quietStart = cpuSeconds()
        try await Task.sleep(for: .seconds(10))
        let quietCPU = cpuSeconds() - quietStart
        let compaction = RecordingCompaction(store: store, preferences: preferences, settleDelay: .milliseconds(200))
        await compaction.start()
        try await Task.sleep(for: .seconds(3))
        let baseline = FootprintSampler.footprint()

        for _ in 0..<1_000 {
            NotificationCenter.default.post(name: RecordingStore.recordingsDidUpdateNotification, object: nil)
        }
        try await Task.sleep(for: .seconds(3))
        let idleStart = cpuSeconds()
        try await Task.sleep(for: .seconds(10))
        let idleCPU = cpuSeconds() - idleStart
        let after = FootprintSampler.footprint()

        let growth = Int64(after) - Int64(baseline)
        print("idle probe: footprint \(baseline) -> \(after) bytes (\(growth)); CPU over 10 s idle \(quietCPU) s before, \(idleCPU) s after")
        XCTAssertLessThan(growth, 2_000_000, "Footprint after the burst, in bytes over the baseline")
        XCTAssertLessThan(idleCPU, quietCPU + 0.1, "CPU seconds over 10 s of idle, against the same idle before compaction started")
        XCTAssertEqual(try await store.compressibleRecordings().count, 50, "Short recordings stay WAV")
    }
}

/// Renders History storage offscreen over a private on-disk History, so the
/// count and size Settings shows before converting can be read back.
@MainActor
final class StorageSettingsRenderTests: XCTestCase {
    func testUncompressedRecordingsShowTheirCountAndSize() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowStorageRender-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try RecordingStore(
            database: DatabaseQueue(path: folder.appendingPathComponent("history.sqlite").path),
            recordingsDirectory: folder, cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        for index in 0..<3 {
            let id = UUID()
            let fileName = AudioRecorder.recordingFileName(id: id)
            try FileManager.default.copyItem(at: jfk, to: folder.appendingPathComponent(fileName))
            try await store.addRecordingSync(Recording(
                id: id, timestamp: Date().addingTimeInterval(-Double(index) * 86_400), fileName: fileName,
                transcription: "dictation \(index)", duration: 11, status: .completed, progress: 1
            ))
        }
        let view = SettingsGroup(title: "History storage") {
            RecordingStorageSettingsView(store: store, compaction: RecordingCompaction(store: store, preferences: .shared))
        }
        .frame(width: 560)
        .padding(20)

        for scheme in [ColorScheme.light, .dark] {
            let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme))
            let size = CGSize(width: 600, height: 330)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            window.contentView = host
            host.frame = NSRect(origin: .zero, size: size)
            var texts: [String] = []
            for _ in 0..<100 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                host.layoutSubtreeIfNeeded()
                texts = AccessibilityTree.withSwiftUITree { AccessibilityTree.labels(in: host, roles: [.staticText]) }
                if texts.contains(where: { $0.hasPrefix("3 recordings") }) { break }
            }
            XCTAssertTrue(texts.contains("3 recordings, 1.1 MB; about 140 KB as AAC."), "\(texts)")
            XCTAssertFalse(window.isVisible)
            if let directory = ProcessInfo.processInfo.environment["WORKFLOW_RENDER_DIR"] {
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("history-storage-\(scheme == .dark ? "dark" : "light").png"))
            }
        }
    }
}
