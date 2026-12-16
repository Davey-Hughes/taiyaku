import Foundation
import GRDB

extension DatabaseManager {
    /// Replaces the values of `column` that start with `prefix` by what `replacement` makes of them.
    ///
    /// The database serves one caller at a time. Each transaction takes a few hundred rows, so that a screen
    /// that needs the database waits for one of them and not for the whole library.
    func rewrite(
        _ column: String,
        of table: String,
        startingWith prefix: String,
        batchSize: Int = 250,
        with replacement: (String, Row) -> String
    ) throws {
        var lastRowID: Int64 = 0
        var rowCount = batchSize
        while rowCount == batchSize {
            try dbQueue.write { db in
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT rowid AS position, * FROM \(table)
                    WHERE rowid > ? AND \(column) LIKE '\(prefix)%'
                    ORDER BY rowid LIMIT ?
                    """,
                    arguments: [lastRowID, batchSize]
                )
                let update = try db.makeStatement(sql: "UPDATE \(table) SET \(column) = ? WHERE rowid = ?")
                for row in rows {
                    lastRowID = row["position"]
                    let value: String = row[column]
                    let replaced = replacement(value, row)
                    if replaced != value {
                        try update.execute(arguments: [replaced, lastRowID])
                    }
                }
                rowCount = rows.count
            }
        }
    }
}
