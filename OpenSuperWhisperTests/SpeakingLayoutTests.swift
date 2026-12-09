import AppKit
import GRDB
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// Renders the speaking-versus-typing surfaces offscreen with synthetic
/// totals: the Settings group, the main window's summary line, and History
/// badges. Attachments are safe to share for visual review.
@MainActor
final class SpeakingLayoutTests: XCTestCase {
    private var originalWPM: Any?

    override func setUp() {
        super.setUp()
        originalWPM = UserDefaults.standard.object(forKey: SpeakingEfficiency.typingWPMKey)
        UserDefaults.standard.removeObject(forKey: SpeakingEfficiency.typingWPMKey)
    }

    override func tearDown() {
        if let originalWPM {
            UserDefaults.standard.set(originalWPM, forKey: SpeakingEfficiency.typingWPMKey)
        } else {
            UserDefaults.standard.removeObject(forKey: SpeakingEfficiency.typingWPMKey)
        }
        super.tearDown()
    }

    /// Twelve measured dictations and three from before active speech was measured.
    private func fixtureStore() async throws -> RecordingStore {
        let store = try RecordingStore(
            database: DatabaseQueue(),
            recordingsDirectory: FileManager.default.temporaryDirectory,
            cancelQueuedRecording: { _ in },
            stopPlayback: { _ in }
        )
        func add(seconds: TimeInterval, active: TimeInterval?, spoken: Int, produced: Int, mode: RecordingMode = .dictation) async throws {
            let id = UUID()
            let recording = Recording(
                id: id, timestamp: Date(), fileName: "\(id).wav", transcription: "synthetic",
                duration: seconds, status: .completed, progress: 1, mode: mode
            )
            let text = { (count: Int) in (0..<count).map { _ in "word" }.joined(separator: " ") }
            var source = DictationSource(
                recordingID: id, recognizerText: text(spoken), emittedText: text(produced),
                disposition: .pasteSent, filter: .builtIn(.everyday),
                captureOrigin: .live, processingSeconds: 1.2,
                speechActivity: active == nil ? nil : .measured
            )
            source.activeSpeechSeconds = active
            try await store.addRecordingSync(recording, source: source)
        }
        for index in 0..<12 {
            try await add(seconds: 20 + Double(index), active: 14 + Double(index) / 2, spoken: 52 + index, produced: 48 + index)
        }
        for _ in 0..<3 { try await add(seconds: 15, active: nil, spoken: 36, produced: 34) }
        try await store.addRecordingSync(Recording(
            id: UUID(), timestamp: Date(), fileName: "meeting.wav", transcription: "synthetic",
            duration: 600, status: .completed, progress: 1, mode: .meeting
        ))
        return store
    }

    @discardableResult
    private func render<Content: View>(_ view: Content, size: CGSize, scheme: ColorScheme, name: String) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).environment(\.colorScheme, scheme))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])), uniformTypeIdentifier: "public.png")
        attachment.name = "\(name)-\(scheme == .dark ? "dark" : "light")"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertFalse(window.isVisible, "Visual verification must stay offscreen")
        return bitmap
    }

    func testSettingsGroupAndMainWindowSummaryRenderInBothThemes() async throws {
        let store = try await fixtureStore()
        let model = SettingsViewModel(credentials: StoredCredentialStatus(bedrock: { false }, cleanup: { _ in false }))
        await model.refreshSpeakingSummary(store: store)
        XCTAssertEqual(model.speakingSummary.counted.count, 12)
        XCTAssertEqual(model.speakingSummary.exclusions, [.meeting: 1, .speechNotMeasured: 3])

        for scheme in [ColorScheme.light, .dark] {
            for width in [460.0, 620.0] {
                try render(
                    ScrollView { SpeakingSettingsGroup(viewModel: model).padding(20) }
                        .background(ThemePalette.windowBackground(scheme)),
                    size: CGSize(width: width, height: 560), scheme: scheme, name: "speaking-settings-\(Int(width))"
                )
            }
            // The summary sits at the foot of the main window's sidebar.
            try render(
                VStack(spacing: 0) {
                    Spacer()
                    SpeakingSummaryStrip(presentation: SpeakingPresentation(summary: model.speakingSummary, typingWPM: 40)) {}
                }
                .padding(WFSpace.sm)
                .background(ThemePalette.sidebarBackground(scheme)),
                size: CGSize(width: MainWindowPanes.sidebarWidth, height: 80), scheme: scheme, name: "speaking-strip-sidebar"
            )
        }
    }

    /// Review finding: the strip reads as one element, which replaced the
    /// button's own; VoiceOver must still be able to press it open.
    func testVoiceOverCanPressTheSummaryOpen() async throws {
        let store = try await fixtureStore()
        let model = SettingsViewModel(credentials: StoredCredentialStatus(bedrock: { false }, cleanup: { _ in false }))
        await model.refreshSpeakingSummary(store: store)
        let presentation = SpeakingPresentation(summary: model.speakingSummary, typingWPM: 40)
        let line = try XCTUnwrap(presentation.stripText)
        var opened = 0
        let strip = OffscreenHost(SpeakingSummaryStrip(presentation: presentation) { opened += 1 },
                                  size: CGSize(width: MainWindowPanes.sidebarWidth, height: 80))
        let pressed = AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: strip.host) { HostedAction.read("accessibilityLabel", of: $0) as? String == line }?.press()
        }
        XCTAssertEqual(pressed, true, "VoiceOver finds the strip by its line and presses it")
        XCTAssertEqual(opened, 1, "The press opens the details")
    }

    func testAssumedTypingSpeedWritesThroughAndIsClamped() {
        let model = SettingsViewModel(credentials: StoredCredentialStatus(bedrock: { false }, cleanup: { _ in false }))
        XCTAssertEqual(model.typingBaselineWPM, 40, "The assumption defaults to 40 WPM")
        model.typingBaselineWPM = 65
        XCTAssertEqual(AppPreferences.shared.typingBaselineWPM, 65)
        model.typingBaselineWPM = 2
        XCTAssertEqual(model.typingBaselineWPM, 10)
        XCTAssertEqual(AppPreferences.shared.typingBaselineWPM, 10)
    }

    /// The summary draws its figures stronger than the words before them;
    /// together they are still the one line VoiceOver reads.
    func testSummaryFiguresAreSplitFromTheirLeadWithoutChangingTheLine() {
        let line = "This month: ≈4.7 min saved · 3.6× faster"
        let parts = SpeakingSummaryStrip.parts(of: line)
        XCTAssertEqual(parts.lead, "This month: ")
        XCTAssertEqual(parts.figures, "≈4.7 min saved · 3.6× faster")
        XCTAssertEqual(parts.lead + parts.figures, line)
        let plain = SpeakingSummaryStrip.parts(of: "No colon here")
        XCTAssertEqual(plain.lead, "")
        XCTAssertEqual(plain.figures, "No colon here")
    }

    func testHistoryBadgesReadMinutesAndMultiplierNeverTokens() {
        func badge(_ speaking: SpeakingEligibility?) -> HistoryRow {
            HistoryRow(
                recording: Recording(
                    id: UUID(), timestamp: Date(), fileName: "badge.wav", transcription: "synthetic",
                    duration: 60, status: .completed, progress: 1, cleanupSource: .disabled,
                    cleanupMode: .technical, rawTokenEstimate: 90, finalTokenEstimate: 30,
                    tokenEstimatorID: LocalTokenEstimator.identifier, speaking: speaking
                ),
                searchQuery: "", isPlaying: false, onPlay: {}, onCopy: {}, onDelete: {}, onRegenerate: {}
            )
        }
        // 120 words at 40 WPM = 180 s of typing; 45 s of active speech.
        let measured = badge(.eligible(SpeakingSample(recordingSeconds: 60, activeSpeechSeconds: 45, spokenWords: 120, producedWords: 120, processingSeconds: 10)))
        XCTAssertEqual(measured.speakingBadgeLabel, "≈2.3 min saved · 4.0× faster")
        XCTAssertTrue(measured.speakingBadgeHelp.contains("assumed 40 WPM"))
        XCTAssertTrue(measured.speakingBadgeHelp.contains("that wait isn’t counted"))
        // 10 words = 15 s of typing; 40 s of active speech.
        let slower = badge(.eligible(SpeakingSample(recordingSeconds: 50, activeSpeechSeconds: 40, spokenWords: 10, producedWords: 10, processingSeconds: 5)))
        XCTAssertEqual(slower.speakingBadgeLabel, "≈−0.4 min saved · 0.4× as fast")
        XCTAssertNil(badge(.excluded(.legacy)).speakingBadgeLabel, "A row with token estimates but no capture evidence shows no productivity badge")
        XCTAssertNil(badge(.excluded(.speechNotMeasured)).speakingBadgeLabel, "Unknown active speech shows no badge, never zero")
        XCTAssertNil(badge(nil).speakingBadgeLabel)
        var regenerating = measured.recording
        regenerating.status = .transcribing
        XCTAssertNil(HistoryRow(recording: regenerating, searchQuery: "", isPlaying: false,
                                onPlay: {}, onCopy: {}, onDelete: {}, onRegenerate: {}).speakingBadgeLabel)
    }
}
