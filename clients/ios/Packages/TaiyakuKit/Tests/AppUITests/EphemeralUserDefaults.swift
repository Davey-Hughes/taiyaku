import Foundation
import os

/// Owns a unique in-memory `UserDefaults` suite for a test and empties it on
/// `cleanup()` or when the last reference is released.
///
/// Using an ARC box lets relaunch fixtures share one suite across instances
/// and empty it once every instance finishes, including on thrown errors.
final class EphemeralUserDefaults: @unchecked Sendable {
    let suiteName: String
    let defaults: UserDefaults
    private let cleanedUp = OSAllocatedUnfairLock(initialState: false)

    init(prefix: String = "taiyaku.test") {
        let suiteName = "\(prefix).\(UUID().uuidString)"
        self.suiteName = suiteName
        self.defaults = InMemoryUserDefaults(suiteName: suiteName)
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
