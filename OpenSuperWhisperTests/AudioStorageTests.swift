import AppKit
import AVFoundation
import FluidAudio
import GRDB
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

// Intent, from the approved space-saver plan: keep recordings as AAC without
// ever deleting a transcript, convert older recordings with their count and
// size shown, and remove unused speech models with their size.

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

/// A private on-disk History whose audio lives in the test host's own
/// recordings folder, the folder `Recording.url` and playback read, so the
/// production paths are exercised. Playback goes through a real
/// `AudioRecorder` on scripted hardware, wired to History as the app wires
/// it. Each test removes only the files of the rows it made.
@MainActor
final class RecordingCompressionStoreTests: XCTestCase {
    private var folder: URL!
    private var store: RecordingStore!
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
        return try RecordingStore(
            database: DatabaseQueue(path: folder.appendingPathComponent("history.sqlite").path),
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

        let candidates = try await store.compressibleRecordings()
        XCTAssertEqual(candidates.map(\.transcription), ["playing"])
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
        let saved = (preferences.compressRecordings, preferences.compressRecordingsSince)
        defer { (preferences.compressRecordings, preferences.compressRecordingsSince) = saved }
        preferences.compressRecordings = true
        preferences.compressRecordingsSince = Date().addingTimeInterval(-3_600)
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

    func testANewerCountIsNotReplacedByAnOlderOne() async throws {
        try await addRow("first", daysAgo: 10)
        let compaction = RecordingCompaction(store: store, preferences: .shared)

        let older = compaction.refreshEstimate()
        try await addRow("second", daysAgo: 9)
        let newer = compaction.refreshEstimate()
        await older.value
        await newer.value

        XCTAssertEqual(compaction.estimate?.count, 2)
        XCTAssertFalse(compaction.estimateFailed)
    }

    func testABurstOfHistoryUpdatesReadsHistoryOnceAndShowsTheCurrentCount() async throws {
        try await addRow("first", daysAgo: 10)
        let compaction = RecordingCompaction(store: store, preferences: .shared, estimateDelay: .seconds(2))

        // Settings refreshes on every History update; a dictation posts many.
        for _ in 0..<100 { compaction.refreshEstimate() }
        try await addRow("second", daysAgo: 9)
        await compaction.refreshEstimate().value

        XCTAssertEqual(compaction.estimateScans, 1)
        XCTAssertEqual(compaction.estimate?.count, 2)
    }

    /// The Settings flow: the count is shown, Convert… fixes it, History
    /// changes while the confirmation is open, then Convert is pressed.
    func testConvertingRewritesExactlyTheRecordingsShownAndReportsEachOutcome() async throws {
        for index in 0..<3 {
            try await addRow("dictation \(index)", daysAgo: Double(10 + index))
        }
        let broken = folder.appendingPathComponent("broken-source.wav")
        try Data("RIFF\u{0}\u{0}\u{0}\u{0}WAVEnot audio".utf8).write(to: broken)
        let brokenRow = try await addRow("unreadable audio", daysAgo: 5, audio: broken)
        // A twentieth of a second: its WAV (1.6 kB) is smaller than an AAC
        // container alone.
        let short = try RecordingAudioCompressorTests.canonicalWAV(frames: 800, to: folder.appendingPathComponent("short.wav"))
        let shortRow = try await addRow("short", daysAgo: 4, audio: short)
        let before = try await rows().map(\.transcription).sorted()
        let compaction = RecordingCompaction(store: store, preferences: .shared)

        await compaction.refreshEstimate().value
        let shown = try XCTUnwrap(compaction.estimate)
        XCTAssertEqual(shown.count, 3)
        XCTAssertEqual(shown.bytes, 3 * 352_078)
        // 11 s at 48 kbps is 66,000 bytes, plus 2,600 for the container.
        XCTAssertEqual(shown.estimatedBytes, 3 * (66_000 + 2_600))
        XCTAssertEqual(shown.keptUncompressed, 2, "The unreadable and the short recording stay WAV")
        XCTAssertEqual(compaction.confirmConversion(), shown)

        // While the confirmation is open: one counted row is deleted, one new
        // row arrives, and History's updates count again.
        let stored = try await store.recording(try XCTUnwrap(shown.candidates.first).id)
        let deleted = try XCTUnwrap(stored)
        try await store.deleteRecordingSync(deleted)
        let arrived = try await addRow("arrived after the count", daysAgo: 1)
        await compaction.refreshEstimate().value

        await compaction.convertConfirmed()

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
        let recounted = try await eventually { compaction.estimate?.count == 1 }
        XCTAssertTrue(recounted, "Only the row that arrived later is left to convert")
    }

    /// Stop, as the storage view's Stop button calls it, pressed while the
    /// first confirmed recording is being converted.
    func testStoppingMidConversionFinishesOnlyTheRecordingInProgress() async throws {
        for index in 0..<3 {
            try await addRow("dictation \(index)", daysAgo: Double(10 + index))
        }
        let compaction = RecordingCompaction(store: store, preferences: .shared)
        await compaction.refreshEstimate().value
        let shown = try XCTUnwrap(compaction.confirmConversion())
        XCTAssertEqual(shown.count, 3)

        gate.arm()
        let converting = Task { await compaction.convertConfirmed() }
        try await gate.waitUntilHeld()
        compaction.stopConversion()
        gate.open()
        await converting.value

        XCTAssertEqual(compaction.conversion.total, 3)
        XCTAssertEqual(compaction.conversion.done, 1)
        XCTAssertEqual(compaction.conversion.converted, 1)
        XCTAssertFalse(compaction.conversion.isRunning)
        let byID = Dictionary(uniqueKeysWithValues: try await rows().map { ($0.id, $0) })
        let first = shown.candidates[0]
        XCTAssertEqual(byID[first.id]?.fileName, "\(first.id.uuidString).m4a", "The one in progress finished")
        for later in shown.candidates.dropFirst() {
            XCTAssertEqual(byID[later.id]?.fileName, later.fileName, "Not started, so still WAV")
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(later.fileName)), try Data(contentsOf: jfk))
        }
        XCTAssertEqual(Set(byID.values.map(\.transcription)), ["dictation 0", "dictation 1", "dictation 2"])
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
        let saved = (preferences.compressRecordings, preferences.compressRecordingsSince)
        defer { (preferences.compressRecordings, preferences.compressRecordingsSince) = saved }
        preferences.compressRecordings = true
        preferences.compressRecordingsSince = .distantPast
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
        // A burst of History updates with Settings' count open: half of
        // History is deleted and replaced, and the count refreshes as the
        // storage view refreshes it on each update.
        for index in 0..<1_000 {
            if index % 40 == 0, history.count > 25 {
                try await store.deleteRecordingSync(history.removeFirst())
                history.append(try await addShortRecording())
            }
            NotificationCenter.default.post(name: RecordingStore.recordingsDidUpdateNotification, object: nil)
            compaction.refreshEstimate()
        }
        await compaction.refreshEstimate().value
        try await Task.sleep(for: .seconds(3))
        let idleStart = cpuSeconds()
        try await Task.sleep(for: .seconds(10))
        let idleCPU = cpuSeconds() - idleStart
        let after = FootprintSampler.footprint()

        let growth = Int64(after) - Int64(baseline)
        print("idle probe: footprint \(baseline) -> \(after) bytes (\(growth)); CPU over 10 s idle \(quietCPU) s before compaction, \(idleCPU) s after")
        XCTAssertLessThan(growth, 2_000_000, "Footprint after the burst, in bytes over the host before compaction existed")
        XCTAssertLessThan(idleCPU, quietCPU + 0.1, "CPU seconds over 10 s of idle, against the same idle before compaction existed")
        XCTAssertEqual(compaction.estimate?.count, 0)
        XCTAssertEqual(compaction.estimate?.keptUncompressed, 50, "Short recordings stay WAV")
        XCTAssertEqual(compaction.staysUncompressed, Set(history.map(\.fileName)), "The skip list holds only recordings still in History")
    }
}

/// Renders History storage offscreen over a private on-disk History, so the
/// count and size Settings shows before converting can be read back.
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

    func testUncompressedRecordingsShowTheirCountAndSize() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowStorageRender-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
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
        self.store = store
        // The count is made by a main-actor task, which the synchronous render
        // below never lets run, so it is counted here first.
        let compaction = RecordingCompaction(store: store, preferences: .shared)
        await compaction.refreshEstimate().value
        let view = SettingsGroup(title: "History storage") {
            RecordingStorageSettingsView(store: store, compaction: compaction)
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
                if texts.contains(where: { $0.hasPrefix("3 recordings") }) { break }
            }
            return (host, window, texts)
        }
        defer { window.contentView = nil }
        XCTAssertTrue(texts.contains("3 recordings, 1.1 MB; about 206 KB as AAC."), "\(texts)")
        XCTAssertFalse(window.isVisible)
        if let directory = ProcessInfo.processInfo.environment["WORKFLOW_RENDER_DIR"] {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("history-storage-\(scheme == .dark ? "dark" : "light").png"))
        }
    }
}
