import Foundation
import os

/// A `UserDefaults` suite that lives in memory and goes with its last reference.
///
/// A real suite costs a file in `~/Library/Preferences` once a test writes to
/// it, because `removePersistentDomain` empties the file and leaves it there
/// (docs/ci.md, "Test settings stay in memory").
///
/// Reads and writes of every type go through `object(forKey:)`,
/// `set(_:forKey:)` and `removeObject(forKey:)`.
/// `InMemoryUserDefaultsTests` holds that for each type.
/// `dictionaryRepresentation()` goes through none of them, so it has an
/// override of its own.
final class InMemoryUserDefaults: UserDefaults {
    private let suiteName: String
    private let values = OSAllocatedUnfairLock<[String: Any]>(uncheckedState: [:])

    init(suiteName: String) {
        self.suiteName = suiteName
        super.init(suiteName: nil)!
    }

    override func object(forKey defaultName: String) -> Any? {
        values.withLockUnchecked { $0[defaultName] }
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        if let value {
            // The app would crash on such a value, so a test must not pass on it.
            precondition(
                PropertyListSerialization.propertyList(value, isValidFor: .binary),
                "\(defaultName) is not a property list value"
            )
        }
        values.withLockUnchecked { $0[defaultName] = value }
    }

    override func removeObject(forKey defaultName: String) {
        values.withLockUnchecked { $0[defaultName] = nil }
    }

    override func dictionaryRepresentation() -> [String: Any] {
        values.withLockUnchecked { $0 }
    }

    override func removePersistentDomain(forName domainName: String) {
        guard domainName == suiteName else { return }
        values.withLockUnchecked { $0.removeAll() }
    }

    override func setPersistentDomain(_ domain: [String: Any], forName domainName: String) {
        preconditionFailure("setPersistentDomain would write a real settings file")
    }
}
