import AppKit

struct PasteTarget: Equatable, Sendable {
    let pid: pid_t?
    let bundleID: String?
    let appName: String?

    static func captureFrontmost() -> PasteTarget {
        let app = NSWorkspace.shared.frontmostApplication
        return PasteTarget(
            pid: app?.processIdentifier,
            bundleID: app?.bundleIdentifier,
            appName: app?.localizedName
        )
    }
}
