import Foundation
import os

/// Owns a unique `UserDefaults` suite for a test and deletes its persistent
/// domain on `cleanup()` or when the last reference is released.
///
/// Using an ARC box lets relaunch fixtures share one suite across instances
/// and remove it once every instance finishes, including on thrown errors.
final class EphemeralUserDefaults: @unchecked Sendable {
    let suiteName: String
    let defaults: UserDefaults
    private let cleanedUp = OSAllocatedUnfairLock(initialState: false)

    init(prefix: String = "taiyaku.test") {
        let suiteName = "\(prefix).\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            preconditionFailure("Could not create UserDefaults suite \(suiteName)")
        }
        self.suiteName = suiteName
        self.defaults = defaults
    }

    func cleanup() {
        let shouldClean = cleanedUp.withLock { done in
            if done { return false }
            done = true
            return true
        }
        if shouldClean {
            defaults.removePersistentDomain(forName: suiteName)
        }
    }

    deinit {
        cleanup()
    }
}
