import Foundation

/// Runs History's audio compression one recording at a time: on its own for
/// recordings made since compression was turned on, and for the recordings
/// the user confirmed in Settings. Work is chained so two passes never
/// rewrite the same file at once.
@MainActor
final class RecordingCompaction: ObservableObject {
    static let shared = RecordingCompaction(store: .shared, preferences: .shared)

    struct Progress: Equatable {
        var done = 0
        var total = 0
        var converted = 0
        /// Recordings that stay WAV: unreadable now, or AAC not smaller.
        var skipped = 0
        /// Recordings deleted, playing, regenerating or changed meanwhile,
        /// left as they were.
        var unavailable = 0
        var bytesSaved: Int64 = 0
        var isRunning = false
    }

    /// The Settings conversion, while it runs and after it finishes.
    @Published private(set) var conversion = Progress()
    /// What converting would do, as Settings shows it; nil until counted.
    @Published private(set) var estimate: RecordingStore.CompressionEstimate?
    /// The last count could not read History.
    @Published private(set) var estimateFailed = false
    /// The count Settings asked the user to confirm; Convert rewrites
    /// exactly these recordings, even if History changes while it asks.
    private(set) var confirmed: RecordingStore.CompressionEstimate?
    /// The one count running or about to; requests meanwhile ask it to
    /// count once more when it finishes.
    private var estimateTask: Task<Void, Never>?
    private var estimateRequested = false
    /// How many times a count read History, for tests of coalescing.
    private(set) var estimateScans = 0
    /// A burst of History updates asks for one count once this has passed.
    private let estimateDelay: Duration

    private let store: RecordingStore
    private let preferences: AppPreferences
    private var tail: Task<Void, Never>?
    private var conversionCancelled = false
    /// The settle timer of the one pending automatic pass.
    private var pendingTimer: Task<Void, Never>?
    /// An automatic pass is waiting in `tail` or running; History updates
    /// meanwhile, its own included, ask for one more pass after it.
    private var isPassQueued = false
    private var passRequestedAgain = false
    /// File names this launch found stay WAV, so later passes do not read
    /// their headers again. A row's file name changes only when compressed.
    private(set) var staysUncompressed: Set<String> = []
    private var observers: [NSObjectProtocol] = []
    /// History posts an update for each step of a dictation; a pass starts
    /// only once they have been quiet this long.
    private let settleDelay: Duration

    init(
        store: RecordingStore, preferences: AppPreferences,
        settleDelay: Duration = .seconds(5), estimateDelay: Duration = .milliseconds(250)
    ) {
        self.store = store
        self.preferences = preferences
        self.settleDelay = settleDelay
        self.estimateDelay = estimateDelay
    }

    /// At launch: finishes compressions the app quit in the middle of, starts
    /// the clock for "new" recordings the first time, and compresses
    /// whatever finished since. A recording becomes eligible when its
    /// transcription or speech measurement finishes, which History announces.
    func start() async {
        await store.reconcileInterruptedCompressions()
        if preferences.compressRecordings, preferences.compressRecordingsSince == nil {
            preferences.compressRecordingsSince = Date()
        }
        // A recording left alone while it played becomes eligible when
        // playback ends, which History does not announce.
        observers = [RecordingStore.recordingsDidUpdateNotification, AudioRecorder.playbackDidEndNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleNewRecordingsPass() }
            }
        }
        scheduleNewRecordingsPass()
    }

    func setCompressNewRecordings(_ isOn: Bool) {
        preferences.compressRecordings = isOn
        if isOn {
            // Recordings made while it was off stay as they are, like older
            // ones, until the user converts them.
            preferences.compressRecordingsSince = Date()
            scheduleNewRecordingsPass()
        }
    }

    func scheduleNewRecordingsPass() {
        guard !isPassQueued else {
            passRequestedAgain = true
            return
        }
        pendingTimer?.cancel()
        let delay = settleDelay
        pendingTimer = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.pendingTimer = nil
            self.isPassQueued = true
            await self.enqueue { [weak self] in await self?.compressNewRecordings() }
            self.isPassQueued = false
            if self.passRequestedAgain {
                self.passRequestedAgain = false
                self.scheduleNewRecordingsPass()
            }
        }
    }

    /// Compresses the recordings made since compression was turned on.
    func compressNewRecordings() async {
        guard preferences.compressRecordings, let since = preferences.compressRecordingsSince else { return }
        guard let rows = try? await store.compressibleRecordings(since: since) else { return }
        // Only names still in History stay remembered, so the set never
        // outgrows History.
        staysUncompressed.formIntersection(rows.map(\.fileName))
        for row in rows where !staysUncompressed.contains(row.fileName) {
            guard preferences.compressRecordings else { return }
            if await store.compressAudio(of: row) == .skipped {
                staysUncompressed.insert(row.fileName)
            }
        }
    }

    /// Counts again what converting would do. Requests while a count waits
    /// or reads join it: History is read once after a short wait, and once
    /// more after a read if requests arrived during it, so counts are
    /// published in order and the last one is current. The returned task
    /// ends after the count that covers this request.
    @discardableResult
    func refreshEstimate() -> Task<Void, Never> {
        estimateRequested = true
        if let estimateTask { return estimateTask }
        let delay = estimateDelay
        let task = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self else { return }
            while self.estimateRequested {
                self.estimateRequested = false
                self.estimateScans += 1
                do {
                    self.estimate = try await self.store.compressionEstimate()
                    self.estimateFailed = false
                } catch {
                    self.estimate = nil
                    self.estimateFailed = true
                }
            }
            self.estimateTask = nil
        }
        estimateTask = task
        return task
    }

    /// Fixes the count the confirmation shows; nil when there is none.
    func confirmConversion() -> RecordingStore.CompressionEstimate? {
        confirmed = estimate
        return confirmed
    }

    /// Converts the confirmed recordings, the Settings Convert button.
    func convertConfirmed() async {
        let candidates = confirmed?.candidates ?? []
        confirmed = nil
        await convert(candidates)
        refreshEstimate()
    }

    /// Converts the given recordings and no others, each only if its row
    /// still has the file that was counted, reporting each as converted,
    /// skipped or unavailable in `conversion`; returns when it has finished
    /// or been stopped.
    func convert(_ candidates: [RecordingStore.CompressionCandidate]) async {
        guard !conversion.isRunning else { return }
        conversionCancelled = false
        conversion = Progress(total: candidates.count, isRunning: true)
        await enqueue { [weak self] in
            guard let self else { return }
            for candidate in candidates {
                if self.conversionCancelled { break }
                guard let row = try? await self.store.recording(candidate.id), row.fileName == candidate.fileName else {
                    self.conversion.unavailable += 1
                    self.conversion.done += 1
                    continue
                }
                switch await self.store.compressAudio(of: row) {
                case .compressed(let before, let after):
                    self.conversion.converted += 1
                    self.conversion.bytesSaved += before - after
                case .skipped:
                    self.conversion.skipped += 1
                    self.staysUncompressed.insert(row.fileName)
                case nil:
                    self.conversion.unavailable += 1
                }
                self.conversion.done += 1
            }
            self.conversion.isRunning = false
        }
    }

    /// Stops a conversion after the recording it is on; each finished one
    /// stays compressed and the rest stay as they were.
    func stopConversion() {
        conversionCancelled = true
    }

    private func enqueue(_ work: @escaping @MainActor () async -> Void) async {
        let previous = tail
        let next = Task { @MainActor in
            await previous?.value
            await work()
        }
        tail = next
        await next.value
    }
}
