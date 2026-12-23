import CoreModels
import Foundation
import GRDB

/// Keeps page measurements in SQLite, one row for both directions. Losing any of them only costs measuring again.
public struct PageMatchStore: PageMatchStoring {
    private enum Kind: String {
        case matched, weak, blank, landscape
    }

    private let database: DatabaseManager

    public init(database: DatabaseManager) {
        self.database = database
    }

    public func filePairs(among files: Set<String>) throws -> [PageMatchFiles] {
        let rows = try database.dbQueue.read { db in
            try Row.fetchAll(
                db,
                sql: """
                SELECT lowSHA256, highSHA256 FROM page_match_files
                WHERE matcherVersion = ?
                ORDER BY usedAt DESC
                """,
                arguments: [PageMatch.matcherVersion]
            )
        }
        // Not in the query, which can name only so many files. The table holds few rows.
        return rows
            .map { PageMatchFiles($0["lowSHA256"], $0["highSHA256"]) }
            .filter { files.contains($0.low) && files.contains($0.high) }
    }

    public func measurements(for files: PageMatchFiles) throws -> [PageMatchPair: PageMeasurement] {
        let rows = try database.dbQueue.read { db in
            try Row.fetchAll(
                db,
                sql: """
                SELECT lowPage, highPage, kind, score, s, dx, dy, aspectLow, aspectHigh
                FROM page_matches JOIN page_match_files USING (lowSHA256, highSHA256)
                WHERE lowSHA256 = ? AND highSHA256 = ? AND matcherVersion = ?
                """,
                arguments: [files.low, files.high, PageMatch.matcherVersion]
            )
        }
        var result: [PageMatchPair: PageMeasurement] = [:]
        result.reserveCapacity(rows.count)
        for row in rows {
            let pair = PageMatchPair(
                a: PageRef(sha256: files.low, page: row["lowPage"]),
                b: PageRef(sha256: files.high, page: row["highPage"])
            )
            result[pair] = Self.measurement(from: row)
        }
        return result
    }

    public func markUsed(_ files: [PageMatchFiles]) throws {
        try database.dbQueue.write { db in
            for pair in files {
                try db.execute(
                    sql: "UPDATE page_match_files SET usedAt = ? WHERE lowSHA256 = ? AND highSHA256 = ?",
                    arguments: [try Self.nextUse(db), pair.low, pair.high]
                )
            }
        }
    }

    public func save(_ measurement: PageMeasurement, for pair: PageMatchPair) throws {
        let kept = pair.aIsLow ? pair : pair.inverted
        let columns = Self.columns(of: pair.aIsLow ? measurement : measurement.inverted)
        let low = kept.a.sha256
        let high = kept.b.sha256
        try database.dbQueue.write { db in
            // The pages go with their files' row, so none measured by another matcher is read as this one's.
            try db.execute(
                sql: """
                DELETE FROM page_match_files
                WHERE lowSHA256 = ? AND highSHA256 = ? AND matcherVersion <> ?
                """,
                arguments: [low, high, PageMatch.matcherVersion]
            )
            try db.execute(
                sql: """
                INSERT INTO page_match_files (
                    lowSHA256, highSHA256, matcherVersion, usedAt
                ) VALUES (?, ?, ?, ?)
                ON CONFLICT(lowSHA256, highSHA256) DO UPDATE SET
                    usedAt = excluded.usedAt
                """,
                arguments: [low, high, PageMatch.matcherVersion, try Self.nextUse(db)]
            )
            let newestPage = try Double.fetchOne(
                db,
                sql: "SELECT max(measuredAt) FROM page_matches WHERE lowSHA256 = ? AND highSHA256 = ?",
                arguments: [low, high]
            )
            try db.execute(
                sql: """
                INSERT OR REPLACE INTO page_matches (
                    lowSHA256, highSHA256, lowPage, highPage,
                    kind, score, s, dx, dy, aspectLow, aspectHigh, measuredAt
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [
                    low,
                    high,
                    kept.a.page,
                    kept.b.page,
                    columns.kind.rawValue,
                    columns.score,
                    columns.s,
                    columns.dx,
                    columns.dy,
                    columns.aspectLow,
                    columns.aspectHigh,
                    Self.now(after: newestPage),
                ]
            )
            try db.execute(
                sql: """
                DELETE FROM page_matches WHERE rowid IN (
                    SELECT rowid FROM page_matches
                    WHERE lowSHA256 = ? AND highSHA256 = ?
                    ORDER BY measuredAt DESC
                    LIMIT -1 OFFSET ?
                )
                """,
                arguments: [low, high, PageMatch.pagesPerFilePair]
            )
            try db.execute(
                sql: """
                DELETE FROM page_match_files WHERE rowid IN (
                    SELECT rowid FROM page_match_files
                    ORDER BY usedAt DESC
                    LIMIT -1 OFFSET ?
                )
                """,
                arguments: [PageMatch.filePairLimit]
            )
        }
    }

    private static func nextUse(_ db: Database) throws -> Double {
        now(after: try Double.fetchOne(db, sql: "SELECT max(usedAt) FROM page_match_files"))
    }

    /// The time, or just past the newest one stored: eviction drops the oldest, which after the clock is set back
    /// would be what was just written.
    private static func now(after newest: Double?) -> Double {
        max(Date().timeIntervalSince1970, (newest ?? 0) + 0.001)
    }

    private struct Columns {
        let kind: Kind
        var score: Double?
        var s: Double?
        var dx: Double?
        var dy: Double?
        let aspectLow: Double
        let aspectHigh: Double
    }

    private static func columns(of measurement: PageMeasurement) -> Columns {
        switch measurement {
        case let .matched(score, s, dx, dy, low, high):
            Columns(kind: .matched, score: score, s: s, dx: dx, dy: dy, aspectLow: low, aspectHigh: high)
        case let .weak(score, low, high):
            Columns(kind: .weak, score: score, aspectLow: low, aspectHigh: high)
        case let .blank(low, high):
            Columns(kind: .blank, aspectLow: low, aspectHigh: high)
        case let .landscape(low, high):
            Columns(kind: .landscape, aspectLow: low, aspectHigh: high)
        }
    }

    /// Nothing for a row that does not hold what its kind needs: that page is measured again.
    private static func measurement(from row: Row) -> PageMeasurement? {
        let score: Double? = row["score"]
        let low: Double = row["aspectLow"]
        let high: Double = row["aspectHigh"]
        switch Kind(rawValue: row["kind"]) {
        case .matched:
            guard let score, let s: Double = row["s"], let dx: Double = row["dx"], let dy: Double = row["dy"] else {
                return nil
            }
            return .matched(score: score, s: s, dx: dx, dy: dy, aspectA: low, aspectB: high)
        case .weak:
            return score.map { .weak(score: $0, aspectA: low, aspectB: high) }
        case .blank:
            return .blank(aspectA: low, aspectB: high)
        case .landscape:
            return .landscape(aspectA: low, aspectB: high)
        case nil:
            return nil
        }
    }
}
