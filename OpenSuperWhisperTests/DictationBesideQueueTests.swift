import AVFoundation
import FluidAudio
import GRDB
import XCTest
@testable import OpenSuperWhisper

/// The ask: a shortcut dictation stopped while a saved meeting is being
/// transcribed is transcribed and pasted at once, instead of waiting and
/// going only to History.
///
/// The speech engine and the microphone are scripted, so each recognition
/// ends only when the test releases it and no microphone is opened. The
/// service, the queue, the capsule and History are the app's own; pasting
/// is read at the capsule's delivery call.
@MainActor
final class DictationBesideQueueTests: XCTestCase {
    private var scratch: URL!
    private var historyAudio: [URL] = []

    override func setUp() async throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-beside-queue-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for url in historyAudio { try? FileManager.default.removeItem(at: url) }
        historyAudio = []
        try? FileManager.default.removeItem(at: scratch)
    }

    func testTheCapsuleRecordsAndPastesWhileAMeetingIsTranscribed() async throws {
        let meetingEntered = expectation(description: "The meeting reached the engine")
        let dictationEntered = expectation(description: "The dictation reached the engine beside it")
        let meetingAudio = scratch.appendingPathComponent("standup.wav")
        try writeSilentWAV(to: meetingAudio, seconds: 2)
        let engine = ControlledTranscriptionEngine { url in
            (url.lastPathComponent == "standup.wav" ? meetingEntered : dictationEntered).fulfill()
        }
        let service = TranscriptionService(engine: engine)
        let store = try BesideQueueFixtures.store(recordingsDirectory: scratch)
        let queue = TranscriptionQueue(
            transcriptionService: service, recordingStore: store, cleanupPipeline: BesideQueueFixtures.localPipeline()
        )
        await queue.addFileToQueue(url: meetingAudio, title: "Standup", mode: .meeting)
        await fulfillment(of: [meetingEntered], timeout: 5)
        let meetingInEngine = try XCTUnwrap(engine.enteredURLs.first)

        let microphones = MicrophoneService.shared
        let savedMicrophone = microphones.currentMicrophone
        microphones.currentMicrophone = MainWindowFixtures.microphone
        defer { microphones.currentMicrophone = savedMicrophone }
        let hardware = ScriptedRecordingHardware()
        let recorder = AudioRecorder(hardware: hardware, temporaryDirectory: scratch, stopTail: 0.05)
        var pasted: [String] = []
        let capsule = IndicatorViewModel(
            latestDictationGate: LatestDictationGate(),
            transcriptionService: service,
            recordingStore: store,
            cleanupPipeline: BesideQueueFixtures.localPipeline(),
            delivery: { text in
                pasted.append(text)
                return .pasteSent
            }
        )
        defer { capsule.cleanup() }
        capsule.recorder = recorder

        capsule.startRecording()
        XCTAssertEqual(capsule.state, .recording, "The shortcut records while the meeting is transcribed")
        await wait("the dictation's microphone to open") { recorder.isRecording }
        try XCTUnwrap(hardware.captures.first).feed(seconds: 1)
        capsule.startDecoding()
        XCTAssertEqual(capsule.state, .decoding, "The stop goes to recognition, not to the queue")

        await fulfillment(of: [dictationEntered], timeout: 5)
        engine.finish(try XCTUnwrap(engine.enteredURLs.last), text: "send the notes to the team")
        await wait("the dictation to be pasted") { !pasted.isEmpty }
        XCTAssertEqual(pasted, ["send the notes to the team"])
        XCTAssertTrue(queue.isProcessing, "The meeting was still being transcribed when the dictation was pasted")
        XCTAssertEqual(service.progress, 0, "The held meeting's progress is not moved by the dictation")

        let dictation = try await row(in: store) { $0.mode == .dictation && !$0.isPending }
        XCTAssertEqual(dictation.status, .completed)
        XCTAssertEqual(dictation.transcription, "send the notes to the team")
        let source = try await store.dictationSource(for: dictation.id)
        XCTAssertEqual(source?.disposition, .pasteSent)
        let meetingWhilePasted = try await row(in: store) { $0.mode == .meeting }
        XCTAssertTrue(meetingWhilePasted.isPending)
        XCTAssertNil(meetingWhilePasted.sourceFileName, "Its row shows the meeting's title, not its audio file's name")

        engine.finish(meetingInEngine, text: "we agreed to ship on friday")
        await wait("the meeting to finish") { !queue.isProcessing }
        let meeting = try await row(in: store) { $0.mode == .meeting }
        XCTAssertEqual(meeting.status, .completed)
        XCTAssertEqual(meeting.transcription, "we agreed to ship on friday")
        XCTAssertEqual(meeting.title, "Standup")
    }

    private func row(in store: RecordingStore, where predicate: (Recording) -> Bool) async throws -> Recording {
        for _ in 0..<500 {
            if let row = try await store.fetchRecordings(limit: 10, offset: 0).first(where: predicate) {
                if !historyAudio.contains(row.url) { historyAudio.append(row.url) }
                return row
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return try XCTUnwrap(nil as Recording?, "History holds the row")
    }

    private func wait(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(condition(), "Timed out waiting for \(what)", file: file, line: line)
    }
}

/// The same ask with the real speech models: the repository's `jfk.wav`,
/// repeated, is the meeting in the queue, and one copy is the dictation.
///
/// The queue, the service, the capsule's finish and History are the app's
/// own. The audio comes from files, not a microphone, and pasting is read
/// at the capsule's delivery call. Parakeet is loaded from files already
/// on this Mac, in place, and nothing is downloaded. Set
/// `TEST_RUNNER_WF_BENCH_OUT` to keep a log of each run.
@MainActor
final class DictationBesideMeetingModelTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    /// What `jfk.wav` says, as `words(in:)` gives it.
    private static let clipWords =
        "and so my fellow americans ask not what your country can do for you ask what you can do for your country"
    /// The clip says "country" twice, so a transcript of the whole meeting
    /// says it at least that often per clip.
    private static let countriesPerClip = 2
    private var scratch: URL!
    private var cleanup: [URL] = []

    override func setUp() async throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-beside-meeting-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for url in cleanup { try? FileManager.default.removeItem(at: url) }
        cleanup = []
        try? FileManager.default.removeItem(at: scratch)
    }

    /// Whisper on the repository's tiny English model, with a meeting of
    /// about five and a half minutes. The tiny model repeats itself on a
    /// looped clip, so the meeting's transcript is compared with the one
    /// the same model gives that file with nothing beside it.
    func testWhisperPastesADictationWhileItTranscribesAMeeting() async throws {
        let engine = WhisperEngine()
        try engine.load(modelPath: Self.root.appendingPathComponent("ggml-tiny.en.bin").path)
        let meeting = try meetingAudio(clips: 30)
        let alone = try await engine.transcribeAudio(url: meeting, settings: Settings())
        XCTAssertTrue(Self.words(in: alone).hasPrefix(Self.clipWords), String(alone.prefix(200)))
        XCTAssertGreaterThanOrEqual(Self.countries(in: alone), 30 * Self.countriesPerClip)
        let beside = try await pastesADictationWhileTheMeetingIsTranscribed(engine: engine, meeting: meeting, log: "whisper")
        XCTAssertEqual(beside, alone)
    }

    /// Parakeet v3, the default model, with a meeting of about eighteen
    /// minutes, which its piece-by-piece path recognizes. Skipped unless
    /// the model is already on this Mac.
    func testParakeetPastesADictationWhileItTranscribesAMeeting() async throws {
        let transcript = try await pastesADictationWhileTheMeetingIsTranscribed(
            engine: try await parakeet(), meeting: try meetingAudio(clips: 98), log: "parakeet"
        )
        XCTAssertEqual(Self.words(in: transcript), Self.clipWords(times: 98))
    }

    /// Parakeet v3 with a meeting over twenty minutes, which takes its
    /// long-form path on the engine's first recognizer. That path does not
    /// give the looped clip back word for word, so the meeting's transcript
    /// is compared with the one the same model gives that file with
    /// nothing beside it.
    func testParakeetPastesADictationWhileItTranscribesALongMeeting() async throws {
        let engine = try await parakeet()
        let meeting = try meetingAudio(clips: 115)
        let alone = try await engine.transcribeAudio(url: meeting, settings: Settings())
        XCTAssertTrue(Self.words(in: alone).hasPrefix(Self.clipWords), String(alone.prefix(200)))
        XCTAssertGreaterThanOrEqual(Self.countries(in: alone), 115 * Self.countriesPerClip)
        let beside = try await pastesADictationWhileTheMeetingIsTranscribed(
            engine: engine, meeting: meeting, log: "parakeet-long-form"
        )
        XCTAssertEqual(beside, alone)
    }

    /// Deleting a meeting from History while it is transcribed stops
    /// whisper through the engine's cancel. The cancel is sent here as the
    /// dictation the ask wants pasted starts beside the meeting, and it
    /// stays set until the next queued recognition, so a dictation that
    /// read it would stop. Cancelling at a chosen point inside the
    /// dictation's decoding is not shown: the engine reports none.
    func testWhispersCancelOfTheMeetingDoesNotStopADictationStartingBesideIt() async throws {
        let engine = WhisperEngine()
        try engine.load(modelPath: Self.root.appendingPathComponent("ggml-tiny.en.bin").path)
        let meeting = try meetingAudio(clips: 30)
        let dictation = Self.root.appendingPathComponent("jfk.wav")
        let underway = expectation(description: "Whisper is decoding the meeting")
        underway.assertForOverFulfill = false
        engine.onProgressUpdate = { progress in if progress > 0.10 { underway.fulfill() } }

        let meetingResult = Task { try await engine.transcribeAudio(url: meeting, settings: Settings()) }
        await fulfillment(of: [underway], timeout: 120)
        let dictationResult = Task { try await engine.transcribeLiveAudio(url: dictation, settings: Settings()) }
        engine.cancelTranscription()

        let words = try await dictationResult.value
        XCTAssertEqual(Self.words(in: words), Self.clipWords)
        do {
            _ = try await meetingResult.value
            XCTFail("The cancelled meeting still returned a transcript")
        } catch {}
    }

    // MARK: The shared run

    /// Returns the meeting's transcript as History holds it.
    private func pastesADictationWhileTheMeetingIsTranscribed(
        engine: any TranscriptionEngine, meeting meetingFile: URL, log name: String
    ) async throws -> String {
        var log: [String] = []
        let started = ContinuousClock.now
        func note(_ line: String) {
            log.append(String(format: "%7.2f s  ", SpeakingEfficiency.seconds(started.duration(to: .now))) + line)
        }

        let service = TranscriptionService(engine: engine)
        let store = try BesideQueueFixtures.store(recordingsDirectory: scratch)
        let queue = TranscriptionQueue(
            transcriptionService: service, recordingStore: store, cleanupPipeline: BesideQueueFixtures.localPipeline()
        )
        let meetingSeconds = await AudioUtil.audioDuration(url: meetingFile)
        note("meeting file: \(String(format: "%.1f", meetingSeconds)) s of audio, the 11 s clip end to end")
        await queue.addFileToQueue(url: meetingFile, title: "Meeting", mode: .meeting)
        // Past 10% the model itself is decoding the meeting on both engines.
        await wait("the model to be decoding the meeting", timeout: 180) { service.progress > 0.10 }
        note("meeting is being transcribed, progress \(String(format: "%.2f", service.progress))")

        var pasted: [(text: String, meetingStillTranscribing: Bool, progress: Float)] = []
        let gate = LatestDictationGate()
        let capsule = IndicatorViewModel(
            latestDictationGate: gate,
            transcriptionService: service,
            recordingStore: store,
            cleanupPipeline: BesideQueueFixtures.localPipeline(),
            delivery: { text in
                pasted.append((text, queue.isProcessing && service.isTranscribing(in: .queue), service.progress))
                return .pasteSent
            }
        )
        defer { capsule.cleanup() }
        note("dictation stopped: one clip, 11.0 s of audio")
        let stopped = ContinuousClock.now
        await capsule.finishDictation(
            audioAt: try dictationAudio(), generation: gate.begin(), recordingStartedAt: Date(), stoppedAt: stopped
        )
        let delivery = try XCTUnwrap(pasted.first, "The dictation reached paste delivery")
        note("dictation pasted \(String(format: "%.2f", SpeakingEfficiency.seconds(stopped.duration(to: .now)))) s after its stop, "
            + "meeting still transcribing: \(delivery.meetingStillTranscribing), meeting progress \(String(format: "%.2f", delivery.progress))")
        note("dictation text: \(delivery.text)")
        XCTAssertEqual(pasted.count, 1)
        XCTAssertEqual(Self.words(in: delivery.text), Self.clipWords)
        XCTAssertTrue(delivery.meetingStillTranscribing, "The dictation was pasted while the meeting was still being transcribed")

        let dictation = try await row(in: store) { $0.mode == .dictation && !$0.isPending }
        XCTAssertEqual(dictation.status, .completed)
        let source = try await store.dictationSource(for: dictation.id)
        XCTAssertEqual(source?.disposition, .pasteSent)

        await wait("the meeting to finish", timeout: 600) { !queue.isProcessing }
        let meeting = try await row(in: store) { $0.mode == .meeting }
        note("meeting finished: status \(meeting.status), \(Self.words(in: meeting.transcription).split(separator: " ").count) words, "
            + "\(meeting.transcription.count) characters")
        note("meeting text begins: \(meeting.transcription.prefix(160))")
        XCTAssertEqual(meeting.status, .completed)

        if let out = ProcessInfo.processInfo.environment["WF_BENCH_OUT"] {
            try (log.joined(separator: "\n") + "\n").write(
                to: URL(fileURLWithPath: out).appendingPathComponent("dictation-beside-meeting-\(name).log"),
                atomically: true, encoding: .utf8
            )
        }
        return meeting.transcription
    }

    /// The words of `text` in lower case with one space between them.
    private static func words(in text: String) -> String {
        text.lowercased().split { !$0.isLetter }.joined(separator: " ")
    }

    private static func countries(in text: String) -> Int {
        words(in: text).split(separator: " ").filter { $0 == "country" }.count
    }

    private static func clipWords(times: Int) -> String {
        Array(repeating: clipWords, count: times).joined(separator: " ")
    }

    /// Parakeet v3 from its files on this Mac: a private copy named in
    /// `TEST_RUNNER_WF_PARAKEET_DIR`, else FluidAudio's cache. The files are
    /// only read, so a failed load changes nothing and fetches nothing.
    private func parakeet() async throws -> FluidAudioEngine {
        let directory = ParakeetFixture.directory ?? AsrModels.defaultCacheDirectory(for: .v3)
        try XCTSkipUnless(
            AsrModels.modelsExist(at: directory, version: .v3),
            "Parakeet v3 must already be on this Mac; this test never downloads it"
        )
        let engine = FluidAudioEngine(modelVersion: "v3", booster: nil)
        try await engine.load(try AsrModels.loadLocal(from: directory, version: .v3))
        return engine
    }

    /// `jfk.wav` end to end `clips` times, as one saved meeting.
    private func meetingAudio(clips: Int) throws -> URL {
        let clip = try AVAudioFile(forReading: Self.root.appendingPathComponent("jfk.wav"))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: clip.processingFormat, frameCapacity: AVAudioFrameCount(clip.length)))
        try clip.read(into: buffer)
        let url = scratch.appendingPathComponent("meeting-\(clips)-clips.wav")
        // AVAudioFile writes its header on deinit, so the file is closed before use.
        try {
            let meeting = try AVAudioFile(forWriting: url, settings: clip.fileFormat.settings)
            for _ in 0..<clips { try meeting.write(from: buffer) }
        }()
        return url
    }

    /// `jfk.wav` copied where the recorder leaves a dictation it just stopped.
    private func dictationAudio() throws -> URL {
        try FileManager.default.createDirectory(at: AudioRecorder.temporaryRecordingsDirectory, withIntermediateDirectories: true)
        let url = AudioRecorder.temporaryRecordingsDirectory.appendingPathComponent("beside-meeting-\(UUID().uuidString).wav")
        try FileManager.default.copyItem(at: Self.root.appendingPathComponent("jfk.wav"), to: url)
        cleanup.append(url)
        return url
    }

    private func row(in store: RecordingStore, where predicate: (Recording) -> Bool) async throws -> Recording {
        for _ in 0..<500 {
            if let row = try await store.fetchRecordings(limit: 10, offset: 0).first(where: predicate) {
                if !cleanup.contains(row.url) { cleanup.append(row.url) }
                return row
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return try XCTUnwrap(nil as Recording?, "History holds the row")
    }

    private func wait(_ what: String, timeout: TimeInterval, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(condition(), "Timed out waiting for \(what)", file: file, line: line)
    }
}

@MainActor
enum BesideQueueFixtures {
    /// A History of its own, in memory, that never measures speech.
    static func store(recordingsDirectory: URL) throws -> RecordingStore {
        try RecordingStore(
            database: DatabaseQueue(),
            recordingsDirectory: recordingsDirectory,
            cancelQueuedRecording: { _ in },
            stopPlayback: { _ in },
            speechDetector: FixedSpeechDetector()
        )
    }

    /// Cleanup switched off, so the pasted text is the recognized text.
    static func localPipeline() -> TranscriptCleanupPipeline {
        TranscriptCleanupPipeline(
            isEnabled: { false },
            vocabularyProvider: { [] },
            appRuleProvider: { _ in nil },
            bedrockBudgetProvider: { nil },
            filterProvider: { .builtIn(.everyday) },
            failureRecorder: { _ in }
        )
    }
}
