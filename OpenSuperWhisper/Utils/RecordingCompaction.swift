import Foundation

/// Runs History's audio compression one recording at a time: on its own for
/// recordings made since compression was turned on, and for every older
/// uncompressed recording when the user asks in Settings. Work is chained so
/// two passes never rewrite the same file at once.
@MainActor
final class RecordingCompaction: ObservableObject {
    static let shared = RecordingCompaction(store: .shared, preferences: .shared)

    struct Progress: Equatable {
        var done = 0
        var total = 0
        var converted = 0
        var bytesSaved: Int64 = 0
        var isRunning = false
    }

    /// The Settings conversion, while it runs and after it finishes.
    @Published private(set) var conversion = Progress()

    private let store: RecordingStore
    private let preferences: AppPreferences
    private var tail: Task<Void, Never>?
    private var conversionCancelled = false
    private var pendingPass: Task<Void, Never>?
    private var observer: NSObjectProtocol?
    /// History posts an update for each step of a dictation; a pass starts
    /// only once they have been quiet this long.
    private let settleDelay: Duration

    init(store: RecordingStore, preferences: AppPreferences, settleDelay: Duration = .seconds(5)) {
        self.store = store
        self.preferences = preferences
        self.settleDelay = settleDelay
    }

    /// At launch: removes half-written copies, starts the clock for "new"
    /// recordings the first time, and compresses whatever finished since.
    func start() {
        store.removePartialCompressions()
        if preferences.compressRecordings, preferences.compressRecordingsSince == nil {
            preferences.compressRecordingsSince = Date()
        }
        observer = NotificationCenter.default.addObserver(
            forName: RecordingStore.recordingsDidUpdateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleNewRecordingsPass() }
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
        pendingPass?.cancel()
        let delay = settleDelay
        pendingPass = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.enqueue { [weak self] in await self?.compressNewRecordings() }
        }
    }

    /// Compresses the recordings made since compression was turned on.
    func compressNewRecordings() async {
        guard preferences.compressRecordings, let since = preferences.compressRecordingsSince else { return }
        guard let rows = try? await store.compressibleRecordings(since: since) else { return }
        for row in rows {
            guard preferences.compressRecordings else { return }
            _ = await store.compressAudio(of: row)
        }
    }

    /// Converts every uncompressed recording in History, reporting progress
    /// in `conversion`; returns when it has finished or been stopped.
    func convertAll() async {
        guard !conversion.isRunning else { return }
        conversionCancelled = false
        conversion = Progress(isRunning: true)
        await enqueue { [weak self] in
            guard let self else { return }
            let rows = (try? await self.store.compressibleRecordings()) ?? []
            self.conversion.total = rows.count
            for row in rows {
                if self.conversionCancelled { break }
                if case .compressed(let before, let after) = await self.store.compressAudio(of: row) {
                    self.conversion.converted += 1
                    self.conversion.bytesSaved += before - after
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
