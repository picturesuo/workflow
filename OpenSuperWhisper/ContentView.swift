//
//  ContentView.swift
//  OpenSuperWhisper
//
//  Created by user on 05.02.2025.
//

import AVFoundation
import Combine
import KeyboardShortcuts
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class RecordingHistoryModel: ObservableObject {
    typealias Loader = @MainActor (String, Int, Int) async throws -> [Recording]

    @Published var recordings: [Recording] = [] {
        didSet {
            // Grouped once per change, not on every render of the list.
            if !Self.sameContent(recordings, oldValue) { days = HistoryDay.group(recordings) }
        }
    }
    /// `recordings` grouped by calendar day, newest first.
    @Published private(set) var days: [HistoryDay] = []
    /// The query whose first page the list currently shows.
    @Published private(set) var shownQuery = ""
    /// True while a later page loads: the spinner below the list.
    @Published private(set) var isLoadingMore = false
    /// True while the first page loads into an empty list. A first page
    /// loading over rows already on screen shows nothing until it arrives.
    @Published private(set) var isInitialLoading = false
    @Published private(set) var canLoadMore = true
    @Published private(set) var errorMessage: String?
    private(set) var query = ""

    private let loader: Loader
    private let pageSize: Int
    private var initialPageLimit: Int
    private var nextOffset = 0
    private var generation = UUID()
    private var loadTask: Task<Void, Never>?
    /// A page request is in flight. Not published: only the spinners are.
    private var isLoading = false
    /// The unsearched first page, read as soon as the model exists so the
    /// read overlaps the window's first layout.
    private var prefetch: Task<[Recording], Error>?
    private var prefetchStartedAt: ContinuousClock.Instant?
    private let now: () -> ContinuousClock.Instant
    /// A prefetch older than this is read again rather than shown.
    private static let prefetchFreshness: Duration = .seconds(2)

    /// With `prefetchesFirstPage`, the unsearched first page starts loading
    /// now and the list's first request uses it if it asks within 2 seconds.
    init(
        pageSize: Int = 100,
        prefetchesFirstPage: Bool = false,
        now: @escaping () -> ContinuousClock.Instant = { .now },
        loader: @escaping Loader
    ) {
        self.pageSize = pageSize
        self.initialPageLimit = pageSize
        self.loader = loader
        self.now = now
        if prefetchesFirstPage {
            prefetchStartedAt = now()
            prefetch = Task { try await loader("", pageSize, 0) }
        }
    }

    /// Starts a new query from its first page. The current rows stay until
    /// that page arrives.
    @discardableResult
    func search(query: String) -> Task<Void, Never> {
        self.query = query
        nextOffset = 0
        return startFirstPage(limit: pageSize)
    }

    /// Starts the current query again from its first page with a loader
    /// whose answers changed, such as another list; nothing prefetched before
    /// the change is shown.
    @discardableResult
    func restart() -> Task<Void, Never> {
        prefetch?.cancel()
        prefetch = nil
        prefetchStartedAt = nil
        return search(query: query)
    }

    @discardableResult
    func refresh() -> Task<Void, Never> {
        startFirstPage(limit: max(pageSize, max(recordings.count, nextOffset)))
    }

    @discardableResult
    func loadMore() -> Task<Void, Never>? {
        guard !isLoading && canLoadMore else { return nil }
        return startLoad()
    }

    private func startFirstPage(limit: Int) -> Task<Void, Never> {
        // Even a refresh of the same query supersedes every older page request.
        generation = UUID()
        loadTask?.cancel()
        isLoading = false
        initialPageLimit = limit
        nextOffset = 0
        return startLoad()
    }

    private func startLoad() -> Task<Void, Never> {
        isLoading = true
        let requestGeneration = generation
        let requestQuery = query
        let offset = nextOffset
        let limit = offset == 0 ? initialPageLimit : pageSize
        setIfChanged(\.isLoadingMore, offset > 0)
        setIfChanged(\.isInitialLoading, offset == 0 && recordings.isEmpty)
        setIfChanged(\.errorMessage, nil)
        // The prefetch answers only the first unsearched page at the normal
        // size, and only while fresh; any first-page load discards it, so it
        // is never shown stale.
        var prefetched: Task<[Recording], Error>?
        let prefetchStart = prefetchStartedAt
        if offset == 0 {
            let isFresh = prefetchStartedAt.map { $0.duration(to: now()) < Self.prefetchFreshness } ?? false
            if requestQuery.isEmpty && limit == pageSize && isFresh {
                prefetched = prefetch
            } else {
                prefetch?.cancel()
            }
            prefetch = nil
            prefetchStartedAt = nil
        }

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                // An obsolete completion must not hide a newer request's spinner.
                if self.generation == requestGeneration {
                    self.isLoading = false
                    self.setIfChanged(\.isLoadingMore, false)
                    self.setIfChanged(\.isInitialLoading, false)
                    self.loadTask = nil
                }
            }

            do {
                let page: [Recording]
                if let prefetched, let prefetchStart, let value = try? await prefetched.value,
                   prefetchStart.duration(to: self.now()) < Self.prefetchFreshness {
                    page = value
                } else {
                    // No prefetch, it failed, or it finished too late to be fresh: read once now.
                    page = try await self.loader(requestQuery, limit, offset)
                }
                guard self.generation == requestGeneration else { return }
                if offset == 0 {
                    if !Self.sameContent(self.recordings, page) { self.recordings = page }
                    self.setIfChanged(\.shownQuery, requestQuery)
                    PerfSignpost.endAfterRender(.searchKeystroke, token: requestQuery)
                    PerfSignpost.endAfterRender(.historyOpen)
                } else {
                    self.recordings.append(contentsOf: page)
                }
                self.nextOffset = offset + page.count
                self.setIfChanged(\.canLoadMore, page.count == limit)
            } catch {
                guard self.generation == requestGeneration else { return }
                // A failed first page can always be retried.
                if offset == 0 { self.setIfChanged(\.canLoadMore, true) }
                self.setIfChanged(\.errorMessage, "History couldn’t load. Try again.")
            }
        }
        loadTask = task
        return task
    }

    /// Whether two pages show exactly the same stored values, row by row.
    private static func sameContent(_ a: [Recording], _ b: [Recording]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { $0.hasSameContent(as: $1) }
    }

    /// Assigns a published property only when the value changes, so an
    /// unchanged flag never invalidates the views that observe this model.
    private func setIfChanged<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<RecordingHistoryModel, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }
}

/// The History search field's text and its debounced query. Typing
/// invalidates only the views that observe this object, never the window.
@MainActor
final class HistorySearch: ObservableObject {
    @Published var text = ""
    /// The query History shows, 200 ms after typing stops.
    @Published private(set) var debounced = ""
    private var task: Task<Void, Never>?
    private let onQuery: @MainActor (String) -> Void

    init(onQuery: @escaping @MainActor (String) -> Void) {
        self.onQuery = onQuery
    }

    func textChanged(_ query: String) {
        PerfSignpost.begin(.searchKeystroke, token: query)
        task?.cancel()

        if query.isEmpty {
            if !debounced.isEmpty { debounced = "" }
            onQuery("")
            return
        }

        task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000) // 200ms debounce
            guard !Task.isCancelled, let self else { return }
            if self.debounced != query { self.debounced = query }
            self.onQuery(query)
        }
    }

    func cancel() {
        task?.cancel()
    }
}

@MainActor
class ContentViewModel: ObservableObject {
    @Published var state: RecordingState = .idle
    @Published var recorder: AudioRecorder = .shared
    @Published var transcriptionService: TranscriptionService
    @Published var transcriptionQueue: TranscriptionQueue
    @Published var recordingStore: RecordingStore
    var cleanupPipeline = TranscriptCleanupPipeline.shared
    /// The History list observes this directly, so its changes never
    /// invalidate views that observe only the window's view model.
    let history: RecordingHistoryModel
    let search: HistorySearch
    /// Whether History shows no rows, for the toolbar's Delete All.
    @Published private(set) var historyIsEmpty = true
    /// Whether History's own file is out of use, so Delete All could not reach it.
    @Published private(set) var historyIsOut = false
    /// Whether Start Fresh set a History aside, which Delete All deletes too.
    @Published private(set) var hasSetAsideHistory = false
    /// Whether a search query is applied, for the toolbar's Delete All.
    @Published private(set) var searchIsActive = false
    var recordings: [Recording] {
        get { history.recordings }
        set { history.recordings = newValue }
    }
    var isLoadingMore: Bool { history.isLoadingMore }
    var canLoadMore: Bool { history.canLoadMore }
    var historyError: String? { history.errorMessage }
    @Published private(set) var recordingStartedAt: Date?
    @Published var microphoneService = MicrophoneService.shared
    @Published var recordingError: String?
    /// What `recordingError` says when the disk filled while recording.
    static let diskFilledMessage = "This Mac’s disk is full, so the recording stopped. The audio recorded until then is being transcribed."
    /// The title `recordingError` is shown under.
    var recordingErrorTitle: String {
        recordingError == Self.diskFilledMessage ? "Recording stopped early" : "Recording failed"
    }
    @Published var historyDeletionError: String?
    /// This month's speaking-versus-typing totals for the main window's summary.
    @Published private(set) var speakingSummary = SpeakingSummary.empty
    private var speakingSummaryTask: Task<Void, Never>?
    /// Which list History shows.
    @Published private(set) var scope: HistoryScope = .all
    /// The list History's loader reads, set before each new first page.
    private let scopeBox: HistoryScopeBox
    /// How many recordings each list holds.
    @Published private(set) var counts = HistoryCounts()
    private var countsTask: Task<Void, Never>?
    /// The dictation this window is recording, which History shows as its
    /// first row. A separate object, so its changes redraw only that row.
    let live = LiveDictation()
    
    private var cancellables = Set<AnyCancellable>()
    private var recorderSessionID: UUID?
    /// The recording's recognition while it is recorded, if the engine can.
    private var liveTranscription: LiveTranscription?

    /// Nil uses the shared service and recorder. History pages always come
    /// from `recordingStore` as it was at init.
    init(
        transcriptionService: TranscriptionService? = nil,
        transcriptionQueue: TranscriptionQueue? = nil,
        recordingStore: RecordingStore? = nil,
        recorder: AudioRecorder? = nil
    ) {
        let recordingStore = recordingStore ?? .shared
        self.transcriptionService = transcriptionService ?? .shared
        self.transcriptionQueue = transcriptionQueue ?? .shared
        self.recordingStore = recordingStore
        let scopeBox = HistoryScopeBox()
        self.scopeBox = scopeBox
        let history = RecordingHistoryModel(prefetchesFirstPage: true) { query, limit, offset in
            let mode = scopeBox.scope.recordingMode
            if query.isEmpty {
                return try await recordingStore.fetchRecordings(limit: limit, offset: offset, mode: mode)
            }
            return try await recordingStore.searchRecordingsAsync(query: query, limit: limit, offset: offset, mode: mode)
        }
        self.history = history
        search = HistorySearch { [weak history] query in history?.search(query: query) }

        history.$recordings
            .sink { [weak self] recordings in
                MainActor.assumeIsolated { self?.live.historyChanged(recordings) }
            }
            .store(in: &cancellables)

        history.$recordings
            .map(\.isEmpty)
            .removeDuplicates()
            .sink { [weak self] isEmpty in
                MainActor.assumeIsolated {
                    guard let self, self.historyIsEmpty != isEmpty else { return }
                    self.historyIsEmpty = isEmpty
                }
            }
            .store(in: &cancellables)

        recordingStore.$historyProblem
            .sink { [weak self] problem in
                MainActor.assumeIsolated {
                    self?.historyIsOut = problem != nil
                    self?.hasSetAsideHistory = recordingStore.hasSetAsideHistory
                }
            }
            .store(in: &cancellables)

        search.$debounced
            .map { !$0.isEmpty }
            .removeDuplicates()
            .sink { [weak self] isActive in
                MainActor.assumeIsolated {
                    guard let self, self.searchIsActive != isActive else { return }
                    self.searchIsActive = isActive
                    // The saved row may not match the query, so the live row stops waiting for it.
                    self.live.stopAwaiting()
                }
            }
            .store(in: &cancellables)

        if let recorder { self.recorder = recorder }
        let recorder = self.recorder
        recorder.$isRecording.combineLatest(recorder.$isConnecting)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, let sessionID = self.recorderSessionID else { return }
                // Both flags publish in the same main-queue block. Read the
                // settled pair rather than an intermediate Combine emission.
                let owned = self.recorder.ownsRecordingSession(sessionID)
                self.updateRecorderState(
                    isRecording: owned && self.recorder.isRecording,
                    isConnecting: owned && self.recorder.isConnecting
                )
            }
            .store(in: &cancellables)

        recorder.captureStopped
            .receive(on: DispatchQueue.main)
            .sink { [weak self] sessionID in
                guard let self, self.recorderSessionID == sessionID else { return }
                self.startDecoding()
            }
            .store(in: &cancellables)
    }

    func updateRecorderState(isRecording: Bool, isConnecting: Bool) {
        guard state != .decoding else { return }
        if isRecording {
            if state != .recording { state = .recording }
            markRecordingStartedIfNeeded()
            live.set(.listening(since: recordingStartedAt ?? Date()))
        } else if isConnecting {
            if state != .connecting { state = .connecting }
            resetRecordingStart()
            live.set(.connecting)
        } else if state == .recording || state == .connecting {
            state = .idle
            resetRecordingStart()
            live.set(nil)
        }
    }

    /// Shows another list in History, from its first page.
    func show(_ scope: HistoryScope) {
        guard scope != self.scope else { return }
        self.scope = scope
        scopeBox.scope = scope
        live.stopAwaiting()
        history.restart()
    }
    
    func loadInitialData() {
        refreshHistory()
    }

    func refreshHistory() {
        history.refresh()
        refreshSpeakingSummary()
        refreshCounts()
    }

    @discardableResult
    func refreshCounts() -> Task<Void, Never> {
        countsTask?.cancel()
        let store = recordingStore
        let task = Task { [weak self] in
            guard let all = try? await store.recordingCount(),
                  let meetings = try? await store.recordingCount(mode: .meeting),
                  !Task.isCancelled else { return }
            let counts = HistoryCounts(all: all, meetings: meetings)
            if self?.counts != counts { self?.counts = counts }
        }
        countsTask = task
        return task
    }

    @discardableResult
    func refreshSpeakingSummary(now: Date = Date()) -> Task<Void, Never> {
        speakingSummaryTask?.cancel()
        let store = recordingStore
        let monthStart = Calendar.current.dateInterval(of: .month, for: now)?.start ?? now
        let task = Task { [weak self] in
            guard let summary = try? await store.speakingSummary(since: monthStart),
                  !Task.isCancelled else { return }
            self?.speakingSummary = summary
        }
        speakingSummaryTask = task
        return task
    }

    func loadMore() {
        history.loadMore()
    }

    func search(query: String) {
        history.search(query: query)
    }

    func handleProgressUpdate(id: UUID, transcription: String?, progress: Float, status: RecordingStatus, isRegeneration: Bool?) {
        if let index = recordings.firstIndex(where: { $0.id == id }) {
            // Every write to the list publishes and regroups it.
            var updated = recordings[index]
            if let transcription = transcription {
                updated.transcription = transcription
            }
            updated.progress = progress
            updated.status = status
            if let isRegeneration = isRegeneration {
                updated.isRegeneration = isRegeneration
            }
            recordings[index] = updated
        }
    }
    
    func deleteRecording(_ recording: Recording) {
        Task {
            do {
                try await recordingStore.deleteRecordingSync(recording)
            } catch {
                historyDeletionError = "The recording could not be deleted. Your saved audio was kept. Please try again."
            }
        }
    }
    
    func deleteAllRecordings() {
        Task {
            do {
                try await recordingStore.deleteAllRecordingsSync()
            } catch {
                historyDeletionError = "History could not be deleted. Your saved audio was kept. Please try again."
            }
            hasSetAsideHistory = recordingStore.hasSetAsideHistory
        }
    }

    var isRecording: Bool {
        guard let sessionID = recorderSessionID, recorder.ownsRecordingSession(sessionID) else { return false }
        return recorder.isRecording
    }
    
    func startRecording() {
        guard microphoneService.getActiveMicrophone() != nil else { return }

        if microphoneService.isActiveMicrophoneRequiresConnection() {
            state = .connecting
            resetRecordingStart()
            live.set(.connecting)
        } else {
            state = .recording
            let startedAt = Date()
            recordingStartedAt = startedAt
            live.set(.listening(since: startedAt))
        }
        
        let sessionID = UUID()
        guard recorder.startRecording(sessionID: sessionID, completion: { [weak self] startError in
            guard let startError else { return }
            Task { @MainActor in
                guard let self, self.recorderSessionID == sessionID else { return }
                self.recorderSessionID = nil
                self.state = .idle
                self.resetRecordingStart()
                self.live.set(nil)
                self.recordingError = startError
            }
        }, started: { [weak self] recordingURL in
            MainActor.assumeIsolated {
                guard let self, self.recorderSessionID == sessionID, self.liveTranscription == nil else { return }
                self.liveTranscription = self.transcriptionService.beginLiveTranscription(
                    audioAt: recordingURL, settings: Settings()
                )
            }
        }) else {
            state = .idle
            resetRecordingStart()
            live.set(nil)
            recordingError = "Another recording is already starting or active."
            return
        }
        recorderSessionID = sessionID
    }

    func startDecoding() {
        guard state != .decoding, let sessionID = recorderSessionID else { return }
        recorderSessionID = nil
        let live = liveTranscription
        liveTranscription = nil
        state = .decoding
        resetRecordingStart()
        self.live.set(.transcribing)
        // Processing is timed from the moment the person stopped speaking.
        let stoppedAt = ContinuousClock.now
        
        IndicatorWindowManager.shared.hide()
        let diskIsFull = recorder.endedForFullDisk(sessionID)

        Task { [weak self] in
            guard let self = self else { return }
            
            if let tempURL = await self.recorder.stopRecording(sessionID: sessionID) {
                if diskIsFull { self.recordingError = Self.diskFilledMessage }
                await self.finishRecording(audioAt: tempURL, stoppedAt: stoppedAt, live: live)
            } else {
                if let live { await live.cancel() }
                await MainActor.run {
                    self.state = .idle
                    self.live.set(nil)
                    if diskIsFull { self.recordingError = AudioRecorder.diskFullMessage }
                }
            }
        }
    }

    /// Transcribes, cleans up, and saves one recording made in this window.
    /// `stoppedAt` times processing to ready text; without it, none is claimed.
    func finishRecording(audioAt tempURL: URL, stoppedAt: ContinuousClock.Instant? = nil, live: LiveTranscription? = nil) async {
        print("start decoding...")
        let duration = await AudioUtil.audioDuration(url: tempURL)
        let rawText: String
        do {
            rawText = try await transcriptionService.transcribeAudio(
                url: tempURL, settings: Settings(), live: live, lane: .live
            )
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: tempURL)
            state = .idle
            self.live.set(nil)
            return
        } catch {
            print("Audio-file transcription failed; the audio is kept.")
            let plan = cleanupPipeline.selectedPlan()
            let saved = await recordingStore.addFailedDictation(
                audioAt: tempURL,
                error: error,
                duration: duration,
                selectedFilter: plan.provisionalFilter,
                autoConfig: plan.autoConfig,
                cleanupRequested: cleanupPipeline.cleanupRequested(),
                targetBundleID: nil,
                recordingStartedAt: nil,
                keepAudio: recorder.keepTemporaryRecording
            )
            // The store's own notice says what became of an unsaved one.
            if saved {
                recordingError = "WorkFlow couldn’t transcribe this recording. Its audio is saved in History, so you can select Regenerate to try again."
            }
            state = .idle
            self.live.set(nil)
            return
        }

        let cleanup = await cleanupPipeline.finalize(rawText)
        let text = cleanup.text

        if text.isEmpty {
            try? FileManager.default.removeItem(at: tempURL)
            print("No speech detected, dictation discarded")
        } else {
            let processingSeconds = stoppedAt.map { SpeakingEfficiency.seconds($0.duration(to: .now)) }
            let timestamp = Date()
            let recordingId = UUID()
            let fileName = AudioRecorder.recordingFileName(id: recordingId)
            var newRecording = Recording(
                id: recordingId,
                timestamp: timestamp,
                fileName: fileName,
                transcription: text,
                duration: duration,
                status: .completed,
                progress: 1.0,
                sourceFileURL: nil,
                cleanupSource: cleanup.source,
                cleanupInputTokens: cleanup.inputTokens,
                cleanupOutputTokens: cleanup.outputTokens,
                cleanupModelID: cleanup.modelID,
                cleanupRequested: cleanup.source != .disabled,
                cleanupMode: cleanup.cleanupMode,
                cleanupFilterName: cleanup.customFilterName,
                cleanupFilterInstructions: cleanup.customFilterInstructions,
                cleanupFilterWritesDigits: cleanup.customFilterWritesDigits,
                cleanupFilterEveryQuantityAsDigits: cleanup.everyQuantityAsDigits,
                cleanupFilterReason: cleanup.filterReason,
                rawTokenEstimate: cleanup.rawTokenEstimate,
                finalTokenEstimate: cleanup.finalTokenEstimate,
                tokenEstimatorID: cleanup.tokenEstimatorID,
                cleanupDisposition: cleanup.disposition
            )

            // A failed move must not lose the transcript: it is still
            // saved, with whatever audio is left.
            let audioURL = recorder.keepTemporaryRecording(tempURL, at: newRecording.url)
            if audioURL != newRecording.url {
                newRecording.sourceFileURL = audioURL?.path
            }
            let source = DictationSource(
                recordingID: recordingId,
                recognizerText: rawText,
                cleanup: cleanup,
                fallbackFilter: cleanupPipeline.selectedFilter(),
                disposition: .notInserted,
                captureOrigin: .live,
                processingSeconds: processingSeconds,
                speechActivity: .measuring
            )

            let saved = await recordingStore.saveDictation(
                newRecording, source: source, audioAt: audioURL, recordedAt: tempURL, clipboard: .plain(text)
            )
            // The live row gives way to the saved row once History shows it.
            if saved { self.live.await(recordingId, in: history.recordings) }
        }

        await MainActor.run {
            self.state = .idle
            if !self.live.isAwaiting { self.live.set(nil) }
        }
    }

    private func resetRecordingStart() {
        if recordingStartedAt != nil { recordingStartedAt = nil }
    }

    private func markRecordingStartedIfNeeded() {
        if recordingStartedAt == nil {
            recordingStartedAt = Date()
        }
    }
}

/// Reloads History when a recording changes. While the window is hidden a
/// change is only noted, and one reload runs when the window shows again.
private struct HistoryReload: ViewModifier {
    let reload: () -> Void
    @Environment(\.isWindowOnScreen) private var isWindowOnScreen
    @State private var isStale = false

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: RecordingStore.recordingsDidUpdateNotification)) { _ in
                if isWindowOnScreen { reload() } else { isStale = true }
            }
            .onChange(of: isWindowOnScreen) { _, isOnScreen in
                guard isOnScreen, isStale else { return }
                isStale = false
                reload()
            }
    }
}

struct ContentView: View {
    @StateObject private var viewModel: ContentViewModel
    @StateObject private var permissionsManager: PermissionsManager
    @StateObject private var meetingController: MeetingSessionController
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var finishedFolder: FinishedFolderSession
    /// The Settings group a click asked for, until the page has shown it.
    @State private var settingsTarget: SettingsPageGroup?
    /// Lives as long as the window, so a key typed in Settings survives
    /// switching pages.
    @State private var unsavedKeys = UnsavedKeys()
    private let credentials: StoredCredentialStatus
    /// What the content column shows.
    @State private var page = MainWindowPage.history(.all)
    @State private var newFilterSeed: NewFilterSeed?
    @State private var learnTarget: CleanupFilterSelection?
    @State private var hasUnsavedFilterWork = false
    /// Where the person was going when asked about unsaved work.
    @State private var pendingLeave: (() -> Void)?
    /// Lives as long as the window, so a document loaded on Learn survives
    /// switching pages.
    @StateObject private var learningSession = CorrectionLearningSession(
        mode: CustomCleanupFilterStore.currentSnapshot().mode
    )
    /// Lives as long as the window, so an import started on a filter's page
    /// keeps going while another page is open.
    @StateObject private var trainingSession = FilterTrainingSession()
    @State private var showDeleteConfirmation = false
    /// The name the Meetings header's Start meeting records under, filled
    /// when Meetings opens.
    @State private var meetingTitle = ""
    /// The default name `meetingTitle` was last filled with, so a name the
    /// person typed is never replaced.
    @State private var meetingDefaultTitle = ""
    @State private var meetingNameFocusRequested = false
    /// The History row the inspector shows.
    @State private var selectedID: UUID?
    /// The person can close the inspector from the toolbar, the View menu or
    /// by dragging its edge away; it stays closed, across launches, until
    /// they open it again.
    @AppStorage(MainWindowPanes.inspectorShownKey) private var inspectorRequested = true
    @AppStorage(MainWindowPanes.inspectorWidthKey) private var inspectorWidth = Double(MainWindowPanes.inspectorWidth)
    /// Where a drag of the inspector's edge has it now; nil while no drag runs.
    @State private var inspectorDrag: MainWindowPanes.InspectorDrag?
    /// The inspector's drawn width when the drag began, 0 when hidden.
    @State private var inspectorDragStart: CGFloat = 0
    @WFReduceMotion private var reduceMotion
    @State private var inspectorTab = InspectorTab.written
    private var writingFilter = WritingFilterPreferences()
    @AppStorage("modifierOnlyHotkey") private var modifierOnlyHotkeyRaw = ModifierKey.fn.rawValue

    /// Nil uses the shared services and live permission checks. `credentials`
    /// is what the Settings page reads each time it opens.
    @MainActor
    init(viewModel: ContentViewModel? = nil, permissionsManager: PermissionsManager? = nil,
         finishedFolder: FinishedFolderSession? = nil, meetingController: MeetingSessionController? = nil,
         credentials: StoredCredentialStatus = .keychain) {
        self.credentials = credentials
        _viewModel = StateObject(wrappedValue: viewModel ?? ContentViewModel())
        _meetingController = StateObject(wrappedValue: meetingController ?? .shared)
        _permissionsManager = StateObject(wrappedValue: permissionsManager ?? PermissionsManager())
        _finishedFolder = ObservedObject(wrappedValue: finishedFolder ?? .shared)
    }

    private var currentShortcutDescription: String { Self.shortcutDescription() }

    /// The dictation shortcut as saved in Settings, e.g. "⌃ / fn".
    static func shortcutDescription() -> String {
        if let symbol = RecordingTriggerConfiguration().symbol {
            return symbol
        } else if let shortcut = KeyboardShortcuts.getShortcut(for: .toggleRecord) {
            return shortcut.description
        }
        return ""
    }

    private var requiresInputMonitoring: Bool {
        RecordingTriggerConfiguration(
            mouseButton: MouseButton(rawValue: AppPreferences.shared.mouseButtonHotkey) ?? .none,
            chord: ModifierChord(rawValue: AppPreferences.shared.modifierChordHotkey) ?? .none,
            modifierKey: ModifierKey(rawValue: modifierOnlyHotkeyRaw) ?? .none,
            secondaryModifierKey: .none
        ).requiresInputMonitoring
    }

    var body: some View {
        FixedMinimumSizeLayout(minimum: MainWindowPanes.minimum, ideal: MainWindowPanes.opening) {
            Group {
                // Settings stays reachable before the permissions are granted.
                if page != .settings,
                   permissionsManager.hasCompletedInitialCheck,
                   !permissionsManager.isMicrophonePermissionGranted
                    || !permissionsManager.isAccessibilityPermissionGranted
                {
                    PermissionsView(permissionsManager: permissionsManager)
                } else {
                    GeometryReader { proxy in
                        panes(width: proxy.size.width)
                    }
                    // The sidebar and the toolbar reach the window's top edge, beside the traffic lights.
                    .ignoresSafeArea(.container, edges: .top)
                }
            }
        }
        .background(ThemePalette.chromeBackground(colorScheme))
        .background(WindowChromeConfigurator())
        .onAppear {
            PerfSignpost.eventSinceProcessStartOnce("launch_window_appeared")
            viewModel.loadInitialData()
        }
        .onReceive(NotificationCenter.default.publisher(for: RecordingStore.recordingProgressDidUpdateNotification)) { notification in
            guard let userInfo = notification.userInfo,
                  let id = userInfo["id"] as? UUID,
                  let progress = userInfo["progress"] as? Float,
                  let status = userInfo["status"] as? RecordingStatus else { return }

            let transcription = userInfo["transcription"] as? String
            let isRegeneration = userInfo["isRegeneration"] as? Bool

            viewModel.handleProgressUpdate(
                id: id,
                transcription: transcription,
                progress: progress,
                status: status,
                isRegeneration: isRegeneration
            )
        }
        .modifier(HistoryReload(reload: viewModel.refreshHistory))
        .tracksWindowOnScreen()
        .onPreferenceChange(UnsavedFilterWork.self) { hasUnsavedFilterWork = $0 }
        .confirmationDialog(
            "Discard unsaved changes?",
            isPresented: Binding(get: { pendingLeave != nil }, set: { if !$0 { pendingLeave = nil } }),
            titleVisibility: .visible,
            presenting: pendingLeave
        ) { go in
            Button("Discard Changes", role: .destructive, action: go)
            Button("Keep Editing", role: .cancel) {}
        } message: { _ in
            Text("This filter page has work you haven’t saved.")
        }
        .fileDropHandler()
        .confirmationDialog(
            "Delete All Recordings",
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete All", role: .destructive) {
                viewModel.deleteAllRecordings()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(viewModel.hasSetAsideHistory
                ? "This deletes every recording, including recordings outside the current search. It also deletes the History that Start Fresh set aside. This cannot be undone."
                : "This deletes every recording, including recordings outside the current search. This cannot be undone.")
        }
        .alert(
            meetingController.issue?.title ?? "Meeting recording failed",
            isPresented: Binding(
                get: { meetingController.issue != nil },
                set: { if !$0 { meetingController.clearError() } }
            )
        ) {
            Button("OK") { meetingController.clearError() }
        } message: {
            Text(meetingController.errorMessage ?? "The recording could not be saved.")
        }
        .alert(
            viewModel.recordingErrorTitle,
            isPresented: Binding(
                get: { viewModel.recordingError != nil },
                set: { if !$0 { viewModel.recordingError = nil } }
            )
        ) {
            Button("OK") { viewModel.recordingError = nil }
        } message: {
            Text(viewModel.recordingError ?? "The microphone could not start.")
        }
        .alert(
            "Couldn’t delete recordings",
            isPresented: Binding(
                get: { viewModel.historyDeletionError != nil },
                set: { if !$0 { viewModel.historyDeletionError = nil } }
            )
        ) {
            Button("OK") { viewModel.historyDeletionError = nil }
        } message: {
            Text(viewModel.historyDeletionError ?? "Please try again.")
        }
        .modifier(OpenSettingsRequests { open(.settings) })
        .modifier(OpenMainWindowPageRequests(request: { request in
            leave {
                show(request.page)
                if request.focusesMeetingName { meetingNameFocusRequested = true }
            }
        }))
        .onChange(of: meetingController.state) { old, new in
            // A saved meeting leaves its name behind; the next one gets a fresh default.
            if case .saving = old, new == .idle { refreshMeetingTitle(force: true) }
        }
        .onDisappear { viewModel.search.cancel() }
    }

    /// The sidebar, History with its toolbar, and the inspector, each
    /// shown when the window has room for it.
    private func panes(width: CGFloat) -> some View {
        // A drag in progress decides whether the inspector shows until it ends.
        let requested = inspectorDrag.map { $0 != .hidden } ?? inspectorRequested
        let visibility = MainWindowPanes.visibility(width: width, inspectorRequested: requested)
        // The toggle and the drag edge show only where the window has room for the inspector.
        let inspectorFits = MainWindowPanes.visibility(width: width).inspector
        let shownWidth: CGFloat = if case .shown(let dragged)? = inspectorDrag {
            dragged
        } else {
            MainWindowPanes.inspectorWidth(CGFloat(inspectorWidth), windowWidth: width)
        }
        return HStack(spacing: 0) {
            if visibility.sidebar {
                MainWindowSidebar(
                    page: page,
                    counts: viewModel.counts,
                    customFilters: writingFilter.filters,
                    learnBadge: finishedFolder.badgeCount,
                    speaking: SpeakingPresentation(summary: viewModel.speakingSummary, typingWPM: SpeakingEfficiency.defaultTypingWPM),
                    onOpen: open
                )
                WFVerticalHairline()
            }
            VStack(spacing: 0) {
                toolbar(visibility, inspectorFits: inspectorFits)
                WFHairline()

                if permissionsManager.hasCompletedInitialCheck,
                   requiresInputMonitoring,
                   !permissionsManager.isInputMonitoringPermissionGranted {
                    InputMonitoringNotice(shortcut: currentShortcutDescription) {
                        permissionsManager.requestInputMonitoringPermissionOrOpenSystemPreferences()
                    }
                }

                HistoryProblemNotice(store: viewModel.recordingStore)
                SaveFailureNotice(store: viewModel.recordingStore)
                RegenerationNotices(queue: viewModel.transcriptionQueue)
                RemovedAppRulesNotice()

                if page == .history(.meetings) {
                    MeetingStartHeader(
                        status: .of(meeting: meetingController.state, startedAt: meetingController.startedAt),
                        title: $meetingTitle,
                        focusRequested: $meetingNameFocusRequested,
                        onStart: {
                            // The default name carries the start time, so it is made now.
                            _ = meetingController.start(title: refreshMeetingTitle(force: false))
                        },
                        onStop: { Task { await meetingController.stop() } },
                        recorder: meetingController.recorder
                    )
                    .background(ThemePalette.contentBackground(colorScheme))
                }

                if page.historyScope == nil {
                    pageContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(ThemePalette.contentBackground(colorScheme))
                } else {
                HStack(spacing: 0) {
                    HistoryList(
                        history: viewModel.history,
                        search: viewModel.search,
                        live: viewModel.live,
                        showsLiveRow: viewModel.scope == .all,
                        selection: $selectedID,
                        regenerationFilters: writingFilter.filters,
                        shortcut: currentShortcutDescription,
                        onDelete: viewModel.deleteRecording
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .environment(\.historyInspectorShown, visibility.inspector)

                    if visibility.inspector {
                        WFVerticalHairline()
                        InspectorPane(
                            history: viewModel.history,
                            store: viewModel.recordingStore,
                            selectedID: selectedID,
                            regenerationFilters: writingFilter.filters,
                            onDelete: viewModel.deleteRecording,
                            tab: $inspectorTab
                        )
                        .frame(width: shownWidth)
                        .transition(.move(edge: .trailing))
                    }
                }
                .focusedSceneValue(\.inspectorCommand, inspectorFits ? InspectorCommand(
                    isShown: inspectorRequested, toggle: { setInspectorShown(!inspectorRequested) }
                ) : nil)
                .overlay(alignment: .trailing) {
                    if inspectorFits {
                        inspectorEdge(shownWidth: visibility.inspector ? shownWidth : nil, windowWidth: width)
                    }
                }
                .background(ThemePalette.contentBackground(colorScheme))
                }
            }
        }
    }

    /// The strip that drags the inspector's left edge: over its hairline
    /// while it shows, near the window's right edge while it is hidden.
    /// It stays one view in both places, so a drag that hides or brings
    /// back the inspector keeps going.
    private func inspectorEdge(shownWidth: CGFloat?, windowWidth: CGFloat) -> some View {
        let strip: CGFloat = shownWidth == nil ? 5 : 7
        return PaneResizeHandle(
            onChanged: { translation in
                if inspectorDrag == nil { inspectorDragStart = shownWidth ?? 0 }
                inspectorDrag = MainWindowPanes.inspectorDrag(
                    startWidth: inspectorDragStart, translation: translation, windowWidth: windowWidth
                )
            },
            onEnded: { translation in
                // A click on the edge leaves the inspector as it was.
                guard inspectorDrag != nil || translation != 0 else { return }
                let start = inspectorDrag == nil ? (shownWidth ?? 0) : inspectorDragStart
                switch MainWindowPanes.inspectorDrag(startWidth: start, translation: translation, windowWidth: windowWidth) {
                case .shown(let width):
                    inspectorWidth = Double(width)
                    inspectorRequested = true
                case .hidden:
                    inspectorRequested = false
                }
                inspectorDrag = nil
            },
            accessibilityLabel: shownWidth == nil ? "Drag to show the inspector" : "Drag to resize the inspector"
        )
        .frame(width: strip)
        // While the inspector shows, mostly over it, so History's scroller
        // stays clickable. While hidden, 4 points in from the window's right
        // edge: AppKit takes a drag on the last few points to resize the
        // window, which would win over a strip flush with the edge.
        .offset(x: shownWidth.map { -($0 + 1) + strip - 2 } ?? -4)
    }

    private func setInspectorShown(_ shown: Bool) {
        withAnimation(WFMotion.unlessReduced(WFMotion.gentle, reduceMotion)) {
            inspectorRequested = shown
        }
    }

    /// The page in place of History and the inspector.
    @ViewBuilder
    private var pageContent: some View {
        switch page {
        case .history:
            EmptyView()
        case .filters:
            FiltersOverviewPage(writingFilter: writingFilter, onOpen: { show($0) })
        case .auto:
            AutoFilterPage(writingFilter: writingFilter, onOpen: { show($0) })
        case .filter(let selection):
            FilterPage(
                selection: selection,
                writingFilter: writingFilter,
                store: viewModel.recordingStore,
                learningSession: learningSession,
                finishedFolder: finishedFolder,
                training: trainingSession,
                onOpen: { show($0) },
                onMakeFilter: { seed in leave { show(.newFilter, seed: seed) } },
                onLearn: {
                    leave {
                        learnTarget = selection
                        show(.learn)
                    }
                }
            )
            .id(selection)
        case .newFilter:
            NewFilterPage(
                writingFilter: writingFilter,
                basedOn: newFilterSeed?.basedOn,
                copying: newFilterSeed?.copying,
                onOpen: { show($0) }
            )
            .id(newFilterSeed?.id)
        case .words:
            WordsPage()
        case .learn:
            LearnPage(finishedFolder: finishedFolder, training: trainingSession, teaches: learnTarget, onOpen: { show($0) })
        case .settings:
            SettingsView(
                target: $settingsTarget, credentials: credentials, unsavedKeys: unsavedKeys
            )
        }
    }

    private func toolbar(_ visibility: MainWindowPanes.Visibility, inspectorFits: Bool) -> some View {
        let scope = page.historyScope
        let canStartMeeting = MoreMenuItem.meetingAvailable(isMeetingBusy: meetingController.isBusy)
        return HistoryToolbar(
            title: page.title,
            subtitle: scope.map { $0.countLabel(viewModel.counts.count(for: $0)) } ?? "",
            // Without the sidebar the traffic lights sit at the toolbar's start.
            leadingInset: visibility.sidebar ? WFSpace.lg : WFChrome.trafficLightInset,
            search: scope == nil ? nil : viewModel.search,
            more: MoreMenuItem.items(
                canStartMeeting: canStartMeeting,
                canDeleteAll: !viewModel.historyIsOut
                    && (!viewModel.historyIsEmpty || viewModel.searchIsActive || viewModel.hasSetAsideHistory),
                showsPages: !visibility.sidebar,
                learnBadge: finishedFolder.badgeCount
            ),
            onMore: { action in
                switch action {
                case .startMeeting:
                    leave {
                        show(.history(.meetings))
                        meetingNameFocusRequested = true
                    }
                case .open(let page):
                    leave { show(page) }
                case .settings:
                    open(.settings)
                case .deleteAll:
                    showDeleteConfirmation = true
                }
            },
            inspectorToggle: inspectorFits && scope != nil
                ? (isShown: inspectorRequested, toggle: { setInspectorShown(!inspectorRequested) })
                : nil,
            microphoneMenu: AnyView(MoreMicrophoneItems(microphoneService: viewModel.microphoneService)),
            moreBadge: visibility.sidebar ? 0 : finishedFolder.badgeCount,
            filterChip: {
                // Without the sidebar the window is narrow, so the chip shows only its symbol.
                ToolbarFilterChip(showsTitle: visibility.sidebar) { leave { show(.filters) } }
            },
            recordControl: {
                ToolbarRecordControl(
                    viewModel: viewModel,
                    transcriptionService: viewModel.transcriptionService,
                    transcriptionQueue: viewModel.transcriptionQueue,
                    microphoneService: viewModel.microphoneService,
                    meetingController: meetingController,
                    shortcut: currentShortcutDescription
                )
            }
        )
    }

    private func open(_ destination: SidebarDestination) {
        switch destination.route {
        case .page(let page):
            // The open page's own row goes nowhere, except from a copy to a
            // blank New filter.
            guard page != self.page || newFilterSeed != nil || page.historyScope != nil else { return }
            leave {
                if case .history = page { selectedID = nil }
                show(page)
            }
        case .settings(let group):
            leave {
                settingsTarget = group
                show(.settings)
            }
        }
    }

    /// Goes at once, or once the person agrees to lose the open page's
    /// unsaved filter work. A page's own Save and Delete need no question.
    private func leave(_ go: @escaping () -> Void) {
        if hasUnsavedFilterWork {
            pendingLeave = go
        } else {
            go()
        }
    }

    private func show(_ page: MainWindowPage, seed: NewFilterSeed? = nil) {
        if let scope = page.historyScope, scope != viewModel.scope {
            viewModel.show(scope)
        }
        if page != .learn { learnTarget = nil }
        newFilterSeed = seed
        self.page = page
        if page == .history(.meetings) { refreshMeetingTitle(force: false) }
    }

    /// Fills the meeting name with the current default unless the person
    /// typed their own, or `force`s it after a meeting was saved, and
    /// returns the name the field now holds.
    @discardableResult
    private func refreshMeetingTitle(force: Bool) -> String {
        guard force || meetingTitle == meetingDefaultTitle else { return meetingTitle }
        let title = MeetingSessionController.defaultTitle()
        meetingTitle = title
        meetingDefaultTitle = title
        return title
    }
}

/// The inspector beside History. It observes History itself, so it shows
/// the selected row as it changes, and reads the row's kept evidence.
struct InspectorPane: View {
    @ObservedObject var history: RecordingHistoryModel
    let store: RecordingStore
    let selectedID: UUID?
    let regenerationFilters: [CustomCleanupFilter]
    let onDelete: (Recording) -> Void
    @Binding var tab: InspectorTab
    private let audioRecorder = AudioRecorder.shared
    @Environment(\.transcriptPasteboard) private var pasteboardName
    @State private var source: DictationSource?
    @State private var changes: [Range<String.Index>] = []
    /// Which recording, in which state, `source` and `changes` were read for.
    @State private var sourceKey: SourceKey?
    @State private var isPlaying = false

    private struct SourceKey: Equatable {
        let id: UUID
        let status: RecordingStatus
        let transcription: String
    }

    private var recording: Recording? {
        guard let selectedID else { return nil }
        return history.recordings.first { $0.id == selectedID }
    }

    var body: some View {
        let recording = recording
        let key = recording.map { SourceKey(id: $0.id, status: $0.status, transcription: $0.transcription) }
        let audioURL = recording?.playableAudioURL
        HistoryInspector(
            recording: recording,
            source: sourceKey == key ? source : nil,
            sourceLoaded: sourceKey == key,
            changes: sourceKey == key ? changes : [],
            isPlaying: isPlaying,
            regenerationFilters: regenerationFilters,
            actions: recording.map { actions(for: $0, audioURL: audioURL) } ?? HistoryItemActions(hasAudio: false),
            tab: $tab
        )
        .task(id: key) {
            guard let key, let recording else { return }
            let loaded = try? await store.dictationSource(for: key.id)
            guard !Task.isCancelled else { return }
            source = loaded
            changes = loaded?.recognizerText.map {
                CleanupChangeMarks.changedRanges(written: HistoryRow.displayText(for: recording), heard: $0)
            } ?? []
            sourceKey = key
        }
        .onReceive(
            audioRecorder.$isPlaying.combineLatest(audioRecorder.$currentlyPlayingURL)
                .map { playing, url in playing && url != nil && url == audioURL }
                .removeDuplicates()
        ) { isPlaying = $0 }
    }

    private func actions(for recording: Recording, audioURL: URL?) -> HistoryItemActions {
        HistoryItemActions(
            hasAudio: audioURL != nil,
            play: {
                if isPlaying {
                    audioRecorder.stopPlaying()
                } else {
                    audioRecorder.playHistoryRecording(recording, in: store)
                }
            },
            copy: { copy(recording.transcription) },
            copyText: copy,
            regenerate: {
                Task { await TranscriptionQueue.shared.requeueRecording(recording) }
            },
            regenerateWith: { selection in
                Task { await TranscriptionQueue.shared.requeueRecording(recording, with: selection) }
            },
            delete: { onDelete(recording) }
        )
    }

    private func copy(_ text: String) {
        let pasteboard = NSPasteboard(name: pasteboardName)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

struct InputMonitoringNotice: View {
    let shortcut: String
    let onEnable: () -> Void

    var body: some View {
        NoticeBanner(
            message: "Enable Input Monitoring to use \(shortcut).",
            button: "Enable", buttonLabel: "Enable Input Monitoring", action: onEnable
        )
    }
}

/// The newest failed Regenerate; dismissing it shows the one before.
struct RegenerationNotices: View {
    @ObservedObject var queue: TranscriptionQueue

    var body: some View {
        if let notice = queue.regenerationNotices.last {
            NoticeBanner(message: notice.message, button: "Dismiss", buttonLabel: "Dismiss") {
                queue.dismissRegenerationNotice(notice.id)
            }
        }
    }
}

/// Says what became of the last thing History could not save.
struct SaveFailureNotice: View {
    @ObservedObject var store: RecordingStore

    var body: some View {
        if let failure = store.saveFailure {
            NoticeBanner(
                message: failure.description, button: "Dismiss", buttonLabel: "Dismiss",
                showInFinder: failure.audio.isEmpty ? nil : { NSWorkspace.shared.activateFileViewerSelecting(failure.audio) }
            ) {
                store.saveFailure = nil
            }
        }
    }
}

/// One line under the toolbar that needs the person's attention.
private struct NoticeBanner: View {
    let message: String
    let button: String
    let buttonLabel: String
    var showInFinder: (() -> Void)?
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: WFSpace.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(ThemePalette.caution(colorScheme))
                .accessibilityHidden(true)
            Text(message)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: WFSpace.sm)
            if let showInFinder {
                Button("Show in Finder", action: showInFinder)
                    .controlSize(.small)
            }
            Button(button, action: action)
                .controlSize(.small)
                .accessibilityLabel(buttonLabel)
        }
        .padding(.horizontal, WFSpace.md)
        .padding(.vertical, WFSpace.sm)
        .background(
            ThemePalette.caution(colorScheme).opacity(0.12),
            in: RoundedRectangle(cornerRadius: WFRadius.panel, style: .continuous)
        )
        .padding(.horizontal, WFSpace.md)
        .padding(.top, WFSpace.sm)
        .background(ThemePalette.contentBackground(colorScheme))
    }
}

/// Says that History's own file is not in use, and offers the two ways back.
struct HistoryProblemNotice: View {
    @ObservedObject var store: RecordingStore
    @State private var isWorking = false
    @State private var hasRetried = false
    @State private var isConfirmingStartFresh = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let problem = store.historyProblem {
            HStack(spacing: WFSpace.sm) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(ThemePalette.caution(colorScheme))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: WFSpace.xs) {
                    Text(hasRetried ? "History still can’t open" : "History couldn’t open")
                        .font(.callout.weight(.semibold))
                    Text(problem.reason + " Nothing was deleted. " + (problem.keepsNewDictations
                        ? "New dictations are saved and will join it."
                        : "New dictations stay here only until you quit."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: WFSpace.sm)
                Button("Start Fresh…") { isConfirmingStartFresh = true }
                Button("Try Again") { reopen(startingFresh: false) }
            }
            .controlSize(.small)
            .disabled(isWorking)
            .padding(.horizontal, WFSpace.md)
            .padding(.vertical, WFSpace.sm)
            .background(
                ThemePalette.caution(colorScheme).opacity(0.12),
                in: RoundedRectangle(cornerRadius: WFRadius.panel, style: .continuous)
            )
            .padding(.horizontal, WFSpace.md)
            .padding(.top, WFSpace.sm)
            .background(ThemePalette.contentBackground(colorScheme))
            .confirmationDialog("Start a new History?", isPresented: $isConfirmingStartFresh, titleVisibility: .visible) {
                Button("Start Fresh") { reopen(startingFresh: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Your current History file is kept under a new name and shown in Finder. Recordings stay on this Mac.")
            }
        }
    }

    private func reopen(startingFresh: Bool) {
        isWorking = true
        Task {
            let aside = await store.reopenHistory(startingFresh: startingFresh)
            isWorking = false
            hasRetried = store.historyProblem != nil
            if store.historyProblem == nil { OpenSuperWhisperApp.startTranscriptionQueue() }
            if let aside { NSWorkspace.shared.activateFileViewerSelecting([aside]) }
        }
    }
}

/// Consecutive History rows from one calendar day, newest first.
struct HistoryDay: Identifiable, Equatable {
    let id: String
    let title: String
    var recordings: [Recording]

    static func group(_ recordings: [Recording], calendar: Calendar = .current) -> [HistoryDay] {
        var days: [HistoryDay] = []
        var lastStart: Date?
        for recording in recordings {
            let start = calendar.startOfDay(for: recording.timestamp)
            if start == lastStart, !days.isEmpty {
                days[days.count - 1].recordings.append(recording)
            } else {
                days.append(HistoryDay(
                    id: "\(start.timeIntervalSince1970)-\(days.count)",
                    title: WFDateFormat.dayLabel(recording.timestamp),
                    recordings: [recording]
                ))
                lastStart = start
            }
        }
        return days
    }
}

struct HistoryDayHeader: View {
    let title: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(title)
            .font(WFType.sectionLabel)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, HistoryRow.horizontalPadding)
            .padding(.top, WFSpace.lg)
            .padding(.bottom, WFSpace.xs)
            .background(ThemePalette.contentBackground(colorScheme))
            .accessibilityAddTraits(.isHeader)
    }
}

/// Between rows of one day, from where the words start, so app icons
/// stand in an unbroken column.
struct HistoryRowSeparator: View {
    var body: some View {
        WFHairline()
            .padding(.leading, HistoryRow.textLeadingInset)
            .padding(.trailing, HistoryRow.horizontalPadding)
    }
}

struct HistoryLoadError: View {
    let message: String
    let onRetry: () -> Void
    /// A single-line bar under rows already on screen, instead of the
    /// centered message an empty History shows.
    var compact = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if compact {
            HStack(spacing: WFSpace.sm) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(ThemePalette.caution(colorScheme))
                    .accessibilityHidden(true)
                Text("Couldn’t load more history")
                    .font(.callout)
                    .lineLimit(1)
                Spacer(minLength: WFSpace.sm)
                Button("Try Again", action: onRetry)
                    .controlSize(.small)
            }
            .padding(.horizontal, WFSpace.lg)
            .padding(.vertical, WFSpace.sm)
            .background(ThemePalette.chromeBackground(colorScheme))
            .overlay(alignment: .top) { WFHairline() }
        } else {
            VStack(spacing: WFSpace.sm) {
                Label("Couldn’t load history", systemImage: "exclamationmark.triangle")
                    .font(.headline)
                Text(message).font(.callout).foregroundStyle(.secondary)
                Button("Try Again", action: onRetry)
            }
            .multilineTextAlignment(.center)
        }
    }
}

struct HistoryEmptyState: View {
    let isSearching: Bool
    var query = ""
    /// The saved dictation shortcut, so the first thing the window teaches
    /// is the one thing to do.
    var shortcut = ""

    static func guidance(shortcut: String) -> String {
        shortcut.isEmpty
            ? "Click the record button above and start talking.\nYou can also drop an audio file here."
            : "Press \(shortcut) in any app and start talking.\nYou can also drop an audio file here."
    }

    var body: some View {
        if isSearching {
            message(
                title: query.isEmpty ? "No results" : "No results for “\(query)”",
                detail: "Check the spelling or try another search."
            ) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 30, weight: .regular))
                    .foregroundStyle(.tertiary)
            }
        } else {
            message(title: "Your dictations will appear here", detail: Self.guidance(shortcut: shortcut)) {
                WorkFlowMark(size: 52)
            }
        }
    }

    /// A quiet message in the middle of an empty History.
    private func message<Icon: View>(title: String, detail: String, @ViewBuilder icon: () -> Icon) -> some View {
        VStack(spacing: WFSpace.sm) {
            icon()
                .padding(.bottom, WFSpace.xs)
                .accessibilityHidden(true)
            Text(title)
                .font(WFType.title)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text(detail)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 340)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct PermissionsView: View {
    @ObservedObject var permissionsManager: PermissionsManager
    @AppStorage(RenamedAppMigration.didMigrateFromChatKey) private var didMigrateFromChat = false

    var body: some View {
        VStack(spacing: 20) {
            Spacer()

            // Centered in the window and no wider than a readable column.
            VStack(spacing: WFSpace.md) {
                WorkFlowMark(size: 52)
                    .padding(.bottom, WFSpace.xs)
                Text("Permissions needed")
                    .font(WFType.title)
                    .padding(.bottom, WFSpace.sm)

                if didMigrateFromChat {
                    Text("WorkFlow now has its own macOS identity. Your settings and History were preserved, but macOS needs these permissions once more.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .accessibilityLabel("WorkFlow was renamed. Settings and History were preserved. Grant permissions once more.")
                }

                PermissionRow(
                    isGranted: permissionsManager.isMicrophonePermissionGranted,
                    title: "Microphone Access",
                    description: "Required for audio recording",
                    action: {
                        permissionsManager.requestMicrophonePermissionOrOpenSystemPreferences()
                    }
                )

                PermissionRow(
                    isGranted: permissionsManager.isAccessibilityPermissionGranted,
                    title: "Accessibility Access",
                    description: "Required to paste transcriptions into other apps",
                    action: { permissionsManager.requestAccessibilityPermissionOrOpenSystemPreferences() }
                )
            }
            .frame(maxWidth: 480)

            Spacer()
        }
        .padding()
    }
}

struct PermissionRow: View {
    let isGranted: Bool
    let title: String
    let description: String
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // The description sits under its title, not under the icon.
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: isGranted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(isGranted ? ThemePalette.success(colorScheme) : ThemePalette.caution(colorScheme))
                .font(.headline)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                Text(description)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: WFSpace.md)

            if !isGranted {
                Button("Grant Access") {
                    action()
                }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("Grant \(title)")
            }
        }
        .padding()
        .surfaceCard()
    }
}

private struct TranscriptPasteboardKey: EnvironmentKey {
    static let defaultValue: NSPasteboard.Name = .general
}

extension EnvironmentValues {
    /// Where Copy Transcript writes; tests use a private pasteboard.
    var transcriptPasteboard: NSPasteboard.Name {
        get { self[TranscriptPasteboardKey.self] }
        set { self[TranscriptPasteboardKey.self] = newValue }
    }
}

enum HistoryRowAction: CaseIterable {
    case play, copy, regenerate, delete
}

/// What a History row offers and when. The row's own buttons, its actions
/// menu, its context menu, and its VoiceOver actions all read from here.
struct HistoryRowActions {
    let recording: Recording
    let hasAudio: Bool
    let isPlaying: Bool

    var isPending: Bool {
        recording.status == .pending || recording.status == .converting || recording.status == .transcribing
    }

    var hasText: Bool {
        !HistoryRow.displayText(for: recording).isEmpty
    }

    func isEnabled(_ action: HistoryRowAction) -> Bool {
        switch action {
        case .play: return isPlaying || (!isPending && recording.status != .failed && hasAudio)
        case .copy: return hasText && recording.status != .failed
        case .regenerate: return !isPending && hasAudio
        case .delete: return true
        }
    }

    func title(_ action: HistoryRowAction) -> String {
        switch action {
        case .play: return isPlaying ? "Stop Playback" : "Play Recording"
        case .copy: return "Copy Transcript"
        case .regenerate: return "Regenerate Transcript"
        case .delete: return "Delete Recording"
        }
    }

    func systemImage(_ action: HistoryRowAction) -> String {
        switch action {
        case .play: return isPlaying ? "stop.fill" : "play"
        case .copy: return "doc.on.doc"
        case .regenerate: return "arrow.clockwise"
        case .delete: return "trash"
        }
    }

    /// Shown on the row besides its actions menu: Stop while playing, then
    /// Regenerate for a failed transcription that kept its audio, else Copy
    /// once there is text to copy.
    var visible: [HistoryRowAction] {
        let primary: HistoryRowAction = recording.status == .failed && hasAudio ? .regenerate : .copy
        return (isPlaying ? [.play, primary] : [primary]).filter(isEnabled)
    }
}
