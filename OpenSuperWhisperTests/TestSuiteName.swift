import Foundation

/// A name for a test's own `UserDefaults` suite that starts with this run's
/// identifier, which is how Scripts/remove-test-copy.sh finds its settings file.
/// `removePersistentDomain(forName:)` only empties that file, so a suite named
/// any other way leaves one on the Mac after every run.
func testSuiteName(_ test: String) -> String {
    "\(Bundle.main.bundleIdentifier!).\(test)-\(UUID().uuidString)"
}
