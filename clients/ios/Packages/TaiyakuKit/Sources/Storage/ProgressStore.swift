import Foundation
import CoreModels
import GRDB

/// Persists and queries reading progress per `(volumeID, editionKey)`.
public struct ProgressStore: Sendable {
    private let database: DatabaseManager

    public init(database: DatabaseManager) {
        self.database = database
    }

    /// Saves or updates reading progress for a volume and edition.
    public func saveProgress(_ progress: ReadingProgress, needsSync: Bool = false) throws {
        let locatorData = try progress.bookLocator.map { try JSONEncoder().encode($0) }
        try database.dbQueue.write { db in
            let volumeID = try db.volumeID(openedAs: progress.volumeID, editionKey: progress.editionKey)
            try db.execute(
                sql: """
                INSERT INTO reading_progress (
                    volumeID, editionKey, pageIndex, totalPages, isCompleted, updatedAt, needsSync, bookLocator
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(volumeID, editionKey) DO UPDATE SET
                    pageIndex = excluded.pageIndex,
                    totalPages = excluded.totalPages,
                    isCompleted = excluded.isCompleted,
                    updatedAt = excluded.updatedAt,
                    needsSync = excluded.needsSync,
                    bookLocator = excluded.bookLocator
                """,
                arguments: [
                    volumeID,
                    progress.editionKey,
                    progress.pageIndex,
                    progress.totalPages,
                    progress.isCompleted,
                    progress.updatedAt.timeIntervalSince1970,
                    needsSync,
                    locatorData,
                ]
            )
        }
    }

    /// Fetches reading progress for a specific volume and edition.
    public func fetchProgress(volumeID: String, editionKey: String) throws -> ReadingProgress? {
        try database.dbQueue.read { db in
            let row = try Row.fetchOne(
                db,
                sql: """
                SELECT volumeID, editionKey, pageIndex, totalPages, isCompleted, updatedAt, bookLocator
                FROM reading_progress
                WHERE volumeID = ? AND editionKey = ?
                """,
                arguments: [volumeID, editionKey]
            )
            return row.map(Self.decodeProgress(from:))
        }
    }

    /// Fetches all recorded progress entries for `volumeID`, newest `updatedAt` first.
    public func fetchProgress(volumeID: String) throws -> [ReadingProgress] {
        try database.dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT volumeID, editionKey, pageIndex, totalPages, isCompleted, updatedAt, bookLocator
                FROM reading_progress
                WHERE volumeID = ?
                ORDER BY updatedAt DESC, editionKey ASC
                """,
                arguments: [volumeID]
            )
            return rows.map(Self.decodeProgress(from:))
        }
    }

    /// Returns all progress entries queued for server sync, oldest first.
    public func fetchUnsyncedProgress() throws -> [ReadingProgress] {
        try database.dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT volumeID, editionKey, pageIndex, totalPages, isCompleted, updatedAt, bookLocator
                FROM reading_progress
                WHERE needsSync = 1
                ORDER BY updatedAt ASC, volumeID ASC, editionKey ASC
                """
            )
            return rows.map(Self.decodeProgress(from:))
        }
    }

    /// Returns the entry for `volumeID` and `editionKey` while it is still queued for server sync.
    public func fetchUnsyncedProgress(volumeID: String, editionKey: String) throws -> ReadingProgress? {
        try database.dbQueue.read { db in
            let row = try Row.fetchOne(
                db,
                sql: """
                SELECT volumeID, editionKey, pageIndex, totalPages, isCompleted, updatedAt, bookLocator
                FROM reading_progress
                WHERE volumeID = ? AND editionKey = ? AND needsSync = 1
                """,
                arguments: [volumeID, editionKey]
            )
            return row.map(Self.decodeProgress(from:))
        }
    }

    /// Clears the `needsSync` flag after a successful server sync.
    ///
    /// When `ifUpdatedAtAtMost` is provided, rows written more recently stay marked `needsSync = 1`.
    ///
    /// A row waiting to be sent can carry a time ahead of this device's clock, to keep it later than the
    /// position it was read on from. A sent row does not need that, and left in place the time would hide
    /// what other devices read until the clock caught up with it.
    public func markSynced(
        volumeID: String,
        editionKey: String,
        ifUpdatedAtAtMost expectedUpdatedAt: Date? = nil
    ) throws {
        try database.dbQueue.write { db in
            if let expectedUpdatedAt {
                // Allow 1 microsecond tolerance for Date <-> timeIntervalSince1970 IEEE-754 round-trip.
                try db.execute(
                    sql: """
                    UPDATE reading_progress
                    SET needsSync = 0, updatedAt = MIN(updatedAt, ?)
                    WHERE volumeID = ? AND editionKey = ? AND updatedAt <= ?
                    """,
                    arguments: [
                        Date().timeIntervalSince1970,
                        volumeID,
                        editionKey,
                        expectedUpdatedAt.timeIntervalSince1970 + 1e-6,
                    ]
                )
            } else {
                try db.execute(
                    sql: """
                    UPDATE reading_progress
                    SET needsSync = 0
                    WHERE volumeID = ? AND editionKey = ?
                    """,
                    arguments: [volumeID, editionKey]
                )
            }
        }
    }

    static func decodeProgress(from row: Row) -> ReadingProgress {
        let locatorData: Data? = row["bookLocator"]
        let locator = locatorData.flatMap { try? JSONDecoder().decode(BookLocator.self, from: $0) }
        return ReadingProgress(
            volumeID: row["volumeID"],
            editionKey: row["editionKey"],
            pageIndex: row["pageIndex"],
            totalPages: row["totalPages"],
            isCompleted: row["isCompleted"],
            updatedAt: Date(timeIntervalSince1970: row["updatedAt"]),
            bookLocator: locator
        )
    }
}
