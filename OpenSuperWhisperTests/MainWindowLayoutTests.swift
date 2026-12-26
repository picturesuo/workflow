import AppKit
import GRDB
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// Hosts the whole `ContentView` in a titled window that is never shown, the
/// way the app's hidden-title-bar window holds it. History is a private
/// in-memory store with synthetic dictations, permissions are fixed answers,
/// the recognizer is a stub, Copy writes to a private pasteboard, and
/// preferences live in the test host's own domain and are restored
/// afterwards. Nothing reads Keychain, the general clipboard, the
/// microphone, or the user's History, and nothing presents a sheet or alert.
@MainActor
final class MainWindowLayoutTests: XCTestCase {
    /// The opening size with all three panes, a window too narrow for the
    /// inspector, one too narrow for the sidebar too, and the minimum.
    static let sizes: [(name: String, size: CGSize)] = [
        ("opening", MainWindowPanes.opening),
        ("no-inspector", CGSize(width: 740, height: 680)),
        ("history-only", CGSize(width: 680, height: 680)),
        ("minimum", MainWindowPanes.minimum),
    ]
    nonisolated static let opening = CGSize(width: 980, height: 680)
    nonisolated static let minimum = CGSize(width: 440, height: 460)
    /// The size most window tests use.
    nonisolated static let screenshot = opening

    private static let savedKeys = [
        "modifierOnlyHotkey", "secondaryModifierOnlyHotkey",
        CustomCleanupFilterStore.modeKey, CustomCleanupFilterStore.selectedIDKey, CustomCleanupFilterStore.dataKey,
    ]
    private var originals: [String: Any?] = [:]
    private var appStorage: UserDefaults!
    private var appStorageSuite: String!
    private var savedMicrophones: [MicrophoneService.AudioDevice] = []
    private var savedCurrentMicrophone: MicrophoneService.AudioDevice?
    private var savedSelectedMicrophone: MicrophoneService.AudioDevice?
    private var pasteboard: NSPasteboard!
    private var fixtureAudio: [URL] = []

    override func setUp() {
        super.setUp()
        let standard = UserDefaults.standard
        for key in Self.savedKeys { originals[key] = standard.object(forKey: key) }
        // The screenshot's shortcut: Control, with Fn as the second key.
        standard.set(ModifierKey.leftControl.rawValue, forKey: "modifierOnlyHotkey")
        standard.set(ModifierKey.fn.rawValue, forKey: "secondaryModifierOnlyHotkey")
        CustomCleanupFilterStore.select(.builtIn(.homework))

        appStorageSuite = testSuiteName("MainWindowLayoutTests")
        appStorage = UserDefaults(suiteName: appStorageSuite)
        appStorage.set(ModifierKey.leftControl.rawValue, forKey: "modifierOnlyHotkey")
        CustomCleanupFilterStore.select(.builtIn(.homework), in: appStorage)

        let microphones = MicrophoneService.shared
        savedMicrophones = microphones.availableMicrophones
        savedCurrentMicrophone = microphones.currentMicrophone
        savedSelectedMicrophone = microphones.selectedMicrophone
        microphones.availableMicrophones = [MainWindowFixtures.microphone]
        microphones.currentMicrophone = MainWindowFixtures.microphone

        pasteboard = NSPasteboard(name: NSPasteboard.Name("MainWindowLayoutTests-\(UUID().uuidString)"))
    }

    override func tearDown() {
        let standard = UserDefaults.standard
        for (key, value) in originals {
            if let value { standard.set(value, forKey: key) } else { standard.removeObject(forKey: key) }
        }
        appStorage.removePersistentDomain(forName: appStorageSuite)
        let microphones = MicrophoneService.shared
        microphones.availableMicrophones = savedMicrophones
        microphones.currentMicrophone = savedCurrentMicrophone
        microphones.selectedMicrophone = savedSelectedMicrophone
        pasteboard.releaseGlobally()
        for url in fixtureAudio { try? FileManager.default.removeItem(at: url) }
        super.tearDown()
    }

    private func host(
        _ recordings: [Recording] = MainWindowFixtures.history(),
        size: CGSize = MainWindowLayoutTests.opening,
        scheme: ColorScheme = .light,
        appStorage: UserDefaults? = nil,
        permissions: PermissionsManager? = nil,
        viewModel: ((TranscriptionService, TranscriptionQueue, RecordingStore) -> ContentViewModel)? = nil
    ) throws -> MainWindowHost {
        try MainWindowHost(recordings: recordings, size: size, scheme: scheme, appStorage: appStorage ?? self.appStorage,
                           pasteboard: pasteboard.name, permissions: permissions, isStill: true, viewModel: viewModel)
    }

    // MARK: - Renders

    func testWholeWindowAtEveryWidthLightAndDark() throws {
        for (name, size) in Self.sizes {
            for scheme in [ColorScheme.light, .dark] {
                let window = try host(size: size, scheme: scheme)
                save(try window.render(), name: "main-\(name)-\(scheme.label)")
                window.assertHistoryStaysBelowTheToolbar()
                window.assertControlsFitWithoutOverlapping()
                XCTAssertFalse(window.window.isVisible, "Visual verification must stay offscreen")
                window.close()
            }
        }
    }

    /// Reported defect: in full screen an empty bar covered the main window's
    /// toolbar. `MainWindowFullScreenTests` sees that on a real display.
    func testFullScreenTakesTheEmptyToolbarAwayAndLeavingBringsItBack() throws {
        let window = try host()
        defer { window.close() }
        XCTAssertNotNil(window.window.toolbar, "A window's traffic lights are centered by its toolbar")

        NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: window.window)
        XCTAssertNil(window.window.toolbar, "Nothing covers WorkFlow's toolbar in full screen")

        NotificationCenter.default.post(name: NSWindow.willExitFullScreenNotification, object: window.window)
        XCTAssertNil(window.window.toolbar, "Added while leaving, it would leave the traffic lights too high")

        NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: window.window)
        XCTAssertNotNil(window.window.toolbar)
        XCTAssertEqual(window.window.toolbarStyle, .unifiedCompact)
    }

    /// Review finding: an install keeps the 560 x 720 frame the old window
    /// saved, which would open with no sidebar or inspector. It opens once at
    /// the opening size, top edge kept, inside its screen.
    func testASavedSingleColumnFrameOpensWithThePanes() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let saved = CGRect(x: 1000, y: 100, width: 560, height: 720)
        XCTAssertEqual(MainWindowPanes.widenedFrame(saved, within: screen),
                       CGRect(x: 460, y: 100, width: 980, height: 720),
                       "980 wide, the saved 720 height and top edge kept, pulled left to stay on screen")
        XCTAssertEqual(MainWindowPanes.widenedFrame(CGRect(x: 0, y: 300, width: 560, height: 500), within: screen),
                       CGRect(x: 0, y: 120, width: 980, height: 680), "A shorter window grows to 680 below its top edge")
        XCTAssertNil(MainWindowPanes.widenedFrame(CGRect(x: 0, y: 0, width: 800, height: 600), within: screen),
                     "A frame wide enough for the inspector is left alone")
        XCTAssertEqual(MainWindowPanes.widenedFrame(saved, within: CGRect(x: 0, y: 0, width: 900, height: 600))?.size,
                       CGSize(width: 900, height: 600), "A small screen caps the size")
    }

    /// The plan's three panes: a 200-point sidebar and a 300-point
    /// inspector beside History at the opening size; the inspector gives
    /// its room to History below 760 points, the sidebar below 700.
    func testPanesFollowTheWindowWidth() throws {
        let cases: [(width: CGFloat, sidebar: Bool, inspector: Bool)] = [
            (980, true, true), (760, true, true), (759, true, false), (700, true, false), (699, false, false), (440, false, false),
        ]
        for item in cases {
            XCTAssertEqual(MainWindowPanes.visibility(width: item.width),
                           .init(sidebar: item.sidebar, inspector: item.inspector), "At \(item.width) points")
        }
        XCTAssertEqual(MainWindowPanes.visibility(width: 980, inspectorRequested: false), .init(sidebar: true, inspector: false),
                       "A closed inspector stays closed in a wide window")

        for (name, size) in Self.sizes {
            let window = try host(size: size)
            let list = window.frameInHost(try XCTUnwrap(window.historyScrollView))
            let shown = MainWindowPanes.visibility(width: size.width)
            // Each side pane is followed by a one-point hairline.
            let start: CGFloat = shown.sidebar ? MainWindowPanes.sidebarWidth + 1 : 0
            let end: CGFloat = size.width - (shown.inspector ? MainWindowPanes.inspectorWidth + 1 : 0)
            XCTAssertEqual(list.minX, start, accuracy: 0.5, "History starts after the sidebar at \(name)")
            XCTAssertEqual(list.maxX, end, accuracy: 0.5, "History ends before the inspector at \(name)")
            XCTAssertEqual(list.maxY, window.host.bounds.height, accuracy: 0.5, "History reaches the window's bottom edge at \(name)")
            window.close()
        }
    }

    /// Review findings: between about 700 and 800 points the toolbar cut its
    /// count to "8 dictati…", and while recording its title to a lone
    /// ellipsis; each now gives way whole instead, while VoiceOver still
    /// hears the heading and its count where neither is drawn.
    func testTheToolbarTitleGivesWayWholeAndKeepsItsSpokenHeading() throws {
        let rows = MainWindowFixtures.history()
        for width: CGFloat in [980, 760, 740, 700] {
            let window = try host(rows, size: CGSize(width: width, height: 680)) {
                ScriptedRecordingViewModel(transcriptionService: $0, transcriptionQueue: $1, recordingStore: $2)
            }
            window.settle { window.textField(containing: "Move the design review") != nil }
            // The recording clock takes the toolbar's room where the inspector does not fit.
            if width < 760, let model = window.viewModel as? ScriptedRecordingViewModel {
                model.scriptedRecording = true
                model.updateRecorderState(isRecording: true, isConnecting: false)
                window.settle(timeout: 0.8)
            }
            let heading = AccessibilityTree.withSwiftUITree { () -> (label: String, value: String, width: CGFloat)? in
                // The sidebar's History row is no heading; the toolbar title is.
                HostedAction.first(in: window.host) {
                    HostedAction.read("accessibilityRole", of: $0) as? String == "AXHeading"
                        && HostedAction.read("accessibilityLabel", of: $0) as? String == "History"
                }.map { found -> (label: String, value: String, width: CGFloat) in
                    let value = HostedAction.read("accessibilityValue", of: found.node)
                    return ("History",
                            (value as? String) ?? (value as? NSAttributedString)?.string ?? "",
                            (found.node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue.width ?? -1)
                }
            }
            let spoken = try XCTUnwrap(heading, "At \(width) points VoiceOver hears the History heading")
            XCTAssertEqual(spoken.value, "\(rows.count) dictations",
                           "At \(width) points VoiceOver hears the count beside the heading")

            let title = NSHostingView(rootView: Text("History").font(.headline)).fittingSize.width
            let count = NSHostingView(rootView: Text(spoken.value).font(.caption).monospacedDigit()).fittingSize.width
            let fallbacks: [(name: String, width: CGFloat)] = [("title with count", max(title, count)),
                                                                ("title alone", title), ("nothing", 0)]
            let drawn = fallbacks.first { abs($0.width - spoken.width) <= 0.5 }
            XCTAssertNotNil(drawn, "At \(width) points the title is drawn \(spoken.width) points wide, "
                            + "which is none of \(fallbacks.map { "\($0.name) \($0.width)" })")
            if width == 980 {
                XCTAssertEqual(drawn?.name, "title with count", "The opening size has room for the count")
            }
            window.close()
        }
    }

    func testTheInspectorToggleHidesAndShowsTheInspector() throws {
        let window = try host(size: Self.opening)
        let toggle = try XCTUnwrap(window.inspectorToggle, "The toolbar offers the inspector toggle where it fits")
        toggle.performClick(nil)
        window.settle()
        XCTAssertEqual(window.frameInHost(try XCTUnwrap(window.historyScrollView)).maxX, Self.opening.width, accuracy: 0.5,
                       "History takes the inspector's room")
        try XCTUnwrap(window.inspectorToggle).performClick(nil)
        window.settle()
        XCTAssertEqual(window.frameInHost(try XCTUnwrap(window.historyScrollView)).maxX,
                       Self.opening.width - MainWindowPanes.inspectorWidth - 1, accuracy: 0.5, "and gives it back")
        window.close()

        let narrow = try host(size: Self.sizes[2].size)
        XCTAssertNil(narrow.inspectorToggle, "No toggle for an inspector the window has no room for")
        narrow.close()
    }

    /// The plan's drag rules for the right pane: 240 to 420 points, hidden
    /// by a drag that would leave it under 200, and never taking more of a
    /// narrow window from History than the 300-point pane did.
    func testDraggingTheInspectorEdgeFollowsThePlansWidths() {
        let drag = MainWindowPanes.inspectorDrag
        XCTAssertEqual(drag(300, -80, 980), .shown(width: 380), "80 points left widens 300 to 380")
        XCTAssertEqual(drag(300, -200, 980), .shown(width: 420), "Wider stops at 420")
        XCTAssertEqual(drag(300, 80, 980), .shown(width: 240), "220 holds at the narrowest, 240")
        XCTAssertEqual(drag(300, 100, 980), .shown(width: 240), "200 still shows")
        XCTAssertEqual(drag(300, 101, 980), .hidden, "Under 200 hides it")
        XCTAssertEqual(drag(0, -150, 980), .hidden, "From the right edge, 150 is not yet enough")
        XCTAssertEqual(drag(0, -330, 980), .shown(width: 330), "and 330 brings it back at 330")
        // 760 = 201 sidebar + 258 History + 1 hairline + 300 inspector.
        XCTAssertEqual(drag(300, -120, 760), .shown(width: 300), "The narrowest window keeps History's 258 points")
        XCTAssertEqual(MainWindowPanes.inspectorWidth(420, windowWidth: 860), 400)
        XCTAssertEqual(MainWindowPanes.inspectorWidth(100, windowWidth: 980), 240, "A kept width outside the range reads within it")
    }

    /// The right pane can be pulled away by dragging its edge, and WorkFlow
    /// keeps its width and whether it shows across launches. AppKit mouse
    /// events go to the view AppKit's hit test finds at the edge of the real
    /// window; a new window on the same preferences stands in for the next
    /// launch.
    func testDraggingTheInspectorResizesHidesAndIsRemembered() throws {
        let width = Self.opening.width
        var window = try host()
        func historyEnd() throws -> CGFloat { window.frameInHost(try XCTUnwrap(window.historyScrollView)).maxX }

        // The edge sits over the hairline left of the 300-point inspector.
        window.drag(fromX: width - 300, by: -80)
        XCTAssertEqual(try historyEnd(), width - 381, accuracy: 0.5, "80 points left makes the inspector 380 wide")
        XCTAssertEqual(appStorage.double(forKey: MainWindowPanes.inspectorWidthKey), 380)
        window.close()

        window = try host()
        XCTAssertEqual(try historyEnd(), width - 381, accuracy: 0.5, "The next window opens at 380")
        window.drag(fromX: width - 380, by: 200)
        XCTAssertEqual(try historyEnd(), width, accuracy: 0.5, "Dragging it under 200 points hides it")
        XCTAssertFalse(appStorage.bool(forKey: MainWindowPanes.inspectorShownKey))
        window.close()

        window = try host()
        XCTAssertEqual(try historyEnd(), width, accuracy: 0.5, "The next window opens without it")
        window.drag(fromX: width - 6, by: -330)
        XCTAssertEqual(try historyEnd(), width - 331, accuracy: 0.5, "A drag from the right edge brings it back 330 wide")
        window.close()

        window = try host()
        XCTAssertEqual(try historyEnd(), width - 331, accuracy: 0.5, "and the next window keeps it")
        window.drag(fromX: width - 330, by: 250)
        try XCTUnwrap(window.inspectorToggle).performClick(nil)
        window.settle()
        XCTAssertEqual(try historyEnd(), width - 331, accuracy: 0.5, "The toolbar brings it back at its kept width")
        window.close()

        // A narrow window keeps the old rules: 740 shows no inspector.
        appStorage.set(420, forKey: MainWindowPanes.inspectorWidthKey)
        window = try host(size: CGSize(width: 740, height: 680))
        XCTAssertEqual(try historyEnd(), 740, accuracy: 0.5, "No inspector below 760 points")
        window.close()
    }

    /// A drag on the pane's edge in a shown window, its events dispatched by
    /// NSApp.sendEvent from the application's queue as the app dispatches a
    /// pointer's, resizes, hides and brings back the pane and never moves or
    /// resizes the window. Events made in the test never pass through the
    /// window server, which moves a window by its background, so this test
    /// cannot show a drag on the strip moving the window; a real pointer can.
    /// It shows a window and takes focus, so it runs only when
    /// WF_SHOWN_WINDOW_DRAG is set (passed as TEST_RUNNER_WF_SHOWN_WINDOW_DRAG).
    func testAPointerDragOnTheEdgeMovesThePaneNotTheWindow() throws {
        guard ProcessInfo.processInfo.environment["WF_SHOWN_WINDOW_DRAG"] == "1" else {
            throw XCTSkip("Set TEST_RUNNER_WF_SHOWN_WINDOW_DRAG=1 to drag the edge in a shown window")
        }
        let width = Self.opening.width
        let window = try host()
        defer { window.close() }
        window.window.setFrameOrigin(CGPoint(x: 120, y: 120))
        window.window.makeKeyAndOrderFront(nil)
        window.settle()
        XCTAssertTrue(window.window.isMovableByWindowBackground, "The window moves by its background, as in the app")
        let frame = window.window.frame
        func historyEnd() throws -> CGFloat { window.frameInHost(try XCTUnwrap(window.historyScrollView)).maxX }

        window.window.sendDrag(fromX: width - 300, by: -80)
        window.settle()
        XCTAssertEqual(try historyEnd(), width - 381, accuracy: 0.5, "80 points left makes the pane 380 wide")
        XCTAssertEqual(window.window.frame, frame, "and the window stays put")

        window.window.sendDrag(fromX: width - 380, by: 200)
        window.settle()
        XCTAssertEqual(try historyEnd(), width, accuracy: 0.5, "Dragging it under 200 points hides it")
        XCTAssertEqual(window.window.frame, frame, "and the window stays put")

        window.window.sendDrag(fromX: width - 6, by: -330)
        window.settle()
        XCTAssertEqual(try historyEnd(), width - 331, accuracy: 0.5, "A drag from the right edge brings it back 330 wide")
        XCTAssertEqual(window.window.frame, frame, "and the window neither moves nor resizes")
    }

    func testDictationStatesKeepHistoryInPlace() throws {
        var historyHeights: [String: CGFloat] = [:]
        for scheme in [ColorScheme.light, .dark] {
            for state in ["ready", "recording", "transcribing", "no-microphone"] {
                if state == "no-microphone" {
                    MicrophoneService.shared.availableMicrophones = []
                    MicrophoneService.shared.currentMicrophone = nil
                }
                defer {
                    MicrophoneService.shared.availableMicrophones = [MainWindowFixtures.microphone]
                    MicrophoneService.shared.currentMicrophone = MainWindowFixtures.microphone
                }
                let window = try host(scheme: scheme) {
                    ScriptedRecordingViewModel(transcriptionService: $0, transcriptionQueue: $1, recordingStore: $2)
                }
                let model = try XCTUnwrap(window.viewModel as? ScriptedRecordingViewModel)
                switch state {
                case "recording":
                    model.scriptedRecording = true
                    model.updateRecorderState(isRecording: true, isConnecting: false)
                case "transcribing":
                    model.state = .decoding
                    model.live.set(.transcribing)
                default:
                    break
                }
                window.settle()
                save(try window.render(), name: "state-\(state)-\(scheme.label)")
                historyHeights[state] = try XCTUnwrap(window.historyScrollView).frame.height
                window.assertControlsFitWithoutOverlapping()

                let record = try XCTUnwrap(window.recordButton)
                XCTAssertLessThanOrEqual(window.frameInHost(record).maxY, WFChrome.titleBarHeight, "The record control is in the toolbar")
                let canStartMeeting = MoreMenuItem.meetingAvailable(isMeetingBusy: false)
                switch state {
                case "ready":
                    XCTAssertTrue(record.isEnabled, "Start recording is available when ready")
                    XCTAssertTrue(canStartMeeting, "A meeting can start when ready")
                    XCTAssertNil(model.live.phase, "No live row when nothing records")
                case "recording":
                    XCTAssertTrue(record.isEnabled, "Stop stays available while recording")
                    XCTAssertTrue(canStartMeeting, "A meeting can start beside a dictation")
                    guard case .listening? = model.live.phase else { return XCTFail("History's first row listens") }
                case "transcribing":
                    XCTAssertFalse(record.isEnabled, "No second recording while transcribing")
                    XCTAssertTrue(canStartMeeting)
                default:
                    XCTAssertFalse(record.isEnabled, "Nothing to record with")
                }
                window.close()
            }
        }
        XCTAssertEqual(Set(historyHeights.values).count, 1, "No dictation state changes History's height: \(historyHeights)")
    }

    /// The live row is the dictation this window records: Listening, then
    /// Transcribing, until History shows the saved row in its place.
    func testTheLiveRowGivesWayToTheSavedDictation() {
        let live = LiveDictation()
        let started = Date()
        live.set(.listening(since: started))
        XCTAssertEqual(live.phase, .listening(since: started))
        live.set(.transcribing)
        let saved = MainWindowFixtures.history()[0]
        live.await(saved.id, in: [])
        XCTAssertEqual(live.phase, .transcribing, "Transcribing until History shows the saved row")
        live.historyChanged(Array(MainWindowFixtures.history().dropFirst()))
        XCTAssertEqual(live.phase, .transcribing, "Other rows do not end it")
        live.historyChanged([saved])
        XCTAssertNil(live.phase, "The saved row takes its place")

        live.set(.transcribing)
        live.await(saved.id, in: [saved])
        XCTAssertNil(live.phase, "A row History already shows ends it at once")

        live.set(.transcribing)
        live.await(saved.id, in: [])
        live.stopAwaiting()
        XCTAssertNil(live.phase, "A search or another list ends the wait")
    }

    /// History is a sibling of the toolbar, not its parent: when History
    /// reloads, as it does after every dictation, the toolbar keeps the same
    /// controls, so an open menu, focus and the record control's state stay.
    func testAHistoryRefreshKeepsTheToolbarsControls() async throws {
        for recordings in [[], MainWindowFixtures.history()] {
            let window = try host(recordings, appStorage: .standard)
            let chip = try XCTUnwrap(window.filterChip)
            let record = try XCTUnwrap(window.recordButton)

            NotificationCenter.default.post(name: RecordingStore.recordingsDidUpdateNotification, object: nil)
            window.viewModel.refreshHistory()
            for _ in 0..<40 { try await Task.sleep(nanoseconds: 10_000_000) }
            window.settle()

            let name = recordings.isEmpty ? "an empty History" : "a History with rows"
            XCTAssertTrue(window.filterChip === chip, "The filter chip survives a refresh of \(name)")
            XCTAssertNotNil(chip.window, "and is still in the window")
            XCTAssertTrue(window.recordButton === record, "The record control survives a refresh of \(name)")
            window.close()
        }
    }

    /// The README preview: the window listening under Auto, with three
    /// successful synthetic dictations, the first selected in the inspector.
    /// It is rendered from the real view like every other state here.
    func testReadmePreviewListensUnderAutoAboveSuccessfulDictations() throws {
        try CustomCleanupFilterStore.upsert(MainWindowFixtures.calculus, in: appStorage)
        try CustomCleanupFilterStore.upsert(MainWindowFixtures.standup, in: appStorage)
        FilterAutoSettings.setEnabled(true, in: appStorage)
        let history = MainWindowFixtures.readmeHistory()
        for scheme in [ColorScheme.light, .dark] {
            let window = try MainWindowHost(
                recordings: history.recordings, sources: history.sources, size: Self.opening, scheme: scheme,
                appStorage: appStorage, pasteboard: pasteboard.name, isStill: true
            ) { ScriptedRecordingViewModel(transcriptionService: $0, transcriptionQueue: $1, recordingStore: $2) }
            let model = try XCTUnwrap(window.viewModel as? ScriptedRecordingViewModel)
            model.scriptedRecording = true
            model.updateRecorderState(isRecording: true, isConnecting: false)
            window.settle { model.speakingSummary.counted.count == 3 }
            XCTAssertEqual(model.speakingSummary.counted.count, 3, "Every row is a measured live dictation")
            XCTAssertTrue(model.recordings.allSatisfy { $0.speaking?.sample != nil })
            save(try window.render(), name: "readme-listening-\(scheme.label)")
            window.assertHistoryStaysBelowTheToolbar()
            window.assertControlsFitWithoutOverlapping()
            XCTAssertTrue(try XCTUnwrap(window.recordButton).isEnabled, "Stop stays available while listening")
            XCTAssertFalse(window.window.isVisible, "Visual verification must stay offscreen")
            window.close()
        }
    }

    func testEmptySearchAndNoResultStates() throws {
        for scheme in [ColorScheme.light, .dark] {
            let empty = try host([], scheme: scheme)
            XCTAssertNil(empty.historyScrollView, "An empty History shows its empty state, not a list")
            save(try empty.render(), name: "state-empty-\(scheme.label)")
            empty.close()

            let window = try host(scheme: scheme)
            window.search("review")
            XCTAssertEqual(window.viewModel.recordings.map(\.fileName), ["fixture-b.wav", "fixture-f.wav"],
                           "The search field filters History through the store")
            save(try window.render(), name: "state-search-\(scheme.label)")

            window.search("zebra")
            XCTAssertEqual(window.viewModel.recordings.count, 0)
            XCTAssertNil(window.historyScrollView)
            save(try window.render(), name: "state-no-results-\(scheme.label)")

            window.search("")
            XCTAssertEqual(window.viewModel.recordings.count, MainWindowFixtures.history().count, "Clearing search restores History")
            window.close()
        }
    }

    /// Meetings in the sidebar shows only meetings, with the count beside
    /// its title; History shows every recording again.
    func testMeetingsListShowsOnlyMeetings() throws {
        let window = try host()
        window.settle { window.viewModel.counts.all == MainWindowFixtures.history().count }
        XCTAssertEqual(window.viewModel.counts, HistoryCounts(all: 8, meetings: 1))
        window.viewModel.show(.meetings)
        window.settle { window.viewModel.recordings.count == 1 }
        XCTAssertEqual(window.viewModel.recordings.map(\.fileName), ["fixture-f.wav"])
        save(try window.render(), name: "state-meetings-light")
        window.viewModel.show(.all)
        window.settle { window.viewModel.recordings.count == 8 }
        XCTAssertEqual(window.viewModel.recordings.count, 8)
        window.close()
    }

    /// The plan for filters' one home: every filter and teaching item opens
    /// its page in the window; only Time saved and Settings open the sheet.
    func testSidebarItemsOpenTheirPages() {
        let id = UUID()
        let routes: [(SidebarDestination, MainWindowRoute)] = [
            (.scope(.all), .page(.history(.all))),
            (.scope(.meetings), .page(.history(.meetings))),
            (.filters, .page(.filters)),
            (.auto, .page(.auto)),
            (.builtIn(.technical), .page(.filter(.builtIn(.technical)))),
            (.custom(id), .page(.filter(.custom(id)))),
            (.newFilter, .page(.newFilter)),
            (.words, .page(.words)),
            (.learn, .page(.learn)),
            (.timeSaved, .settings(.month)),
            (.settings, .settings(nil)),
        ]
        for (destination, route) in routes {
            XCTAssertEqual(destination.route, route, "\(destination)")
        }

        // One SF Symbol per filter, each one AppKit can draw.
        let planned: [CleanupMode: String] = [
            .everyday: "text.bubble", .technical: "chevron.left.forwardslash.chevron.right",
            .homework: "graduationcap", .writing: "pencil",
        ]
        for mode in CleanupMode.allCases {
            XCTAssertEqual(FilterSymbol.symbol(for: mode), planned[mode], "\(mode)")
        }
        XCTAssertEqual(FilterSymbol.auto, "arrow.triangle.branch")
        let symbols = [FilterSymbol.auto] + CleanupMode.allCases.map(FilterSymbol.symbol(for:))
        XCTAssertEqual(Set(symbols).count, symbols.count, "Every filter has its own symbol")
        for symbol in symbols + ["character.book.closed", "square.grid.2x2", "doc.text.magnifyingglass", "gearshape",
                                 HistoryScope.all.symbol, HistoryScope.meetings.symbol] {
            XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), symbol)
        }
        XCTAssertEqual(FilterSymbol.symbol(for: MainWindowFixtures.calculus), FilterSymbol.symbol(for: .homework),
                       "A saved filter shows its base filter's symbol")
    }

    func testRecoveryQueueCustomFiltersAndInputMonitoringRender() throws {
        let failed = try MainWindowFixtures.failedWithAudio()
        fixtureAudio.append(failed.url)
        CustomCleanupFilterStore.save([CustomCleanupFilterStore.examples[0], CustomCleanupFilterStore.examples[2]], to: appStorage)
        for scheme in [ColorScheme.light, .dark] {
            let window = try host([failed, MainWindowFixtures.queued()] + MainWindowFixtures.history(),
                                  scheme: scheme,
                                  permissions: PermissionsManager(microphone: true, accessibility: true, inputMonitoring: false))
            save(try window.render(), name: "state-recovery-filters-notice-\(scheme.label)")
            window.assertControlsFitWithoutOverlapping()
            window.close()
        }
        let minimum = try host([failed] + MainWindowFixtures.history(), size: Self.minimum,
                               permissions: PermissionsManager(microphone: true, accessibility: true, inputMonitoring: false))
        save(try minimum.render(), name: "state-recovery-filters-notice-minimum-light")
        minimum.assertControlsFitWithoutOverlapping()
        minimum.close()
    }

    // MARK: - Text

    /// A row shows three lines of a long text; the inspector holds every
    /// word, selectable, and Copy takes them all.
    func testLongTranscriptShowsThreeLinesAndTheInspectorCopiesItInFull() throws {
        // History lists newest first: dropping the three newer rows makes
        // the essay the first row, which the inspector shows.
        let rows = Array(MainWindowFixtures.history().drop { $0.transcription != MainWindowFixtures.longEssay })
        XCTAssertEqual(rows.first?.transcription, MainWindowFixtures.longEssay)
        let window = try host(rows, size: Self.opening)
        window.settle { window.textField(containing: "The French Revolution began") != nil }
        let text = try XCTUnwrap(window.textField(containing: "The French Revolution began"), "The inspector shows the first row")
        XCTAssertEqual(text.stringValue, MainWindowFixtures.longEssay, "The inspector holds every word")
        XCTAssertTrue(text.isSelectable, "The transcript can be selected")
        XCTAssertFalse(text.isDescendant(of: try XCTUnwrap(window.historyScrollView)), "Rows are not text fields")

        XCTAssertEqual(window.inspectorAction("inspector.copy") { $0.press() }, true, "The inspector shows Copy")
        window.settle()
        XCTAssertEqual(pasteboard.string(forType: .string), MainWindowFixtures.longEssay, "Copy takes the whole transcript")
        pasteboard.clearContents()

        let rowCopy = try XCTUnwrap(window.selectedRowButtons.first, "The selected row shows its Copy button")
        rowCopy.performClick(nil)
        XCTAssertEqual(pasteboard.string(forType: .string), MainWindowFixtures.longEssay, "The row's Copy takes it all too")
        window.close()

        let row = NSHostingView(rootView:
            HistoryRow(recording: rows[0], searchQuery: "", isPlaying: false, onPlay: {}, onCopy: {}, onDelete: {}, onRegenerate: {})
                .frame(width: 480)
        )
        let lineHeight = NSFont.preferredFont(forTextStyle: .body).boundingRectForFont.height
        // Three lines of words, the time's button row, and the row's padding.
        XCTAssertLessThan(row.fittingSize.height, 4 * lineHeight + 30, "Three lines of the essay, not all of it")
        XCTAssertGreaterThan(row.fittingSize.height, 3 * lineHeight, "and all three of them")
    }

    /// Review finding: below 760 points no inspector shows, so a row offers
    /// its whole text itself; with the inspector beside it, it does not.
    func testWithoutTheInspectorARowShowsItsFullText() throws {
        let rows = Array(MainWindowFixtures.history().drop { $0.transcription != MainWindowFixtures.longEssay })
        func link(_ label: String, in window: MainWindowHost) -> Bool {
            AccessibilityTree.withSwiftUITree {
                HostedAction.first(in: window.host) { HostedAction.read("accessibilityLabel", of: $0) as? String == label } != nil
            }
        }

        func textHeight(in window: MainWindowHost) -> CGFloat {
            AccessibilityTree.withSwiftUITree {
                HostedAction.first(in: window.host) { HostedAction.spokenText(of: $0) == MainWindowFixtures.longEssay }
                    .flatMap { ($0.node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue.height } ?? 0
            }
        }

        let wide = try host(rows, size: Self.opening)
        wide.settle { wide.textField(containing: "The French Revolution began") != nil }
        XCTAssertFalse(link("Show full text", in: wide), "The inspector holds the whole text")
        wide.close()

        let narrow = try host(rows, size: CGSize(width: 440, height: 680))
        narrow.settle { link("Show full text", in: narrow) }
        let threeLines = textHeight(in: narrow)
        let pressed = AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: narrow.host) { HostedAction.read("accessibilityLabel", of: $0) as? String == "Show full text" }?.press()
        }
        XCTAssertEqual(pressed, true, "A long row offers its full text")
        narrow.settle { link("Show less", in: narrow) }
        XCTAssertTrue(link("Show less", in: narrow), "and shows it")
        XCTAssertGreaterThan(threeLines, 0, "The row's words are found")
        XCTAssertGreaterThan(textHeight(in: narrow), threeLines * 2, "The whole essay takes far more than three lines")
        save(try narrow.render(), name: "row-full-text-440-light")
        narrow.close()

        // Review finding: the expanded text dropped its search marks. "Terror"
        // ends the essay's last paragraph, past the three lines a row shows.
        let expanded = HistoryRow.rowText(MainWindowFixtures.longEssay, query: "terror", expanded: true)
        let marked = expanded.runs.filter { $0.backgroundColor != nil }.map { String(expanded[$0.range].characters) }
        XCTAssertEqual(marked, ["Terror"], "An expanded row keeps the search match marked")
        XCTAssertEqual(String(expanded.characters), MainWindowFixtures.longEssay, "and holds every word")

        // A dictation longer than the 1,000 characters a folded row lays out:
        // the essay twice, so its second "Terror" sits past the limit.
        let twice = MainWindowFixtures.longEssay + "\n\n" + MainWindowFixtures.longEssay
        let full = HistoryRow.rowText(twice, query: "terror", expanded: true)
        XCTAssertEqual(String(full.characters), twice, "An expanded row holds every character past the limit")
        XCTAssertEqual(full.runs.filter { $0.backgroundColor != nil }.count, 2, "and marks the match past it")
        let folded = HistoryRow.rowText(twice, query: "terror", expanded: false)
        XCTAssertEqual(folded.characters.count, HistoryRow.shownCharacterLimit, "A folded row lays out only the first 1,000")
        XCTAssertEqual(folded.runs.filter { $0.backgroundColor != nil }.count, 1)
    }

    /// Intent: without the inspector, "Show full text" shows on every row
    /// whose words are cut off and on no row shown whole. Each expected
    /// answer is read off the lines the text needs at that width.
    func testShowFullTextIsOfferedExactlyWhereTextIsCutOff() {
        let sentence = "The French Revolution began in 1789 and changed how people thought about power. "
        let threeLines = sentence + "It still shapes how we vote today."
        let essay = MainWindowFixtures.longEssay
        let cases: [(name: String, text: String, width: CGFloat, offered: Bool)] = [
            ("a few words", "Call the dentist.", 440, false),
            ("three short lines", "Milk\nEggs\nBread", 440, false),
            ("two short lines and a line break", "Milk\nEggs\n", 440, false),
            ("three short lines and a line break", "Milk\nEggs\nBread\n", 440, true),
            ("four short lines", "Milk\nEggs\nBread\nTea", 440, true),
            ("three full lines", threeLines, 440, false),
            ("one line more", sentence + sentence, 440, true),
            ("four sentences in a narrow window", String(repeating: sentence, count: 4), 440, true),
            ("the same four in a wide window", String(repeating: sentence, count: 4), 1_200, false),
            ("an essay", essay, 440, true),
            ("an essay in a wide window", essay, 1_200, true),
            // The row draws only the first 1,000 characters, so a longer
            // text is cut off even where three lines would hold it.
            ("1,040 characters in a very wide window", String(repeating: sentence, count: 13), 2_600, true),
        ]
        for (name, text, width, offered) in cases {
            XCTAssertEqual(FoldedRow(text, width: width).offers("Show full text"), offered, name)
        }

        // The same row, resized after it was drawn. Its 400 characters are
        // more than the column is points wide at 440, however wide the time is.
        let resized = FoldedRow(String(repeating: sentence, count: 5), width: 440)
        XCTAssertTrue(resized.offers("Show full text"))
        resized.setWidth(1_200)
        XCTAssertFalse(resized.offers("Show full text"), "Widened until its words fit")
        resized.setWidth(440)
        XCTAssertTrue(resized.offers("Show full text"), "and narrowed again")

        // The same row, its text replaced by one that draws at the same
        // size, as Regenerate can.
        let replaced = FoldedRow(essay, width: 440)
        XCTAssertTrue(replaced.offers("Show full text"))
        replaced.setText(threeLines)
        XCTAssertFalse(replaced.offers("Show full text"), "The new text is shown whole")
        replaced.setText(essay)
        XCTAssertTrue(replaced.offers("Show full text"), "and the essay is cut off again")

        // One text decided by its length, one by its fourth line.
        for text in [essay, sentence + sentence] {
            let row = FoldedRow(text, width: 440)
            let folded = row.height
            XCTAssertTrue(row.press("Show full text"))
            XCTAssertGreaterThan(row.height, folded, "The whole text is taller")
            XCTAssertFalse(row.offers("Show full text"))
            XCTAssertTrue(row.press("Show less"))
            XCTAssertEqual(row.height, folded, accuracy: 0.5, "Show less folds it again")
            XCTAssertTrue(row.offers("Show full text"))
        }
    }

    /// One History row with no inspector beside it.
    @MainActor
    private final class FoldedRow {
        private var recording: Recording
        private var width: CGFloat
        private let host: NSHostingView<AnyView>
        var height: CGFloat { host.fittingSize.height }

        init(_ text: String, width: CGFloat) {
            recording = Recording(id: UUID(), timestamp: Date(), fileName: "row.wav", transcription: text, duration: 2,
                                  status: .completed, progress: 1)
            self.width = width
            host = NSHostingView(rootView: AnyView(EmptyView()))
            draw()
        }

        func setWidth(_ width: CGFloat) {
            self.width = width
            draw()
        }

        func setText(_ text: String) {
            recording.transcription = text
            draw()
        }

        private func draw() {
            host.rootView = AnyView(
                HistoryRow(recording: recording, searchQuery: "", isPlaying: false, onPlay: {}, onCopy: {}, onDelete: {}, onRegenerate: {})
                    .environment(\.historyInspectorShown, false)
                    .frame(width: width)
            )
            settle()
        }

        private func settle() {
            for _ in 0..<4 {
                host.frame.size = host.fittingSize
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            }
        }

        private func link<T>(_ label: String, _ body: (HostedAction) -> T) -> T? {
            AccessibilityTree.withSwiftUITree {
                HostedAction.first(in: host) { HostedAction.read("accessibilityLabel", of: $0) as? String == label }.map(body)
            }
        }

        func offers(_ label: String) -> Bool { link(label) { _ in true } == true }

        func press(_ label: String) -> Bool {
            defer { settle() }
            return link(label) { $0.press() } == true
        }
    }

    /// Review finding: deleting a selected row that is not first, from a
    /// page that stays full, left the inspector empty. The selection is kept
    /// again whenever the selected row leaves the list, even when the first
    /// row and the count stay the same.
    func testSelectionIsKeptAgainWhenTheSelectedRowLeavesAFullPage() {
        let page = MainWindowFixtures.history()
        let refilled = page.filter { $0.id != page[1].id } + [MainWindowFixtures.history()[0]]
        XCTAssertEqual(refilled.count, page.count, "The page refills to the same count")
        XCTAssertEqual(refilled.first?.id, page.first?.id, "and keeps its first row")
        XCTAssertNotEqual(SelectionAnchor(refilled, selection: page[1].id), SelectionAnchor(page, selection: page[1].id),
                          "The selected row leaving the list asks for a new selection")
        XCTAssertEqual(SelectionAnchor(refilled, selection: page[0].id), SelectionAnchor(page, selection: page[0].id),
                       "A selection still listed is left alone")
    }

    /// The same finding in the window: History's first page holds 100 rows,
    /// so deleting the selected second row of 101 refills the page to the
    /// same count under the same first row, and the inspector still shows a row.
    func testDeletingTheSelectedRowOfAFullPageKeepsTheInspectorFilled() throws {
        let now = Date()
        let page = (0...100).map { index in
            Recording(id: UUID(), timestamp: now.addingTimeInterval(TimeInterval(-60 * (index + 1))), fileName: "page-\(index).wav",
                      transcription: "Dictation \(index) of a full page.", duration: 2, status: .completed, progress: 1)
        }
        let window = try host(page, size: Self.opening)
        window.settle { window.textField(containing: "Dictation 0 of") != nil }
        let selected = AccessibilityTree.withSwiftUITree {
            // The row holds its words as a child element and carries the action itself.
            HostedAction.first(in: window.host) { node in
                HostedAction(node: node).customActionNames.contains("Show details")
                    && HostedAction.first(in: node) { HostedAction.spokenText(of: $0) == page[1].transcription } != nil
            }
            .flatMap { $0.perform(customAction: "Show details") }
        }
        XCTAssertEqual(selected, true, "VoiceOver selects the second row through Show details")
        window.settle { window.textField(containing: "Dictation 1 of") != nil }
        XCTAssertNotNil(window.textField(containing: "Dictation 1 of"), "The inspector shows the selected row")

        window.viewModel.deleteRecording(page[1])
        window.settle { window.textField(containing: "Dictation 1 of") == nil && window.textField(containing: "Dictation") != nil }
        XCTAssertNil(window.textField(containing: "Dictation 1 of"), "The deleted row is gone")
        XCTAssertNotNil(window.textField(containing: "Dictation 0 of"), "The inspector falls back to the first row, not to empty")
        window.close()
    }

    /// Written marks the words cleanup changed against what was heard; Heard
    /// shows the recognizer's words; a dictation from before evidence was
    /// kept says so.
    func testInspectorShowsWrittenAndHeardWithChanges() throws {
        let history = MainWindowFixtures.readmeHistory()
        let window = try MainWindowHost(recordings: history.recordings, sources: history.sources, size: Self.opening,
                                        scheme: .light, appStorage: appStorage, pasteboard: pasteboard.name, isStill: true)
        window.settle { window.textField(containing: "The derivative") != nil }
        let tabs = try XCTUnwrap(window.segmentedControls.first, "Written and Heard")
        XCTAssertEqual((0..<tabs.segmentCount).map { tabs.label(forSegment: $0) }, ["Written", "Heard"])
        save(try window.render(), name: "inspector-written-light")

        tabs.selectedSegment = 1
        XCTAssertTrue(tabs.sendAction(tabs.action, to: tabs.target))
        window.settle()
        let heard = try XCTUnwrap(window.textField(containing: "the derivative of three"), "Heard shows the recognizer's words")
        XCTAssertEqual(heard.stringValue, history.sources[0].recognizerText)
        XCTAssertEqual(window.inspectorAction("inspector.copyHeard") { $0.press() }, true, "The inspector shows Copy Heard")
        window.settle()
        XCTAssertEqual(pasteboard.string(forType: .string), history.sources[0].recognizerText)
        save(try window.render(), name: "inspector-heard-light")
        window.close()

        let ranges = CleanupChangeMarks.changedRanges(
            written: "The derivative of 3x² is 6x.", heard: "the derivative of three x squared is six x"
        )
        let written = "The derivative of 3x² is 6x."
        XCTAssertEqual(ranges.map { String(written[$0]) }, ["The", "3x²", "6x"],
                       "Changed words are marked, a new capital included; kept words are not")

        let legacy = try host([MainWindowFixtures.history()[2]], size: Self.opening)
        let legacyTabs = try XCTUnwrap(legacy.segmentedControls.first)
        legacyTabs.selectedSegment = 1
        XCTAssertTrue(legacyTabs.sendAction(legacyTabs.action, to: legacyTabs.target))
        legacy.settle()
        XCTAssertEqual(legacy.inspectorAction("inspector.copyHeard") { $0.isEnabled }, false, "Copy Heard shows, with nothing heard to copy")
        save(try legacy.render(), name: "inspector-no-heard-light")
        legacy.close()
    }

    /// Regression: the inspector said an imported file was "Recorded in
    /// WorkFlow", as it does for a dictation recorded in the main window.
    func testTheInspectorSaysWhereADictationWasRecordedButNotAnImport() {
        func shown(_ origin: CaptureOrigin) -> String {
            var row = MainWindowFixtures.queued()
            row.status = .completed
            row.captureOrigin = origin
            let source = DictationSource(
                recordingID: row.id, disposition: .notInserted, filter: .builtIn(.everyday), captureOrigin: origin
            )
            let host = OffscreenHost(HistoryInspector(
                recording: row, source: source, sourceLoaded: true, isPlaying: false, regenerationFilters: [],
                actions: HistoryItemActions(), tab: .constant(.written)
            ), size: CGSize(width: 320, height: 600))
            return AccessibilityTree.withSwiftUITree { AccessibilityTree.texts(in: host.host).joined(separator: "\n") }
        }
        XCTAssertTrue(shown(.live).contains("Recorded in WorkFlow"))
        XCTAssertFalse(shown(.imported).contains("Recorded in WorkFlow"))
    }

    // MARK: - Actions

    func testRowActionsFollowTheRecordingState() {
        func actions(_ status: RecordingStatus, text: String = "Words", audio: Bool = true, playing: Bool = false) -> HistoryRowActions {
            HistoryRowActions(
                recording: Recording(id: UUID(), timestamp: Date(), fileName: "x.wav", transcription: text,
                                     duration: 2, status: status, progress: status == .completed ? 1 : 0.4),
                hasAudio: audio, isPlaying: playing
            )
        }
        func enabled(_ a: HistoryRowActions) -> [HistoryRowAction] { HistoryRowAction.allCases.filter(a.isEnabled) }

        XCTAssertEqual(enabled(actions(.completed)), [.play, .copy, .regenerate, .delete])
        XCTAssertEqual(enabled(actions(.completed, audio: false)), [.copy, .delete], "No playback or Regenerate without audio")
        XCTAssertEqual(enabled(actions(.completed, text: "")), [.play, .regenerate, .delete], "Nothing to copy")
        XCTAssertEqual(enabled(actions(.failed)), [.regenerate, .delete], "A failure keeps Regenerate and Delete")
        XCTAssertEqual(enabled(actions(.failed, audio: false)), [.delete])
        for pending in [RecordingStatus.pending, .converting, .transcribing] {
            XCTAssertEqual(enabled(actions(pending)), [.copy, .delete], "\(pending) is still being written")
        }
        XCTAssertEqual(enabled(actions(.pending, text: "In queue...")), [.delete], "The queue placeholder is not a transcript")

        XCTAssertEqual(actions(.completed).visible, [.copy])
        XCTAssertEqual(actions(.failed).visible, [.regenerate], "Recovery is one click away")
        XCTAssertEqual(actions(.failed, audio: false).visible, [], "Only the actions menu, which keeps Delete")
        XCTAssertEqual(actions(.transcribing, text: "").visible, [], "Nothing to copy yet")
        XCTAssertEqual(actions(.completed, playing: true).visible, [.play, .copy], "Stop shows while playing")
        XCTAssertEqual(actions(.completed, playing: true).title(.play), "Stop Playback")

        let titles = HistoryRowAction.allCases.map { actions(.completed).title($0) }
        XCTAssertEqual(titles, ["Play Recording", "Copy Transcript", "Regenerate Transcript", "Delete Recording"])
        for action in HistoryRowAction.allCases {
            XCTAssertNotNil(NSImage(systemSymbolName: actions(.completed).systemImage(action), accessibilityDescription: nil))
        }
    }

    func testToolbarMoreMenuAndInspectorToggle() throws {
        var toggles = 0
        let toolbar = OffscreenHost(
            HistoryToolbar(
                title: "History", subtitle: "8 dictations", leadingInset: WFSpace.lg,
                search: HistorySearch(onQuery: { _ in }),
                more: MoreMenuItem.items(canStartMeeting: true, canDeleteAll: true), onMore: { _ in },
                inspectorToggle: (isShown: true, toggle: { toggles += 1 }),
                filterChip: { EmptyView() }, recordControl: { EmptyView() }
            ),
            size: CGSize(width: 780, height: WFChrome.titleBarHeight)
        )
        XCTAssertEqual(toolbar.buttons.count, 1, "Only the inspector toggle is a button")
        XCTAssertEqual(toolbar.popUps.count, 1, "More opens a menu")
        XCTAssertEqual(toolbar.searchFields.first?.placeholderString, "Search History")
        toolbar.buttons.forEach { $0.performClick(nil) }
        XCTAssertEqual(toggles, 1)

        XCTAssertEqual(MoreMenuItem.items(canStartMeeting: true, canDeleteAll: true).map(\.title),
                       ["Start Meeting Recording…", "Settings…", "Delete All Recordings…"])
        XCTAssertEqual(MoreMenuItem.items(canStartMeeting: false, canDeleteAll: false).map(\.isEnabled), [false, true, false],
                       "No second meeting; nothing to delete; Settings always opens")
        // With the sidebar hidden, More reaches the sidebar's pages, and
        // Learn carries the count of files waiting the sidebar would show.
        let narrow = MoreMenuItem.items(canStartMeeting: true, canDeleteAll: true, showsPages: true, learnBadge: 2)
        XCTAssertEqual(narrow.map(\.title),
                       ["Start Meeting Recording…", "Filters", "Words", "Learn", "Settings…", "Delete All Recordings…"])
        XCTAssertEqual(narrow.map(\.action), [.startMeeting, .open(.filters), .open(.words), .open(.learn), .settings, .deleteAll])
        XCTAssertEqual(narrow.map(\.badge), [0, 0, 0, 2, 0, 0])

        let badged = OffscreenHost(
            HistoryToolbar(
                title: "History", subtitle: "8 dictations", leadingInset: WFSpace.lg,
                search: HistorySearch(onQuery: { _ in }),
                more: MoreMenuItem.items(canStartMeeting: true, canDeleteAll: true, showsPages: true, learnBadge: 2), onMore: { _ in },
                moreBadge: 2,
                filterChip: { EmptyView() }, recordControl: { EmptyView() }
            ),
            size: CGSize(width: 440, height: WFChrome.titleBarHeight)
        )
        let moreValue = AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: badged.host) { HostedAction.read("accessibilityLabel", of: $0) as? String == "More actions" }
                .flatMap { HostedAction.read("accessibilityValue", of: $0.node) as? String }
        }
        XCTAssertEqual(moreValue, FinishedFolderCard.waitingDescription(2), "More says files are waiting")
        badged.host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(badged.host.bitmapImageRepForCachingDisplay(in: badged.host.bounds))
        badged.host.cacheDisplay(in: badged.host.bounds, to: bitmap)
        save(bitmap, name: "toolbar-440-learn-count-light")
        withExtendedLifetime(badged) {}
        XCTAssertTrue(MoreMenuItem.meetingAvailable(isMeetingBusy: false))
        XCTAssertFalse(MoreMenuItem.meetingAvailable(isMeetingBusy: true))
        withExtendedLifetime(toolbar) {}
    }

    /// Reported defect: on Everyday's page, which has no count, the title sat
    /// about 6 points above the middle of the filter chip and record button.
    func testATitleWithoutACountSitsLevelWithTheRecordButton() throws {
        let toolbar = OffscreenHost(
            HistoryToolbar(
                title: "Filters", subtitle: "", leadingInset: WFSpace.lg, search: nil, more: [], onMore: { _ in },
                filterChip: { ToolbarFilterChip(onManage: {}) },
                recordControl: { RecordControlView(status: .ready, shortcut: "⌃ / fn", onRecord: {}) }
            ),
            size: CGSize(width: 780, height: WFChrome.titleBarHeight)
        )
        let record = try XCTUnwrap(toolbar.buttons.first { $0.frame.size == CGSize(width: 30, height: 30) }, "The record button")
        let bitmap = try XCTUnwrap(toolbar.host.bitmapImageRepForCachingDisplay(in: toolbar.host.bounds))
        toolbar.host.cacheDisplay(in: toolbar.host.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsHigh) / toolbar.host.bounds.height
        // Only the title is drawn in the toolbar's first 100 points.
        let inked = (0..<bitmap.pixelsHigh).filter { y in
            (0..<Int(100 * scale)).contains { x in (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 }
        }
        let top = CGFloat(try XCTUnwrap(inked.first, "The title is drawn")) / scale
        let bottom = CGFloat(try XCTUnwrap(inked.last) + 1) / scale
        XCTAssertEqual((top + bottom) / 2, toolbar.frameInHost(record).midY, accuracy: 1.5,
                       "The title's letters span \(top) to \(bottom)")
        withExtendedLifetime(toolbar) {}
    }

    /// The 30-point record button records or stops; its menu and its
    /// chevron choose the microphone.
    func testRecordControlRecordsAndChoosesTheMicrophone() throws {
        var calls: [String] = []
        let second = MicrophoneService.AudioDevice(id: "fixture-usb", name: "Fixture USB", manufacturer: nil, isBuiltIn: false)
        let control = OffscreenHost(
            RecordControlView(status: .ready, shortcut: "⌃ / fn", microphones: [MainWindowFixtures.microphone, second],
                              currentMicrophoneID: MainWindowFixtures.microphone.id,
                              onSelectMicrophone: { calls.append($0.id) }, onRecord: { calls.append("record") }),
            size: CGSize(width: 200, height: WFChrome.titleBarHeight)
        )
        let record = try XCTUnwrap(control.buttons.first)
        XCTAssertEqual(record.frame.size, CGSize(width: 30, height: 30), "A 30-point toolbar button")
        record.performClick(nil)
        XCTAssertEqual(calls, ["record"])
        let microphones = try XCTUnwrap(control.popUps.first, "The microphone menu sits beside the record button")
        XCTAssertTrue(microphones.itemTitles.contains("Fixture USB"), "\(microphones.itemTitles)")
        microphones.menu?.performActionForItem(at: microphones.indexOfItem(withTitle: "Fixture USB"))
        XCTAssertEqual(calls, ["record", "fixture-usb"])

        XCTAssertEqual(DictationStatus.recording(75).toolbarLabel, "1:15", "The timer while recording")
        XCTAssertEqual(DictationStatus.meeting(5).toolbarLabel, "Meeting 0:05")
        XCTAssertNil(DictationStatus.ready.toolbarLabel)
        XCTAssertNil(DictationStatus.transcribing.toolbarLabel, "History's live row says Transcribing")
        withExtendedLifetime(control) {}
    }

    /// The mic-menu scenario at its signal: a pick in the window's toolbar
    /// becomes the microphone MicrophoneService records from. Two fixture
    /// inputs stand in for the Mac's own, which are put back afterwards.
    func testPickingAMicrophoneInTheWindowSelectsItForRecording() throws {
        let service = MicrophoneService.shared
        let kept = (service.availableMicrophones, service.selectedMicrophone, service.currentMicrophone,
                    AppPreferences.shared.selectedMicrophoneData)
        defer {
            service.availableMicrophones = kept.0
            service.selectedMicrophone = kept.1
            service.currentMicrophone = kept.2
            AppPreferences.shared.selectedMicrophoneData = kept.3
        }
        let usb = MicrophoneService.AudioDevice(id: "fixture-usb", name: "Fixture USB", manufacturer: nil, isBuiltIn: false)
        service.availableMicrophones = [MainWindowFixtures.microphone, usb]
        service.selectedMicrophone = MainWindowFixtures.microphone
        service.currentMicrophone = MainWindowFixtures.microphone

        let window = try host(size: Self.opening)
        window.settle { window.popUps.contains { $0.itemTitles.contains("Fixture USB") } }
        let menu = try XCTUnwrap(window.popUps.first { $0.itemTitles.contains("Fixture USB") }, "The toolbar lists the inputs")
        menu.menu?.performActionForItem(at: menu.indexOfItem(withTitle: "Fixture USB"))
        XCTAssertEqual(service.currentMicrophone?.id, "fixture-usb", "The pick is the microphone recording uses")
        window.close()
    }

    /// The toolbar's filter chip writes the filter dictation uses.
    func testFilterChipShowsTheFilterAndSavesAChoice() throws {
        let window = try host()
        let chip = try XCTUnwrap(window.filterChip)
        XCTAssertTrue(chip.itemTitles.contains("Technical"), "\(chip.itemTitles)")
        chip.menu?.performActionForItem(at: chip.indexOfItem(withTitle: "Technical"))
        window.settle()
        // Choosing a filter writes the app's own defaults, which dictation reads.
        XCTAssertEqual(CustomCleanupFilterStore.currentSnapshot().mode, .technical)
        window.close()

        let names = AccessibilityTree.withSwiftUITree {
            let chip = OffscreenHost(ToolbarFilterChip(onManage: {}).defaultAppStorage(appStorage),
                                     size: CGSize(width: 220, height: WFChrome.titleBarHeight))
            return AccessibilityTree.labels(in: chip.host, roles: [.popUpButton, .menuButton])
        }
        XCTAssertEqual(names, ["Filter"], "The chip says what it is once")
    }

    /// Every switch in the filter chip reaches the next dictation and
    /// survives a reload. The model keeps spoken numbers as words, as Nova
    /// Micro did in the user's Homework dictations, so Homework's digits come
    /// from WorkFlow itself.
    func testEveryFilterSwitchReachesTheNextDictationAndSurvivesReload() async throws {
        let store = try RecordingStore(database: DatabaseQueue(), recordingsDirectory: Recording.recordingsDirectory,
                                       cancelQueuedRecording: { _ in }, stopPlayback: { _ in })
        let engine = MainWindowFixtures.SpokenWords()
        let model = MainWindowFixtures.WordKeepingCleanup()
        let gate = LatestDictationGate()
        let indicator = IndicatorViewModel(
            latestDictationGate: gate,
            transcriptionService: TranscriptionService(engine: engine),
            recordingStore: store,
            cleanupPipeline: TranscriptCleanupPipeline(
                isEnabled: { true }, providerResolver: { model }, vocabularyProvider: { [] },
                bedrockBudgetProvider: { nil }, failureRecorder: { _ in }
            ),
            delivery: { _ in .pasteSent }
        )
        defer { indicator.cleanup() }
        let spoken = "fifteen percent of the one hundred five students finished by twenty twenty six"
        let words = "Fifteen percent of the one hundred five students finished by twenty twenty six."

        let window = try host([], appStorage: .standard)
        let chip = try XCTUnwrap(window.filterChip)
        for mode in [CleanupMode.writing, .homework, .technical, .everyday, .homework] {
            chip.menu?.performActionForItem(at: chip.indexOfItem(withTitle: mode.displayName))
            window.settle()
            XCTAssertEqual(CustomCleanupFilterStore.currentSnapshot().mode, mode)

            let audio = FileManager.default.temporaryDirectory.appendingPathComponent("MainWindowLayoutTests-\(UUID().uuidString).wav")
            try Data("synthetic audio".utf8).write(to: audio)
            engine.spoken[audio] = spoken
            let saved = try await store.fetchRecordings(limit: 50, offset: 0).count
            await indicator.finishDictation(audioAt: audio, generation: gate.begin(), recordingStartedAt: Date())
            var rows: [Recording] = []
            for _ in 0..<200 {
                rows = try await store.fetchRecordings(limit: 50, offset: 0)
                if rows.count > saved { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let row = try XCTUnwrap(rows.first { !fixtureAudio.contains($0.url) }, "History saved the \(mode) dictation")
            fixtureAudio.append(row.url)
            XCTAssertEqual(row.cleanupMode, mode)
            let evidence = try await store.dictationSource(for: row.id)
            XCTAssertEqual(evidence?.selectedMode, mode)
            XCTAssertTrue(try XCTUnwrap(model.prompts.last).contains("\n\(mode.displayName) mode"), "\(mode) prompt")
            XCTAssertEqual(row.transcription, mode == .homework ? "15% of the 105 students finished by 2026." : words, "\(mode)")
        }
        window.close()

        let reopened = try host([], appStorage: .standard)
        defer { reopened.close() }
        XCTAssertNotNil(reopened.filterChip)
        XCTAssertEqual(CustomCleanupFilterStore.currentSnapshot().mode, .homework, "Homework after reload")
    }

    func testShortcutHintFollowsTheSavedShortcut() {
        let standard = UserDefaults.standard
        XCTAssertEqual(ContentView.shortcutDescription(), "⌃ / fn")
        XCTAssertEqual(DictationStatus.ready.detail(shortcut: ContentView.shortcutDescription()), "Press ⌃ / fn to dictate anywhere")
        standard.set(ModifierKey.none.rawValue, forKey: "secondaryModifierOnlyHotkey")
        XCTAssertEqual(ContentView.shortcutDescription(), "⌃")
    }

    func testDayGroupingKeepsOrderAndLabelsDays() {
        let rows = MainWindowFixtures.history()
        let days = HistoryDay.group(rows)
        XCTAssertEqual(days.map(\.title), ["Today", "Yesterday"])
        XCTAssertEqual(days.flatMap(\.recordings).map(\.id), rows.map(\.id), "Grouping never reorders or drops a row")
        XCTAssertEqual(Set(days.map(\.id)).count, days.count)
    }

    private func save(_ bitmap: NSBitmapImageRep, name: String) {
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            return XCTFail("PNG encoding failed for \(name)")
        }
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let directory = MainWindowHost.renderDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: directory.appendingPathComponent("\(name).png"))
    }
}

/// A SwiftUI control reached through accessibility. SwiftUI's own elements
/// are not `NSAccessibilityProtocol` values in Swift, so each is read and
/// pressed through its Objective-C accessibility methods.
@MainActor
struct HostedAction {
    let node: NSObject

    var isEnabled: Bool { (node.value(forKey: "accessibilityEnabled") as? NSNumber)?.boolValue ?? false }

    func press() -> Bool {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard node.responds(to: selector) else { return false }
        // perform(_:) would read the BOOL result as an object pointer.
        typealias Press = @convention(c) (NSObject, Selector) -> Bool
        return unsafeBitCast(node.method(for: selector), to: Press.self)(node, selector)
    }

    static func read(_ getter: String, of node: NSObject) -> Any? {
        let selector = NSSelectorFromString(getter)
        guard node.responds(to: selector) else { return nil }
        return node.perform(selector)?.takeUnretainedValue()
    }

    /// What VoiceOver reads for the element: its label, else its value,
    /// each of which SwiftUI may hand back as plain or attributed text.
    static func spokenText(of node: NSObject) -> String? {
        for getter in ["accessibilityLabel", "accessibilityValue", "accessibilityTitle"] {
            switch read(getter, of: node) {
            case let text as String where !text.isEmpty: return text
            case let text as NSAttributedString where text.length > 0: return text.string
            default: continue
            }
        }
        return nil
    }

    private var customActions: [NSAccessibilityCustomAction] {
        HostedAction.read("accessibilityCustomActions", of: node) as? [NSAccessibilityCustomAction] ?? []
    }

    var customActionNames: [String] { customActions.map(\.name) }

    /// Runs the element's named custom action, such as a row's Show details.
    func perform(customAction name: String) -> Bool {
        guard let action = customActions.first(where: { $0.name == name }) else { return false }
        if let handler = action.handler { return handler() }
        guard let target = action.target as? NSObject, let selector = action.selector else { return false }
        target.perform(selector, with: action)
        return true
    }

    /// The first element below `root`, in tree order, that `matches`. Call it
    /// inside `AccessibilityTree.withSwiftUITree`.
    static func first(in root: Any, depth: Int = 0, where matches: (NSObject) -> Bool) -> HostedAction? {
        guard depth < 60, let node = root as? NSObject else { return nil }
        if matches(node) { return HostedAction(node: node) }
        for child in read("accessibilityChildren", of: node) as? [Any] ?? [] {
            if let found = first(in: child, depth: depth + 1, where: matches) { return found }
        }
        return nil
    }
}

/// Stands in for a live microphone session, which only the recorder can own.
private final class ScriptedRecordingViewModel: ContentViewModel {
    var scriptedRecording = false
    override var isRecording: Bool { scriptedRecording }
}

/// AppKit views behind a hosted SwiftUI tree, found without accessibility clients.
@MainActor
protocol HostedControls {
    var host: NSView { get }
}

extension HostedControls {
    func allViews(_ view: NSView? = nil) -> [NSView] {
        let root = view ?? host
        return [root] + root.subviews.flatMap { allViews($0) }
    }

    func frameInHost(_ view: NSView) -> CGRect {
        let frame = view.convert(view.bounds, to: host)
        return host.isFlipped ? frame : CGRect(x: frame.minX, y: host.bounds.height - frame.maxY, width: frame.width, height: frame.height)
    }

    /// Borderless SwiftUI buttons, which AppKit backs with real buttons.
    var buttons: [NSButton] {
        allViews().compactMap { $0 as? NSButton }.filter { !($0 is NSPopUpButton) && String(describing: type(of: $0)).contains("SwiftUI") }
    }
    var popUps: [NSPopUpButton] { allViews().compactMap { $0 as? NSPopUpButton } }
    var searchFields: [NSSearchField] { allViews().compactMap { $0 as? NSSearchField } }
    var segmentedControls: [NSSegmentedControl] { allViews().compactMap { $0 as? NSSegmentedControl } }
}

extension NSPopUpButton {
    /// SwiftUI fills a Menu's items only as it opens, from its menu delegate's
    /// popUpButtonCell:willShowMenu:; menu update() and menuWillOpen: leave it
    /// empty. Calling that method fills the items without showing the menu.
    func fillSwiftUIItems() {
        let willShowMenu = NSSelectorFromString("popUpButtonCell:willShowMenu:")
        guard let menu, let delegate = menu.delegate as? NSObject, delegate.responds(to: willShowMenu) else { return }
        _ = delegate.perform(willShowMenu, with: cell, with: menu)
    }
}

/// One production component alone in an offscreen window.
@MainActor
final class OffscreenHost<Content: View>: HostedControls {
    let window: NSWindow
    let host: NSView

    init(_ content: Content, size: CGSize) {
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: content.frame(width: size.width, height: size.height))
        window.contentView = hosting
        host = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertFalse(window.isVisible)
    }
}

/// A hosting view that counts its layout passes. SwiftUI lays its hosting
/// view out once for every frame it draws, so the count says how often a
/// window was redrawn without timing anything.
final class LayoutCountingHostingView<Content: View>: NSHostingView<Content> {
    private(set) var layoutPasses = 0

    override func layout() {
        layoutPasses += 1
        super.layout()
    }
}

/// Keeps a dialog attached without putting it, or this window, on screen:
/// AppKit would order both in for a real sheet.
private final class HeldSheetWindow: NSWindow {
    private var held: (sheet: NSWindow, done: ((NSApplication.ModalResponse) -> Void)?)?

    override var attachedSheet: NSWindow? { held?.sheet }

    override func beginSheet(_ sheetWindow: NSWindow, completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        held = (sheetWindow, handler)
    }

    override func endSheet(_ sheetWindow: NSWindow) { endSheet(sheetWindow, returnCode: .stop) }

    override func endSheet(_ sheetWindow: NSWindow, returnCode: NSApplication.ModalResponse) {
        guard let ended = held, ended.sheet === sheetWindow else { return }
        held = nil
        ended.done?(returnCode)
    }
}

/// A `ContentView` in an offscreen window shaped like the app's main window.
@MainActor
final class MainWindowHost: HostedControls {
    /// `WF_RENDER_DIR` (passed as `TEST_RUNNER_WF_RENDER_DIR`) collects renders for review.
    static var renderDirectory: URL {
        if let path = ProcessInfo.processInfo.environment["WF_RENDER_DIR"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowMainWindowRenders", isDirectory: true)
    }

    let window: NSWindow
    let host: NSView
    let viewModel: ContentViewModel
    let store: RecordingStore
    /// How many times SwiftUI has laid the window out, which it does once
    /// for every frame it draws.
    let layoutPasses: () -> Int

    init(
        recordings: [Recording],
        sources: [DictationSource] = [],
        size: CGSize,
        scheme: ColorScheme,
        appStorage: UserDefaults,
        pasteboard: NSPasteboard.Name = NSPasteboard.Name("MainWindowHost-unused"),
        permissions: PermissionsManager? = nil,
        windowOnScreen: Bool? = true,
        inFront: Bool = false,
        meetingController: MeetingSessionController? = nil,
        credentials: StoredCredentialStatus = StoredCredentialStatus(
            bedrock: { false }, cleanup: { _ in false }, chatGPTPlan: ChatGPTPlanStandIn.account()),
        isStill: Bool = false,
        viewModel makeViewModel: ((TranscriptionService, TranscriptionQueue, RecordingStore) -> ContentViewModel)? = nil
    ) throws {
        store = try RecordingStore(
            database: DatabaseQueue(),
            recordingsDirectory: Recording.recordingsDirectory,
            cancelQueuedRecording: { _ in },
            stopPlayback: { _ in },
            pasteboard: NSPasteboard(name: pasteboard)
        )
        for recording in recordings {
            if let source = sources.first(where: { $0.recordingID == recording.id }) {
                Task { [store] in try await store.addRecordingSync(recording, source: source) }
            } else {
                store.addRecording(recording)
            }
        }
        let transcription = TranscriptionService(engine: ControlledTranscriptionEngine { _ in })
        let queue = TranscriptionQueue(
            transcriptionService: transcription,
            recordingStore: store,
            cleanupPipeline: TranscriptCleanupPipeline(
                isEnabled: { false },
                providerResolver: { throw CleanupProviderError.missingCredential("none") },
                vocabularyProvider: { [] },
                bedrockBudgetProvider: { nil },
                filterProvider: { .builtIn(.homework) },
                failureRecorder: { _ in }
            )
        )
        let model = makeViewModel?(transcription, queue, store)
            ?? ContentViewModel(transcriptionService: transcription, transcriptionQueue: queue, recordingStore: store)
        viewModel = model

        let content = ContentView(
            viewModel: model,
            permissionsManager: permissions ?? PermissionsManager(microphone: true, accessibility: true, inputMonitoring: true),
            meetingController: meetingController,
            credentials: credentials
        )
        .workFlowControlColors()
        .environment(\.colorScheme, scheme)
        .environment(\.transcriptPasteboard, pasteboard)
        // The window is never shown. Renders draw it as it looks on screen;
        // nil lets the window answer for itself, which is "not on screen".
        .environment(\.windowOnScreenOverride, windowOnScreen)
        // A window behind others draws its buttons without their tint, and this
        // one is always behind; `inFront` draws them as in the front window.
        .transformEnvironment(\.appearsActive) { if inFront { $0 = true } }
        .defaultAppStorage(appStorage)
        .stillPicture(isStill)

        window = HeldSheetWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let hosting = LayoutCountingHostingView(rootView: content)
        layoutPasses = { hosting.layoutPasses }
        window.contentView = hosting
        host = hosting
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()
        settle { model.recordings.count == recordings.count && !model.isLoadingMore }
    }

    /// Lets SwiftUI and the History loader finish without showing anything.
    func settle(timeout: TimeInterval = 3, until condition: () -> Bool = { true }) {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            host.layoutSubtreeIfNeeded()
        } while !condition() && Date() < deadline
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        host.layoutSubtreeIfNeeded()
    }

    func close() {
        window.contentView = nil
        window.close()
    }

    /// Types into the toolbar's search field the way AppKit reports typing,
    /// then waits out the search debounce and the store query.
    func search(_ query: String) {
        guard let field = searchFields.first else { return XCTFail("No search field") }
        field.stringValue = query
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        let previous = viewModel.recordings.map(\.id)
        settle(timeout: 2) { viewModel.recordings.map(\.id) != previous && !viewModel.isLoadingMore }
        settle()
    }

    /// The History list: the widest scroll view right of the sidebar, which
    /// leaves out the sidebar's own list and the narrower inspector.
    var historyScrollView: NSScrollView? {
        let columnStart = MainWindowPanes.visibility(width: host.bounds.width).sidebar ? MainWindowPanes.sidebarWidth : 0
        return allViews().compactMap { $0 as? NSScrollView }
            .filter { !($0.documentView is NSTextView) && frameInHost($0).height > 60 && frameInHost($0).minX >= columnStart }
            .max { frameInHost($0).width < frameInHost($1).width }
    }

    /// Selectable text, which SwiftUI backs with a text field.
    func textField(containing prefix: String) -> NSTextField? {
        allViews().compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix(prefix) && !($0 is NSSearchField) }
    }

    /// The buttons of the selected row, the only row showing them without
    /// a pointer over it.
    var selectedRowButtons: [NSButton] {
        guard let list = historyScrollView else { return [] }
        return buttons.filter { $0.isDescendant(of: list) }
    }

    /// Finds an inspector action by its identifier and reads or presses it
    /// while SwiftUI's accessibility tree exists. SwiftUI draws bordered
    /// buttons itself, with no AppKit button behind them, and builds that
    /// tree only while an assistive client is present.
    func inspectorAction<T>(_ identifier: String, _ body: (HostedAction) -> T) -> T? {
        AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: host) { HostedAction.read("accessibilityIdentifier", of: $0) as? String == identifier }.map(body)
        }
    }

    private var toolbarButtons: [NSButton] {
        buttons.filter { frameInHost($0).maxY <= WFChrome.titleBarHeight }
    }

    /// Drags the left mouse button from `x` points across the window's
    /// content, halfway down, `dx` points to the right.
    func drag(fromX x: CGFloat, by dx: CGFloat, file: StaticString = #filePath, line: UInt = #line) {
        let target = window.dragMouse(fromX: x, by: dx)
        XCTAssertTrue(target is PaneResizeHandle.HandleView,
                      "At \(x) points the pointer is over \(String(describing: target)), not the inspector's edge", file: file, line: line)
        settle()
    }

    /// The toolbar's inspector toggle: its rightmost button.
    var inspectorToggle: NSButton? {
        let toggle = toolbarButtons.max { frameInHost($0).minX < frameInHost($1).minX }
        return toggle.flatMap { abs(frameInHost($0).maxX - host.bounds.width) < 40 && $0 !== recordButton ? $0 : nil }
    }

    /// The toolbar's filter chip: the menu that lists the built-in filters.
    var filterChip: NSPopUpButton? {
        popUps.first { frameInHost($0).maxY <= WFChrome.titleBarHeight && $0.itemTitles.contains(CleanupMode.technical.displayName) }
    }

    /// The record control: the one button of its size.
    var recordButton: NSButton? {
        let size = RecordControlView.metrics.size
        return buttons.first { abs($0.frame.width - size) < 1 && abs($0.frame.height - size) < 1 }
    }

    /// macOS 26 stretches a scroll view that touches the toolbar band up under
    /// it and lays a glass edge over the toolbar row; History must stay below.
    func assertHistoryStaysBelowTheToolbar(file: StaticString = #filePath, line: UInt = #line) {
        guard let scrollView = historyScrollView else { return XCTFail("No History list", file: file, line: line) }
        XCTAssertGreaterThanOrEqual(frameInHost(scrollView).minY, WFChrome.titleBarHeight, "History reaches under the toolbar", file: file, line: line)
        XCTAssertEqual(scrollView.contentInsets.top, 0, "History is inset for a toolbar it should not sit under", file: file, line: line)
        let backdrops = scrollView.subviews.filter { String(describing: type(of: $0)).contains("Backdrop") }
        XCTAssertTrue(backdrops.isEmpty, "A glass edge would cover the toolbar row", file: file, line: line)
    }

    /// Toolbar, sidebar and inspector controls are wholly inside the window,
    /// clear of the traffic lights, and never on top of each other.
    func assertControlsFitWithoutOverlapping(file: StaticString = #filePath, line: UInt = #line) {
        let list = historyScrollView
        let chrome: [NSView] = (buttons as [NSView]) + popUps + searchFields + segmentedControls
        let controls = chrome.filter { view in list.map { !view.isDescendant(of: $0) } ?? true }
        let frames = controls.map { frameInHost($0) }
        XCTAssertGreaterThanOrEqual(frames.count, 5, "Search, More, filter, microphone, record", file: file, line: line)
        for (index, frame) in frames.enumerated() {
            XCTAssertTrue(host.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(controls[index]) at \(frame) is clipped", file: file, line: line)
            if frame.maxY <= WFChrome.titleBarHeight {
                XCTAssertGreaterThanOrEqual(frame.minX, WFChrome.trafficLightInset - 0.5, "\(controls[index]) sits on the traffic lights", file: file, line: line)
            }
            for otherIndex in frames.indices where otherIndex > index {
                let other = frames[otherIndex]
                let overlap = frame.intersection(other)
                XCTAssertTrue(overlap.isNull || overlap.width < 0.5 || overlap.height < 0.5,
                              "\(controls[index]) at \(frame) overlaps \(controls[otherIndex]) at \(other)", file: file, line: line)
            }
        }
        if let search = searchFields.first {
            XCTAssertGreaterThanOrEqual(search.frame.width, 100, "Search stays usable", file: file, line: line)
        }
    }

    /// The hosting view's drawing plus the window's traffic lights, which
    /// live in the title bar rather than in the content.
    func render() throws -> NSBitmapImageRep {
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw XCTSkip("No bitmap for the hosting view")
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        // Their layers draw just the discs; a view snapshot would add a square backing.
        let context = NSGraphicsContext.current!.cgContext
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = window.standardWindowButton(type), let layer = button.layer else { continue }
            button.display()
            let frame = button.convert(button.bounds, to: nil)
            context.saveGState()
            context.translateBy(x: frame.minX, y: frame.minY)
            if layer.isGeometryFlipped == false && button.isFlipped {
                context.translateBy(x: 0, y: frame.height)
                context.scaleBy(x: 1, y: -1)
            }
            layer.render(in: context)
            context.restoreGState()
        }
        NSGraphicsContext.restoreGraphicsState()
        return bitmap
    }
}

/// Synthetic dictations only; none come from a real History.
enum MainWindowFixtures {
    static let microphone = MicrophoneService.AudioDevice(id: "fixture-microphone", name: "Fixture Microphone", manufacturer: nil, isBuiltIn: true)

    /// Returns the words "spoken" into each synthetic audio file.
    final class SpokenWords: TranscriptionEngine {
        let isModelLoaded = true
        let engineName = "Spoken words fixture"
        var spoken: [URL: String] = [:]

        func initialize() async throws {}
        func getSupportedLanguages() -> [String] { ["en"] }
        func cancelTranscription() {}
        func transcribeAudio(url: URL, settings: OpenSuperWhisper.Settings) async throws -> String { spoken[url] ?? "" }
    }

    /// A cleanup model that keeps spoken numbers as words whatever its prompt
    /// says; it only capitalizes and ends the sentence. The real guard checks it.
    final class WordKeepingCleanup: TranscriptCleanupProviding {
        let providerID: CleanupProviderID = .ollama
        private(set) var prompts: [String] = []

        func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
            prompts.append(systemPrompt)
            var text = transcript.prefix(1).uppercased() + transcript.dropFirst()
            if let last = text.last, !".!?".contains(last) { text += "." }
            return CleanupProviderResult(
                text: try CleanupGuard.postprocess(text, source: transcript, mode: filter.mode, allowsNumberFormatting: filter.allowsNumberFormatting),
                inputTokens: nil, outputTokens: nil, modelID: "word-keeping"
            )
        }
    }

    /// When the fixture rows below were just dictated. A time of day that is
    /// always the same, for the pictures; midday, because rows go back 27
    /// hours and all of them read Today or Yesterday.
    private static var now: Date { StillPicture.today(at: 12) }

    static func history() -> [Recording] {
        let now = now
        func ago(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(-seconds) }
        return [
            Recording(id: UUID(), timestamp: ago(40), fileName: "fixture-a.wav",
                      transcription: "Okay so", duration: 2, status: .completed, progress: 1,
                      cleanupSource: .rawFallback, cleanupRequested: true),
            Recording(id: UUID(), timestamp: ago(95), fileName: "fixture-b.wav",
                      transcription: "Move the design review to Thursday afternoon.", duration: 3, status: .completed, progress: 1,
                      cleanupSource: .rawFallback, cleanupRequested: true),
            Recording(id: UUID(), timestamp: ago(210), fileName: "fixture-c.wav",
                      transcription: "Let's ship the smaller fix first and test the rest tomorrow.", duration: 4, status: .completed, progress: 1,
                      cleanupSource: .bedrock, cleanupInputTokens: 212, cleanupOutputTokens: 31,
                      cleanupModelID: "us.amazon.nova-micro-v1:0", cleanupRequested: true, cleanupMode: .technical,
                      rawTokenEstimate: 48, finalTokenEstimate: 29, tokenEstimatorID: LocalTokenEstimator.identifier),
            Recording(id: UUID(), timestamp: ago(330), fileName: "fixture-d.wav",
                      transcription: longEssay, duration: 91, status: .completed, progress: 1,
                      cleanupSource: .bedrock, cleanupInputTokens: 980, cleanupOutputTokens: 640,
                      cleanupModelID: "us.amazon.nova-micro-v1:0", cleanupRequested: true, cleanupMode: .homework,
                      rawTokenEstimate: 420, finalTokenEstimate: 352, tokenEstimatorID: LocalTokenEstimator.identifier),
            Recording(id: UUID(), timestamp: ago(3_900), fileName: "fixture-e.wav",
                      transcription: "Failed to transcribe: The speech model could not process the audio.", duration: 12, status: .failed, progress: 0),
            Recording(id: UUID(), timestamp: ago(5_400), fileName: "fixture-f.wav",
                      transcription: "We agreed to keep the current shortcuts, make failures easy to recover from, and review the first version on Friday.",
                      duration: 246, status: .completed, progress: 1, cleanupSource: .disabled,
                      title: "Product review", mode: .meeting),
            Recording(id: UUID(), timestamp: ago(93_600), fileName: "fixture-g.wav",
                      transcription: "Remind me to send the slides before lunch.", duration: 3, status: .completed, progress: 1,
                      cleanupSource: .budgetLimited, cleanupRequested: true),
            Recording(id: UUID(), timestamp: ago(97_200), fileName: "fixture-h.wav",
                      transcription: "Draft a short thank-you note to the team for staying late.", duration: 5, status: .completed, progress: 1,
                      cleanupSource: .bedrock, cleanupInputTokens: 150, cleanupOutputTokens: 40,
                      cleanupModelID: "us.amazon.nova-micro-v1:0", cleanupRequested: true, cleanupMode: .writing,
                      rawTokenEstimate: 61, finalTokenEstimate: 44, tokenEstimatorID: LocalTokenEstimator.identifier),
        ]
    }

    /// Three successful live dictations with their evidence, for the README
    /// preview: a Writing semicolon, a Technical request, and a saved filter
    /// Auto picked from two of its phrases. Every word is synthetic.
    static let calculus = CustomCleanupFilter(
        name: "Calculus", baseMode: .homework, instructions: "Write math notation compactly.", writesDigits: true,
        triggers: ["derivative", "integral", "limit"]
    )
    static let standup = CustomCleanupFilter(
        name: "Standup notes", baseMode: .writing, instructions: "Write short standup sentences."
    )

    static func readmeHistory() -> (recordings: [Recording], sources: [DictationSource]) {
        let now = now
        let rows: [(seconds: TimeInterval, ago: TimeInterval, spoken: String, emitted: String, mode: CleanupMode,
                    filter: CustomCleanupFilter?, reason: FilterChoiceReason?, source: TranscriptCleanupOutcome.Source)] = [
            (6, 60, "the derivative of three x squared is six x and the integral brings it back",
             "The derivative of 3x² is 6x, and the integral brings it back.", .homework, calculus,
             .triggers(["derivative", "integral"]), .anthropic),
            (7, 300, "um add a retry with backoff to the upload client and uh cover it with a unit test",
             "Add a retry with backoff to the upload client and cover it with a unit test.", .technical, nil, nil, .openAI),
            (8, 900, "the draft is due friday i will send the outline tonight so we can review it together",
             "The draft is due Friday; I'll send the outline tonight so we can review it together.", .writing, nil, nil, .bedrock),
        ]
        var recordings: [Recording] = []
        var sources: [DictationSource] = []
        for row in rows {
            let id = UUID()
            let snapshot = row.filter.map { CleanupFilterSnapshot(filter: $0) } ?? .builtIn(row.mode)
            recordings.append(Recording(
                id: id, timestamp: now.addingTimeInterval(-row.ago), fileName: "fixture-readme-\(id.uuidString).wav",
                transcription: row.emitted, duration: row.seconds, status: .completed, progress: 1,
                cleanupSource: row.source, cleanupInputTokens: row.source == .bedrock ? 212 : nil,
                cleanupOutputTokens: row.source == .bedrock ? 31 : nil,
                cleanupModelID: row.source == .bedrock ? "us.amazon.nova-micro-v1:0" : nil, cleanupRequested: true,
                cleanupMode: row.mode, cleanupFilterName: row.filter?.name, cleanupFilterInstructions: row.filter?.instructions,
                cleanupFilterWritesDigits: row.filter?.writesDigits ?? false, cleanupFilterReason: row.reason
            ))
            var source = DictationSource(
                recordingID: id, recordingStartedAt: now.addingTimeInterval(-row.ago - row.seconds),
                recognizerText: row.spoken, emittedText: row.emitted, insertedText: row.emitted, disposition: .pasteSent,
                filter: snapshot, filterReason: row.reason, cleanupSource: row.source, captureOrigin: .live, processingSeconds: 0.9,
                speechActivity: .measured
            )
            source.activeSpeechSeconds = row.seconds * 0.75
            sources.append(source)
        }
        return (recordings, sources)
    }

    /// A failed dictation whose audio was kept, so Regenerate is offered.
    static func failedWithAudio() throws -> Recording {
        let recording = Recording(id: UUID(), timestamp: now.addingTimeInterval(-10), fileName: "fixture-failed-\(UUID().uuidString).wav",
                                  transcription: "Failed to transcribe: The speech model could not process the audio.",
                                  duration: 7, status: .failed, progress: 0)
        try FileManager.default.createDirectory(at: Recording.recordingsDirectory, withIntermediateDirectories: true)
        try Data([0]).write(to: recording.url)
        return recording
    }

    /// An imported lecture still in the queue.
    static func queued() -> Recording {
        Recording(id: UUID(), timestamp: now.addingTimeInterval(-5), fileName: "fixture-queued.wav",
                  transcription: "", duration: 1_820, status: .transcribing, progress: 0.42,
                  sourceFileURL: "/fixtures/Biology lecture 12.m4a")
    }

    /// A long homework-style answer, the case that must never be clipped.
    static let longEssay = """
    The French Revolution began in 1789 when financial crisis, food shortages, and resentment of noble privilege pushed the Third Estate to declare itself the National Assembly. Within weeks the storming of the Bastille showed that ordinary Parisians would defend that claim by force.

    Over the next three years the Assembly abolished feudal dues, issued the Declaration of the Rights of Man and of the Citizen, and wrote a constitution that limited the king's power. Each reform raised a harder question: who counted as a citizen, and what should happen to a monarch who would not accept the new order?

    By 1792 war with Austria and Prussia, fear of betrayal, and pressure from the Paris sections turned the revolution toward a republic. The execution of Louis XVI in January 1793 ended any compromise and opened the period historians call the Terror.
    """
}

extension ColorScheme {
    var label: String { self == .dark ? "dark" : "light" }
}

extension NSWindow {
    /// Drags with the left button from `x` points across the content and
    /// halfway down it, `dx` points to the right: down, two moves, up. The
    /// window is never shown, so the window server delivers nothing to it;
    /// AppKit's hit test picks the view under the point, as for a real
    /// click, and that view receives the events. Returns the view hit.
    @discardableResult
    func dragMouse(fromX x: CGFloat, by dx: CGFloat) -> NSView? {
        guard let content = contentView else { return nil }
        content.layoutSubtreeIfNeeded()
        let y = content.bounds.height / 2
        let start = CGPoint(x: x, y: y)
        guard let target = content.hitTest(content.superview?.convert(start, from: nil) ?? start) else { return nil }
        let steps: [(NSEvent.EventType, CGFloat)] = [
            (.leftMouseDown, 0), (.leftMouseDragged, dx / 2), (.leftMouseDragged, dx), (.leftMouseUp, dx),
        ]
        for (type, offset) in steps {
            guard let event = NSEvent.mouseEvent(
                with: type, location: CGPoint(x: x + offset, y: y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: type == .leftMouseUp ? 0 : 1
            ) else { continue }
            switch type {
            case .leftMouseDown: target.mouseDown(with: event)
            case .leftMouseDragged: target.mouseDragged(with: event)
            default: target.mouseUp(with: event)
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            content.layoutSubtreeIfNeeded()
        }
        return target
    }
}

extension NSWindow {
    /// A left-button drag `x` points from the content's left edge and
    /// halfway down, posted to the application's event queue and dispatched
    /// with NSApp.sendEvent, the way the app's own loop dispatches a
    /// pointer's events. They are queued first because a view that tracks
    /// the mouse after mouse down reads the rest from the queue itself; sent
    /// one by one, that loop would wait forever for a mouse up. Events made
    /// here never pass through the window server.
    func sendDrag(fromX x: CGFloat, by dx: CGFloat) {
        let y = (contentView?.bounds.height ?? frame.height) / 2
        let steps: [(NSEvent.EventType, CGFloat)] = [
            (.leftMouseDown, 0), (.leftMouseDragged, dx / 2), (.leftMouseDragged, dx), (.leftMouseUp, dx),
        ]
        for (type, offset) in steps {
            guard let event = NSEvent.mouseEvent(
                with: type, location: CGPoint(x: x + offset, y: y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: type == .leftMouseUp ? 0 : 1
            ) else { continue }
            NSApp.postEvent(event, atStart: false)
        }
        let mouse: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        while let event = NSApp.nextEvent(matching: mouse, until: Date().addingTimeInterval(0.5), inMode: .default, dequeue: true) {
            NSApp.sendEvent(event)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            contentView?.layoutSubtreeIfNeeded()
        }
    }
}
