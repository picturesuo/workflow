import XCTest

/// Drags the main window's inspector edge in the running app with pointer
/// events that pass through the window server, which also moves a window by
/// its background and resizes it by its edges, so these checks see what
/// in-process events cannot: that each drag moves the pane and never the
/// window.
///
/// It launches WorkFlow, takes the pointer, deletes every WorkFlow preference
/// and adds made-up dictations to History, so it runs only on a GitHub
/// Actions runner with GITHUB_ACTIONS and WF_UI_POINTER_DRAG set, which
/// reach the test as TEST_RUNNER_GITHUB_ACTIONS and
/// TEST_RUNNER_WF_UI_POINTER_DRAG, never on someone's own Mac.
/// Pictures go to WF_UI_POINTER_SHOTS when that names a folder.
final class InspectorPointerDragUITests: XCTestCase {
    private let bundleID = "com.picturesuo.WorkFlow"
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        guard environment["GITHUB_ACTIONS"] == "true" else {
            throw XCTSkip("Runs only on a GitHub Actions runner: it deletes WorkFlow's preferences and adds to History")
        }
        guard environment["WF_UI_POINTER_DRAG"] == "1" else {
            throw XCTSkip("Set TEST_RUNNER_WF_UI_POINTER_DRAG=1 to drag the inspector edge in the running app")
        }
        app = XCUIApplication(bundleIdentifier: bundleID)
    }

    override func tearDown() {
        app?.terminate()
        super.tearDown()
    }

    @MainActor
    func testARealPointerResizesHidesAndBringsBackThePaneWithoutMovingTheWindow() throws {
        try defaults("delete", bundleID, allowFailure: true)
        try defaults("write", bundleID, "hasCompletedOnboarding", "-bool", "YES")
        try defaults("write", bundleID, "startHiddenInMenuBar", "-bool", "NO")
        try defaults("write", bundleID, "launchAtLogin", "-bool", "NO")

        // The first launch creates History's database; it is filled while
        // WorkFlow is closed so History needs a scroll bar.
        launch()
        app.terminate()
        try seedHistory(rows: 60)

        var window = launch()
        var frame = window.frame
        XCTAssertEqual(paneWidth(in: window), 300, accuracy: 2, "The pane opens at 300 points")
        shot(window, "1-opened")

        drag(in: window, fromX: try edgeX(in: window), by: -80)
        XCTAssertEqual(paneWidth(in: window), 380, accuracy: 2, "80 points left makes the pane 380 wide")
        XCTAssertEqual(window.frame, frame, "and the window stays put")
        shot(window, "2-widened")

        app.terminate()
        window = launch()
        frame = window.frame
        XCTAssertEqual(paneWidth(in: window), 380, accuracy: 2, "WorkFlow opens again with the pane 380 wide")

        drag(in: window, fromX: try edgeX(in: window), by: 200)
        XCTAssertTrue(isHidden(window), "Dragging the pane under 200 points hides it")
        XCTAssertEqual(window.frame, frame, "and the window stays put")
        shot(window, "3-dragged-away")

        checkHistoryScrollBar(in: window)

        app.terminate()
        window = launch()
        frame = window.frame
        XCTAssertTrue(isHidden(window), "WorkFlow opens again with the pane hidden")

        drag(in: window, fromX: frame.width - 6, by: -330)
        XCTAssertEqual(paneWidth(in: window), 330, accuracy: 2, "A drag from the window's right edge brings it back 330 wide")
        XCTAssertEqual(window.frame, frame, "and the window neither moves nor resizes")
        shot(window, "4-brought-back")

        let view = app.menuBars.menuBarItems["View"]
        view.click()
        let hide = app.menuItems["Hide Inspector"]
        XCTAssertTrue(hide.waitForExistence(timeout: 5), "View offers Hide Inspector while the pane shows")
        hide.click()
        XCTAssertTrue(isHidden(window), "View > Hide Inspector hides it")
        view.click()
        XCTAssertTrue(app.menuItems["Show Inspector"].waitForExistence(timeout: 5), "and then offers Show Inspector")
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey("i", modifierFlags: [.command, .option])
        XCTAssertEqual(paneWidth(in: window), 330, accuracy: 2, "Option-Command-I brings it back at its remembered width")

        drag(in: window, fromX: try edgeX(in: window), by: 110)
        XCTAssertEqual(paneWidth(in: window), 240, accuracy: 2, "Dragging it to 220 points stops at the narrowest pane, 240")
        XCTAssertEqual(window.frame, frame, "and the window stays put")
        shot(window, "5-narrowest")
        print("INSPECTOR-PROOF: window frame stayed \(frame) through every drag")
    }

    // MARK: - Reading the window

    /// The pane's edge strip: over the pane's hairline while it shows, near
    /// the window's right edge while it is hidden.
    private func edge(in window: XCUIElement) -> XCUIElement {
        window.descendants(matching: .splitter).matching(NSPredicate(format: "label BEGINSWITH 'Drag to'")).firstMatch
    }

    private func edgeX(in window: XCUIElement) throws -> CGFloat {
        let strip = edge(in: window)
        XCTAssertTrue(strip.waitForExistence(timeout: 5), "The pane's edge is in the window")
        return strip.frame.midX - window.frame.minX
    }

    private func isHidden(_ window: XCUIElement) -> Bool {
        let strip = edge(in: window)
        return strip.waitForExistence(timeout: 5) && strip.label == "Drag to show the inspector"
    }

    /// The shown strip is 7 points wide and starts 3 points left of the
    /// pane's leading edge (ContentView.inspectorEdge).
    private func paneWidth(in window: XCUIElement) -> CGFloat {
        let strip = edge(in: window)
        guard strip.waitForExistence(timeout: 5), strip.label == "Drag to resize the inspector" else { return 0 }
        let width = window.frame.maxX - (strip.frame.minX + 3)
        print("INSPECTOR-PROOF: pane \(width) wide in window \(window.frame)")
        return width
    }

    /// With the pane hidden, the strip covers 4 to 9 points in from the
    /// window's right edge, over part of History's scroll bar. A drag there
    /// either scrolls History or reaches the strip and leaves the pane
    /// hidden; either is recorded. The scroll wheel must still scroll.
    private func checkHistoryScrollBar(in window: XCUIElement) {
        // History's is the vertical scroll bar nearest the window's right edge.
        let bars = window.scrollBars.allElementsBoundByIndex.filter { $0.frame.height > $0.frame.width }
        guard let bar = bars.max(by: { $0.frame.maxX < $1.frame.maxX }) else {
            XCTFail("History shows a vertical scroll bar")
            return
        }
        let barFrame = bar.frame
        print("INSPECTOR-PROOF: scroll bar \(barFrame), value \(String(describing: bar.value))")
        let before = (bar.value as? NSNumber)?.doubleValue
        let start = window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: window.frame.width - 6, dy: barFrame.minY - window.frame.minY + 40))
        start.press(forDuration: 0.3, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 120)))
        let afterDrag = (bar.value as? NSNumber)?.doubleValue
        print("INSPECTOR-PROOF: dragging the scroll bar 6 points in moved it from \(String(describing: before)) to \(String(describing: afterDrag)); pane hidden: \(isHidden(window))")

        let middle = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        middle.scroll(byDeltaX: 0, deltaY: (afterDrag ?? 0) > 0.5 ? 400 : -400)
        let afterWheel = (bar.value as? NSNumber)?.doubleValue
        print("INSPECTOR-PROOF: the scroll wheel moved it from \(String(describing: afterDrag)) to \(String(describing: afterWheel))")
        XCTAssertNotEqual(afterWheel, afterDrag, "The scroll wheel scrolls History with the pane hidden")
        XCTAssertTrue(isHidden(window), "and the pane stays hidden")
    }

    // MARK: - Driving the app

    @discardableResult
    private func launch() -> XCUIElement {
        app.launch()
        app.activate()
        // Element queries cannot match on frames, so the main window is the
        // one holding the pane's edge.
        let window = app.windows.containing(NSPredicate(
            format: "elementType == %d AND label BEGINSWITH 'Drag to'", XCUIElement.ElementType.splitter.rawValue
        )).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 30), "WorkFlow opens its main window")
        return window
    }

    private func drag(in window: XCUIElement, fromX x: CGFloat, by dx: CGFloat) {
        let origin = window.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(dx: x, dy: window.frame.height / 2))
        start.press(forDuration: 0.3, thenDragTo: start.withOffset(CGVector(dx: dx, dy: 0)))
    }

    private func shot(_ window: XCUIElement, _ name: String) {
        let screenshot = window.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let folder = ProcessInfo.processInfo.environment["WF_UI_POINTER_SHOTS"], !folder.isEmpty {
            let url = URL(fileURLWithPath: folder).appendingPathComponent("inspector-pointer-\(name).png")
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try? screenshot.pngRepresentation.write(to: url)
        }
    }

    private func defaults(_ arguments: String..., allowFailure: Bool = false) throws {
        try run("/usr/bin/defaults", arguments, allowFailure: allowFailure)
    }

    /// Completed dictations, newest first, enough to overflow History.
    private func seedHistory(rows: Int) throws {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let database = support.appendingPathComponent(bundleID).appendingPathComponent("recordings.sqlite")
        XCTAssertTrue(FileManager.default.fileExists(atPath: database.path), "WorkFlow made History's database")
        let values = (0..<rows).map { index in
            "('\(UUID().uuidString)', datetime('now', '-\(index * 7) minutes'), 'seed-\(index).wav', "
                + "'Dictation number \(index + 1), long enough to fill a row in History.', 4.0)"
        }
        let sql = "INSERT INTO recordings (id, timestamp, fileName, transcription, duration) VALUES "
            + values.joined(separator: ", ") + ";"
        try run("/usr/bin/sqlite3", [database.path, sql])
    }

    private func run(_ path: String, _ arguments: [String], allowFailure: Bool = false) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        if !allowFailure {
            XCTAssertEqual(process.terminationStatus, 0, "\(path) \(arguments.prefix(3)) succeeded")
        }
    }
}
