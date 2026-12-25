import Foundation

// The cleanup sources name these app types in code the runner never
// calls. The app's own need GRDB or SwiftUI scenes, which only Xcode builds.

/// The app's writes to a preferences file; the runner prices its own replies.
enum ProviderUsageStore {
    enum Use { case cleanup }
    static let cleanupStartKey = "cleanupUsageStart"
    static func record(_: Use, providerID _: CleanupProviderID, modelID _: String, inputTokens _: Int?, outputTokens _: Int?) {}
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
