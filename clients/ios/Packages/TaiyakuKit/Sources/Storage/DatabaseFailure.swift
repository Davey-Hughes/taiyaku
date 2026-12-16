import Foundation
import GRDB

/// Why the database refused a change, for modules that do not link its library.
public enum DatabaseFailure: Sendable {
    case diskFull
    case other

    /// `nil` when the error did not come from the database.
    public init?(_ error: any Error) {
        guard let error = error as? DatabaseError else { return nil }
        self = error.resultCode == .SQLITE_FULL ? .diskFull : .other
    }
}
