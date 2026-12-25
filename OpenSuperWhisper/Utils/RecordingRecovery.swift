import AppKit
import AVFoundation
import DictationCore
import Foundation

/// Runs `RecordingRecoveryCore` at launch and daily: recordings a WorkFlow
/// left in the recorder's folder when it quit, crashed or was force-quit
/// before they reached History become failed History rows that keep their
/// audio and offer Regenerate. Recovery transcribes, pastes, copies and
/// deletes nothing. The 24-hour sweep runs after it and only when it ran, and
/// leaves every recording it chose and could not save.
///
/// Only recordings written after the first launch that ran recovery are
/// adopted. Builds before it left a deleted queued row's audio in the folder,
/// and that launch cannot tell such a file from a lost recording.
///
/// A recording whose process died while it was still capturing has every
/// sample on disk behind a header that declares none, because the recorder
/// fills in the sizes only when it stops. `WAVLayoutCore` finds that audio,
/// and the two size fields are rewritten in place so the engine can read it
/// on Regenerate. Those eight bytes, in a file it adopts, are the only ones
/// recovery ever writes.
@MainActor
enum RecordingRecovery {
    /// Why a recovered row has no transcript. Its description is the row's
    /// History text, shown the way every failed row's message is. The file
    /// cannot tell a recording that was never transcribed from one that was
    /// and that History refused, so the words are true of both.
    struct NotInHistory: LocalizedError {
        /// The file holds more audio than its header can declare, so the
        /// row's audio stops at the 4 GB mark.
        var endIsMissing = false

        var errorDescription: String? {
            "Recovered recording - it was not in History when \(AppIdentity.productName) closed. "
                + (endIsMissing ? "It was too long to read in full, so its end is missing. " : "")
                + "Select Regenerate to transcribe it."
        }
    }

    /// What one pass did with the recordings it chose.
    struct Outcome: Equatable {
        /// History rows added.
        var adopted = 0
        /// The recordings the pass chose and could not save, by standardized
        /// path: a header that could not be finished or a row History refused,
        /// in this pass or an earlier one since WorkFlow opened.
        var unsaved: Set<String> = []
    }

    /// The pass over the app's own folders and History, at launch and then
    /// daily while the app stays open.
    static func recoverThenSweep() async {
        let launchedAt = PerfSignpost.processStartDate()
        await recoverThenSweep(
            in: [AudioRecorder.temporaryRecordingsDirectory, AudioRecorder.earlierRecordingsDirectory],
            launchedAt: launchedAt,
            defaults: .standard,
            store: .shared,
            cleanupPipeline: .shared,
            anotherWorkFlowIsRunning: isAnotherWorkFlowRunning,
            keepAudio: AudioRecorder.shared.keepTemporaryRecording,
            deleteExpired: {
                let preferences = AppPreferences.shared
                guard preferences.autoDeleteRecordingsEnabled else { return }
                try? await RecordingStore.shared.deleteRecordings(olderThanDays: preferences.autoDeleteRecordingsAfterDays)
            },
            sweep: { AudioRecorder.shared.sweepTemporaryRecordings(launchedAt: launchedAt ?? .distantPast, keeping: $0) }
        )
    }

    /// `deleteExpired` is the automatic delete of old recordings. It comes
    /// first and is finished before recovery looks: it removes a row before
    /// the row's audio, and recovery would take audio caught in between for
    /// a lost recording.
    ///
    /// Then recovery, then `sweep`, which deletes the stale temporary recordings
    /// except the paths it is handed: the ones History still uses (queued, or
    /// kept after a failed move) and the ones recovery chose and could not
    /// save. A pass whose recovery could not run sweeps nothing, because
    /// nothing then says a stale file is not a lost recording.
    static func recoverThenSweep(
        in directories: [URL],
        launchedAt: Date?,
        defaults: UserDefaults,
        store: RecordingStore,
        cleanupPipeline: TranscriptCleanupPipeline,
        anotherWorkFlowIsRunning: () -> Bool,
        keepAudio: (URL, URL) -> URL?,
        deleteExpired: () async -> Void,
        sweep: (Set<String>) -> Void
    ) async {
        await deleteExpired()
        // Without the launch time, a file this process is recording cannot
        // be told from one an earlier process left.
        guard let launchedAt,
              let outcome = await adoptOrphans(
                  in: directories,
                  launchedAt: launchedAt,
                  defaults: defaults,
                  store: store,
                  cleanupPipeline: cleanupPipeline,
                  anotherWorkFlowIsRunning: anotherWorkFlowIsRunning,
                  keepAudio: keepAudio
              ),
              let referenced = try? await store.referencedAudioPaths()
        else { return }
        if outcome.adopted > 0 {
            print("Recovered \(outcome.adopted) recording(s) into History.")
        }
        sweep(referenced.union(outcome.unsaved))
    }

    /// The preference holding the launch date of the first launch that ran
    /// recovery.
    static let activeSinceKey = "recordingRecoveryActiveSince"

    /// The stored date recovery has been active since. A launch that finds
    /// none stores its own launch date, so it adopts nothing.
    static func activeSince(launchedAt: Date, in defaults: UserDefaults) -> Date {
        if let stored = defaults.object(forKey: activeSinceKey) as? Date { return stored }
        defaults.set(launchedAt, forKey: activeSinceKey)
        return launchedAt
    }

    /// Adopts the orphaned recordings in `directories` into History; nil when
    /// the pass could not run. `keepAudio` moves a recording into History and
    /// returns where it is left, as for any failed dictation.
    @discardableResult
    static func adoptOrphans(
        in directories: [URL],
        launchedAt: Date,
        defaults: UserDefaults,
        store: RecordingStore,
        cleanupPipeline: TranscriptCleanupPipeline,
        anotherWorkFlowIsRunning: () -> Bool,
        keepAudio: (URL, URL) -> URL?
    ) async -> Outcome? {
        let recoveryActiveSince = activeSince(launchedAt: launchedAt, in: defaults)
        // A file with no row here may be one another WorkFlow is still
        // recording or transcribing: one with this build's identifier shares
        // the recorder's own folder, and older builds the temporary one.
        guard !anotherWorkFlowIsRunning() else { return nil }
        // If History cannot say what it references, nothing is adopted.
        guard let referenced = try? await store.referencedAudioPaths() else { return nil }
        let minimumDuration = AudioRecorder.minimumRecordingDuration
        let scanned = await Task.detached(priority: .utility) {
            directories.flatMap { scan($0, referenced: referenced, minimumDuration: minimumDuration) }
        }.value
        let orphans = RecordingRecoveryCore.filesToAdopt(
            scanned.map(\.candidate),
            recoveryActiveSince: recoveryActiveSince,
            launchedAt: launchedAt,
            minimumDuration: minimumDuration
        )
        var outcome = Outcome()
        guard !orphans.isEmpty else { return outcome }
        let files = Dictionary(scanned.map { ($0.candidate.url, $0) }, uniquingKeysWith: { first, _ in first })

        // Regenerate uses the filter selected now, as for a queued recording:
        // the one selected when it was recorded is not known.
        let plan = cleanupPipeline.selectedPlan()
        let cleanupRequested = cleanupPipeline.cleanupRequested(targetBundleID: nil)
        for orphan in orphans {
            guard let modified = orphan.modified, let duration = orphan.duration else { continue }
            let path = orphan.url.standardizedFileURL.path
            guard !store.refusedRecordings.contains(path) else {
                outcome.unsaved.insert(path)
                continue
            }
            let file = files[orphan.url]
            var saved = true
            if let repair = file?.repair {
                // Only a file the core adopts is ever written to. A row whose
                // audio the engine cannot read would offer a Regenerate that fails.
                let url = orphan.url
                saved = await Task.detached(priority: .utility) {
                    repairHeader(of: url, repair, modified: modified)
                }.value
                if !saved { store.leaveOutOfHistory(url, recordedAt: url) }
            }
            if saved {
                saved = await store.addFailedDictation(
                    audioAt: orphan.url,
                    error: NotInHistory(endIsMissing: file?.holdsMoreThanAHeaderDeclares ?? false),
                    duration: duration,
                    timestamp: modified,
                    selectedFilter: plan.provisionalFilter,
                    autoConfig: plan.autoConfig,
                    cleanupRequested: cleanupRequested,
                    targetBundleID: nil,
                    recordingStartedAt: nil,
                    keepAudio: keepAudio
                )
            }
            if saved {
                outcome.adopted += 1
            } else {
                outcome.unsaved.insert(path)
            }
        }
        return outcome
    }

    /// One file in the folder: what the core decides on, and the header
    /// repair it needs before it can be adopted, if any.
    struct ScannedFile: Sendable {
        let candidate: RecordingRecoveryCore.Candidate
        let repair: WAVLayoutCore.Layout?
        /// The file is over 4 GB behind a header with 32-bit sizes. The
        /// recorder writes its samples last, so some of them lie past what
        /// that header can declare. `AVAudioRecorder` and `AVAudioFile` close
        /// such a recording with 64-bit sizes (`BW64` in place of `RIFF`), and
        /// that reads in full.
        let holdsMoreThanAHeaderDeclares: Bool
    }

    /// Reads the folder: every regular file with its date, its audio length,
    /// and whether History references it. Nothing is changed.
    ///
    /// A file that reads as at least `minimumDuration` is taken as it is.
    /// One that reads shorter, or not at all, is offered to `WAVLayoutCore`:
    /// if its samples are on disk behind unfinished sizes, the audio found
    /// there is its length and the layout is the repair it needs.
    nonisolated static func scan(_ directory: URL, referenced: Set<String>, minimumDuration: TimeInterval) -> [ScannedFile] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys)
        ) else { return [] }
        return files.compactMap { file in
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { return nil }
            var duration = audioDuration(of: file)
            var repair: WAVLayoutCore.Layout?
            if (duration ?? 0) < minimumDuration, let layout = unfinishedLayout(of: file), layout.duration >= minimumDuration {
                duration = layout.duration
                repair = layout
            }
            return ScannedFile(
                candidate: RecordingRecoveryCore.Candidate(
                    url: file,
                    modified: values.contentModificationDate,
                    duration: duration,
                    isReferenced: referenced.contains(file.standardizedFileURL.path)
                ),
                repair: repair,
                holdsMoreThanAHeaderDeclares: (values.fileSize ?? 0) > Int(UInt32.max) && layout(of: file) != nil
            )
        }
    }

    /// The layout of a PCM WAV file whose header sizes were never finished;
    /// nil for a file that needs no repair or is not such a file.
    nonisolated static func unfinishedLayout(of url: URL) -> WAVLayoutCore.Layout? {
        guard let layout = layout(of: url), layout.needsRepair else { return nil }
        return layout
    }

    /// The layout of a PCM WAV file with 32-bit sizes; nil for any other file.
    nonisolated private static func layout(of url: URL) -> WAVLayoutCore.Layout? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: WAVLayoutCore.maximumHeaderBytes),
              let fileSize = try? handle.seekToEnd(),
              case let .success(layout) = WAVLayoutCore.layout(header: [UInt8](header), fileSize: Int(fileSize))
        else { return nil }
        return layout
    }

    /// Writes the two size fields `layout` asks for and checks that the file
    /// then reads as the audio found on disk. On any failure the original
    /// bytes are put back and false is returned. The file keeps `modified`
    /// as its date either way, so a later launch still dates it correctly.
    nonisolated static func repairHeader(of url: URL, _ layout: WAVLayoutCore.Layout, modified: Date) -> Bool {
        // The file must still be what the scan saw.
        guard unfinishedLayout(of: url) == layout, let handle = try? FileHandle(forUpdating: url) else { return false }
        defer {
            try? handle.close()
            try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        func write(_ bytes: Data, at offset: Int) throws {
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: bytes)
        }
        let fields = [
            (offset: WAVLayoutCore.riffSizeFieldOffset, value: layout.repairedRIFFSize),
            (offset: layout.dataSizeFieldOffset, value: layout.repairedDataSize),
        ]
        var originals: [(offset: Int, bytes: Data)] = []
        var isRepaired = false
        do {
            for field in fields {
                try handle.seek(toOffset: UInt64(field.offset))
                guard let bytes = try handle.read(upToCount: 4), bytes.count == 4 else { return false }
                originals.append((field.offset, bytes))
            }
            for field in fields {
                try write(withUnsafeBytes(of: field.value.littleEndian) { Data($0) }, at: field.offset)
            }
            try handle.synchronize()
            // Regenerate hands this file to the engine, which reads it this way.
            if let seconds = audioDuration(of: url) {
                isRepaired = abs(seconds - layout.duration) <= 1 / Double(layout.sampleRate)
            }
        } catch {
            isRepaired = false
        }
        if !isRepaired {
            for original in originals { try? write(original.bytes, at: original.offset) }
            try? handle.synchronize()
        }
        return isRepaired
    }

    /// Seconds of audio the file's header describes; nil when the file does
    /// not open as audio.
    nonisolated static func audioDuration(of url: URL) -> TimeInterval? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let sampleRate = file.fileFormat.sampleRate
        guard sampleRate > 0 else { return nil }
        return Double(file.length) / sampleRate
    }

    /// Whether another WorkFlow process is running right now.
    static func isAnotherWorkFlowRunning() -> Bool {
        let ownBundleIdentifier = Bundle.main.bundleIdentifier
        let ownProcessIdentifier = ProcessInfo.processInfo.processIdentifier
        let identifiers = Set(
            [AppIdentity.bundleIdentifier] + AppIdentity.legacyBundleIdentifiers + [ownBundleIdentifier].compactMap { $0 }
        )
        return identifiers.contains { identifier in
            NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains { application in
                !application.isTerminated && isAnotherWorkFlow(
                    bundleIdentifier: application.bundleIdentifier,
                    processIdentifier: application.processIdentifier,
                    ownBundleIdentifier: ownBundleIdentifier,
                    ownProcessIdentifier: ownProcessIdentifier
                )
            }
        }
    }

    /// Whether a running application is another WorkFlow, which may be
    /// recording into a folder this pass reads: any process but this one whose
    /// bundle identifier is this build's, WorkFlow's, or an earlier identity's.
    nonisolated static func isAnotherWorkFlow(
        bundleIdentifier: String?,
        processIdentifier: pid_t,
        ownBundleIdentifier: String?,
        ownProcessIdentifier: pid_t
    ) -> Bool {
        guard processIdentifier != ownProcessIdentifier, let bundleIdentifier else { return false }
        return bundleIdentifier == ownBundleIdentifier
            || bundleIdentifier == AppIdentity.bundleIdentifier
            || AppIdentity.legacyBundleIdentifiers.contains(bundleIdentifier)
    }
}
