import GRDB
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// The ask: a failed count of old recordings never turns automatic delete on
/// silently. Choosing a time in the Delete old recordings menu first
/// counts what would be deleted and asks; a count History could not give was
/// read as nothing to delete.
///
/// These work the controls of the real Storage group, offscreen. They are
/// synchronous because they turn the run loop, which an async test may not.
@MainActor
final class AutoDeleteSwitchTests: XCTestCase {
    private let history = try! DatabaseQueue()
    private let preferences = AppPreferences.shared
    private var saved = (isOn: false, days: 0)
    private let notice = "Couldn’t change Delete old recordings"

    // Async, so both run on the main actor with the rest of the class.
    override func setUp() async throws {
        saved = (preferences.autoDeleteRecordingsEnabled, preferences.autoDeleteRecordingsAfterDays)
        preferences.autoDeleteRecordingsAfterDays = 30
    }

    override func tearDown() async throws {
        preferences.autoDeleteRecordingsEnabled = saved.isOn
        preferences.autoDeleteRecordingsAfterDays = saved.days
    }

    func testNeverStaysAndThePageSaysWhyUntilHistoryCanCountWhatWouldBeDeleted() throws {
        preferences.autoDeleteRecordingsEnabled = false
        try withPane { pane in
            let menu = try menu(in: pane)

            try historyCanBeRead(false)
            for attempt in 1...2 {
                pick("After 30 days", in: menu)
                turn(pane) { says(notice, pane) && menu.titleOfSelectedItem == "Never" }
                XCTAssertFalse(preferences.autoDeleteRecordingsEnabled, "Choice \(attempt) turned automatic delete on without asking")
                XCTAssertTrue(says(notice, pane), "Choice \(attempt): the page says so")
                XCTAssertEqual(menu.titleOfSelectedItem, "Never", "Choice \(attempt): the menu shows it is still off")
            }
            for scheme in [ColorScheme.light, .dark] {
                pane.window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                turn(pane) { true }
                let picture = try XCTUnwrap(pane.host.bitmapImageRepForCachingDisplay(in: pane.host.bounds))
                pane.host.cacheDisplay(in: pane.host.bounds, to: picture)
                ShareReadyRenders.save(picture, name: "auto-delete-count-failed-\(scheme.label)", in: self)
            }

            try historyCanBeRead(true)
            pick("After 30 days", in: menu)
            turn(pane) { preferences.autoDeleteRecordingsEnabled && !says(notice, pane) }
            XCTAssertTrue(preferences.autoDeleteRecordingsEnabled, "Counted, and nothing is old enough to ask about")
            XCTAssertFalse(says(notice, pane), "The notice goes")
        }
    }

    func testAShorterTimeIsNotTakenUntilHistoryCanCountWhatWouldBeDeleted() throws {
        preferences.autoDeleteRecordingsEnabled = true
        try withPane { pane in
            let menu = try menu(in: pane)

            try historyCanBeRead(false)
            for attempt in 1...2 {
                pick("After 7 days", in: menu)
                turn(pane) { says(notice, pane) && menu.titleOfSelectedItem == "After 30 days" }
                XCTAssertEqual(preferences.autoDeleteRecordingsAfterDays, 30, "Choice \(attempt) was taken without asking")
                XCTAssertTrue(says(notice, pane), "Choice \(attempt): the page says so")
                XCTAssertEqual(menu.titleOfSelectedItem, "After 30 days", "Choice \(attempt): the menu shows the time still set")
            }

            try historyCanBeRead(true)
            pick("After 7 days", in: menu)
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

    // MARK: The Storage group

    /// SwiftUI builds its accessibility tree for views made while a client is
    /// attached, so the pane is made and read inside it.
    private func withPane(_ body: (OffscreenHost<AnyView>) throws -> Void) throws {
        let store = try RecordingStore(
            database: history, recordingsDirectory: Recording.recordingsDirectory,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        let model = SettingsViewModel(
            credentials: StoredCredentialStatus(bedrock: { false }, cleanup: { _ in false }),
            speechModelRoots: SpeechModelStorage.Roots(
                parakeetFolders: [], whisperDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("no-models-\(UUID())"))
        )
        try AccessibilityTree.withSwiftUITree {
            try body(OffscreenHost(
                AnyView(OnThePage {
                    StorageSettingsSection(viewModel: model, store: store)
                        .frame(width: 560)
                        .padding(20)
                }),
                size: CGSize(width: 600, height: 380)
            ))
        }
    }

    private func menu(in pane: OffscreenHost<AnyView>) throws -> NSPopUpButton {
        pane.popUps.forEach { $0.fillSwiftUIItems() }
        return try XCTUnwrap(pane.popUps.first { $0.itemTitles.contains("After 7 days") }, "The menu of times")
    }

    private func pick(_ title: String, in menu: NSPopUpButton) {
        menu.menu?.performActionForItem(at: menu.indexOfItem(withTitle: title))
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

/// The page's own background, which follows the window's appearance. Without
/// it a dark picture shows white words on nothing.
private struct OnThePage<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @ViewBuilder let content: Content

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ThemePalette.contentBackground(scheme))
    }
}
