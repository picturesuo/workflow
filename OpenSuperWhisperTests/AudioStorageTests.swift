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
}

@MainActor
final class RecordingCompressionStoreTests: XCTestCase {
    private var folder: URL!
    private var store: RecordingStore!
    private var playing: Set<String> = []

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowCompressionHistory-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        store = try RecordingStore(
            database: DatabaseQueue(path: folder.appendingPathComponent("history.sqlite").path),
            recordingsDirectory: folder,
            cancelQueuedRecording: { _ in },
            stopPlayback: { _ in },
            isPlaying: { [unowned self] in playing.contains($0.lastPathComponent) }
        )
    }

    override func tearDown() async throws {
        store = nil
        try? FileManager.default.removeItem(at: folder)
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
        let fileName = AudioRecorder.recordingFileName(id: id)
        try FileManager.default.copyItem(at: audio, to: folder.appendingPathComponent(fileName))
        let recording = Recording(
            id: id, timestamp: Date().addingTimeInterval(-daysAgo * 86_400), fileName: fileName,
            transcription: text, duration: 11, status: status, progress: status == .completed ? 1 : 0,
            sourceFileURL: folder.appendingPathComponent(fileName).path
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

    private func files() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { !$0.hasPrefix("history.sqlite") }.sorted()
    }

    func testCompressingKeepsTheTranscriptAndPointsTheRowAtTheAACFile() async throws {
        let recording = try await addRow("And so my fellow Americans, ask not what your country can do for you.")

        let outcome = await store.compressAudio(of: recording)

        guard case .compressed = outcome else { return XCTFail("\(String(describing: outcome))") }
        let row = try XCTUnwrap(try await rows().first)
        XCTAssertEqual(row.transcription, "And so my fellow Americans, ask not what your country can do for you.")
        XCTAssertEqual(row.fileName, "\(recording.id.uuidString).m4a")
        XCTAssertEqual(row.sourceFileURL, folder.appendingPathComponent(row.fileName).path)
        XCTAssertEqual(try files(), [row.fileName])
        XCTAssertEqual(try AVAudioFile(forReading: folder.appendingPathComponent(row.fileName)).length, 176_000)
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

    func testARowRequeuedDuringCompressionKeepsItsWAVAndNoM4AIsLeft() async throws {
        let recording = try await addRow("regenerate me")
        // Regenerate marks the row pending after the pass read it.
        await store.updateRecordingStatusOnly(recording.id, progress: 0, status: .pending, isRegeneration: true)

        let outcome = await store.compressAudio(of: recording)

        XCTAssertNil(outcome)
        XCTAssertEqual(try files(), [recording.fileName])
        XCTAssertEqual(try await rows().first?.transcription, "regenerate me")
    }

    func testAStaleCopyOfTheRowStillFindsItsAudioAfterCompression() async throws {
        let recording = try await addRow("stale")
        _ = await store.compressAudio(of: recording)

        // `recording` is the copy read before compression: its paths name the WAV.
        let playable = try XCTUnwrap(recording.playableAudioURL)
        XCTAssertEqual(playable.lastPathComponent, "\(recording.id.uuidString).m4a")
        XCTAssertEqual(Recording.existingAudioURL(URL(fileURLWithPath: try XCTUnwrap(recording.sourceFileURL)))?.lastPathComponent,
                       "\(recording.id.uuidString).m4a")
    }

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
        XCTAssertEqual(names["from today"], "\(new.id.uuidString).m4a")

        preferences.compressRecordings = false
        let another = try await addRow("while off")
        await compaction.compressNewRecordings()
        XCTAssertTrue(try files().contains(another.fileName))
    }

    func testConvertingShowsCountAndSizeThenKeepsEveryTranscript() async throws {
        for index in 0..<3 {
            try await addRow("dictation \(index)", daysAgo: Double(10 + index))
        }
        let broken = folder.appendingPathComponent("broken-source.wav")
        try Data("RIFF\u{0}\u{0}\u{0}\u{0}WAVEnot audio".utf8).write(to: broken)
        let brokenRow = try await addRow("unreadable audio", daysAgo: 5, audio: broken)
        try FileManager.default.removeItem(at: broken)
        let before = try await rows().map(\.transcription).sorted()

        let estimate = try await store.compressionEstimate()
        // The unreadable file is not counted: it would not be converted.
        XCTAssertEqual(estimate.count, 3)
        XCTAssertEqual(estimate.bytes, 3 * 352_078)
        XCTAssertEqual(estimate.estimatedBytes, 3 * (44_000 + 2_600))

        let compaction = RecordingCompaction(store: store, preferences: .shared)
        await compaction.convertAll()

        XCTAssertEqual(compaction.conversion.total, 4)
        XCTAssertEqual(compaction.conversion.done, 4)
        XCTAssertEqual(compaction.conversion.converted, 3)
        XCTAssertFalse(compaction.conversion.isRunning)
        let after = try await rows()
        XCTAssertEqual(after.map(\.transcription).sorted(), before)
        XCTAssertEqual(after.filter { $0.fileName.hasSuffix(".m4a") }.count, 3)
        XCTAssertEqual(after.first { $0.id == brokenRow.id }?.fileName, brokenRow.fileName)
        for row in after {
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(row.fileName).path), row.fileName)
        }
        let saved = 3 * 352_078 - (try after.filter { $0.fileName.hasSuffix(".m4a") }
            .map { Int64(try folder.appendingPathComponent($0.fileName).resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
            .reduce(0, +))
        XCTAssertEqual(compaction.conversion.bytesSaved, saved)
        let remaining = try await store.compressionEstimate()
        XCTAssertEqual(remaining.count, 0)
    }

    func testAHalfWrittenCopyFromAnEarlierRunIsRemoved() async throws {
        let recording = try await addRow("kept")
        let partial = folder.appendingPathComponent(recording.id.uuidString + RecordingAudioCompressor.partialSuffix)
        try Data([1, 2, 3]).write(to: partial)

        store.removePartialCompressions()

        XCTAssertEqual(try files(), [recording.fileName])
    }

    func testARegeneratedCompressedRecordingIsRecognizedFromItsAAC() async throws {
        let recording = try await addRow("before regeneration")
        _ = await store.compressAudio(of: recording)
        let compressed = try XCTUnwrap(try await rows().first)

        let engine = WhisperEngine()
        try engine.load(modelPath: repositoryRoot.appendingPathComponent("ggml-tiny.en.bin").path)
        let text = try await engine.transcribeAudio(url: try XCTUnwrap(compressed.playableAudioURL), settings: OpenSuperWhisper.Settings())

        XCTAssertTrue(text.lowercased().contains("ask not what your country can do for you"), text)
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

    func testOnlyModelsOtherThanTheOneInUseAreOfferedWithTheirSize() throws {
        let v2 = folder.appendingPathComponent("parakeet-v2")
        let v3 = folder.appendingPathComponent("parakeet-v3")
        try write(3_000_000, to: v2.appendingPathComponent("Encoder.mlmodelc/weights/weight.bin"))
        try write(1_000_000, to: v2.appendingPathComponent("Decoder.mlmodelc/weights/weight.bin"))
        try write(2_000_000, to: v3.appendingPathComponent("Encoder.mlmodelc/weights/weight.bin"))
        let whisper = folder.appendingPathComponent("whisper")
        try write(500_000, to: whisper.appendingPathComponent(SpeechModelStorage.bundledWhisperFilename))
        try write(1_500_000, to: whisper.appendingPathComponent("ggml-large-v3-turbo-q5_0.bin"))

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
