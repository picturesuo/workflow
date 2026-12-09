import AppKit
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// Renders the custom filter views without opening, activating, or capturing a
/// window. Fixtures are synthetic, live in a throwaway defaults suite, and
/// never touch the user's preferences or History.
@MainActor
final class CustomCleanupFilterLayoutTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "CustomCleanupFilterLayoutTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testFilterCardWithSavedFiltersAndEditor() throws {
        let digits = CustomCleanupFilterStore.examples[0]
        let hyphens = CustomCleanupFilterStore.examples[2]
        CustomCleanupFilterStore.save([digits, hyphens], to: defaults)
        CustomCleanupFilterStore.select(.custom(digits.id), in: defaults)
        XCTAssertEqual(CustomCleanupFilterStore.currentSelection(in: defaults), .custom(digits.id))

        let draft = CustomCleanupFilter(name: "Technical with words", baseMode: .technical, instructions: "")
        for (name, view) in [
            ("list", AnyView(FiltersOverviewPage(writingFilter: WritingFilterPreferences(), facts: FilterFacts(), onOpen: { _ in }, onCreate: { _, _ in }).frame(height: 900))),
            ("editor", AnyView(FilterEditor(draft: draft) { _ in })),
            ("picker", AnyView(WritingFilterPicker(
                selection: .constant(.custom(digits.id)),
                customFilters: [digits, hyphens]
            )))
        ] {
            for scheme in [ColorScheme.light, .dark] {
                try render(view, name: "custom-filters-\(name)", scheme: scheme)
            }
        }
    }

    private func render(_ view: AnyView, name: String, scheme: ColorScheme) throws {
        let width = 560.0
        let content = view
            .padding()
            .frame(width: width)
            .background(Color(.windowBackgroundColor))
            .environment(\.colorScheme, scheme)
            .defaultAppStorage(defaults)
        let host = NSHostingView(rootView: content)
        let size = host.fittingSize
        XCTAssertGreaterThan(size.height, 20)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: size.height),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: width, height: size.height)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = "\(name)-\(scheme == .dark ? "dark" : "light")"
        attachment.lifetime = .keepAlways
        add(attachment)
        if let directory = ProcessInfo.processInfo.environment["WORKFLOW_RENDER_DIR"] {
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(attachment.name ?? name).png"))
        }
        XCTAssertFalse(window.isVisible, "Visual verification must stay offscreen")
    }
}
