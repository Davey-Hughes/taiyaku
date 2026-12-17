import Foundation
import GRDB

/// Persists per-`(volumeID, editionKey)` double-spread regroup breakpoints in SQLite.
public struct ReaderLayoutStore: Sendable {
    private let database: DatabaseManager

    public init(database: DatabaseManager) {
        self.database = database
    }

    /// Fetches saved regroup breakpoints for a specific volume and edition.
    ///
    /// Returns `nil` when no custom breakpoint record has been saved for `(volumeID, editionKey)`,
    /// allowing callers to distinguish "never customized" from an explicit empty override `[]`.
    public func fetchBreakpoints(volumeID: String, editionKey: String) throws -> Set<Int>? {
        try database.dbQueue.read { db in
            let json: String? = try String.fetchOne(
                db,
                sql: """
                SELECT breakpointsJSON
                FROM regroup_breakpoints
                WHERE volumeID = ? AND editionKey = ?
                """,
                arguments: [volumeID, editionKey]
            )
            guard let json else { return nil }
            return try Self.decodeBreakpoints(from: json)
        }
    }

    /// Fetches all saved regroup breakpoints for `volumeID`, keyed by `editionKey`.
    public func fetchAllBreakpoints(volumeID: String) throws -> [String: Set<Int>] {
        try database.dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT editionKey, breakpointsJSON
                FROM regroup_breakpoints
                WHERE volumeID = ?
                """,
                arguments: [volumeID]
            )
            var result: [String: Set<Int>] = [:]
            result.reserveCapacity(rows.count)
            for row in rows {
                let editionKey: String = row["editionKey"]
                let json: String = row["breakpointsJSON"]
                result[editionKey] = try Self.decodeBreakpoints(from: json)
            }
            return result
        }
    }

    /// Saves or updates regroup breakpoints for `(volumeID, editionKey)`.
    public func saveBreakpoints(
        _ breakpoints: Set<Int>,
        volumeID: String,
        editionKey: String,
        updatedAt: Date = Date()
    ) throws {
        let json = try Self.encodeBreakpoints(breakpoints)
        try database.dbQueue.write { db in
            let volumeID = try db.volumeID(openedAs: volumeID, editionKey: editionKey)
            try db.execute(
                sql: """
                INSERT INTO regroup_breakpoints (
                    volumeID, editionKey, breakpointsJSON, updatedAt
                ) VALUES (?, ?, ?, ?)
                ON CONFLICT(volumeID, editionKey) DO UPDATE SET
                    breakpointsJSON = excluded.breakpointsJSON,
                    updatedAt = excluded.updatedAt
                """,
                arguments: [
                    volumeID,
                    editionKey,
                    json,
                    updatedAt.timeIntervalSince1970,
                ]
            )
        }
    }

    /// Deletes the saved regroup breakpoint record for `(volumeID, editionKey)`.
    public func clearBreakpoints(volumeID: String, editionKey: String) throws {
        try database.dbQueue.write { db in
            let volumeID = try db.volumeID(openedAs: volumeID, editionKey: editionKey)
            try db.execute(
                sql: """
                DELETE FROM regroup_breakpoints
                WHERE volumeID = ? AND editionKey = ?
                """,
                arguments: [volumeID, editionKey]
            )
        }
    }

    /// Deletes all saved regroup breakpoint records for `volumeID`.
    public func clearBreakpoints(volumeID: String) throws {
        try database.dbQueue.write { db in
            try db.execute(
                sql: """
                DELETE FROM regroup_breakpoints
                WHERE volumeID = ?
                """,
                arguments: [volumeID]
            )
        }
    }

    private static func encodeBreakpoints(_ breakpoints: Set<Int>) throws -> String {
        let sorted = breakpoints.filter { $0 >= 0 }.sorted()
        let data = try JSONEncoder().encode(sorted)
        return String(decoding: data, as: UTF8.self)
    }

    private static func decodeBreakpoints(from json: String) throws -> Set<Int> {
        let data = Data(json.utf8)
        let decoded = try JSONDecoder().decode([Int].self, from: data)
        return Set(decoded.filter { $0 >= 0 })
    }
}
