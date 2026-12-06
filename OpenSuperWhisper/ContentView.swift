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
    @Published var historyDeletionError: String?
    /// This month's speaking-versus-typing totals for the main window's summary.
    @Published private(set) var speakingSummary = SpeakingSummary.empty
    private var speakingSummaryTask: Task<Void, Never>?
    
    private var cancellables = Set<AnyCancellable>()
    private var recorderSessionID: UUID?
    /// The recording's recognition while it is recorded, if the engine can.
    private var liveTranscription: LiveTranscription?

    /// Nil uses the shared service. History pages always come from
    /// `recordingStore` as it was at init.
    init(
        transcriptionService: TranscriptionService? = nil,
        transcriptionQueue: TranscriptionQueue? = nil,
        recordingStore: RecordingStore? = nil
    ) {
        let recordingStore = recordingStore ?? .shared
        self.transcriptionService = transcriptionService ?? .shared
        self.transcriptionQueue = transcriptionQueue ?? .shared
        self.recordingStore = recordingStore
        let history = RecordingHistoryModel(prefetchesFirstPage: true) { query, limit, offset in
            if query.isEmpty {
                return try await recordingStore.fetchRecordings(limit: limit, offset: offset)
            }
            return try await recordingStore.searchRecordingsAsync(query: query, limit: limit, offset: offset)
        }
        self.history = history
        search = HistorySearch { [weak history] query in history?.search(query: query) }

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

        search.$debounced
            .map { !$0.isEmpty }
            .removeDuplicates()
            .sink { [weak self] isActive in
                MainActor.assumeIsolated {
                    guard let self, self.searchIsActive != isActive else { return }
                    self.searchIsActive = isActive
                }
            }
            .store(in: &cancellables)

        recorder.$isRecording.combineLatest(recorder.$isConnecting)
            .receive(on: RunLoop.main)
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
            .receive(on: RunLoop.main)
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
        } else if isConnecting {
            if state != .connecting { state = .connecting }
            resetRecordingStart()
        } else if state == .recording || state == .connecting {
            state = .idle
            resetRecordingStart()
        }
    }
    
    func loadInitialData() {
        refreshHistory()
    }

    func refreshHistory() {
        history.refresh()
        refreshSpeakingSummary()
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

    func retryLoading() {
        history.loadMore()
    }

    func search(query: String) {
        history.search(query: query)
    }

    func handleProgressUpdate(id: UUID, transcription: String?, progress: Float, status: RecordingStatus, isRegeneration: Bool?) {
        if let index = recordings.firstIndex(where: { $0.id == id }) {
            if let transcription = transcription {
                recordings[index].transcription = transcription
            }
            recordings[index].progress = progress
            recordings[index].status = status
            if let isRegeneration = isRegeneration {
                recordings[index].isRegeneration = isRegeneration
            }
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
        }
    }

    var isRecording: Bool {
        guard let sessionID = recorderSessionID, recorder.ownsRecordingSession(sessionID) else { return false }
        return recorder.isRecording
    }
    
    func startRecording() {
        guard !MeetingSessionController.shared.isRecording else { return }
        guard microphoneService.getActiveMicrophone() != nil else { return }

        if microphoneService.isActiveMicrophoneRequiresConnection() {
            state = .connecting
            resetRecordingStart()
        } else {
            state = .recording
            recordingStartedAt = Date()
        }
        
        let sessionID = UUID()
        guard recorder.startRecording(sessionID: sessionID, completion: { [weak self] startError in
            guard let startError else { return }
            Task { @MainActor in
                guard let self, self.recorderSessionID == sessionID else { return }
                self.recorderSessionID = nil
                self.state = .idle
                self.resetRecordingStart()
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
        // Processing is timed from the moment the person stopped speaking.
        let stoppedAt = ContinuousClock.now
        
        IndicatorWindowManager.shared.hide()

        Task { [weak self] in
            guard let self = self else { return }
            
            if let tempURL = await self.recorder.stopRecording(sessionID: sessionID) {
                await self.finishRecording(audioAt: tempURL, stoppedAt: stoppedAt, live: live)
            } else {
                if let live { await live.cancel() }
                await MainActor.run {
                    self.state = .idle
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
            rawText = try await transcriptionService.transcribeAudio(url: tempURL, settings: Settings(), live: live)
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: tempURL)
            state = .idle
            return
        } catch {
            print("Audio-file transcription failed; the audio is kept in History.")
            let plan = cleanupPipeline.selectedPlan()
            let saved = await recordingStore.addFailedDictation(
                audioAt: tempURL,
                error: error,
                duration: duration,
                selectedFilter: plan.provisionalFilter,
                autoConfig: plan.autoConfig,
                cleanupRequested: cleanupPipeline.cleanupRequested(targetBundleID: nil),
                targetBundleID: nil,
                recordingStartedAt: nil,
                keepAudio: recorder.keepTemporaryRecording
            )
            recordingError = saved
                ? "WorkFlow couldn’t transcribe this recording. Its audio is saved in History, so you can select Regenerate to try again."
                : "The recording could not be transcribed or saved. Please try again."
            state = .idle
            return
        }

        do {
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
                    tokenEstimatorID: cleanup.tokenEstimatorID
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

                do {
                    try await self.recordingStore.addRecordingSync(newRecording, source: source)
                } catch {
                    // No history row owns this audio.
                    if let audioURL { try? FileManager.default.removeItem(at: audioURL) }
                    throw error
                }
                self.recordingStore.measureSpeechActivityInBackground(for: recordingId)

            }
        } catch {
            self.recordingError = "The recording could not be saved to History. Please try again."
            print("Saving the recording failed.")
            try? FileManager.default.removeItem(at: tempURL)
        }

        await MainActor.run {
            self.state = .idle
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

struct ContentView: View {
    @StateObject private var viewModel: ContentViewModel
    @StateObject private var permissionsManager: PermissionsManager
    @StateObject private var meetingController = MeetingSessionController.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var isSettingsPresented = false
    @ObservedObject private var finishedFolder: FinishedFolderSession
    @State private var settingsPane = SettingsPane.dictation
    @State private var showDeleteConfirmation = false
    @State private var showMeetingNamePrompt = false
    @State private var meetingTitle = MeetingSessionController.defaultTitle()
    /// The floating dictation bar's height, which History keeps clear at
    /// its end. It is the same in every dictation state.
    @State private var dockHeight: CGFloat = DictationDock.expectedHeight
    private var writingFilter = WritingFilterPreferences()
    @AppStorage(SpeakingEfficiency.typingWPMKey) private var typingWPM = SpeakingEfficiency.defaultTypingWPM
    @AppStorage("modifierOnlyHotkey") private var modifierOnlyHotkeyRaw = ModifierKey.fn.rawValue
    @AppStorage("modifierChordHotkey") private var modifierChordHotkeyRaw = ModifierChord.none.rawValue

    /// Nil uses the shared services and live permission checks.
    @MainActor
    init(viewModel: ContentViewModel? = nil, permissionsManager: PermissionsManager? = nil,
         finishedFolder: FinishedFolderSession? = nil) {
        _viewModel = StateObject(wrappedValue: viewModel ?? ContentViewModel())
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
            chord: ModifierChord(rawValue: modifierChordHotkeyRaw) ?? .none,
            modifierKey: ModifierKey(rawValue: modifierOnlyHotkeyRaw) ?? .none,
            secondaryModifierKey: .none
        ).requiresInputMonitoring
    }

    var body: some View {
        FixedMinimumSizeLayout(minimum: CGSize(width: 440, height: 460), ideal: CGSize(width: 560, height: 720)) {
            Group {
                if permissionsManager.hasCompletedInitialCheck,
                   !permissionsManager.isMicrophonePermissionGranted
                    || !permissionsManager.isAccessibilityPermissionGranted
                {
                    PermissionsView(permissionsManager: permissionsManager)
                } else {
                    VStack(spacing: 0) {
                        MainToolbar(
                            search: viewModel.search,
                            meetingLabel: meetingController.statusLabel,
                            isMeetingRecording: meetingController.isRecording,
                            isMeetingInProgress: meetingController.isBusy,
                            isMeetingAvailable: MainToolbar.meetingAvailable(
                                isMeetingRecording: meetingController.isRecording,
                                isMeetingBusy: meetingController.isBusy,
                                dictationState: viewModel.state
                            ),
                            canDeleteAll: !(viewModel.historyIsEmpty && !viewModel.searchIsActive),
                            onMeeting: {
                                if meetingController.isRecording {
                                    Task { await meetingController.stop() }
                                } else {
                                    meetingTitle = MeetingSessionController.defaultTitle()
                                    showMeetingNamePrompt = true
                                }
                            },
                            onDeleteAll: { showDeleteConfirmation = true },
                            onSettings: {
                                // Files waiting to learn open where Learn is.
                                SettingsRequest.open(pane: finishedFolder.badgeCount > 0 ? .personalize : nil)
                            },
                            settingsBadge: finishedFolder.badgeCount
                        )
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
                            Text("This deletes every recording, including recordings outside the current search. This cannot be undone.")
                        }
                        WFHairline()

                        if permissionsManager.hasCompletedInitialCheck,
                           requiresInputMonitoring,
                           !permissionsManager.isInputMonitoringPermissionGranted {
                            InputMonitoringNotice(shortcut: currentShortcutDescription) {
                                permissionsManager.requestInputMonitoringPermissionOrOpenSystemPreferences()
                            }
                        }

                        SearchInactive(search: viewModel.search) {
                            SpeakingSummaryStrip(
                                presentation: SpeakingPresentation(summary: viewModel.speakingSummary, typingWPM: typingWPM)
                            ) { SettingsRequest.open(pane: .dictation) }
                        }

                        // The dictation bar floats over the History, which
                        // scrolls beneath it and keeps its last row clear of
                        // it. The bar is a sibling of the list, never part of
                        // it, so a History refresh cannot rebuild its controls.
                        ZStack(alignment: .bottom) {
                            HistoryList(
                                history: viewModel.history,
                                search: viewModel.search,
                                regenerationFilters: writingFilter.filters,
                                shortcut: currentShortcutDescription,
                                bottomInset: dockHeight,
                                onDelete: viewModel.deleteRecording
                            )
                                .frame(maxWidth: .infinity, maxHeight: .infinity)

                            DictationControls(
                                viewModel: viewModel,
                                transcriptionService: viewModel.transcriptionService,
                                transcriptionQueue: viewModel.transcriptionQueue,
                                microphoneService: viewModel.microphoneService,
                                meetingController: meetingController,
                                shortcut: currentShortcutDescription,
                                writingFilter: writingFilter
                            )
                            .background { DockScrim() }
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { dockHeight = $0 }
                        }
                        .background(ThemePalette.contentBackground(colorScheme))
                    }
                    // The toolbar row is the title bar, beside the traffic lights.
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
        .onReceive(NotificationCenter.default.publisher(for: RecordingStore.recordingsDidUpdateNotification)) { _ in
            viewModel.refreshHistory()
        }
        .fileDropHandler()
        .sheet(isPresented: $isSettingsPresented) {
            SettingsView(selection: $settingsPane, finishedFolder: finishedFolder)
        }
        .alert("Start meeting recording", isPresented: $showMeetingNamePrompt) {
            TextField("Meeting name", text: $meetingTitle)
            Button("Cancel", role: .cancel) {}
            Button("Start") {
                _ = meetingController.start(title: meetingTitle)
            }
        } message: {
            Text("\(AppIdentity.productName) records locally until you stop it. Meeting mode never pastes into another app.")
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
            "Recording failed",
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
        .modifier(OpenSettingsRequests(isPresented: $isSettingsPresented, pane: $settingsPane))
        .onDisappear { viewModel.search.cancel() }
    }
}


/// What scrolls beneath the floating dictation bar fades into the window
/// instead of being cut off at the bar's edge.
struct DockScrim: View {
    @Environment(\.colorScheme) private var colorScheme

    /// How far above the bar the fade starts.
    static let lead: CGFloat = 28

    var body: some View {
        let surface = ThemePalette.contentBackground(colorScheme)
        LinearGradient(
            stops: [
                .init(color: surface.opacity(0), location: 0),
                .init(color: surface.opacity(0.9), location: 0.35),
                .init(color: surface, location: 1),
            ],
            startPoint: .top, endPoint: .bottom
        )
        // The fade begins a line of text above the bar.
        .padding(.top, -Self.lead)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The toolbar's search field. Only this view observes the typed text.
private struct HistorySearchField: View {
    @ObservedObject var search: HistorySearch

    var body: some View {
        SearchField(text: $search.text, prompt: "Search History")
            .onChange(of: search.text) { _, query in search.textChanged(query) }
    }
}

/// Shows its content only while no search is applied.
private struct SearchInactive<Content: View>: View {
    @ObservedObject var search: HistorySearch
    @ViewBuilder let content: () -> Content

    var body: some View {
        if search.debounced.isEmpty {
            content()
        }
    }
}

/// The History list. It observes the history and the applied query itself,
/// so a page or a keystroke re-renders only the list.
struct HistoryList: View {
    @ObservedObject var history: RecordingHistoryModel
    @ObservedObject var search: HistorySearch
    let regenerationFilters: [CustomCleanupFilter]
    let shortcut: String
    /// Room kept clear at the end of the list for what floats over it.
    var bottomInset: CGFloat = 0
    let onDelete: (Recording) -> Void

    private static let topAnchor = "history-list-top"

    /// The load-error bar under the rows already keeps the list clear.
    private var listEndInset: CGFloat {
        history.errorMessage == nil ? bottomInset : 0
    }

    var body: some View {
        if history.recordings.isEmpty {
            Group {
                if history.isInitialLoading {
                    ProgressView("Loading history…")
                } else if let error = history.errorMessage {
                    HistoryLoadError(message: error, onRetry: { history.loadMore() })
                } else {
                    HistoryEmptyState(isSearching: !search.debounced.isEmpty, query: search.debounced,
                                      shortcut: shortcut)
                }
            }
            .padding(WFSpace.xl)
            .padding(.bottom, bottomInset)
        } else {
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                            Color.clear.frame(height: 0).id(Self.topAnchor).accessibilityHidden(true)
                            ForEach(history.days) { day in
                                Section {
                                    ForEach(day.recordings) { recording in
                                        RecordingRow(
                                            recording: recording,
                                            searchQuery: search.debounced,
                                            onDelete: {
                                                onDelete(recording)
                                            },
                                            onRegenerate: {
                                                Task {
                                                    await TranscriptionQueue.shared.requeueRecording(recording)
                                                }
                                            },
                                            onRegenerateWith: { selection in
                                                Task {
                                                    await TranscriptionQueue.shared.requeueRecording(recording, with: selection)
                                                }
                                            },
                                            regenerationFilters: regenerationFilters
                                        )
                                        .id(recording.id)
                                        .onAppear {
                                            if recording.id == history.recordings.last?.id {
                                                history.loadMore()
                                            }
                                        }
                                        if recording.id != day.recordings.last?.id {
                                            HistoryRowSeparator()
                                        }
                                    }
                                } header: {
                                    HistoryDayHeader(title: day.title)
                                }
                            }

                            if history.isLoadingMore {
                                ProgressView()
                                    .controlSize(.small)
                                    .frame(maxWidth: .infinity)
                                    .padding(WFSpace.md)
                            }
                        }
                        .padding(.bottom, WFSpace.sm + listEndInset)
                    }
                    .contentMargins(.bottom, listEndInset, for: .scrollIndicators)
                    // A new query's results start at the top once they arrive,
                    // as they did when the list was rebuilt. Scroll to the top
                    // of the list, not to the first row: a row scrolled to the
                    // top would sit under the pinned day header.
                    .onChange(of: history.shownQuery) { _, _ in
                        proxy.scrollTo(Self.topAnchor, anchor: .top)
                    }
                }
                if let error = history.errorMessage {
                    HistoryLoadError(message: error, onRetry: { history.loadMore() }, compact: true)
                        .padding(.bottom, bottomInset)
                }
            }
        }
    }
}

/// One row in the title bar band: the window title, search, and the
/// window's actions, the way a unified macOS toolbar reads. Meeting
/// recording is occasional, so it starts from More; while a meeting records
/// or saves, its stop button joins the toolbar.
struct MainToolbar: View {
    let search: HistorySearch
    let meetingLabel: String
    let isMeetingRecording: Bool
    /// A meeting is recording or saving, so its button shows.
    var isMeetingInProgress = false
    let isMeetingAvailable: Bool
    let canDeleteAll: Bool
    let onMeeting: () -> Void
    let onDeleteAll: () -> Void
    let onSettings: () -> Void
    /// Finished files that matched dictations and wait to learn.
    var settingsBadge = 0
    @Environment(\.colorScheme) private var colorScheme

    struct MenuItem: Equatable {
        let title: String
        let isEnabled: Bool
    }

    /// A meeting can stop while it records, and start only when neither a
    /// meeting nor a dictation is using the microphone.
    static func meetingAvailable(isMeetingRecording: Bool, isMeetingBusy: Bool, dictationState: RecordingState) -> Bool {
        isMeetingRecording || !(isMeetingBusy || dictationState != .idle)
    }

    /// The More menu, in order; the menu draws exactly these.
    var moreMenuItems: [MenuItem] {
        [
            MenuItem(title: "Start Meeting Recording…", isEnabled: !isMeetingInProgress && isMeetingAvailable),
            MenuItem(title: "Delete All Recordings…", isEnabled: canDeleteAll),
        ]
    }

    var body: some View {
        HStack(spacing: WFSpace.sm) {
            HStack(spacing: 7) {
                WorkFlowMark(size: 20)
                Text("History")
                    .font(.headline)
                    .lineLimit(1)
            }
            .fixedSize()
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            Spacer(minLength: WFSpace.sm)

            HistorySearchField(search: search)
                .frame(minWidth: 110, idealWidth: 220, maxWidth: 240)

            HStack(spacing: 2) {
                if isMeetingInProgress {
                    ToolbarIconButton(
                        systemImage: "stop.circle.fill",
                        help: meetingLabel,
                        accessibilityLabel: meetingLabel,
                        tint: ThemePalette.signal(colorScheme),
                        action: onMeeting
                    )
                    .disabled(!isMeetingRecording)
                }

                Menu {
                    let items = moreMenuItems
                    Button(items[0].title, action: onMeeting)
                        .disabled(!items[0].isEnabled)
                    Divider()
                    Button(items[1].title, role: .destructive, action: onDeleteAll)
                        .disabled(!items[1].isEnabled)
                } label: {
                    ToolbarGlyph(systemImage: "ellipsis.circle")
                }
                .frame(width: 28, height: 28)
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .menuIndicator(.hidden)
                .tint(.secondary)
                .fixedSize()
                .help("More")
                .accessibilityLabel("More History actions")

                ToolbarIconButton(
                    systemImage: "gearshape",
                    help: settingsBadge > 0 ? "Settings: " + FinishedFolderCard.waitingDescription(settingsBadge) : "Settings",
                    accessibilityLabel: settingsBadge > 0 ? "Settings, " + FinishedFolderCard.waitingDescription(settingsBadge) : "Settings",
                    action: onSettings
                )
                .overlay(alignment: .topTrailing) {
                    if settingsBadge > 0 {
                        CountBadge(count: settingsBadge)
                            .offset(x: 5, y: -3)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
        .padding(.leading, WFChrome.trafficLightInset)
        .padding(.trailing, WFSpace.md)
        .frame(height: WFChrome.titleBarHeight)
    }
}

struct InputMonitoringNotice: View {
    let shortcut: String
    let onEnable: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: WFSpace.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(ThemePalette.caution(colorScheme))
                .accessibilityHidden(true)
            Text("Enable Input Monitoring to use \(shortcut).")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: WFSpace.sm)
            Button("Enable", action: onEnable)
                .controlSize(.small)
                .accessibilityLabel("Enable Input Monitoring")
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

struct HistoryRowSeparator: View {
    var body: some View {
        WFHairline().padding(.horizontal, HistoryRow.horizontalPadding)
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
            ? "Click the record button below and start talking.\nYou can also drop an audio file here."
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

private struct DictationControls: View {
    @ObservedObject var viewModel: ContentViewModel
    @ObservedObject var transcriptionService: TranscriptionService
    @ObservedObject var transcriptionQueue: TranscriptionQueue
    @ObservedObject var microphoneService: MicrophoneService
    @ObservedObject var meetingController: MeetingSessionController
    let shortcut: String
    let writingFilter: WritingFilterPreferences

    private var status: DictationDockStatus {
        if meetingController.isSaving { return .savingMeeting }
        if meetingController.isRecording { return .startedMeeting(isConnecting: meetingController.isConnecting) }
        if viewModel.state == .decoding { return .transcribing }
        // Stopping dictation must remain available even when another service becomes busy.
        if viewModel.isRecording { return .recording(0) }
        if viewModel.state == .connecting || viewModel.state == .recording { return .connecting }
        if transcriptionService.isLoading { return .loadingModel }
        if transcriptionService.isTranscribing || transcriptionQueue.isProcessing { return .processingQueue }
        if microphoneService.availableMicrophones.isEmpty { return .noMicrophone }
        return .ready
    }

    var body: some View {
        if status.isRecording, let startedAt = viewModel.recordingStartedAt {
            // Only the dock ticks. The history does not depend on elapsed time.
            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                dock(status: .recording(max(0, context.date.timeIntervalSince(startedAt))))
            }
        } else if case .meeting = status, let startedAt = meetingController.startedAt {
            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                dock(status: .meeting(max(0, context.date.timeIntervalSince(startedAt))))
            }
        } else {
            dock(status: status)
        }
    }

    private func dock(status: DictationDockStatus) -> some View {
        DictationDock(
            status: status,
            shortcut: shortcut,
            writingSelection: writingFilter.selectionBinding,
            writingAuto: writingFilter.autoBinding,
            autoFallbackName: writingFilter.name(of: writingFilter.autoFallback),
            customFilters: writingFilter.filters,
            writingHelp: writingFilter.selectionDescription,
            onLearn: { SettingsRequest.open(pane: .personalize) },
            microphones: microphoneService.availableMicrophones,
            currentMicrophoneID: microphoneService.currentMicrophone?.id,
            onSelectMicrophone: { microphoneService.selectMicrophone($0) }
        ) {
            if meetingController.isRecording {
                Task { await meetingController.stop() }
            } else if viewModel.isRecording {
                viewModel.startDecoding()
            } else {
                viewModel.startRecording()
            }
        }
    }
}

enum DictationDockStatus: Equatable {
    case ready, connecting, transcribing, loadingModel, processingQueue, savingMeeting, noMicrophone
    /// A meeting was started and its microphone has not delivered audio yet.
    case meetingConnecting
    case recording(TimeInterval)
    case meeting(TimeInterval)

    /// A meeting that was started and not stopped. While its microphone is
    /// still connecting it records nothing yet, and can still be stopped.
    static func startedMeeting(isConnecting: Bool) -> DictationDockStatus {
        isConnecting ? .meetingConnecting : .meeting(0)
    }

    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }
    var canActivate: Bool { recordPhase.isEnabled }

    /// What the record control draws. Listening needs a recorder-owned
    /// session; an optimistic start shows Connecting until audio arrives.
    var recordPhase: RecordButtonPhase {
        switch self {
        case .ready: .ready
        case .recording: .listening
        case .meeting: .meeting
        case .meetingConnecting: .meetingConnecting
        case .connecting: .connecting
        case .transcribing, .loadingModel, .processingQueue, .savingMeeting: .working
        case .noMicrophone: .unavailable
        }
    }

    var title: String {
        switch self {
        case .ready: return "Ready to dictate"
        case .recording: return "Listening"
        case .connecting, .meetingConnecting: return "Connecting microphone…"
        case .transcribing: return "Transcribing your dictation…"
        case .loadingModel: return "Loading speech model…"
        case .processingQueue: return "Processing audio…"
        case .meeting: return "Recording meeting"
        case .savingMeeting: return "Saving meeting…"
        case .noMicrophone: return "No microphone available"
        }
    }
    func detail(shortcut: String) -> String {
        switch self {
        case .recording(let duration): return "\(WFTime.clock(duration)) · Stop when you’re finished"
        case .meeting(let duration): return "\(WFTime.clock(duration)) · Stop to save it to History"
        case .ready: return shortcut.isEmpty ? "Click the microphone to start" : "Press \(shortcut) to dictate anywhere"
        case .connecting: return "Your microphone is getting ready"
        case .meetingConnecting: return "The meeting starts when your microphone is ready"
        case .transcribing, .loadingModel, .processingQueue, .savingMeeting: return "You can keep browsing your history"
        case .noMicrophone: return "Connect a microphone to start dictating"
        }
    }

    var recordAccessibilityLabel: String {
        switch self {
        case .recording: "Stop recording"
        case .meeting: "Stop & save meeting"
        case .meetingConnecting: "Stop meeting"
        default: "Start recording"
        }
    }

    func recordAccessibilityHint(shortcut: String) -> String {
        switch self {
        case .recording: "Stops recording and begins transcription"
        case .meeting: "Stops the meeting recording and adds it to History"
        case .meetingConnecting: "Stops the meeting; audio recorded by then is added to History"
        default: detail(shortcut: shortcut)
        }
    }
}

/// The window's command bar: how future dictations are written, what the
/// dictation is doing now, and the record control. Its height stays the
/// same in every state, so History never jumps.
struct DictationDock: View {
    let status: DictationDockStatus
    let shortcut: String
    @Binding var writingSelection: CleanupFilterSelection
    /// Offers Auto in the picker when given.
    var writingAuto: Binding<Bool>?
    var autoFallbackName = CleanupMode.everyday.displayName
    var customFilters: [CustomCleanupFilter] = []
    var writingHelp = ""
    /// Opens Learn from finished writing; the dock shows no link without it.
    var onLearn: (() -> Void)?
    var microphones: [MicrophoneService.AudioDevice] = []
    var currentMicrophoneID: String?
    /// Chooses the input; the dock shows no microphone menu without it.
    var onSelectMicrophone: ((MicrophoneService.AudioDevice) -> Void)?
    let onRecord: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    static let statusHeight: CGFloat = WFRecordControl.size
    /// The space between the floating bar and the window's edges.
    static let margin: CGFloat = WFSpace.md
    /// The widest the mode menu grows.
    static let menuPickerWidth: CGFloat = 260
    /// The bar's height with its margins before it is first measured.
    static let expectedHeight: CGFloat = 126

    var body: some View {
        VStack(spacing: 10) {
            ViewThatFits(in: .horizontal) {
                modeControls(showsLabel: true)
                modeControls(showsLabel: false)
            }
            HStack(spacing: WFSpace.md) {
                statusLine
                Spacer(minLength: WFSpace.sm)
                recordControls
            }
            .frame(height: Self.statusHeight)
        }
        .padding(.leading, 14)
        .padding(.trailing, WFSpace.md)
        .padding(.top, WFSpace.md)
        .padding(.bottom, WFSpace.sm)
        .floatingBar()
        .padding(.horizontal, Self.margin)
        .padding(.top, WFSpace.sm)
        .padding(.bottom, Self.margin)
        // The record control follows the meter, and its arc turns, only
        // while this bar's window can be seen.
        .tracksWindowOnScreen()
    }

    /// Built-in modes alone are segments; custom filters or Auto make the
    /// picker a menu, which would otherwise stretch across the bar.
    private var usesSegments: Bool {
        customFilters.isEmpty && writingAuto?.wrappedValue != true
    }

    private func modeControls(showsLabel: Bool) -> some View {
        // Tight enough that the label and four segments fit the window's
        // opening width with room to spare, so the row never flips to its
        // narrower form when a segment is chosen.
        HStack(spacing: 10) {
            if showsLabel {
                Text("Dictation mode")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .accessibilityHidden(true)
            }
            if !usesSegments {
                writingPicker.frame(maxWidth: Self.menuPickerWidth, alignment: .leading)
            } else if showsLabel {
                writingPicker.fixedSize()
            } else {
                writingPicker.frame(maxWidth: .infinity, alignment: .leading)
            }
            if showsLabel || !usesSegments { Spacer(minLength: 0) }
            learnLink
        }
    }

    private var writingPicker: some View {
        WritingFilterPicker(
            selection: $writingSelection,
            customFilters: customFilters,
            isAuto: writingAuto,
            autoFallbackName: autoFallbackName
        )
            .labelsHidden()
            .help(writingHelp)
            .accessibilityHint("Changes how AI cleanup rewrites future dictations")
    }

    @ViewBuilder
    private var learnLink: some View {
        if let onLearn {
            Button("Learn…", action: onLearn)
                .buttonStyle(.borderless)
                .font(.callout.weight(.medium))
                .foregroundStyle(ThemePalette.linkText(colorScheme))
                .fixedSize()
                .help("Teach a dictation mode your style from a document you finished")
                .accessibilityLabel("Learn from finished writing")
                .accessibilityHint("Opens Personalize settings")
        }
    }

    /// The state in words: a quiet title over one line of detail. Two lines
    /// in every state, so nothing shifts. Recording adds only a small
    /// vermilion dot; a missing microphone keeps its warning glyph.
    private var statusLine: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if status.recordPhase.isLive {
                    Circle()
                        .fill(ThemePalette.signal(colorScheme))
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                }
                if status == .noMicrophone {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(ThemePalette.caution(colorScheme))
                        .accessibilityHidden(true)
                }
                Text(status.title)
                    .font(WFType.status)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            detailLine
        }
        .accessibilityElement(children: .combine)
    }

    /// While recording under Auto, the filter is not known yet: it is chosen
    /// from the words once they are transcribed.
    private var autoSuffix: String? {
        guard status.isRecording, writingAuto?.wrappedValue == true else { return nil }
        return " · Auto picks the filter after"
    }

    /// The detail, cut at its end if it must be. The Auto hint is dropped
    /// whole when it does not fit, and VoiceOver always reads it.
    @ViewBuilder
    private var detailLine: some View {
        let detail = status.detail(shortcut: shortcut)
        if let autoSuffix {
            ViewThatFits(in: .horizontal) {
                detailText(detail + autoSuffix).fixedSize()
                detailText(detail)
            }
            .accessibilityLabel(detail + autoSuffix)
        } else {
            detailText(detail)
        }
    }

    private func detailText(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private var recordControls: some View {
        HStack(spacing: 4) {
            if let onSelectMicrophone {
                MicrophoneMenu(
                    microphones: microphones,
                    currentID: currentMicrophoneID,
                    onSelect: onSelectMicrophone
                )
            }
            Button(action: onRecord) { LiveRecordButtonFace(phase: status.recordPhase) }
                .buttonStyle(.borderless)
                .disabled(!status.canActivate)
                .help(status.recordAccessibilityLabel)
                .accessibilityLabel(status.recordAccessibilityLabel)
                .accessibilityHint(status.recordAccessibilityHint(shortcut: shortcut))
        }
    }
}

/// The input menu beside the record button, as in QuickTime's recorder.
struct MicrophoneMenu: View {
    let microphones: [MicrophoneService.AudioDevice]
    let currentID: String?
    let onSelect: (MicrophoneService.AudioDevice) -> Void

    private var currentName: String? {
        microphones.first { $0.id == currentID }?.displayName
    }

    private var selection: Binding<String> {
        Binding(
            get: { currentID ?? "" },
            set: { id in
                if let microphone = microphones.first(where: { $0.id == id }) { onSelect(microphone) }
            }
        )
    }

    var body: some View {
        Menu {
            if microphones.isEmpty {
                Text("No microphones available")
            } else {
                Picker("Microphone", selection: selection) {
                    Section {
                        ForEach(microphones.filter(\.isBuiltIn)) { Text($0.displayName).tag($0.id) }
                    }
                    Section {
                        ForEach(microphones.filter { !$0.isBuiltIn }) { Text($0.displayName).tag($0.id) }
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        } label: {
            ToolbarGlyph(
                systemImage: microphones.isEmpty ? "mic.slash" : "chevron.down",
                size: 22,
                symbolSize: microphones.isEmpty ? 13 : 9
            )
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .tint(.secondary)
        .fixedSize()
        .help(currentName.map { "Microphone: \($0)" } ?? "Choose a microphone")
        .accessibilityLabel("Microphone")
        .accessibilityValue(currentName ?? "None")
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
                    action: { permissionsManager.openSystemPreferences(for: .accessibility) }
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

struct RecordingRow: View {
    let recording: Recording
    let searchQuery: String
    let onDelete: () -> Void
    let onRegenerate: () -> Void
    var onRegenerateWith: ((CleanupFilterSelection) -> Void)?
    var regenerationFilters: [CustomCleanupFilter] = []
    private let audioRecorder = AudioRecorder.shared
    @Environment(\.transcriptPasteboard) private var pasteboardName
    @State private var isPlaying = false

    var body: some View {
        // Audio kept at its temporary path after a failed move still plays;
        // a row with no audio left offers neither playback nor Regenerate.
        let audioURL = recording.playableAudioURL
        HistoryRow(
            recording: recording,
            searchQuery: searchQuery,
            isPlaying: isPlaying,
            hasAudio: audioURL != nil,
            onPlay: {
                if isPlaying {
                    audioRecorder.stopPlaying()
                } else if let url = RecordingStore.shared.committedPlayableAudioURL(for: recording.id) ?? audioURL {
                    // Resolved as History last committed it, in the same
                    // main-actor turn playback starts, so a compression that
                    // finished after this row was drawn cannot remove the
                    // file between the two.
                    audioRecorder.playRecording(url: url)
                }
            },
            onCopy: {
                let pasteboard = NSPasteboard(name: pasteboardName)
                pasteboard.clearContents()
                pasteboard.setString(recording.transcription, forType: .string)
            },
            onDelete: onDelete,
            onRegenerate: onRegenerate,
            onRegenerateWith: onRegenerateWith,
            regenerationFilters: regenerationFilters
        )
        .onReceive(
            audioRecorder.$isPlaying.combineLatest(audioRecorder.$currentlyPlayingURL)
                .map { playing, url in playing && url != nil && url == audioURL }
                .removeDuplicates()
        ) { isPlaying = $0 }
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

/// One History entry, independent of audio services, so rendering and action
/// tests can exercise the real UI without opening devices or touching history.
struct HistoryRow: View {
    let recording: Recording
    let searchQuery: String
    let isPlaying: Bool
    var hasAudio = true
    let onPlay: () -> Void
    let onCopy: () -> Void
    let onDelete: () -> Void
    let onRegenerate: () -> Void
    /// Regenerates with a filter picked by hand; the row offers no
    /// "Regenerate with" menu without it.
    var onRegenerateWith: ((CleanupFilterSelection) -> Void)?
    var regenerationFilters: [CustomCleanupFilter] = []
    @State private var showTranscription = false
    @State private var isHovered = false
    @AppStorage(SpeakingEfficiency.typingWPMKey) private var typingWPM = SpeakingEfficiency.defaultTypingWPM
    @Environment(\.colorScheme) private var colorScheme

    static let horizontalPadding: CGFloat = 20

    private var actions: HistoryRowActions {
        HistoryRowActions(recording: recording, hasAudio: hasAudio, isPlaying: isPlaying)
    }

    private var isPending: Bool { actions.isPending }

    private var isRegenerating: Bool {
        recording.isRegeneration && isPending
    }
    
    private var statusText: String {
        switch recording.status {
        case .pending:
            return "In queue…"
        case .converting:
            return "Converting…"
        case .transcribing:
            return "Transcribing…"
        case .completed:
            return ""
        case .failed:
            return "Failed"
        }
    }

    static func displayText(for recording: Recording) -> String {
        if recording.transcription.isEmpty || recording.transcription == "Starting transcription..." || recording.transcription == "In queue..." {
            return ""
        }
        return recording.transcription
    }

    private var displayText: String { Self.displayText(for: recording) }

    /// A failed row's message without the "Failed to transcribe: " prefix,
    /// which the row's title already says. Display only.
    static func failureDetail(_ text: String) -> String {
        let prefix = "Failed to transcribe: "
        return text.hasPrefix(prefix) ? String(text.dropFirst(prefix.count)) : text
    }

    var cleanupBadgeLabel: String? {
        guard recording.status == .completed else { return nil }
        guard let source = recording.cleanupSource else { return nil }
        switch source {
        case .bedrock:
            if let modelID = recording.cleanupModelID,
               let estimate = BedrockPricing.estimateUSD(
                   modelID: modelID,
                   inputTokens: recording.cleanupInputTokens,
                   outputTokens: recording.cleanupOutputTokens
               ) {
                return "Bedrock · \(BedrockPricing.formatUSD(estimate))"
            }
            let tokenCount = (recording.cleanupInputTokens ?? 0) + (recording.cleanupOutputTokens ?? 0)
            return tokenCount > 0 ? "Bedrock · \(tokenCount) tokens" : "Bedrock"
        case .ollama:
            return "Ollama · free"
        case .openAICompatible:
            let tokenCount = (recording.cleanupInputTokens ?? 0) + (recording.cleanupOutputTokens ?? 0)
            return tokenCount > 0 ? "Custom API · \(tokenCount) tokens" : "Custom API"
        case .azureOpenAI, .openAI, .anthropic:
            let name = source == .azureOpenAI ? "Azure OpenAI" : source == .openAI ? "OpenAI" : "Anthropic"
            let tokenCount = (recording.cleanupInputTokens ?? 0) + (recording.cleanupOutputTokens ?? 0)
            return tokenCount > 0 ? "\(name) · \(tokenCount) tokens" : name
        case .rawFallback:
            return "Original transcript"
        case .budgetLimited:
            return "Cost stop reached"
        case .disabled:
            return "Cleanup off"
        }
    }

    var cleanupBadgeHelp: String {
        switch recording.cleanupSource {
        case .bedrock:
            let input = recording.cleanupInputTokens.map(String.init) ?? "unknown"
            let output = recording.cleanupOutputTokens.map(String.init) ?? "unknown"
            return "Transcript cleaned by Bedrock (\(input) input / \(output) output tokens). Audio stayed on this Mac."
        case .ollama:
            return "Transcript cleaned locally by Ollama. No transcript or audio left this Mac."
        case .openAICompatible:
            return "Transcript cleaned by the configured OpenAI-compatible API. Audio stayed on this Mac."
        case .azureOpenAI:
            return "Transcript cleaned by your Azure OpenAI deployment. Audio stayed on this Mac."
        case .openAI:
            return "Transcript cleaned by OpenAI with your API key. Audio stayed on this Mac."
        case .anthropic:
            return "Transcript cleaned by Anthropic with your API key. Audio stayed on this Mac."
        case .rawFallback:
            return "AI cleanup didn’t finish, so \(AppIdentity.productName) kept the original transcript.\(hasAudio ? " Regenerate tries cleanup again." : "")"
        case .budgetLimited:
            return "This month’s estimated-cost stop was reached, so cleanup paused and \(AppIdentity.productName) kept the original transcript."
        case .disabled:
            return "AI cleanup was off, so this is the recognized text with your vocabulary applied. It never left this Mac."
        case nil:
            return "Cleanup source was not recorded for this older transcription."
        }
    }

    /// Minutes saved and how many times faster than the assumed typing
    /// speed, by active speech; nothing for rows not compared.
    var speakingBadgeLabel: String? {
        // A row being regenerated shows its progress, not stale figures.
        guard recording.status == .completed, let sample = recording.speaking?.sample else { return nil }
        return SpeakingFormat.headline(SpeakingTotals(sample), typingWPM: typingWPM)
    }

    var speakingBadgeHelp: String {
        guard let sample = recording.speaking?.sample else { return "" }
        return SpeakingFormat.explanation(sample, typingWPM: typingWPM)
    }

    /// Which filter Auto chose and why. Filters picked by hand show nothing
    /// new, so rows look as they always did unless Auto was on.
    var filterChoiceLabel: String? {
        guard recording.status == .completed,
              recording.cleanupSource != .disabled,
              let reason = recording.cleanupFilterReason,
              let label = reason.label else { return nil }
        let name = recording.cleanupFilterName ?? recording.cleanupMode?.displayName ?? CleanupMode.everyday.displayName
        return "\(name) · \(label)"
    }

    @ViewBuilder
    private var filterChoiceBadge: some View {
        if let filterChoiceLabel, let reason = recording.cleanupFilterReason {
            Label(filterChoiceLabel, systemImage: "wand.and.stars")
                .labelStyle(CompactLabelStyle(spacing: 4))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help("\(reason.explanation)\(onRegenerateWith == nil ? "" : " To use another filter, choose Regenerate With in this row’s menu.")")
                .accessibilityLabel("Filter: \(filterChoiceLabel)")
                .accessibilityHint(reason.explanation)
        }
    }

    /// System orange is 2.2:1 on the light History background, too faint
    /// for words; the caution token keeps AA contrast in both appearances.
    private var cleanupBadgeColor: Color {
        switch recording.cleanupSource {
        case .rawFallback, .budgetLimited:
            return ThemePalette.caution(colorScheme)
        case .bedrock, .ollama, .openAICompatible, .azureOpenAI, .openAI, .anthropic, .disabled, nil:
            return .secondary
        }
    }

    private func perform(_ action: HistoryRowAction) {
        switch action {
        case .play: onPlay()
        case .copy: onCopy()
        case .regenerate: onRegenerate()
        case .delete: onDelete()
        }
    }

    @ViewBuilder
    private var actionMenuItems: some View {
        ForEach([HistoryRowAction.play, .copy, .regenerate], id: \.self) { action in
            Button { perform(action) } label: {
                Label(actions.title(action), systemImage: actions.systemImage(action))
            }
            .disabled(!actions.isEnabled(action))
        }
        if let onRegenerateWith, recording.mode == .dictation {
            Menu {
                Section("Built-in") {
                    ForEach(CleanupMode.allCases) { mode in
                        Button(mode.displayName) { onRegenerateWith(.builtIn(mode)) }
                    }
                }
                if FilterCollection.isLarge(regenerationFilters) {
                    ForEach(FilterCollection.grouped(regenerationFilters), id: \.mode) { group in
                        Menu("Based on \(group.mode.displayName)") {
                            ForEach(group.filters) { filter in
                                Button(filter.name) { onRegenerateWith(.custom(filter.id)) }
                            }
                        }
                    }
                } else if !regenerationFilters.isEmpty {
                    Section("Custom filters") {
                        ForEach(regenerationFilters) { filter in
                            Button(filter.name) { onRegenerateWith(.custom(filter.id)) }
                        }
                    }
                }
            } label: {
                Label("Regenerate With", systemImage: "wand.and.stars")
            }
            .disabled(!actions.isEnabled(.regenerate))
        }
        Divider()
        Button(role: .destructive) { perform(.delete) } label: {
            Label(actions.title(.delete), systemImage: actions.systemImage(.delete))
        }
    }

    private var rowActions: some View {
        HStack(spacing: 0) {
            ForEach(actions.visible, id: \.self) { action in
                Button { perform(action) } label: {
                    ToolbarGlyph(
                        systemImage: actions.systemImage(action),
                        tint: action == .play ? ThemePalette.signal(colorScheme) : .secondary,
                        size: 24,
                        symbolSize: 12
                    )
                }
                .buttonStyle(.borderless)
                .disabled(!actions.isEnabled(action))
                .help(actions.title(action))
                .accessibilityLabel(actions.title(action))
            }
            Menu { actionMenuItems } label: {
                ToolbarGlyph(systemImage: "ellipsis", size: 24, symbolSize: 12)
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .tint(.secondary)
            .fixedSize()
            .help("More actions")
            .accessibilityLabel("More actions")
        }
        // A lone actions menu centers in the same 24 points as one beside a button.
        .frame(height: 24)
        .fixedSize()
    }

    @ViewBuilder
    private var cleanupBadge: some View {
        if let cleanupBadgeLabel {
            Group {
                if recording.cleanupSource == .rawFallback || recording.cleanupSource == .budgetLimited {
                    Label(cleanupBadgeLabel, systemImage: "exclamationmark.triangle.fill")
                        .labelStyle(CompactLabelStyle())
                } else {
                    Text(cleanupBadgeLabel)
                }
            }
            .foregroundStyle(cleanupBadgeColor)
            .help(cleanupBadgeHelp)
            .accessibilityHint(cleanupBadgeHelp)
        }
    }

    @ViewBuilder
    private var speakingBadge: some View {
        if let speakingBadgeLabel {
            Text(speakingBadgeLabel)
                .help(speakingBadgeHelp)
                .accessibilityHint(speakingBadgeHelp)
        }
    }

    private var hasBadges: Bool { cleanupBadgeLabel != nil || speakingBadgeLabel != nil }

    private func timeLabel(_ text: String) -> some View {
        Text(text)
    }

    /// The same spaced dot that separates parts inside a badge, so gaps
    /// between groups match gaps within them.
    private var separatorDot: some View {
        Text(" · ").accessibilityHidden(true)
    }

    /// Time, length, and how the text was produced, on one line when it fits.
    private var metadata: some View {
        // Formatted once for the three layouts below.
        let time = "\(recording.timestamp.formatted(date: .omitted, time: .shortened)) · \(TextUtil.formatDuration(recording.duration))"
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                timeLabel(time)
                if cleanupBadgeLabel != nil { separatorDot; cleanupBadge }
                if speakingBadgeLabel != nil { separatorDot; speakingBadge }
            }
            .fixedSize()
            VStack(alignment: .leading, spacing: 2) {
                timeLabel(time)
                if hasBadges {
                    HStack(spacing: 0) {
                        cleanupBadge
                        if cleanupBadgeLabel != nil && speakingBadgeLabel != nil { separatorDot }
                        speakingBadge
                    }
                    .fixedSize()
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                timeLabel(time)
                cleanupBadge
                speakingBadge
            }
        }
        .font(WFType.meta)
        .foregroundStyle(.secondary)
        .monospacedDigit()
    }

    private var progressLabel: some View {
        HStack(spacing: 6) {
            if recording.status == .pending {
                // Waiting is not work in progress: a still clock, not a spinner.
                Image(systemName: "clock").font(.system(size: 11)).frame(width: 12, height: 12)
            } else {
                ProgressView().controlSize(.small).scaleEffect(0.6).frame(width: 12, height: 12)
            }
            Text(isRegenerating ? "Updating transcription · \(statusText)" : statusText)
            if recording.status != .pending {
                Text("\(Int(recording.progress * 100))%")
                    .monospacedDigit()
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }

    /// Under the text: when it was said and how it was produced on the
    /// left, what can be done with it on the right.
    private var footer: some View {
        HStack(alignment: .center, spacing: WFSpace.sm) {
            VStack(alignment: .leading, spacing: 2) {
                metadata
                filterChoiceBadge
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // The glyphs sit in 24-point plates; pulling the group out lines
            // the last glyph up with the edge the toolbar's glyphs keep.
            rowActions.padding(.trailing, -(Self.horizontalPadding - WFSpace.md))
        }
    }

    /// What the row is about, before its details: the words, or the state
    /// of a row that has none yet.
    @ViewBuilder
    private var content: some View {
        if recording.mode == .meeting {
            Label(recording.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Meeting", systemImage: "person.2")
                .labelStyle(CompactLabelStyle(spacing: 5, iconScale: .medium))
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
        }

        if isPending {
            if !isRegenerating, let name = recording.sourceFileName {
                Text(name)
                    .font(.body.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            progressLabel
        }

        if recording.status == .failed {
            VStack(alignment: .leading, spacing: 2) {
                Label("Transcription failed", systemImage: "exclamationmark.triangle.fill")
                    .labelStyle(CompactLabelStyle(spacing: 4))
                    .font(.body.weight(.medium))
                    .foregroundStyle(ThemePalette.signalText(colorScheme))
                if !recording.transcription.isEmpty {
                    Text(Self.failureDetail(recording.transcription))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .accessibilityLabel(recording.transcription)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        } else if !displayText.isEmpty {
            TranscriptionView(transcribedText: displayText, searchQuery: searchQuery, isExpanded: $showTranscription)
        } else if !isPending {
            Text("No speech detected")
                .font(.body)
                .foregroundStyle(.secondary)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            content
            footer
        }
        .padding(.horizontal, Self.horizontalPadding)
        .padding(.top, WFSpace.md)
        .padding(.bottom, WFSpace.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: WFRadius.panel, style: .continuous)
                .fill(isHovered ? ThemePalette.panelSurface(colorScheme) : Color.clear)
                .padding(.horizontal, WFSpace.sm)
                .padding(.vertical, 2)
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .contextMenu { actionMenuItems }
        .accessibilityElement(children: .contain)
        .accessibilityActions {
            ForEach(HistoryRowAction.allCases.filter { actions.isEnabled($0) }, id: \.self) { action in
                Button(actions.title(action)) { perform(action) }
            }
        }
    }
}

/// An icon tucked against its words, for metadata and inline status.
private struct CompactLabelStyle: LabelStyle {
    var spacing: CGFloat = 3
    var iconScale: Image.Scale = .small

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: spacing) {
            configuration.icon.imageScale(iconScale)
            configuration.title
        }
    }
}

struct TranscriptionView: View {
    let transcribedText: String
    let searchQuery: String
    @Binding var isExpanded: Bool
    @Environment(\.colorScheme) private var colorScheme
    
    @State private var highlightedAttributedString: AttributedString?
    @State private var computeTask: Task<Void, Never>?
    @State private var fullHeight: CGFloat = 0
    @State private var collapsedHeight: CGFloat = 0

    static let collapsedLineLimit = 4
    /// Behind a search match: amber soft enough that the words keep their
    /// own color in light and dark mode.
    static let highlight = BrandPalette.amber.opacity(0.45)

    /// Offer the toggle only when the collapsed text actually hides lines.
    private var isTruncated: Bool {
        fullHeight > collapsedHeight + 1
    }
    
    private var highlightedText: Text {
        guard !searchQuery.isEmpty else {
            return Text(transcribedText)
        }
        if let attributed = highlightedAttributedString {
            return Text(attributed)
        }
        return Text(transcribedText)
    }
    
    private func computeHighlighting() {
        computeTask?.cancel()
        highlightedAttributedString = nil
        
        guard !searchQuery.isEmpty else {
            highlightedAttributedString = nil
            return
        }
        
        let text = transcribedText
        let query = searchQuery
        let highlight = Self.highlight
        
        computeTask = Task.detached(priority: .userInitiated) {
            var attributedString = AttributedString(text)
            let searchOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
            
            var searchStartIndex = text.startIndex
            while let range = text.range(of: query, options: searchOptions, range: searchStartIndex..<text.endIndex) {
                guard !Task.isCancelled else { return }
                if let attributedRange = Range(range, in: attributedString) {
                    attributedString[attributedRange].backgroundColor = highlight
                }
                searchStartIndex = range.upperBound
            }
            
            guard !Task.isCancelled else { return }
            
            await MainActor.run { [attributedString] in
                guard !Task.isCancelled else { return }
                self.highlightedAttributedString = attributedString
            }
        }
    }

    private func styled(_ text: Text) -> some View {
        text
            .font(WFType.transcript)
            .lineSpacing(3)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WFSpace.xs) {
            styled(highlightedText)
                .lineLimit(isExpanded ? nil : Self.collapsedLineLimit)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .background(alignment: .top) {
                    GeometryReader { proxy in
                        Color.clear
                            .onAppear { collapsedHeight = proxy.size.height }
                            .onChange(of: proxy.size.height) { _, height in collapsedHeight = height }
                    }
                }
                .background(alignment: .top) {
                    // The whole text, unclipped and invisible, to measure against.
                    styled(Text(transcribedText))
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .background(GeometryReader { proxy in
                            Color.clear
                                .onAppear { fullHeight = proxy.size.height }
                                .onChange(of: proxy.size.height) { _, height in fullHeight = height }
                        })
                        .accessibilityHidden(true)
                }

            if isExpanded || isTruncated {
                Button { isExpanded.toggle() } label: {
                    Label(isExpanded ? "Show less" : "Show full text", systemImage: isExpanded ? "chevron.up" : "chevron.down")
                        .labelStyle(CompactLabelStyle())
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(ThemePalette.quietLink(colorScheme))
                }
                .buttonStyle(.borderless)
            }
        }
        .onAppear {
            computeHighlighting()
        }
        .onChange(of: searchQuery) { _, _ in
            computeHighlighting()
        }
        .onChange(of: transcribedText) { _, _ in
            computeHighlighting()
        }
        .onDisappear {
            computeTask?.cancel()
        }
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
    }
}
