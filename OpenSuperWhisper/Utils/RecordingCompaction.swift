import Foundation

/// Compresses History's audio in the background, one recording at a time:
/// every settled recording still kept as WAV, however old. Nothing records
/// how far a pass got. Each pass asks History which recordings are still
/// WAV, so one cut short by a quit carries on at the next launch.
@MainActor
final class RecordingCompaction {
    static let shared = RecordingCompaction(store: .shared, preferences: .shared)

    private let store: RecordingStore
    private let preferences: AppPreferences
    /// The settle timer of the one pending pass.
    private var pendingTimer: Task<Void, Never>?
    /// History updates during a pass, its own included, ask for one more
    /// pass after it, so two passes never rewrite the same file at once.
    private var isPassRunning = false
    private var passRequestedAgain = false
    /// File names this launch found stay WAV, so later passes do not read
    /// them again. A row's file name changes only when compressed.
    private(set) var staysUncompressed: Set<String> = []
    private var observers: [NSObjectProtocol] = []
    /// History posts an update for each step of a dictation; a pass starts
    /// only once they have been quiet this long.
    private let settleDelay: Duration

    init(store: RecordingStore, preferences: AppPreferences, settleDelay: Duration = .seconds(5)) {
        self.store = store
        self.preferences = preferences
        self.settleDelay = settleDelay
    }

    /// At launch: finishes compressions the app quit in the middle of, then
    /// compresses whatever is still WAV. A recording becomes eligible when
    /// its transcription or speech measurement finishes, which History
    /// announces.
    func start() async {
        await store.reconcileInterruptedCompressions()
        // A recording left alone while it played becomes eligible when
        // playback ends, which History does not announce.
        observers = [RecordingStore.recordingsDidUpdateNotification, AudioRecorder.playbackDidEndNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.schedulePass() }
            }
        }
        schedulePass()
    }

    func setCompressRecordings(_ isOn: Bool) {
        preferences.compressRecordings = isOn
        if isOn { schedulePass() }
    }

    func schedulePass() {
        guard !isPassRunning else {
            passRequestedAgain = true
            return
        }
        pendingTimer?.cancel()
        let delay = settleDelay
        pendingTimer = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.pendingTimer = nil
            await self.compressRecordings()
        }
    }

    /// One pass: compresses every settled recording still kept as WAV,
    /// oldest first, while the setting stays on.
    func compressRecordings() async {
        guard !isPassRunning else {
            passRequestedAgain = true
            return
        }
        isPassRunning = true
        await compressWhatIsStillWAV()
        isPassRunning = false
        if passRequestedAgain {
            passRequestedAgain = false
            schedulePass()
        }
    }

    private func compressWhatIsStillWAV() async {
        guard preferences.compressRecordings else { return }
        guard let files = try? await store.compressibleFiles() else { return }
        // Only names still in History stay remembered, so the set never
        // outgrows History.
        staysUncompressed.formIntersection(files.map(\.fileName))
        for file in files where !staysUncompressed.contains(file.fileName) {
            guard preferences.compressRecordings else { return }
            // Each row is read when its turn comes: a pass over a long
            // History holds one transcript at a time, and a row deleted or
            // compressed since the list was read is passed over.
            guard let row = try? await store.recording(file.id), row.fileName == file.fileName else { continue }
            if await store.compressAudio(of: row) == .skipped {
                staysUncompressed.insert(row.fileName)
            }
        }
    }
}
