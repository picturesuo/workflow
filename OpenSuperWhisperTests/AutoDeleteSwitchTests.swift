import GRDB
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// The ask: a failed count of old recordings never turns automatic delete on
/// silently. Turning it on first counts what would be deleted and asks; a
/// count History could not give was read as nothing to delete.
@MainActor
final class AutoDeleteSwitchTests: XCTestCase {
    private let history = try! DatabaseQueue()
    private let preferences = AppPreferences.shared
    private var saved = (isOn: false, days: 0)

    // Async, so both run on the main actor with the rest of the class.
    override func setUp() async throws {
        saved = (preferences.autoDeleteRecordingsEnabled, preferences.autoDeleteRecordingsAfterDays)
        preferences.autoDeleteRecordingsEnabled = false
    }

    override func tearDown() async throws {
        preferences.autoDeleteRecordingsEnabled = saved.isOn
        preferences.autoDeleteRecordingsAfterDays = saved.days
    }

    /// Clicks the switch of the real settings pane, offscreen. Synchronous
    /// because it turns the run loop, which an async test may not.
    func testTheSwitchStaysOffAndSaysWhyUntilHistoryCanCountWhatWouldBeDeleted() throws {
        let store = try RecordingStore(
            database: history, recordingsDirectory: Recording.recordingsDirectory,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        let table = Recording.databaseTableName
        try history.write { try $0.execute(sql: "ALTER TABLE \(table) RENAME TO \(table)_away") }

        // SwiftUI builds its accessibility tree for views made while a
        // client is attached, so the pane is made and read inside it.
        try AccessibilityTree.withSwiftUITree {
            let pane = OffscreenHost(
                SettingsGroup(title: "History storage") {
                    RecordingStorageSettingsView(store: store, compaction: RecordingCompaction(store: store, preferences: preferences))
                }
                .frame(width: 560)
                .padding(20),
                size: CGSize(width: 600, height: 380)
            )
            let toggle = try XCTUnwrap(
                pane.allViews().compactMap { $0 as? NSSwitch }.max { pane.frameInHost($0).minY < pane.frameInHost($1).minY },
                "Delete old recordings is the pane's last switch"
            )
            func saysWhy() -> Bool {
                MainWindowPolishTests.spokenText(in: pane.host).contains { $0.contains("Couldn’t turn on Delete old recordings") }
            }
            func turn(until isDone: () -> Bool) {
                let deadline = Date().addingTimeInterval(10)
                repeat {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                    pane.host.layoutSubtreeIfNeeded()
                } while !isDone() && Date() < deadline
            }

            for attempt in 1...2 {
                toggle.performClick(nil)
                turn { saysWhy() && toggle.state == .off }
                XCTAssertFalse(preferences.autoDeleteRecordingsEnabled, "Click \(attempt) turned automatic delete on without asking")
                XCTAssertTrue(saysWhy(), "Click \(attempt): the pane says so")
                XCTAssertEqual(toggle.state, .off, "Click \(attempt): the switch shows it is still off")
            }
            for scheme in [ColorScheme.light, .dark] {
                pane.window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                turn { true }
                let picture = try XCTUnwrap(pane.host.bitmapImageRepForCachingDisplay(in: pane.host.bounds))
                pane.host.cacheDisplay(in: pane.host.bounds, to: picture)
                ShareReadyRenders.save(picture, name: "auto-delete-count-failed-\(scheme.label)", in: self)
            }

            try history.write { try $0.execute(sql: "ALTER TABLE \(table)_away RENAME TO \(table)") }
            toggle.performClick(nil)
            turn { preferences.autoDeleteRecordingsEnabled && !saysWhy() }
            XCTAssertTrue(preferences.autoDeleteRecordingsEnabled, "Counted, and nothing is old enough to ask about")
            XCTAssertFalse(saysWhy(), "The notice goes")
        }
    }
}
