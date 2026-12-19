import Foundation
import GRDB

/// Persists per-`(volumeID, editionKey)` double-spread layout state (regroup breakpoints
/// and discovered landscape page indices) in SQLite.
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
            return try Self.decodePageIndices(from: json)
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
                result[editionKey] = try Self.decodePageIndices(from: json)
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
        let json = try Self.encodePageIndices(breakpoints)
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

    // MARK: - Landscape Pages

    /// Fetches saved landscape page indices for a specific volume and edition.
    ///
    /// Returns `nil` when no landscape page record has been saved for `(volumeID, editionKey)`.
    public func fetchLandscapePages(volumeID: String, editionKey: String) throws -> Set<Int>? {
        try database.dbQueue.read { db in
            let json: String? = try String.fetchOne(
                db,
                sql: """
                SELECT pagesJSON
                FROM landscape_pages
                WHERE volumeID = ? AND editionKey = ?
                """,
                arguments: [volumeID, editionKey]
            )
            guard let json else { return nil }
            return try Self.decodePageIndices(from: json)
        }
    }

    /// Fetches all saved landscape page indices for `volumeID`, keyed by `editionKey`.
    public func fetchAllLandscapePages(volumeID: String) throws -> [String: Set<Int>] {
        try database.dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT editionKey, pagesJSON
                FROM landscape_pages
                WHERE volumeID = ?
                """,
                arguments: [volumeID]
            )
            var result: [String: Set<Int>] = [:]
            result.reserveCapacity(rows.count)
            for row in rows {
                let editionKey: String = row["editionKey"]
                let json: String = row["pagesJSON"]
                result[editionKey] = try Self.decodePageIndices(from: json)
            }
            return result
        }
    }

    /// Saves or updates discovered landscape page indices for `(volumeID, editionKey)`.
    public func saveLandscapePages(
        _ pages: Set<Int>,
        volumeID: String,
        editionKey: String,
        updatedAt: Date = Date()
    ) throws {
        let json = try Self.encodePageIndices(pages)
        try database.dbQueue.write { db in
            let volumeID = try db.volumeID(openedAs: volumeID, editionKey: editionKey)
            try db.execute(
                sql: """
                INSERT INTO landscape_pages (
                    volumeID, editionKey, pagesJSON, updatedAt
                ) VALUES (?, ?, ?, ?)
                ON CONFLICT(volumeID, editionKey) DO UPDATE SET
                    pagesJSON = excluded.pagesJSON,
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

    /// Deletes the saved landscape page record for `(volumeID, editionKey)`.
    public func clearLandscapePages(volumeID: String, editionKey: String) throws {
        try database.dbQueue.write { db in
            let volumeID = try db.volumeID(openedAs: volumeID, editionKey: editionKey)
            try db.execute(
                sql: """
                DELETE FROM landscape_pages
                WHERE volumeID = ? AND editionKey = ?
                """,
                arguments: [volumeID, editionKey]
            )
        }
    }

    /// Deletes all saved landscape page records for `volumeID`.
    public func clearLandscapePages(volumeID: String) throws {
        try database.dbQueue.write { db in
            try db.execute(
                sql: """
                DELETE FROM landscape_pages
                WHERE volumeID = ?
                """,
                arguments: [volumeID]
            )
        }
    }

    // MARK: - Companion Editions

    /// Saves or updates the selected companion edition key for `volumeID`.
    public func saveCompanionEditionKey(_ editionKey: String, volumeID: String, sourceID: String) throws {
        let updatedAt = Date().timeIntervalSince1970
        try database.dbQueue.write { db in
            try db.execute(
                sql: """
                INSERT INTO companion_editions (
                    volumeID, sourceID, companionEditionKey, updatedAt
                ) VALUES (?, ?, ?, ?)
                ON CONFLICT(volumeID) DO UPDATE SET
                    sourceID = excluded.sourceID,
                    companionEditionKey = excluded.companionEditionKey,
                    updatedAt = excluded.updatedAt
                """,
                arguments: [volumeID, sourceID, editionKey, updatedAt]
            )
        }
    }

    /// Fetches the saved companion edition key for `volumeID`, if any.
    public func fetchCompanionEditionKey(volumeID: String) throws -> String? {
        try database.dbQueue.read { db in
            try String.fetchOne(
                db,
                sql: """
                SELECT companionEditionKey
                FROM companion_editions
                WHERE volumeID = ?
                """,
                arguments: [volumeID]
            )
        }
    }

    /// Deletes the saved companion edition key for `volumeID`.
    public func clearCompanionEditionKey(volumeID: String) throws {
        try database.dbQueue.write { db in
            try db.execute(
                sql: """
                DELETE FROM companion_editions
                WHERE volumeID = ?
                """,
                arguments: [volumeID]
            )
        }
    }

    /// Deletes all saved reader layout records (regroup breakpoints, landscape pages, and
    /// companion edition choice) for `volumeID`.
    public func clearAllLayoutState(volumeID: String) throws {
        try database.dbQueue.write { db in
            try db.execute(
                sql: "DELETE FROM regroup_breakpoints WHERE volumeID = ?",
                arguments: [volumeID]
            )
            try db.execute(
                sql: "DELETE FROM landscape_pages WHERE volumeID = ?",
                arguments: [volumeID]
            )
            try db.execute(
                sql: "DELETE FROM companion_editions WHERE volumeID = ?",
                arguments: [volumeID]
            )
        }
    }

    private static func encodePageIndices(_ indices: Set<Int>) throws -> String {
        let sorted = indices.filter { $0 >= 0 }.sorted()
        let data = try JSONEncoder().encode(sorted)
        return String(decoding: data, as: UTF8.self)
    }

    private static func decodePageIndices(from json: String) throws -> Set<Int> {
        let data = Data(json.utf8)
        let decoded = try JSONDecoder().decode([Int].self, from: data)
        return Set(decoded.filter { $0 >= 0 })
    }
}
