import AppKit
import Combine
import GRDB
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// The History window's cost guarantees: what is measured, published and
/// loaded when it opens and when a search runs.
@MainActor
final class HistoryPerformanceBehaviorTests: XCTestCase {
    // MARK: Window minimum size

    func testWindowMinimumSizeIsConstantAndDoesNotMeasureContent() {
        let counter = MeasureCounter()
        let controller = NSHostingController(rootView: FixedMinimumSizeLayout(
            minimum: CGSize(width: 440, height: 460), ideal: CGSize(width: 560, height: 720)
        ) {
            MeasuringProbe(counter: counter) { Color.clear }
        })

        XCTAssertEqual(controller.sizeThatFits(in: .zero), CGSize(width: 440, height: 460))
        XCTAssertEqual(controller.sizeThatFits(in: CGSize(width: 10_000, height: 10_000)),
                       CGSize(width: 10_000, height: 10_000))
        XCTAssertEqual(counter.count, 0, "The window's size queries never measure the content")
    }

    /// The app's WindowGroup keeps its `.frame` minimum (onboarding needs it);
    /// around the constant layout that frame still measures nothing inside.
    func testOuterWindowFrameDoesNotMeasureTheConstantLayoutsContent() {
        let counter = MeasureCounter()
        let controller = NSHostingController(rootView: FixedMinimumSizeLayout(
            minimum: CGSize(width: 440, height: 460), ideal: CGSize(width: 560, height: 720)
        ) {
            MeasuringProbe(counter: counter) { Color.clear }
        }
        .frame(minWidth: 440, idealWidth: 560, minHeight: 460))

        XCTAssertEqual(controller.sizeThatFits(in: .zero), CGSize(width: 440, height: 460))
        XCTAssertEqual(controller.sizeThatFits(in: CGSize(width: 10_000, height: 10_000)),
                       CGSize(width: 10_000, height: 10_000))
        XCTAssertEqual(counter.count, 0, "The outer frame's size queries never reach the content")
    }

    func testMainWindowMinimumMatchesWhatItsContentNeeds() async throws {
        let minimum = CGSize(width: 440, height: 460)
        let store = try temporaryStore()
        for index in 0..<4 {
            try await store.store.addRecordingSync(row("Row \(index) with a few words in it.", daysAgo: Double(index)))
        }
        defer { store.remove() }
        let pasteboard = NSPasteboard(name: .init("workflow-history-perf-tests"))
        defer { pasteboard.releaseGlobally() }

        for (name, microphone) in [("main window", true), ("permissions", false)] {
            func content(_ model: ContentViewModel) -> some View {
                ContentView(
                    viewModel: model,
                    permissionsManager: PermissionsManager(microphone: microphone, accessibility: true, inputMonitoring: true)
                )
                .environment(\.transcriptPasteboard, pasteboard.name)
            }
            let controller = NSHostingController(rootView: content(ContentViewModel(recordingStore: store.store)))
            XCTAssertEqual(controller.sizeThatFits(in: .zero), minimum, "\(name): the window minimum")

            let model = ContentViewModel(recordingStore: store.store)
            let host = NSHostingView(rootView: content(model))
            host.frame = NSRect(origin: .zero, size: minimum)
            host.layoutSubtreeIfNeeded()
            if microphone {
                let loaded = try await waitUntil { model.recordings.count == 4 }
                XCTAssertTrue(loaded, "\(name): rows load")
            }
            try await Task.sleep(for: .milliseconds(200))
            host.layoutSubtreeIfNeeded()
            var outside: [String] = []
            var stack = host.subviews
            while let view = stack.popLast() {
                let frame = view.convert(view.bounds, to: host)
                if frame.minX < -0.5 || frame.minY < -0.5
                    || frame.maxX > host.bounds.width + 0.5 || frame.maxY > host.bounds.height + 0.5 {
                    outside.append("\(type(of: view)) \(frame)")
                }
                stack.append(contentsOf: view.subviews)
            }
            XCTAssertEqual(outside, [], "\(name): nothing extends outside the window at its minimum")
        }
    }

    // MARK: Search keeps the list on screen

    func testSearchKeepsPreviousRowsUntilTheNewPageArrives() async {
        let loader = SuspendingHistoryLoader()
        let history = RecordingHistoryModel(loader: loader.load)
        let rows = [row("alpha"), row("bravo"), row("charlie")]
        let firstTask = history.refresh()
        await loader.nextRequest().succeed(rows)
        await firstTask.value
        XCTAssertEqual(history.recordings, rows)

        let searchTask = history.search(query: "x")
        let request = await loader.nextRequest()
        XCTAssertEqual(request.query, "x")
        XCTAssertEqual(history.recordings, rows, "The previous rows stay on screen while the search loads")
        XCTAssertFalse(history.isInitialLoading, "No loading placeholder replaces the list")

        let match = row("x match")
        request.succeed([match])
        await searchTask.value
        XCTAssertEqual(history.recordings, [match])
    }

    func testSearchPublishesNothingUntilItsPageArrives() async {
        let loader = SuspendingHistoryLoader()
        let history = RecordingHistoryModel(loader: loader.load)
        let firstTask = history.refresh()
        await loader.nextRequest().succeed([row("alpha"), row("bravo"), row("charlie")])
        await firstTask.value

        let changes = ChangeCounter(history.objectWillChange)
        let searchTask = history.search(query: "x")
        let request = await loader.nextRequest()
        XCTAssertEqual(changes.count, 0, "A search with rows on screen publishes nothing while it loads")
        request.succeed([row("x match")])
        await searchTask.value
        XCTAssertGreaterThan(changes.count, 0)
        XCTAssertLessThanOrEqual(changes.count, 3, "The new page publishes once per changed property (rows, days, shown query)")

        changes.count = 0
        let sameTask = history.search(query: "x m")
        let sameRequest = await loader.nextRequest()
        sameRequest.succeed(history.recordings)
        await sameTask.value
        XCTAssertEqual(changes.count, 1, "An identical page for a new query publishes only the shown query")

        changes.count = 0
        let refreshTask = history.refresh()
        let refreshRequest = await loader.nextRequest()
        refreshRequest.succeed(history.recordings)
        await refreshTask.value
        XCTAssertEqual(changes.count, 0, "An identical page for the same query publishes nothing")
    }

    func testFirstLoadStillShowsLoading() async {
        let loader = SuspendingHistoryLoader()
        let history = RecordingHistoryModel(loader: loader.load)
        XCTAssertFalse(history.isInitialLoading)
        let task = history.refresh()
        let request = await loader.nextRequest()
        XCTAssertTrue(history.isInitialLoading, "An empty window shows its loading state")
        XCTAssertFalse(history.isLoadingMore, "The bottom spinner is only for later pages")
        request.succeed([row("alpha")])
        await task.value
        XCTAssertFalse(history.isInitialLoading)
        XCTAssertEqual(history.recordings.count, 1)
    }

    // MARK: A refresh shows every changed stored value

    func testRefreshShowsAChangedDurationOrAudioLocation() async {
        let original = [row("alpha"), row("bravo"), row("charlie")]
        let longer = Recording(id: original[1].id, timestamp: original[1].timestamp, fileName: original[1].fileName,
                               transcription: original[1].transcription, duration: 42,
                               status: original[1].status, progress: original[1].progress)
        var moved = original[2]
        moved.sourceFileURL = "/tmp/moved.wav"

        for (name, changed) in [("duration", [original[0], longer, original[2]]),
                                ("audio location", [original[0], original[1], moved])] {
            let loader = SuspendingHistoryLoader()
            let history = RecordingHistoryModel(loader: loader.load)
            let firstTask = history.refresh()
            await loader.nextRequest().succeed(original)
            await firstTask.value

            let changes = ChangeCounter(history.objectWillChange)
            let refreshTask = history.refresh()
            await loader.nextRequest().succeed(changed)
            await refreshTask.value
            XCTAssertGreaterThan(changes.count, 0, "\(name): the changed row publishes")
            XCTAssertTrue(history.recordings.elementsEqual(changed) { $0.hasSameContent(as: $1) }, "\(name): the list shows it")
            let shown = history.days.flatMap(\.recordings)
            XCTAssertTrue(shown.elementsEqual(changed) { $0.hasSameContent(as: $1) }, "\(name): the day groups show it")

            changes.count = 0
            let sameTask = history.refresh()
            await loader.nextRequest().succeed(changed)
            await sameTask.value
            XCTAssertEqual(changes.count, 0, "\(name): an identical page still publishes nothing")
        }
    }

    /// A refresh keeps the rows on screen when `hasSameContent(as:)` finds no
    /// difference, so a stored property it skips leaves that value stale in
    /// History. The property names come from Recording itself, so a new stored
    /// property fails here by name until it has a changed copy below.
    func testRecordingContentComparisonCoversEveryStoredProperty() {
        let original = row("alpha")
        // `let` properties take their new value through the initializer.
        func rebuilt(id: UUID? = nil, timestamp: Date? = nil, duration: TimeInterval? = nil) -> Recording {
            Recording(id: id ?? original.id, timestamp: timestamp ?? original.timestamp, fileName: original.fileName,
                      transcription: original.transcription, duration: duration ?? original.duration,
                      status: original.status, progress: original.progress)
        }
        func changed(_ change: (inout Recording) -> Void) -> Recording {
            var copy = original
            change(&copy)
            return copy
        }
        let copies = [
            rebuilt(id: UUID()),
            rebuilt(timestamp: original.timestamp.addingTimeInterval(60)),
            changed { $0.fileName = "fixture.m4a" },
            changed { $0.transcription = "alpha, regenerated" },
            rebuilt(duration: 42),
            changed { $0.status = .failed },
            changed { $0.progress = 0.5 },
            changed { $0.sourceFileURL = "/tmp/moved.wav" },
            changed { $0.cleanupSource = .bedrock },
            changed { $0.cleanupInputTokens = 412 },
            changed { $0.cleanupOutputTokens = 96 },
            changed { $0.cleanupModelID = "us.amazon.nova-micro-v1:0" },
            changed { $0.title = "Lecture notes" },
            changed { $0.mode = .meeting },
            changed { $0.cleanupRequested = true },
            changed { $0.targetBundleID = "com.apple.TextEdit" },
            changed { $0.cleanupMode = .homework },
            changed { $0.cleanupFilterName = "Math & science" },
            changed { $0.cleanupFilterInstructions = "Write every quantity as digits." },
            changed { $0.cleanupFilterWritesDigits = true },
            changed { $0.cleanupFilterEveryQuantityAsDigits = true },
            changed { $0.cleanupFilterReason = .subject(["derivative", "x squared"]) },
            changed { $0.cleanupFilterAuto = FilterAutoConfig(candidates: [], fallback: .builtIn(.everyday, learned: [])) },
            changed { $0.cleanupFilterPicked = "homework" },
            changed { $0.cleanupLearned = ["Use contractions such as “don't” and “it's”."] },
            changed { $0.rawTokenEstimate = 120 },
            changed { $0.finalTokenEstimate = 118 },
            changed { $0.tokenEstimatorID = LocalTokenEstimator.identifier },
            changed { $0.regeneration = RegenerationRequest(pick: nil, keepsText: true) },
            changed { $0.isRegeneration = true },
            changed { $0.speaking = .excluded(.meeting) },
            changed { $0.captureOrigin = .imported },
            changed { $0.cleanupDisposition = CleanupDisposition(chunks: 3, failedChunks: 1, retries: 1, reason: .rateLimited) },
        ]

        let originalValues = storedValues(of: original)
        var covered: Set<String> = []
        for copy in copies {
            let differing = storedValues(of: copy).filter { originalValues[$0.key] != $0.value }.keys.sorted()
            XCTAssertEqual(differing.count, 1, "Each copy changes exactly one stored property, not \(differing)")
            guard differing.count == 1, let property = differing.first else { continue }
            covered.insert(property)
            XCTAssertFalse(original.hasSameContent(as: copy), "hasSameContent(as:) ignores a changed \(property)")
        }
        XCTAssertEqual(Set(originalValues.keys).subtracting(covered).sorted(), [],
                       "Add a changed copy above for each new stored property of Recording")
    }

    // MARK: The first page is read early

    func testFirstPageIsReadOnceAndBeforeTheListAsksForIt() async {
        let loader = CountingHistoryLoader(page: [row("alpha"), row("bravo")])
        let history = RecordingHistoryModel(prefetchesFirstPage: true, loader: loader.load)
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(loader.calls.count, 1, "Constructing the model starts reading the first page")
        XCTAssertEqual(loader.calls.first, CountingHistoryLoader.Call(query: "", limit: 100, offset: 0))

        await history.refresh().value
        XCTAssertEqual(loader.calls.count, 1, "The list's first request uses the page already read")
        XCTAssertEqual(history.recordings.map(\.transcription), ["alpha", "bravo"])

        await history.refresh().value
        XCTAssertEqual(loader.calls.count, 2, "A later refresh reads again")
    }

    func testPrefetchIsUsedOnlyWhileFresh() async {
        for (elapsed, expectedCalls) in [(1, 1), (3, 2)] {
            let start = ContinuousClock.now
            var clock = start
            let loader = CountingHistoryLoader(page: [row("alpha")])
            let history = RecordingHistoryModel(prefetchesFirstPage: true, now: { clock }, loader: loader.load)
            await Task.yield()
            await Task.yield()
            XCTAssertEqual(loader.calls.count, 1)
            clock = start.advanced(by: .seconds(elapsed))
            loader.page = [row("fresh")]
            await history.refresh().value
            XCTAssertEqual(loader.calls.count, expectedCalls,
                           "A first page asked for \(elapsed) s after init \(expectedCalls == 1 ? "uses" : "rereads") the prefetch")
            XCTAssertEqual(history.recordings.map(\.transcription), [expectedCalls == 1 ? "alpha" : "fresh"],
                           "A stale prefetch is never shown")
        }
    }

    func testPrefetchFinishingTooLateIsReadAgain() async {
        let start = ContinuousClock.now
        var clock = start
        let loader = SuspendingHistoryLoader()
        let history = RecordingHistoryModel(prefetchesFirstPage: true, now: { clock }, loader: loader.load)
        let prefetchRequest = await loader.nextRequest()
        clock = start.advanced(by: .seconds(1))
        let task = history.refresh()
        clock = start.advanced(by: .seconds(4))
        prefetchRequest.succeed([row("stale")])
        let reread = await loader.nextRequest()
        XCTAssertEqual(reread.query, "", "A prefetch that finishes more than 2 s after it started is read again")
        reread.succeed([row("fresh")])
        await task.value
        XCTAssertEqual(history.recordings.map(\.transcription), ["fresh"])
    }

    // MARK: Scrolling follows the shown results

    func testShownQueryChangesOnlyWhenTheNewPageIsApplied() async {
        let loader = SuspendingHistoryLoader()
        let history = RecordingHistoryModel(loader: loader.load)
        let rows = [row("alpha"), row("bravo")]
        let firstTask = history.refresh()
        await loader.nextRequest().succeed(rows)
        await firstTask.value
        XCTAssertEqual(history.shownQuery, "")

        let searchTask = history.search(query: "x")
        let request = await loader.nextRequest()
        XCTAssertEqual(history.shownQuery, "", "The previous query is shown until its page arrives")
        request.succeed(rows)
        await searchTask.value
        XCTAssertEqual(history.shownQuery, "x", "An identical page still marks the new query as shown")

        let refreshTask = history.refresh()
        await loader.nextRequest().succeed([row("charlie")])
        await refreshTask.value
        XCTAssertEqual(history.shownQuery, "x", "A refresh of the same query never changes it")
    }

    // MARK: History changes stay inside the list

    func testHistoryChangesDoNotInvalidateTheWholeWindowModel() async throws {
        let temporary = try temporaryStore()
        defer { temporary.remove() }
        let store = temporary.store
        for (index, text) in ["alpha river", "bravo river", "charlie stone"].enumerated() {
            try await store.addRecordingSync(row(text, daysAgo: Double(index)))
        }
        let viewModel = ContentViewModel(recordingStore: store)
        viewModel.search(query: "")
        let loaded = try await waitUntil { viewModel.recordings.count == 3 }
        XCTAssertTrue(loaded, "The first page loads")

        let changes = ChangeCounter(viewModel.objectWillChange)
        for typed in ["r", "ri", "riv"] { viewModel.search.textChanged(typed) }
        XCTAssertEqual(changes.count, 0, "Typing publishes nothing on the window's view model before the debounce")
        let debounced = try await waitUntil { viewModel.search.debounced == "riv" && viewModel.recordings.count == 2 }
        XCTAssertTrue(debounced, "The debounced query applies")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(changes.count, 1, "Only the search-active flag changes when the query applies")

        changes.count = 0
        viewModel.search.textChanged("")
        let cleared = try await waitUntil { viewModel.recordings.count == 3 }
        XCTAssertTrue(cleared, "Clearing the field restores History")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(changes.count, 1, "Clearing the field flips only the search-active flag")

        changes.count = 0
        viewModel.search(query: "river")
        let searched = try await waitUntil { viewModel.recordings.count == 2 }
        XCTAssertTrue(searched, "The search returns its page")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(changes.count, 0, "History publishes on its own object, not the window's view model")

        viewModel.search(query: "zzzz")
        let emptied = try await waitUntil { viewModel.recordings.isEmpty }
        XCTAssertTrue(emptied, "A search with no match shows no rows")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(changes.count, 1, "Only the empty flag changes the window's view model")
        withExtendedLifetime(viewModel) {}
    }

    // MARK: Audio file checks

    /// Intent: a row asks the disk for its audio when it appears and when
    /// that audio could have changed or Play is pressed, never because it was
    /// redrawn, and offers Play and Regenerate exactly when there is audio.
    /// The files are real, and nothing plays: Play is pressed once the file
    /// is gone.
    func testARowAsksTheDiskForItsAudioOnlyWhenItCouldHaveChanged() throws {
        var recording = row("A few words.")
        recording.fileName = "audio-check-\(UUID().uuidString).wav"
        let wav = recording.url
        let compressed = wav.deletingPathExtension().appendingPathExtension("m4a")
        try FileManager.default.createDirectory(at: Recording.recordingsDirectory, withIntermediateDirectories: true)
        defer { for url in [wav, compressed] { try? FileManager.default.removeItem(at: url) } }

        var checks = 0
        func view(selected: Bool = true) -> some View {
            RecordingRow(recording: recording, searchQuery: "", isSelected: selected, onDelete: {}, onRegenerate: {},
                         findAudio: { checks += 1; return $0.playableAudioURL })
                .frame(width: 480)
        }
        recording.status = .transcribing
        let host = NSHostingView(rootView: view())
        func settle() {
            host.frame.size = host.fittingSize
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            host.layoutSubtreeIfNeeded()
        }
        func rowActions<T>(_ read: (HostedAction) -> T) -> T? {
            AccessibilityTree.withSwiftUITree {
                HostedAction.first(in: host) { HostedAction(node: $0).customActionNames.contains("Delete Recording") }.map(read)
            }
        }
        func audioActions() -> [String]? {
            rowActions { $0.customActionNames.filter { ["Play Recording", "Regenerate Transcript"].contains($0) }.sorted() }
        }
        let withAudio = ["Play Recording", "Regenerate Transcript"]
        settle()
        XCTAssertEqual(audioActions(), [], "No audio is saved yet")
        XCTAssertEqual(checks, 1, "Appearing asks once")

        try Data("audio".utf8).write(to: wav)
        recording.status = .completed
        host.rootView = view()
        settle()
        XCTAssertEqual(audioActions(), withAudio, "The transcription that ended saved the audio")
        XCTAssertEqual(checks, 2)

        for redraw in 0..<20 {
            recording.progress = Float(redraw) / 20
            host.rootView = view(selected: redraw.isMultiple(of: 2))
            settle()
        }
        XCTAssertEqual(checks, 2, "Twenty redraws ask nothing")

        try FileManager.default.moveItem(at: wav, to: compressed)
        recording.fileName = compressed.lastPathComponent
        host.rootView = view()
        settle()
        XCTAssertEqual(audioActions(), withAudio, "The compressed file is found under its new name")
        XCTAssertEqual(checks, 3)

        try FileManager.default.removeItem(at: compressed)
        XCTAssertEqual(rowActions { $0.perform(customAction: "Play Recording") }, true)
        settle()
        XCTAssertEqual(checks, 4, "Play asks again")
        XCTAssertEqual(audioActions(), [], "and a row whose audio is gone stops offering it")
    }

    // MARK: Row formatting and word counting

    func testDurationFormattingIsUnchanged() {
        // Captured from the per-call DateComponentsFormatter before it was shared.
        let expected: [(TimeInterval, String)] = [
            (0, "0s"), (0.4, "0s"), (7, "7s"), (59, "59s"), (60, "1m 0s"), (61, "1m 1s"),
            (599, "9m 59s"), (3600, "1h 0m 0s"), (3661, "1h 1m 1s"),
        ]
        for (seconds, text) in expected {
            XCTAssertEqual(TextUtil.formatDuration(seconds), text, "\(seconds) s")
        }
    }

    func testHasWordMatchesAPositiveWordCount() {
        let long = Array(repeating: "word", count: 2_000).joined(separator: " ")
        for text in ["", "   \n\t", "…", "a", "hello world", long, "😀🎉", "12345"] {
            XCTAssertEqual(SpeakingEfficiency.hasWord(text), SpeakingEfficiency.wordCount(text) > 0,
                           "\(text.prefix(20).debugDescription)")
        }
    }

    func testDaysFollowTheRows() {
        let history = RecordingHistoryModel { _, _, _ in [] }
        let rows = [row("today"), row("also today"), row("yesterday", daysAgo: 1)]
        history.recordings = rows
        XCTAssertEqual(history.days, HistoryDay.group(rows))
        history.recordings[2].transcription = "edited"
        XCTAssertEqual(history.days, HistoryDay.group(history.recordings), "An in-place change regroups")
        history.recordings = []
        XCTAssertEqual(history.days, [])
    }

    // MARK: Fixtures

    /// An on-disk History in its own temporary folder.
    private func temporaryStore() throws -> (store: RecordingStore, remove: () -> Void) {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkFlowHistoryPerf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let store = try RecordingStore(
            database: DatabaseQueue(path: scratch.appendingPathComponent("history.sqlite").path),
            recordingsDirectory: scratch.appendingPathComponent("recordings"),
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        return (store, { try? FileManager.default.removeItem(at: scratch) })
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return false }
            try await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    /// Values are compared as `String(reflecting:)` text because the stored
    /// properties have different types.
    private func storedValues(of recording: Recording) -> [String: String] {
        Dictionary(uniqueKeysWithValues: Mirror(reflecting: recording).children.map {
            ($0.label ?? "", String(reflecting: $0.value))
        })
    }

    private func row(_ text: String, daysAgo: Double = 0) -> Recording {
        Recording(
            id: UUID(), timestamp: Date(timeIntervalSince1970: 1_800_000_000 - daysAgo * 86_400),
            fileName: "fixture.wav", transcription: text, duration: 1,
            status: .completed, progress: 1
        )
    }
}

// MARK: - Helpers

/// Counts a publisher's emissions on the main actor.
@MainActor
private final class ChangeCounter {
    var count = 0
    private var subscription: AnyCancellable?

    init<P: Publisher>(_ publisher: P) where P.Failure == Never {
        subscription = publisher.sink { [weak self] _ in self?.count += 1 }
    }
}

/// Returns a fixed page at once and records every call.
@MainActor
private final class CountingHistoryLoader {
    struct Call: Equatable {
        let query: String
        let limit: Int
        let offset: Int
    }

    var page: [Recording]
    private(set) var calls: [Call] = []

    init(page: [Recording]) { self.page = page }

    func load(query: String, limit: Int, offset: Int) async throws -> [Recording] {
        calls.append(Call(query: query, limit: limit, offset: offset))
        return page
    }
}

/// History pages that arrive only when the test resumes them.
@MainActor
private final class SuspendingHistoryLoader {
    struct Request {
        let query: String
        let limit: Int
        let offset: Int
        let continuation: CheckedContinuation<[Recording], Error>

        func succeed(_ recordings: [Recording]) { continuation.resume(returning: recordings) }
    }

    private var requests: [Request] = []
    private var waiting: CheckedContinuation<Request, Never>?

    func load(query: String, limit: Int, offset: Int) async throws -> [Recording] {
        try await withCheckedThrowingContinuation { continuation in
            let request = Request(query: query, limit: limit, offset: offset, continuation: continuation)
            if let waiting {
                self.waiting = nil
                waiting.resume(returning: request)
            } else {
                requests.append(request)
            }
        }
    }

    func nextRequest() async -> Request {
        if !requests.isEmpty { return requests.removeFirst() }
        return await withCheckedContinuation { waiting = $0 }
    }
}

private final class MeasureCounter {
    var count = 0
}

/// A layout that counts how often SwiftUI measures it.
private struct MeasuringProbe: Layout {
    let counter: MeasureCounter

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        counter.count += 1
        return CGSize(width: 100, height: 100)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            subview.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }
}
