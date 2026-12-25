import AppKit
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// What saved pictures hold still, so the same code draws the same pixels on
/// every run and on every Mac.
enum StillPicture {
    /// The time every running clock, turning arc and travelling wave shows.
    /// It has passed, so a recording the app itself starts during a test
    /// reads 0:00 however long the test takes.
    static let clock = Date(timeIntervalSinceReferenceDate: 800_000_000.5)

    /// A time of day today, for rows whose day reads Today.
    static func today(at hour: Int, _ minute: Int = 0) -> Date {
        Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date())!
    }

    /// The editable fields under `view` that are too short for their text.
    /// SwiftUI sets the height from its own line height for the font, whatever
    /// the field says it needs: 28 points for Add a rule, 24 in the body font.
    /// On GitHub that field has come out at 24, in eight pictures of one run
    /// and one of another. Nothing has shown why.
    @MainActor
    static func shortFields(in view: NSView) -> [String] {
        if let field = view as? NSTextField, field.isEditable {
            let needed = field.fittingSize.height
            guard field.frame.height < needed - 1 else { return [] }
            return ["“\(field.placeholderString ?? field.stringValue)” is \(field.frame.height) points tall and its text needs \(needed)"]
        }
        return view.subviews.flatMap { shortFields(in: $0) }
    }

    /// Opens a screen, and opens it again while it has a short field, for up
    /// to `seconds`. The eight short ones came one right after another, and
    /// the next one fit.
    @MainActor
    static func open<Screen>(
        within seconds: TimeInterval = 30, _ open: () -> Screen, view: (Screen) -> NSView, close: (Screen) -> Void
    ) -> Screen {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let screen = open()
            let short = shortFields(in: view(screen))
            if short.isEmpty || Date() >= deadline { return screen }
            print("Opened a screen again: \(short.joined(separator: ", "))")
            close(screen)
        }
    }
}

extension View {
    /// Shows this view at rest: its clocks stopped, its changes made at once
    /// instead of animated, and with motion on whatever this Mac's Reduce
    /// Motion setting, which GitHub's macOS images turn on.
    @ViewBuilder
    func stillPicture(_ isStill: Bool = true) -> some View {
        if isStill {
            environment(\.clockOverride, StillPicture.clock)
                .environment(\.reduceMotionOverride, false)
                .transaction {
                    $0.disablesAnimations = true
                    $0.animation = nil
                }
        } else {
            self
        }
    }
}

@MainActor
final class StillPictureTests: XCTestCase {
    /// AppKit picks the scroll bar style once, when the process first asks.
    /// A legacy scroll bar takes 15 points from the list beside it, so the
    /// style has to be set before any test can ask: the scheme's test action
    /// passes it. A Mac with no pointing device otherwise uses legacy ones.
    func testTestsUseOverlayScrollBars() {
        XCTAssertEqual(NSScroller.preferredScrollerStyle, .overlay)
    }

    /// The arc, the wave and a recording's clock, each drawn twice, a
    /// quarter second apart.
    func testAStillPictureIsTheSameWheneverItIsDrawn() throws {
        let since = StillPicture.clock.addingTimeInterval(-754)
        let moving: [(String, AnyView)] = [
            ("arc", AnyView(RecordButtonFace(phase: .working))),
            ("wave", AnyView(IndicatorProcessingWave(color: .black))),
            ("clock", AnyView(WFTimeline(.periodic(from: since, by: 1)) { Text(WFTime.clock($0.timeIntervalSince(since))) })),
        ]
        for (name, view) in moving {
            func picture() throws -> Data {
                let bitmap = try ShareReadyRenders.render(
                    AnyView(view.stillPicture().background(Color.white)), size: CGSize(width: 60, height: 52), scheme: .light
                )
                return try XCTUnwrap(bitmap.tiffRepresentation)
            }
            let first = try picture()
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            XCTAssertEqual(first, try picture(), "The \(name) holds still")
        }
    }

    func testAStillPictureShowsAChangeAtOnce() throws {
        final class Model: ObservableObject { @Published var isWide = false }
        struct Bar: View {
            @ObservedObject var model: Model
            var body: some View {
                Color.black
                    .frame(width: model.isWide ? 60 : 10, height: 10)
                    .frame(width: 60, height: 10, alignment: .leading)
                    .background(Color.white)
                    .animation(.linear(duration: 30), value: model.isWide)
            }
        }
        let model = Model()
        let host = OffscreenHost(Bar(model: model).stillPicture(), size: CGSize(width: 60, height: 10))
        withAnimation(.linear(duration: 30)) { model.isWide = true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        host.host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.host.bitmapImageRepForCachingDisplay(in: host.host.bounds))
        host.host.cacheDisplay(in: host.host.bounds, to: bitmap)
        let nearTheEnd = try XCTUnwrap(ShareReadyRenders.pixel(in: bitmap, at: CGPoint(x: 55, y: 5), viewSize: 60))
        XCTAssertLessThan(nearTheEnd.brightnessComponent, 0.1, "The bar is already wide, not 30 seconds away from it")
    }

    func testAFieldTooShortForItsTextIsNamed() throws {
        let host = OffscreenHost(
            TextField("Add a rule", text: .constant("")).textFieldStyle(.roundedBorder).font(.title3),
            size: CGSize(width: 200, height: 60)
        )
        func field(in view: NSView) -> NSTextField? { view as? NSTextField ?? view.subviews.lazy.compactMap { field(in: $0) }.first }
        let rule = try XCTUnwrap(field(in: host.host))
        rule.setFrameSize(CGSize(width: 200, height: 24))
        XCTAssertEqual(StillPicture.shortFields(in: host.host).count, 1, "24 points is a field of 13 point text; this one is 15")
        rule.setFrameSize(CGSize(width: 200, height: 28))
        XCTAssertEqual(StillPicture.shortFields(in: host.host), [])
    }

    func testAScreenWithAShortFieldIsOpenedAgain() {
        func open(short: Int, within seconds: TimeInterval) -> (opened: [NSTextField], closed: [NSTextField], kept: NSTextField) {
            var opened: [NSTextField] = []
            var closed: [NSTextField] = []
            let kept = StillPicture.open(within: seconds, { () -> NSTextField in
                let field = NSTextField(string: "Never use em dashes")
                field.setFrameSize(field.fittingSize)
                if opened.count < short { field.frame.size.height -= 4 }
                opened.append(field)
                return field
            }, view: { $0 }, close: { closed.append($0) })
            return (opened, closed, kept)
        }
        let fits = open(short: 2, within: 30)
        XCTAssertEqual(fits.opened.count, 3, "Two short ones, then one that fits")
        XCTAssertEqual(fits.closed, Array(fits.opened.prefix(2)))
        XCTAssertEqual(fits.kept, fits.opened.last)

        let late = open(short: 2, within: 0)
        XCTAssertEqual(late.opened, [late.kept], "No time to open another")
        XCTAssertEqual(late.closed, [])
    }
}
