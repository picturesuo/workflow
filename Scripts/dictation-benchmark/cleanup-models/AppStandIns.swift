import Foundation

// The cleanup sources name these app types in code the runner never
// calls. The app's own need GRDB or SwiftUI scenes, which only Xcode builds.

struct RecordingStore {
    struct Usage { let estimatedCostUSD: Double }
    static let shared = RecordingStore()

    func bedrockUsage(since _: Date) async throws -> Usage {
        fatalError("The runner reads no monthly usage")
    }
}

enum OpenSuperWhisperApp {
    /// True keeps AppPreferences from migrating an earlier app name's settings.
    static let isRunningTests = true
}

enum SpeakingEfficiency {
    static let typingWPMKey = "typingBaselineWPM"
    static let defaultTypingWPM = 40.0
}
