//
//  FocusUtils.swift
//  OpenSuperWhisper
//
//  Created by user on 07.02.2025.
//

import AppKit
import ApplicationServices

class FocusUtils {

    /// Every AX call is a synchronous round trip to the focused app with a
    /// 6-second default timeout, and this one runs on the main thread right
    /// before the capsule appears.
    private static let axCallTimeoutSeconds: Float = 0.25

    /// The screen that holds the window taking the keyboard, or macOS's own
    /// guess (NSScreen.main) when WorkFlow is in front or cannot read the
    /// window.
    static func getFocusedWindowScreen() -> NSScreen? {
        let screens = NSScreen.screens
        guard screens.count > 1,
              PrivacyAccess.allowsReadingOtherApps(),
              let app = NSWorkspace.shared.frontmostApplication,
              app != .current,
              let frame = focusedWindowFrame(pid: app.processIdentifier),
              let index = screenIndex(forAXFrame: frame, screenFrames: screens.map(\.frame))
        else { return NSScreen.main }
        return screens[index]
    }

    /// Asked of the app itself: the system-wide element has no focused window
    /// and answers kAXErrorAttributeUnsupported.
    private static func focusedWindowFrame(pid: pid_t) -> CGRect? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axCallTimeoutSeconds)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        let element = window as! AXUIElement
        AXUIElementSetMessagingTimeout(element, axCallTimeoutSeconds)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXFrame" as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var frame = CGRect.zero
        return AXValueGetValue(value as! AXValue, .cgRect, &frame) ? frame : nil
    }

    /// The screen under the window's center, or any screen the window touches
    /// when its center is off every screen.
    /// - Parameter screenFrames: Cocoa frames, the primary screen first.
    static func screenIndex(forAXFrame frame: CGRect, screenFrames: [CGRect]) -> Int? {
        guard let primary = screenFrames.first else { return nil }
        let origin = convertAXPointToCocoa(CGPoint(x: frame.minX, y: frame.maxY), primaryScreenMaxY: primary.maxY)
        let window = CGRect(origin: origin, size: frame.size)
        return frameIndex(containing: NSPoint(x: window.midX, y: window.midY), frames: screenFrames)
            ?? screenFrames.firstIndex { $0.intersects(window) }
    }

    /// AX coordinates start at the primary screen's top left with y pointing
    /// down; Cocoa's start at its bottom left with y pointing up.
    static func convertAXPointToCocoa(_ axPoint: CGPoint, primaryScreenMaxY: CGFloat) -> NSPoint {
        NSPoint(x: axPoint.x, y: primaryScreenMaxY - axPoint.y)
    }

    /// Index of the first frame containing the point, edges included
    /// (NSRect.contains excludes the top and right edges, which loses points
    /// sitting exactly on a screen border).
    static func frameIndex(containing point: NSPoint, frames: [CGRect]) -> Int? {
        frames.firstIndex { frame in
            point.x >= frame.minX && point.x <= frame.maxX &&
            point.y >= frame.minY && point.y <= frame.maxY
        }
    }
}
