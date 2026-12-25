import GRDB
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// The ask: a failed count of old recordings never turns automatic delete on
/// silently. Turning it on, or choosing another time once it is on, first
/// counts what would be deleted and asks; a count History could not give was
/// read as nothing to delete.
///
/// These work the controls of the real settings pane, offscreen. They are
/// synchronous because they turn the run loop, which an async test may not.
@MainActor
final class AutoDeleteSwitchTests: XCTestCase {
    private let history = try! DatabaseQueue()
    private let preferences = AppPreferences.shared
    private var saved = (isOn: false, days: 0)

    // Async, so both run on the main actor with the rest of the class.
    override func setUp() async throws {
        saved = (preferences.autoDeleteRecordingsEnabled, preferences.autoDeleteRecordingsAfterDays)
        preferences.autoDeleteRecordingsAfterDays = 30
    }

    override func tearDown() async throws {
        preferences.autoDeleteRecordingsEnabled = saved.isOn
        preferences.autoDeleteRecordingsAfterDays = saved.days
    }

    func testTheSwitchStaysOffAndSaysWhyUntilHistoryCanCountWhatWouldBeDeleted() throws {
        preferences.autoDeleteRecordingsEnabled = false
        try withPane { pane in
            let toggle = try XCTUnwrap(
                pane.allViews().compactMap { $0 as? NSSwitch }.max { pane.frameInHost($0).minY < pane.frameInHost($1).minY },
                "Delete old recordings is the pane's last switch"
            )
            let notice = "Couldn’t turn on Delete old recordings"

            try historyCanBeRead(false)
            for attempt in 1...2 {
                toggle.performClick(nil)
                turn(pane) { says(notice, pane) && toggle.state == .off }
                XCTAssertFalse(preferences.autoDeleteRecordingsEnabled, "Click \(attempt) turned automatic delete on without asking")
                XCTAssertTrue(says(notice, pane), "Click \(attempt): the pane says so")
                XCTAssertEqual(toggle.state, .off, "Click \(attempt): the switch shows it is still off")
            }
            for scheme in [ColorScheme.light, .dark] {
                pane.window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                turn(pane) { true }
                let picture = try XCTUnwrap(pane.host.bitmapImageRepForCachingDisplay(in: pane.host.bounds))
                pane.host.cacheDisplay(in: pane.host.bounds, to: picture)
                ShareReadyRenders.save(picture, name: "auto-delete-count-failed-\(scheme.label)", in: self)
            }

            try historyCanBeRead(true)
            toggle.performClick(nil)
            turn(pane) { preferences.autoDeleteRecordingsEnabled && !says(notice, pane) }
            XCTAssertTrue(preferences.autoDeleteRecordingsEnabled, "Counted, and nothing is old enough to ask about")
            XCTAssertFalse(says(notice, pane), "The notice goes")
        }
    }

    func testAShorterTimeIsNotTakenUntilHistoryCanCountWhatWouldBeDeleted() throws {
        preferences.autoDeleteRecordingsEnabled = true
        try withPane { pane in
            pane.popUps.forEach { $0.fillSwiftUIItems() }
            let days = try XCTUnwrap(pane.popUps.first { $0.itemTitles.contains("After 7 days") }, "The pane's menu of times")
            let notice = "Couldn’t change Delete old recordings"

            try historyCanBeRead(false)
            for attempt in 1...2 {
                days.menu?.performActionForItem(at: days.indexOfItem(withTitle: "After 7 days"))
                turn(pane) { says(notice, pane) && days.titleOfSelectedItem == "After 30 days" }
                XCTAssertEqual(preferences.autoDeleteRecordingsAfterDays, 30, "Choice \(attempt) was taken without asking")
                XCTAssertTrue(says(notice, pane), "Choice \(attempt): the pane says so")
                XCTAssertEqual(days.titleOfSelectedItem, "After 30 days", "Choice \(attempt): the menu shows the time still set")
            }

            try historyCanBeRead(true)
            days.menu?.performActionForItem(at: days.indexOfItem(withTitle: "After 7 days"))
            turn(pane) { preferences.autoDeleteRecordingsAfterDays == 7 && !says(notice, pane) }
            XCTAssertEqual(preferences.autoDeleteRecordingsAfterDays, 7, "Counted, and nothing is old enough to ask about")
            XCTAssertFalse(says(notice, pane), "The notice goes")
        }
    }

    /// The same ask: while History's file cannot open, a stand-in file takes
    /// new dictations, and its count of old recordings says nothing of
    /// History's own.
    func testNothingIsCountedWhileHistoryCannotOpen() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-auto-delete-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = HistoryDatabase.historyFile(in: folder)
        try Data(repeating: 0xA5, count: 4096).write(to: file)
        let store = RecordingStore(
            history: HistoryDatabase(folder: folder), recordingsDirectory: folder,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )

        XCTAssertNotNil(store.historyProblem)
        let whileOut = try? await store.recordingsOlderThan(days: 30)
        XCTAssertNil(whileOut, "A count of none would turn automatic delete on without asking")

        try FileManager.default.removeItem(at: file)
        await store.reopenHistory()
        let reopened = try await store.recordingsOlderThan(days: 30)
        XCTAssertEqual(reopened.count, 0)
    }

    // MARK: The pane

    /// SwiftUI builds its accessibility tree for views made while a client is
    /// attached, so the pane is made and read inside it.
    private func withPane(_ body: (OffscreenHost<AnyView>) throws -> Void) throws {
        let store = try RecordingStore(
            database: history, recordingsDirectory: Recording.recordingsDirectory,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        try AccessibilityTree.withSwiftUITree {
            try body(OffscreenHost(
                AnyView(SettingsGroup(title: "History storage") {
                    RecordingStorageSettingsView(store: store, compaction: RecordingCompaction(store: store, preferences: preferences))
                }
                .frame(width: 560)
                .padding(20)),
                size: CGSize(width: 600, height: 380)
            ))
        }
    }

    private func historyCanBeRead(_ canBeRead: Bool) throws {
        let table = Recording.databaseTableName
        let (from, to) = canBeRead ? ("\(table)_away", table) : (table, "\(table)_away")
        try history.write { try $0.execute(sql: "ALTER TABLE \(from) RENAME TO \(to)") }
    }

    private func says(_ words: String, _ pane: OffscreenHost<AnyView>) -> Bool {
        MainWindowPolishTests.spokenText(in: pane.host).contains { $0.contains(words) }
    }

    private func turn(_ pane: OffscreenHost<AnyView>, until isDone: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        repeat {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            pane.host.layoutSubtreeIfNeeded()
        } while !isDone() && Date() < deadline
    }
}
