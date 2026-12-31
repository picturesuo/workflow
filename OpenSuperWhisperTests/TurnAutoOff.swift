import XCTest
@testable import OpenSuperWhisper

extension XCTestCase {
    /// For tests of a filter chosen by hand that lasts. Auto is on by
    /// default and a pick under it lasts one dictation, so these tests turn
    /// Auto off, as a person who wants one filter does, and put both settings
    /// back after.
    func turnAutoOff(in defaults: UserDefaults = .standard) {
        let keys = [FilterAutoSettings.enabledKey, FilterAutoSettings.nextPickKey]
        let earlier = keys.map { defaults.object(forKey: $0) }
        FilterAutoSettings.setEnabled(false, in: defaults)
        addTeardownBlock {
            for (key, value) in zip(keys, earlier) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
    }
}
