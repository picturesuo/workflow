import Foundation

// The cleanup sources name these app types. The app's own need GRDB or
// SwiftUI scenes, which only Xcode builds.

/// Called for every reply. The app's writes to a preferences file; the runner
/// prices its own replies.
enum ProviderUsageStore {
    static let cleanupStartKey = "cleanupUsageStart"
    static func record(providerID _: CleanupProviderID, modelID _: String, inputTokens _: Int?, outputTokens _: Int?) {}
}

extension BedrockBudgetStatus {
    static func current() async -> BedrockBudgetStatus? {
        fatalError("The runner reads no monthly usage")
    }
}

enum OpenSuperWhisperApp {
    /// True keeps AppPreferences from migrating an earlier app name's settings.
    static let isRunningTests = true
}
