import AVFoundation
import GRDB
import XCTest
@testable import OpenSuperWhisper

/// A recording whose WorkFlow quit, crashed or was force-quit before it
/// reached History must not be swept away a day later. At launch it becomes
/// a failed History row that keeps its audio and offers Regenerate; nothing
/// is transcribed or pasted until the user asks. Every recording here is a
/// synthetic tone written by the test into a private folder that stands in
/// for the recorder's own folder, History is a private in-memory
/// database, and the recognizer is scripted: no microphone, model, provider,
/// pasteboard or real History is used.
@MainActor
final class RecordingRecoveryTests: XCTestCase {
    /// Stands in for the folder the recorder writes into.
    private var directory: URL!
    /// Audio that moved into the test History folder.
    private var historyAudio: [URL] = []
    private let launchedAt = Date()
    /// A private preferences suite. Recovery has been active in it since
    /// long before every fixture, unless a test says otherwise.
    private var defaults: UserDefaults!
    private var suiteName: String!

    // Async, so both run on the main actor with the rest of the class.
    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecordingRecoveryTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suiteName = testSuiteName("RecordingRecoveryTests")
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(launchedAt.addingTimeInterval(-30 * 86_400), forKey: RecordingRecovery.activeSinceKey)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        for url in historyAudio { try? FileManager.default.removeItem(at: url) }
        defaults.removePersistentDomain(forName: suiteName)
    }

    // MARK: - The loss

    func testAnOrphanedRecordingBecomesOneFailedRowWithItsAudioAndDate() async throws {
        let store = try makeStore()
        // Three days old: today's launch sweep deletes it.
        let orphan = try makeRecording(seconds: 1, modified: launchedAt.addingTimeInterval(-3 * 86_400))
        let recordedAt = try modificationDate(of: orphan)
        let audio = try Data(contentsOf: orphan)

        await launch(into: store)

        let rows = try await rows(in: store)
        XCTAssertEqual(rows.count, 1, "Before the fix History stayed empty and the sweep deleted the audio")
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.status, .failed)
        XCTAssertEqual(row.mode, .dictation)
        XCTAssertEqual(row.timestamp.timeIntervalSince1970, recordedAt.timeIntervalSince1970, accuracy: 0.002,
                       "The row is dated when it was recorded, not when it was recovered")
        XCTAssertEqual(row.duration, 1, accuracy: 0.01)
        let playable = try XCTUnwrap(row.playableAudioURL, "The row keeps its audio")
        XCTAssertEqual(playable, row.url, "The audio moved into History, as every failed dictation's does")
        XCTAssertNil(row.sourceFileURL)
        XCTAssertEqual(try Data(contentsOf: playable), audio, "The recording still exists, byte for byte")
        XCTAssertEqual(try contents(of: directory), [], "It is no longer an orphan in the temporary folder")
    }

    func testARecoveredRowSaysWhatItIsAndOffersRegenerate() async throws {
        let store = try makeStore()
        try makeRecording(seconds: 1)

        await adopt(into: store)

        let row = try await onlyRow(in: store)
        XCTAssertEqual(row.transcription, TranscriptionQueue.failedTranscriptionText(RecordingRecovery.NotInHistory()),
                       "Stored the way every failed row's message is")
        XCTAssertEqual(
            HistoryRow.failureDetail(row.transcription),
            "Recovered recording - it was not in History when WorkFlow closed. Select Regenerate to transcribe it."
        )
        let actions = HistoryRowActions(recording: row, hasAudio: row.playableAudioURL != nil, isPlaying: false)
        XCTAssertEqual(actions.visible, [.regenerate], "The existing failed-row action")
        XCTAssertFalse(actions.isEnabled(.copy), "There is no transcript to copy")
        let source = try await store.dictationSource(for: row.id)
        let evidence = try XCTUnwrap(source)
        XCTAssertEqual(evidence.disposition, .pending, "Filled on the first regeneration, as failed dictations are")
        XCTAssertNil(evidence.recognizerText)
        XCTAssertNil(evidence.insertedText, "Nothing was pasted")
    }

    func testNothingIsTranscribedUntilTheUserRegenerates() async throws {
        let store = try makeStore()
        let engine = CountingEngine(text: "Send the draft to Priya")
        let queue = TranscriptionQueue(
            transcriptionService: TranscriptionService(engine: engine),
            recordingStore: store,
            cleanupPipeline: makeLocalPipeline()
        )
        try makeRecording(seconds: 1)

        await adopt(into: store)
        // Launch starts the queue too; a recovered row gives it nothing to do.
        queue.startProcessingQueue()
        var row = try await settledRow(in: store, queue: queue)

        XCTAssertEqual(engine.calls, 0, "Recovery never transcribes on its own")
        XCTAssertEqual(row.status, .failed)
        XCTAssertTrue(store.getPendingRecordings().isEmpty)

        await queue.requeueRecording(row)
        row = try await settledRow(in: store, queue: queue)
        XCTAssertEqual(engine.calls, 1)
        XCTAssertEqual(row.status, .completed)
        XCTAssertEqual(row.transcription, "Send the draft to Priya")
        XCTAssertNotNil(row.playableAudioURL, "Regenerate keeps the audio")
    }

    // MARK: - What is left alone

    func testFilesThatAreNotOrphanedRecordingsAreLeftUntouched() async throws {
        let store = try makeStore()
        let referenced = try makeRecording(seconds: 1)
        // A queued row points at its temporary audio, written here with a
        // path that is not standardized.
        try await store.addRecordingSync(Recording(
            id: UUID(), timestamp: Date(), fileName: AudioRecorder.recordingFileName(), transcription: "", duration: 1,
            status: .pending, progress: 0,
            sourceFileURL: directory.appendingPathComponent("../\(directory.lastPathComponent)/\(referenced.lastPathComponent)").path
        ))
        let recordedAfterLaunch = try makeRecording(seconds: 1, modified: launchedAt.addingTimeInterval(5))
        let tooShort = try makeRecording(seconds: 0.2)
        let notAudio = directory.appendingPathComponent(AudioRecorder.recordingFileName())
        try Data("not audio".utf8).write(to: notAudio)
        try setModificationDate(launchedAt.addingTimeInterval(-60), of: notAudio)
        let otherName = try makeRecording(seconds: 1, name: "meeting-notes.wav")
        // Unfinished recordings the pass must not repair: too short, still
        // being written by this process, not the recorder's name, already
        // owned by a row, and floating-point audio the repair does not cover.
        let unfinishedShort = try makeUnfinishedRecording(.killed, seconds: 0.2)
        let unfinishedNow = try makeUnfinishedRecording(.killed, seconds: 1, modified: launchedAt.addingTimeInterval(5))
        let unfinishedOtherName = try makeUnfinishedRecording(.killed, seconds: 1, name: "draft.wav")
        let unfinishedReferenced = try makeUnfinishedRecording(.killed, seconds: 1)
        try await store.addRecordingSync(Recording(
            id: UUID(), timestamp: Date(), fileName: AudioRecorder.recordingFileName(), transcription: "", duration: 1,
            status: .pending, progress: 0, sourceFileURL: unfinishedReferenced.path
        ))
        let unfinishedFloat = try makeUnfinishedRecording(.killed, seconds: 1, isFloat: true)
        let files = [
            referenced, recordedAfterLaunch, tooShort, notAudio, otherName,
            unfinishedShort, unfinishedNow, unfinishedOtherName, unfinishedReferenced, unfinishedFloat,
        ]
        let before = try files.map { try Snapshot(of: $0) }

        let adopted = await adopt(into: store)

        XCTAssertEqual(adopted, 0)
        let rows = try await rows(in: store)
        XCTAssertEqual(rows.map(\.status), [.pending, .pending], "Only the rows that were already there")
        XCTAssertEqual(try files.map { try Snapshot(of: $0) }, before, "Nothing was moved, rewritten or deleted")
        XCTAssertEqual(try contents(of: directory), Set(files.map(\.lastPathComponent)))
    }

    func testNothingIsAdoptedWhileAnotherWorkFlowIsRunning() async throws {
        let store = try makeStore()
        let orphan = try makeRecording(seconds: 1)
        let before = try Snapshot(of: orphan)

        let skipped = await adopt(into: store, anotherWorkFlowIsRunning: true)

        XCTAssertEqual(skipped, 0, "The other WorkFlow may be about to transcribe it")
        let rowsWhileShared = try await rows(in: store)
        XCTAssertEqual(rowsWhileShared.count, 0)
        XCTAssertEqual(try Snapshot(of: orphan), before)

        let adopted = await adopt(into: store)
        XCTAssertEqual(adopted, 1, "The same file is adopted once this WorkFlow is alone")
        _ = try await onlyRow(in: store)
    }

    func testAFailedInsertLeavesTheRecordingInPlace() async throws {
        let database = try DatabaseQueue()
        let store = try makeStore(database)
        try await refuseRows(in: database)
        let orphan = try makeRecording(seconds: 1)
        let before = try Snapshot(of: orphan)
        var historyURL: URL?

        let adopted = await adopt(into: store) { temporary, final in
            historyURL = final
            return AudioRecorder.shared.keepTemporaryRecording(temporary, at: final)
        }

        XCTAssertEqual(adopted, 0)
        let rowsAfterFailure = try await rows(in: store)
        XCTAssertEqual(rowsAfterFailure.count, 0)
        XCTAssertEqual(try Snapshot(of: orphan), before, "The recording is back where it was found, for the next launch and the sweep")
        let moved = try XCTUnwrap(historyURL, "History was offered the audio before the insert failed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: moved.path), "No unowned audio is left in History")

        try await database.write { db in try db.execute(sql: "DROP TRIGGER refuse_rows") }
        let retried = await adopt(into: try makeStore(database))
        XCTAssertEqual(retried, 1, "The next launch adopts it")
        _ = try await onlyRow(in: store)
    }

    func testAFailedSavePutsAFailedDictationsAudioBack() async throws {
        let database = try DatabaseQueue()
        let store = try makeStore(database)
        try await refuseRows(in: database)
        let recorded = try makeRecording(seconds: 1)
        let before = try Snapshot(of: recorded)
        var historyURL: URL?

        let saved = await store.addFailedDictation(
            audioAt: recorded,
            error: TranscriptionError.processingFailed,
            duration: 1,
            selectedFilter: .builtIn(.everyday),
            cleanupRequested: false,
            targetBundleID: nil,
            recordingStartedAt: nil
        ) { temporary, final in
            historyURL = final
            return AudioRecorder.shared.keepTemporaryRecording(temporary, at: final)
        }

        XCTAssertFalse(saved)
        XCTAssertEqual(try Snapshot(of: recorded), before, "The audio is back where the next launch looks for it")
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(historyURL).path))
    }

    // MARK: - Killed while recording

    func testARecordingKilledMidCaptureIsRepairedAndAdopted() async throws {
        // What each unfinished header reads as before recovery, in frames,
        // and whether recovery has to rewrite its sizes.
        let table: [(kind: Unfinished, readsAs: AVAudioFramePosition?, isPatched: Bool)] = [
            (.killed, 0, true),
            (.killedWithPartialFrame, 0, true),
            (.riffSizeNeverFilled, 2, true),
            (.noSizes, nil, true),
            (.allOnes, 16_000, false),
            (.declaresMoreThanIsOnDisk, 16_000, false),
        ]
        for row in table {
            let store = try makeStore()
            let orphan = try makeUnfinishedRecording(row.kind, seconds: 1, modified: launchedAt.addingTimeInterval(-7_200))
            let recordedAt = try modificationDate(of: orphan)
            let before = try Data(contentsOf: orphan)
            let samples = try payload(of: before, frames: 16_000)
            XCTAssertEqual(try? AVAudioFile(forReading: orphan).length, row.readsAs, "\(row.kind) before recovery")

            let adopted = await adopt(into: store)

            XCTAssertEqual(adopted, 1, "\(row.kind)")
            let saved = try await onlyRow(in: store)
            XCTAssertEqual(saved.status, .failed, "\(row.kind)")
            XCTAssertEqual(saved.duration, 1, accuracy: 0.001, "\(row.kind): the audio on disk, not what the header declared")
            XCTAssertEqual(saved.timestamp.timeIntervalSince1970, recordedAt.timeIntervalSince1970, accuracy: 0.002,
                           "\(row.kind): dated before the repair touched the file")
            let playable = try XCTUnwrap(saved.playableAudioURL, "\(row.kind)")
            XCTAssertEqual(try AVAudioFile(forReading: playable).length, 16_000, "\(row.kind): Regenerate can read every frame")
            let after = try Data(contentsOf: playable)
            XCTAssertEqual(try payload(of: after, frames: 16_000), samples, "\(row.kind): no sample changed")
            XCTAssertEqual(after.count, before.count, "\(row.kind): only size fields are ever rewritten")
            XCTAssertEqual(after != before, row.isPatched, "\(row.kind)")
            XCTAssertEqual(try contents(of: directory), [], "\(row.kind)")
        }
    }

    func testTheFixtureMatchesAKilledCoreAudioWriter() throws {
        // A writer killed with SIGKILL left: JUNK, fmt, a FLLR filler up to
        // byte 4,096, RIFF size 4,088, data size 0, and every sample on disk.
        let bytes = [UInt8](try Data(contentsOf: try makeUnfinishedRecording(.killed, seconds: 1)))
        XCTAssertEqual(String(bytes: bytes[12..<16], encoding: .ascii), "JUNK")
        XCTAssertEqual(String(bytes: bytes[48..<52], encoding: .ascii), "fmt ")
        XCTAssertEqual(String(bytes: bytes[72..<76], encoding: .ascii), "FLLR")
        XCTAssertEqual(String(bytes: bytes[4_088..<4_092], encoding: .ascii), "data")
        XCTAssertEqual(Array(bytes[4..<8]), [0xF8, 0x0F, 0, 0])
        XCTAssertEqual(Array(bytes[4_092..<4_096]), [0, 0, 0, 0])
        XCTAssertEqual(bytes.count, 4_096 + 32_000)
    }

    func testNothingIsRepairedWhileAnotherWorkFlowIsRunning() async throws {
        let store = try makeStore()
        let orphan = try makeUnfinishedRecording(.killed, seconds: 1)
        let before = try Snapshot(of: orphan)

        let adopted = await adopt(into: store, anotherWorkFlowIsRunning: true)

        XCTAssertEqual(adopted, 0)
        XCTAssertEqual(try Snapshot(of: orphan), before, "The other WorkFlow may still be writing it")
    }

    func testARepairThatCannotBeWrittenLeavesTheFileUntouchedAndUnadopted() async throws {
        let store = try makeStore()
        let orphan = try makeUnfinishedRecording(.killed, seconds: 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: orphan.path)
        let before = try Snapshot(of: orphan)

        let adopted = await adopt(into: store)

        XCTAssertEqual(adopted, 0, "A row whose audio the engine cannot read would promise a Regenerate that fails")
        let rows = try await rows(in: store)
        XCTAssertEqual(rows.count, 0)
        XCTAssertEqual(try Snapshot(of: orphan), before)
    }

    func testARepairedRecordingKeepsItsDateWhenHistoryCannotSaveIt() async throws {
        let database = try DatabaseQueue()
        let store = try makeStore(database)
        try await refuseRows(in: database)
        let orphan = try makeUnfinishedRecording(.killed, seconds: 1, modified: launchedAt.addingTimeInterval(-7_200))
        let recordedAt = try modificationDate(of: orphan)

        let adopted = await adopt(into: store)

        XCTAssertEqual(adopted, 0)
        XCTAssertEqual(try AVAudioFile(forReading: orphan).length, 16_000, "Back where it was found, now readable")
        XCTAssertEqual(try modificationDate(of: orphan), recordedAt, "Still dated when it was recorded")

        try await database.write { db in try db.execute(sql: "DROP TRIGGER refuse_rows") }
        let retried = await adopt(into: try makeStore(database))
        XCTAssertEqual(retried, 1)
        let saved = try await onlyRow(in: store)
        XCTAssertEqual(saved.timestamp.timeIntervalSince1970, recordedAt.timeIntervalSince1970, accuracy: 0.002)
    }

    // MARK: - What the launch cleanup must leave

    // The ask: the launch cleanup never deletes a recording recovery tried
    // and failed to save, or one over 4 GB, and automatic delete leaves a
    // recovered recording until it has been shown for the chosen time.

    func testTheLaunchCleanupKeepsARecordingHistoryCouldNotSave() async throws {
        let database = try DatabaseQueue()
        let store = try makeStore(database)
        try await refuseRows(in: database)
        let old = launchedAt.addingTimeInterval(-3 * 86_400)
        let orphan = try makeRecording(seconds: 1, modified: old)
        let leftover = try makeRecording(seconds: 0.2, modified: old)
        let audio = try Data(contentsOf: orphan)

        await launch(into: store)

        XCTAssertEqual(try? Data(contentsOf: orphan), audio, "History could not save it, so it is the only copy")
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path), "Too short to use: the cleanup still deletes it")

        try await database.write { db in try db.execute(sql: "DROP TRIGGER refuse_rows") }
        await launch(into: try makeStore(database))
        let saved = try await onlyRow(in: store)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(saved.playableAudioURL)), audio, "The next launch saves it")
    }

    func testTheLaunchCleanupKeepsEveryRecordingWhenTheLaunchTimeIsUnknown() async throws {
        let store = try makeStore()
        let orphan = try makeRecording(seconds: 1, modified: launchedAt.addingTimeInterval(-3 * 86_400))

        await launch(into: store, launchTimeIsKnown: false)

        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path), "Recovery did not run, so it saved nothing")
        await launch(into: store)
        _ = try await onlyRow(in: store)
    }

    func testTheLaunchCleanupKeepsEveryRecordingWhileAnotherWorkFlowIsOpen() async throws {
        let store = try makeStore()
        let orphan = try makeRecording(seconds: 1, modified: launchedAt.addingTimeInterval(-3 * 86_400))
        let audio = try Data(contentsOf: orphan)

        await launch(into: store, anotherWorkFlowIsRunning: true)

        XCTAssertEqual(try? Data(contentsOf: orphan), audio, "Recovery did not run, so nothing says this file is not a lost recording")

        await launch(into: store)
        let saved = try await onlyRow(in: store)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(saved.playableAudioURL)), audio, "The next launch on its own saves it")
    }

    func testTheLaunchCleanupKeepsARecordingWhoseHeaderCouldNotBeFinished() async throws {
        let database = try DatabaseQueue()
        let store = try makeStore(database)
        let orphan = try makeUnfinishedRecording(.killed, seconds: 1, modified: launchedAt.addingTimeInterval(-3 * 86_400))
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: orphan.path)
        let audio = try Data(contentsOf: orphan)

        await launch(into: store)

        XCTAssertEqual(try? Data(contentsOf: orphan), audio, "Every sample is still on disk behind the unfinished header")

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: orphan.path)
        await launch(into: try makeStore(database))
        let saved = try await onlyRow(in: store)
        XCTAssertEqual(saved.duration, 1, accuracy: 0.001, "The next launch that can finish the header saves it")
    }

    /// The ask: "WorkFlow tells the person when a recording it keeps on disk
    /// can never be saved into History, with a way to find it".
    ///
    /// The rule: a launch names exactly the recordings it kept and could not
    /// add to History, and the daily pass names none of them again. Checked
    /// for every mix of the three outcomes among three recordings.
    func testALaunchNamesExactlyTheRecordingsItCouldNotAdd() async throws {
        enum Fate: CaseIterable { case saved, headerCannotBeFinished, refusedByHistory }
        for first in Fate.allCases {
            for second in Fate.allCases {
                for third in Fate.allCases {
                    let fates = [first, second, third]
                    let database = try DatabaseQueue()
                    let store = try makeStore(database)
                    var recordings: [URL] = []
                    for (index, fate) in fates.enumerated() {
                        // A refusal goes by the row's length, the one thing
                        // the fixture decides that History sees.
                        let seconds = fate == .refusedByHistory ? 2.0 : 1.0
                        let modified = launchedAt.addingTimeInterval(TimeInterval(index - 10) * 60)
                        let url = fate == .headerCannotBeFinished
                            ? try makeUnfinishedRecording(.killed, seconds: seconds, modified: modified)
                            : try makeRecording(seconds: seconds, modified: modified)
                        if fate == .headerCannotBeFinished {
                            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
                        }
                        recordings.append(url)
                    }
                    try await database.write { db in
                        try db.execute(sql: """
                            CREATE TRIGGER refuse_long BEFORE INSERT ON \(Recording.databaseTableName) WHEN NEW.duration > 1.5
                            BEGIN SELECT RAISE(ABORT, 'History refuses this row in this test'); END
                            """)
                    }
                    let before = try recordings.map { try Data(contentsOf: $0) }
                    let kept = recordings.indices.filter { fates[$0] != .saved }

                    await launch(into: store)
                    await recoverThenSweep(store, launchedAt: launchedAt)

                    XCTAssertEqual(
                        (store.saveFailure?.audio ?? []).map(\.lastPathComponent), kept.map { recordings[$0].lastPathComponent }, "\(fates)"
                    )
                    XCTAssertEqual(store.saveFailure.map { $0.earlier + 1 } ?? 0, kept.count, "\(fates)")
                    for index in kept {
                        XCTAssertEqual(try? Data(contentsOf: recordings[index]), before[index], "\(fates)")
                        try? FileManager.default.removeItem(at: recordings[index])
                    }
                    let saved = try await rows(in: store)
                    XCTAssertEqual(saved.count, 3 - kept.count, "\(fates)")
                }
            }
        }
    }

    func testARecordingOverFourGigabytesIsRecoveredWithTheAudioAHeaderCanDeclare() async throws {
        let store = try makeStore()
        _ = try makeRecordingOverFourGigabytes(modified: launchedAt.addingTimeInterval(-3 * 86_400))

        await launch(into: store)

        let rows = try await rows(in: store)
        XCTAssertEqual(rows.count, 1, "It is adopted, not left for the cleanup to delete")
        let saved = try XCTUnwrap(rows.first)
        let playable = try XCTUnwrap(saved.playableAudioURL)
        let size = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: playable.path)[.size] as? Int)
        XCTAssertEqual(size, Self.overFourGigabytes, "No byte of the recording is removed")
        let compression = try RecordingAudioCompressor.compress(playable, to: directory.appendingPathComponent("copy.m4a")) { _, _ in }
        XCTAssertEqual(compression, .skipped, "Nor later: a compressed copy would hold only the part that can be read")
        // A WAV header counts its audio in 32 bits. With the samples starting
        // at byte 4,096, as the recorder writes them, the most whole 16-bit
        // mono frames it can declare is (4,294,967,295 - 4,096) / 2.
        XCTAssertEqual(try AVAudioFile(forReading: playable).length, 2_147_481_599, "Regenerate can read up to the 4 GB mark")
        XCTAssertEqual(saved.duration, 2_147_481_599 / 16_000, accuracy: 0.001)
        XCTAssertEqual(
            HistoryRow.failureDetail(saved.transcription),
            "Recovered recording - it was not in History when WorkFlow closed. It was too long to read in full, so its end is missing. Select Regenerate to transcribe it."
        )
    }

    /// The ask: "a recording that passes 4 GB and ends normally is proven to
    /// keep all its audio".
    func testACompleteRecordingOverFourGigabytesIsRecoveredInFull() async throws {
        let store = try makeStore()
        let recording = try makeRecordingOverFourGigabytes(modified: launchedAt.addingTimeInterval(-3 * 86_400))
        try finishHeaderPastFourGigabytes(of: recording)

        await launch(into: store)

        let saved = try await onlyRow(in: store)
        // One channel of 16-bit samples from byte 4,096 to the end.
        let frames: Int64 = (4_600_004_096 - 4_096) / 2
        XCTAssertEqual(try AVAudioFile(forReading: try XCTUnwrap(saved.playableAudioURL)).length, frames)
        XCTAssertEqual(saved.duration, Double(frames) / 16_000, accuracy: 0.001)
        XCTAssertEqual(
            HistoryRow.failureDetail(saved.transcription),
            "Recovered recording - it was not in History when WorkFlow closed. Select Regenerate to transcribe it."
        )
    }

    /// Builds before WorkFlow's own folder recorded into macOS's temporary
    /// one, so the first launch after the update finds their orphans there.
    func testARecordingAnEarlierBuildLeftInTheTemporaryFolderIsRecovered() async throws {
        let store = try makeStore()
        let earlier = directory.appendingPathComponent("earlier")
        try FileManager.default.createDirectory(at: earlier, withIntermediateDirectories: true)
        let orphan = try makeRecording(seconds: 1, name: "earlier/" + AudioRecorder.recordingFileName())
        let audio = try Data(contentsOf: orphan)

        await launch(into: store, in: [directory, earlier])

        let saved = try await onlyRow(in: store)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(saved.playableAudioURL)), audio)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path), "It moved into History")
    }

    func testAutomaticDeleteLeavesARecoveredRecordingUntilItHasBeenShownForTheChosenTime() async throws {
        let store = try makeStore()
        try makeRecording(seconds: 1, modified: launchedAt.addingTimeInterval(-3 * 86_400))
        await launch(into: store)
        let saved = try await onlyRow(in: store)

        // Delete after 1 day, as the same launch runs it.
        let offered = try await store.recordingsOlderThan(days: 1)
        try await store.deleteRecordings(olderThanDays: 1)

        XCTAssertEqual(offered.count, 0, "Settings does not count it among the recordings that will go")
        let kept = try await onlyRow(in: store)
        XCTAssertNotNil(kept.playableAudioURL, "Recorded three days ago, shown in History for a moment: it stays")

        let twoDaysLater = launchedAt.addingTimeInterval(2 * 86_400)
        let due = try await store.recordingsOlderThan(days: 1, now: twoDaysLater)
        try await store.deleteRecordings(olderThanDays: 1, now: twoDaysLater)

        XCTAssertEqual(due.count, 1)
        let left = try await rows(in: store)
        XCTAssertEqual(left.count, 0, "Shown for longer than the chosen day, it goes like any other recording")
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.url.path))
    }

    // MARK: - Once only

    func testASecondPassAdoptsNothing() async throws {
        let store = try makeStore()
        try makeRecording(seconds: 1)
        try makeRecording(seconds: 2, modified: launchedAt.addingTimeInterval(-7_200))

        let first = await adopt(into: store)
        let second = await adopt(into: store)

        XCTAssertEqual(first, 2)
        XCTAssertEqual(second, 0)
        let rows = try await rows(in: store)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.map(\.duration).map { $0.rounded() }, [1, 2], "Newest first, dated by their files")
    }

    func testAudioThatCannotMoveIntoHistoryIsReferencedWhereItIsAndAdoptedOnce() async throws {
        let store = try makeStore()
        let orphan = try makeRecording(seconds: 1, modified: launchedAt.addingTimeInterval(-3 * 86_400))
        let before = try Snapshot(of: orphan)
        let stays: (URL, URL) -> URL? = { temporary, _ in temporary }

        let first = await adopt(into: store, keepAudio: stays)
        let second = await adopt(into: store, keepAudio: stays)
        let referenced = try await store.referencedAudioPaths()
        AudioRecorder.sweepTemporaryRecordings(in: directory, olderThan: AudioRecorder.temporaryFileMaxAge, keeping: referenced)

        XCTAssertEqual(first, 1)
        XCTAssertEqual(second, 0, "History references it now")
        let row = try await onlyRow(in: store)
        XCTAssertEqual(row.sourceFileURL.map { URL(fileURLWithPath: $0).standardizedFileURL }, orphan.standardizedFileURL)
        XCTAssertEqual(row.playableAudioURL?.standardizedFileURL, orphan.standardizedFileURL)
        XCTAssertEqual(try Snapshot(of: orphan), before, "The sweep keeps audio a row still uses")
    }

    // MARK: - Deleted recordings stay deleted

    func testDeletingARowDeletesItsTemporaryAudioSoItIsNeverRecovered() async throws {
        let store = try makeStore()
        // A dictation queued while the engine was busy: its row points at
        // audio that is still in the temporary folder.
        let queuedAudio = try makeRecording(seconds: 1)
        let queued = Recording(
            id: UUID(), timestamp: Date(), fileName: AudioRecorder.recordingFileName(), transcription: "", duration: 1,
            status: .pending, progress: 0, sourceFileURL: queuedAudio.path
        )
        // An imported file is the user's own and lives elsewhere.
        let imports = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecordingRecoveryTests-imports-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: imports, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: imports) }
        let importedAudio = imports.appendingPathComponent("interview.wav")
        try Data("the user's own file".utf8).write(to: importedAudio)
        let imported = Recording(
            id: UUID(), timestamp: Date(), fileName: AudioRecorder.recordingFileName(), transcription: "", duration: 1,
            status: .pending, progress: 0, sourceFileURL: importedAudio.path
        )
        try await store.addRecordingSync(queued)
        try await store.addRecordingSync(imported)

        try await store.deleteRecordingSync(queued)
        try await store.deleteRecordingSync(imported)

        XCTAssertFalse(FileManager.default.fileExists(atPath: queuedAudio.path),
                       "Before the fix the audio stayed, and the next launch would have recovered a deleted recording")
        XCTAssertTrue(FileManager.default.fileExists(atPath: importedAudio.path), "A file outside the temporary folder is never deleted")
        let adopted = await adopt(into: store)
        XCTAssertEqual(adopted, 0)
        let rows = try await rows(in: store)
        XCTAssertEqual(rows.count, 0)
    }

    // MARK: - Recordings from before recovery existed

    func testTheFirstLaunchAdoptsNothingAndLaterLaunchesAdoptOnlyNewerRecordings() async throws {
        let store = try makeStore()
        defaults.removeObject(forKey: RecordingRecovery.activeSinceKey)
        let firstLaunch = launchedAt.addingTimeInterval(-3_600)
        // Left by a build that did not delete a deleted row's audio: one
        // finished, one whose header was never finished.
        let leftovers = [
            try makeRecording(seconds: 1, modified: launchedAt.addingTimeInterval(-3 * 86_400)),
            try makeUnfinishedRecording(.killed, seconds: 1, modified: launchedAt.addingTimeInterval(-7_200)),
        ]
        let before = try leftovers.map { try Snapshot(of: $0) }

        let first = await adopt(into: store, launchedAt: firstLaunch)

        XCTAssertEqual(first, 0, "Before the guard both came back as recovered rows")
        XCTAssertEqual(defaults.object(forKey: RecordingRecovery.activeSinceKey) as? Date, firstLaunch)
        XCTAssertEqual(try leftovers.map { try Snapshot(of: $0) }, before, "Not moved, repaired or redated")

        // Lost by this build between its first launch and the next one.
        let lost = try makeRecording(seconds: 2, modified: launchedAt.addingTimeInterval(-1_800))

        let second = await adopt(into: store)
        let third = await adopt(into: store, launchedAt: launchedAt.addingTimeInterval(3_600))

        XCTAssertEqual(second, 1)
        XCTAssertEqual(third, 0, "The older leftovers are never adopted")
        let row = try await onlyRow(in: store)
        XCTAssertEqual(row.duration, 2, accuracy: 0.01)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lost.path))
        XCTAssertEqual(try leftovers.map { try Snapshot(of: $0) }, before, "Left for the 24-hour sweep")
        XCTAssertEqual(try contents(of: directory), Set(leftovers.map(\.lastPathComponent)))
        XCTAssertEqual(defaults.object(forKey: RecordingRecovery.activeSinceKey) as? Date, firstLaunch,
                       "Later launches do not move the date")
    }

    func testTheFirstLaunchStoresTheDateEvenWhenThePassIsSkipped() async throws {
        let store = try makeStore()
        defaults.removeObject(forKey: RecordingRecovery.activeSinceKey)
        let orphan = try makeRecording(seconds: 1)
        let before = try Snapshot(of: orphan)

        await recoverThenSweep(store, launchedAt: launchedAt, anotherIsOpen: { true })
        let later = await adopt(into: store, launchedAt: launchedAt.addingTimeInterval(3_600))

        XCTAssertEqual(later, 0, "It predates the first launch of a build that recovers")
        XCTAssertEqual(defaults.object(forKey: RecordingRecovery.activeSinceKey) as? Date, launchedAt)
        XCTAssertEqual(try Snapshot(of: orphan), before)
    }

    func testAMissingOrUnreadableDateIsSetAgainAndNothingIsAdopted() async throws {
        let unreadable: [Any?] = [nil, "yesterday", 12.5]
        for value in unreadable {
            let store = try makeStore()
            // Would be adopted if the date recovery became active were known.
            let orphan = try makeRecording(seconds: 1)
            let before = try Snapshot(of: orphan)
            defaults.set(value, forKey: RecordingRecovery.activeSinceKey)

            let adopted = await adopt(into: store)

            XCTAssertEqual(adopted, 0, "\(String(describing: value)): skip, never resurrect")
            XCTAssertEqual(defaults.object(forKey: RecordingRecovery.activeSinceKey) as? Date, launchedAt,
                           "\(String(describing: value))")
            let rows = try await rows(in: store)
            XCTAssertEqual(rows.count, 0)
            XCTAssertEqual(try Snapshot(of: orphan), before)
            try FileManager.default.removeItem(at: orphan)
        }
    }

    // MARK: - The daily pass

    /// The ask: leftover temporary audio is cleared daily too, but never a
    /// file with no History row until recovery has run on it. Every case of
    /// when a file was last written, whether a row uses it, whether another
    /// WorkFlow is open and whether History can answer.
    func testTheDailyPassDeletesOnlyWhatRecoveryHasJudged() async throws {
        let day: TimeInterval = 86_400
        // WorkFlow has been open for three days.
        let opened = Date().addingTimeInterval(-3 * day)
        let recoverySince = opened.addingTimeInterval(-10 * day)
        enum Fate { case kept, deleted, inHistory }
        // Last written, by which its fate is decided when nothing else holds it.
        let files: [(name: String, written: Date, fate: Fate)] = [
            ("left before recovery existed", recoverySince.addingTimeInterval(-day), .deleted),
            ("lost by an earlier WorkFlow", opened.addingTimeInterval(-2 * day), .inHistory),
            ("lost just before this one opened", opened.addingTimeInterval(-60), .inHistory),
            ("written by this one two days ago", opened.addingTimeInterval(day), .kept),
            ("written by this one just now", Date(), .kept),
        ]
        for file in files {
            for (hasRow, anotherIsOpen, historyAnswers) in [
                (false, false, true), (false, false, false), (false, true, true), (false, true, false),
                (true, false, true), (true, false, false), (true, true, true), (true, true, false),
            ] {
                let name = "\(file.name), row \(hasRow), another open \(anotherIsOpen), History answers \(historyAnswers)"
                defaults.set(recoverySince, forKey: RecordingRecovery.activeSinceKey)
                let database = try DatabaseQueue()
                let store = try makeStore(database)
                let audio = try makeRecording(seconds: 1, modified: file.written)
                if hasRow {
                    try await store.addRecordingSync(Recording(
                        id: UUID(), timestamp: file.written, fileName: AudioRecorder.recordingFileName(), transcription: "", duration: 1,
                        status: .pending, progress: 0, sourceFileURL: audio.path
                    ))
                }
                if !historyAnswers { try await database.write { try $0.execute(sql: "ALTER TABLE recordings RENAME TO unreadable") } }

                await recoverThenSweep(store, launchedAt: opened, anotherIsOpen: { anotherIsOpen })

                let fate = hasRow || anotherIsOpen || !historyAnswers ? .kept : file.fate
                XCTAssertEqual(FileManager.default.fileExists(atPath: audio.path), fate == .kept, name)
                if historyAnswers {
                    let rows = try await rows(in: store)
                    XCTAssertEqual(rows.count, hasRow || fate == .inHistory ? 1 : 0, name)
                    if fate == .inHistory { XCTAssertNotNil(rows.first?.playableAudioURL, name) }
                }
                try? FileManager.default.removeItem(at: audio)
            }
        }
    }

    /// The ask: History never loses audio it refused, and the notice, which
    /// says the audio joins History the next time WorkFlow opens, stays true
    /// while the pass runs daily.
    func testTheDailyPassLeavesARefusedRecordingToTheNextLaunch() async throws {
        let database = try DatabaseQueue()
        let store = try makeStore(database)
        try await refuseRows(in: database)
        let refused = try makeRecording(seconds: 1, modified: launchedAt.addingTimeInterval(-3 * 86_400))
        let audio = try Data(contentsOf: refused)

        await launch(into: store)
        let notice = try XCTUnwrap(store.saveFailure?.description)
        XCTAssertTrue(notice.hasSuffix("WorkFlow tries again the next time it opens."), notice)

        await recoverThenSweep(store, launchedAt: launchedAt)
        XCTAssertEqual(store.saveFailure?.description, notice, "The same recording is not counted twice")
        XCTAssertEqual(try? Data(contentsOf: refused), audio)

        try await database.write { db in try db.execute(sql: "DROP TRIGGER refuse_rows") }
        await recoverThenSweep(store, launchedAt: launchedAt)
        let sameDay = try await rows(in: store)
        XCTAssertEqual(sameDay.count, 0)
        XCTAssertEqual(try? Data(contentsOf: refused), audio)

        await launch(into: try makeStore(database))
        let saved = try await onlyRow(in: store)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(saved.playableAudioURL)), audio)
    }

    /// A deleted recording never comes back: the automatic delete removes a
    /// row before its audio, so recovery waits until both are gone.
    func testTheDailyPassFinishesTheAutomaticDeleteBeforeItRecovers() async throws {
        let day: TimeInterval = 86_400
        let opened = Date().addingTimeInterval(-3 * day)
        let store = try makeStore()
        // Failed ten days ago, and its audio could not be moved into History.
        let audio = try makeRecording(seconds: 1, modified: opened.addingTimeInterval(-7 * day))
        try await store.addRecordingSync(Recording(
            id: UUID(), timestamp: opened.addingTimeInterval(-7 * day), fileName: AudioRecorder.recordingFileName(),
            transcription: "", duration: 1, status: .failed, progress: 0, sourceFileURL: audio.path
        ))

        var lookedAfterDelete: Bool?
        var isDeleted = false
        await recoverThenSweep(store, launchedAt: opened, anotherIsOpen: { lookedAfterDelete = isDeleted; return false }, deleteExpired: {
            try? await store.deleteRecordings(olderThanDays: 7)
            isDeleted = true
        })

        XCTAssertEqual(lookedAfterDelete, true)
        let rows = try await rows(in: store)
        XCTAssertEqual(rows.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
    }

    // MARK: - Another WorkFlow

    func testOnlyAnotherWorkFlowProcessCountsAsSharingTheFolder() {
        let own: pid_t = 100
        let table: [(bundleIdentifier: String?, pid: pid_t, ownBundleIdentifier: String?, shares: Bool)] = [
            ("com.picturesuo.WorkFlow", 200, "com.picturesuo.WorkFlow", true),
            ("com.picturesuo.WorkFlow", own, "com.picturesuo.WorkFlow", false),
            ("com.picturesuo.Chat", 200, "com.picturesuo.WorkFlow", true),
            ("com.picturesuo.GlowScribe", 200, "com.picturesuo.WorkFlow", true),
            ("com.picturesuo.WorkFlow", 200, "com.picturesuo.WorkFlow.fmtest.run1", true),
            ("com.picturesuo.WorkFlow.fmtest.run1", 200, "com.picturesuo.WorkFlow.fmtest.run1", true),
            ("com.picturesuo.WorkFlow.fmtest.run2", 200, "com.picturesuo.WorkFlow", false),
            ("com.picturesuo.WorkFlowTests", 200, "com.picturesuo.WorkFlow", false),
            ("com.apple.TextEdit", 200, "com.picturesuo.WorkFlow", false),
            ("com.picturesuo.WorkFlow", 200, nil, true),
            (nil, 200, "com.picturesuo.WorkFlow", false),
            (nil, 200, nil, false),
        ]
        for row in table {
            XCTAssertEqual(
                RecordingRecovery.isAnotherWorkFlow(
                    bundleIdentifier: row.bundleIdentifier, processIdentifier: row.pid,
                    ownBundleIdentifier: row.ownBundleIdentifier, ownProcessIdentifier: own
                ),
                row.shares,
                "\(row.bundleIdentifier ?? "nil") pid \(row.pid) seen from \(row.ownBundleIdentifier ?? "nil")"
            )
        }
    }

    // MARK: - Fixtures

    @discardableResult
    private func adopt(
        into store: RecordingStore,
        launchedAt: Date? = nil,
        anotherWorkFlowIsRunning: Bool = false,
        keepAudio: ((URL, URL) -> URL?)? = nil
    ) async -> Int {
        await RecordingRecovery.adoptOrphans(
            in: [directory],
            launchedAt: launchedAt ?? self.launchedAt,
            defaults: defaults,
            store: store,
            cleanupPipeline: makeLocalPipeline(),
            anotherWorkFlowIsRunning: { anotherWorkFlowIsRunning },
            keepAudio: keepAudio ?? AudioRecorder.shared.keepTemporaryRecording
        )?.adopted ?? 0
    }

    /// The pass as the app runs it at launch.
    private func launch(
        into store: RecordingStore,
        in directories: [URL]? = nil,
        launchTimeIsKnown: Bool = true,
        anotherWorkFlowIsRunning: Bool = false
    ) async {
        await recoverThenSweep(
            store, in: directories, launchedAt: launchTimeIsKnown ? launchedAt : nil, anotherIsOpen: { anotherWorkFlowIsRunning }
        )
    }

    /// The whole pass, with the real sweep of the recorder's own folder.
    private func recoverThenSweep(
        _ store: RecordingStore, in directories: [URL]? = nil, launchedAt: Date?, anotherIsOpen: () -> Bool = { false },
        deleteExpired: () async -> Void = {}
    ) async {
        await RecordingRecovery.recoverThenSweep(
            in: directories ?? [directory], launchedAt: launchedAt, defaults: defaults, store: store, cleanupPipeline: makeLocalPipeline(),
            anotherWorkFlowIsRunning: anotherIsOpen, keepAudio: AudioRecorder.shared.keepTemporaryRecording,
            deleteExpired: deleteExpired,
            sweep: {
                AudioRecorder.sweepTemporaryRecordings(
                    in: self.directory, olderThan: AudioRecorder.temporaryFileMaxAge, launchedAt: launchedAt ?? .distantPast, keeping: $0
                )
            }
        )
    }

    private static let overFourGigabytes = 4_600_004_096

    /// A made-up recording of more than 4 GB, as a WorkFlow killed while
    /// recording leaves it: one second of tone behind an unfinished header,
    /// grown to its full length without writing the rest, so it takes no
    /// room on disk.
    private func makeRecordingOverFourGigabytes(modified: Date) throws -> URL {
        let url = try makeUnfinishedRecording(.killed, seconds: 1, modified: modified)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(Self.overFourGigabytes))
        try handle.close()
        try setModificationDate(modified, of: url)
        return url
    }

    /// Turns the header into the one `AVAudioFile` writes when it closes a
    /// recording past 4 GB: `BW64`, 32-bit sizes of all ones, and the real
    /// sizes in the `ds64` chunk, for which it reserved a `JUNK` chunk.
    private func finishHeaderPastFourGigabytes(of url: URL) throws {
        let modified = try modificationDate(of: url)
        let handle = try FileHandle(forUpdating: url)
        let start = [UInt8](try XCTUnwrap(try handle.read(upToCount: 4_096)))
        XCTAssertEqual(Array(start[12..<16]), Array("JUNK".utf8))
        let dataOffset = try dataOffset(in: start)
        let audio = UInt64(Self.overFourGigabytes - dataOffset)
        func write(_ bytes: Data, at offset: Int) throws {
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: bytes)
        }
        func bytes(_ value: UInt64) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        let allOnes = Data(repeating: 0xFF, count: 4)
        try write(Data("BW64".utf8) + allOnes, at: 0)
        try write(Data("ds64".utf8), at: 12)
        try write(bytes(UInt64(Self.overFourGigabytes - 8)) + bytes(audio) + bytes(audio / 2), at: 20)
        try write(allOnes, at: dataOffset - 4)
        try handle.close()
        try setModificationDate(modified, of: url)
    }

    /// A private in-memory History whose speech measurement is scripted.
    private func makeStore(_ database: DatabaseQueue? = nil) throws -> RecordingStore {
        try RecordingStore(
            database: database ?? DatabaseQueue(),
            recordingsDirectory: Recording.recordingsDirectory,
            temporaryRecordingsDirectory: directory,
            cancelQueuedRecording: { _ in },
            stopPlayback: { _ in },
            speechDetector: FixedSpeechDetector()
        )
    }

    /// Cleanup off, so text stays local and no provider can be reached.
    private func makeLocalPipeline() -> TranscriptCleanupPipeline {
        TranscriptCleanupPipeline(
            isEnabled: { false },
            providerResolver: { throw CleanupProviderError.missingCredential("none") },
            vocabularyProvider: { [] },
            appRuleProvider: { _ in nil },
            bedrockBudgetProvider: { nil },
            filterProvider: { .builtIn(.everyday) },
            failureRecorder: { _ in }
        )
    }

    /// Writes a 16 kHz mono 16-bit WAV of a quiet tone, the recorder's own
    /// format, dated a minute before launch unless told otherwise.
    @discardableResult
    private func makeRecording(
        seconds: Double,
        name: String = AudioRecorder.recordingFileName(),
        modified: Date? = nil,
        isFloat: Bool = false
    ) throws -> URL {
        let url = directory.appendingPathComponent(name)
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: isFloat ? 32 : 16,
            AVLinearPCMIsFloatKey: isFloat,
        ]
        var writer: AVAudioFile? = try AVAudioFile(forWriting: url, settings: settings)
        let frames = AVAudioFrameCount((seconds * 16_000).rounded())
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: try XCTUnwrap(writer).processingFormat, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        for index in 0..<Int(frames) {
            samples[index] = 0.2 * sin(2 * .pi * 440 * Float(index) / 16_000)
        }
        try writer?.write(from: buffer)
        writer = nil
        try setModificationDate(modified ?? launchedAt.addingTimeInterval(-60), of: url)
        return url
    }

    /// Makes every insert into History fail until the trigger is dropped.
    private func refuseRows(in database: DatabaseQueue) async throws {
        try await database.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse_rows BEFORE INSERT ON \(Recording.databaseTableName)
                BEGIN SELECT RAISE(ABORT, 'History refuses rows in this test'); END
                """)
        }
    }

    /// The header states a recording is left in when its writer never stopped.
    private enum Unfinished {
        /// What a killed CoreAudio writer leaves: the RIFF size covers only
        /// the header, the data size is 0, every sample is on disk.
        case killed
        /// The same, killed halfway through writing a frame.
        case killedWithPartialFrame
        /// The data size was filled in but the RIFF size was not.
        case riffSizeNeverFilled
        /// Both sizes are 0.
        case noSizes
        /// Both sizes are 0xFFFFFFFF, a streaming writer's placeholder.
        case allOnes
        /// Sizes for twice the audio that reached the disk.
        case declaresMoreThanIsOnDisk
    }

    /// Writes a finished recording, then rewrites its header and length the
    /// way an interrupted writer would have left them.
    private func makeUnfinishedRecording(
        _ kind: Unfinished,
        seconds: Double,
        name: String = AudioRecorder.recordingFileName(),
        modified: Date? = nil,
        isFloat: Bool = false
    ) throws -> URL {
        let written = kind == .declaresMoreThanIsOnDisk ? seconds * 2 : seconds
        let url = try makeRecording(seconds: written, name: name, modified: modified, isFloat: isFloat)
        let date = try modificationDate(of: url)
        var bytes = [UInt8](try Data(contentsOf: url))
        let dataOffset = try dataOffset(in: bytes)
        func set(_ value: UInt32, at offset: Int) {
            for index in 0..<4 { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index)) }
        }
        switch kind {
        case .killed:
            set(UInt32(dataOffset - 8), at: 4)
            set(0, at: dataOffset - 4)
        case .killedWithPartialFrame:
            set(UInt32(dataOffset - 8), at: 4)
            set(0, at: dataOffset - 4)
            bytes.append(0x55)
        case .riffSizeNeverFilled:
            set(UInt32(dataOffset - 8), at: 4)
        case .noSizes:
            set(0, at: 4)
            set(0, at: dataOffset - 4)
        case .allOnes:
            set(0xFFFF_FFFF, at: 4)
            set(0xFFFF_FFFF, at: dataOffset - 4)
        case .declaresMoreThanIsOnDisk:
            bytes.removeLast((bytes.count - dataOffset) / 2)
        }
        try Data(bytes).write(to: url)
        try setModificationDate(date, of: url)
        return url
    }

    /// Where the samples of a fixture begin.
    private func dataOffset(in bytes: [UInt8]) throws -> Int {
        var offset = 12
        var found: Int?
        while found == nil, offset + 8 <= bytes.count {
            if bytes[offset..<offset + 4].elementsEqual(Array("data".utf8)) { found = offset + 8 }
            let size = (0..<4).reduce(0) { $0 | Int(bytes[offset + 4 + $1]) << (8 * $1) }
            offset += 8 + size + size % 2
        }
        return try XCTUnwrap(found, "The fixture has a data chunk")
    }

    /// The first `frames` 16-bit samples of a fixture.
    private func payload(of data: Data, frames: Int) throws -> Data {
        let offset = try dataOffset(in: [UInt8](data))
        return data.subdata(in: offset..<offset + frames * 2)
    }

    private func setModificationDate(_ date: Date, of url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func modificationDate(of url: URL) throws -> Date {
        try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
    }

    private func contents(of directory: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    }

    /// Every row, newest first, with its History audio removed after the test.
    private func rows(in store: RecordingStore) async throws -> [Recording] {
        let rows = try await store.fetchRecordings(limit: 20, offset: 0)
        historyAudio.append(contentsOf: rows.map(\.url))
        return rows
    }

    private func onlyRow(in store: RecordingStore) async throws -> Recording {
        let rows = try await rows(in: store)
        XCTAssertEqual(rows.count, 1)
        return try XCTUnwrap(rows.first)
    }

    /// Waits for the queue to finish and returns the newest row.
    private func settledRow(in store: RecordingStore, queue: TranscriptionQueue) async throws -> Recording {
        for _ in 0..<300 {
            if let row = try await rows(in: store).first, !row.isPending, !queue.isProcessing {
                return row
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return try await onlyRow(in: store)
    }

    /// A file's bytes and date, to show it was not touched.
    private struct Snapshot: Equatable {
        let data: Data
        let modified: Date

        init(of url: URL) throws {
            data = try Data(contentsOf: url)
            modified = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
        }
    }
}

/// Returns one scripted transcript and counts how often it was asked.
private final class CountingEngine: TranscriptionEngine {
    let isModelLoaded = true
    let engineName = "Counting fixture"
    private let text: String
    private(set) var calls = 0

    init(text: String) {
        self.text = text
    }

    func initialize() async throws {}
    func getSupportedLanguages() -> [String] { ["en"] }
    func cancelTranscription() {}
    func transcribeAudio(url: URL, settings: Settings) async throws -> String {
        calls += 1
        return text
    }
}
