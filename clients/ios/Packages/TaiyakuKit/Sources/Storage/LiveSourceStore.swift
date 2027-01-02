import CoreModels
import GRDB

/// What an OPDS source that is browsed live keeps in the library: the series with a volume in use or open in the
/// reader.
///
/// Downloads and places are read inside each write, because one can begin after a caller looked. Only the app knows what
/// is open, so that comes in as `openVolumeIDs`: call the two that write on the main actor, where nothing can open a
/// volume between reading the set and the call. With an `await` between them, a series that was just opened could go.
extension CatalogStore {
    /// How many series of the source have no volume in use.
    public func unusedSeriesCount(sourceID: String, openVolumeIDs: Set<String>) throws -> Int {
        let open = try Self.encodeJSONIDList(Array(openVolumeIDs))
        return try database.dbQueue.read { db in
            try Self.unusedSeriesIDs(sourceID: sourceID, openVolumeIDs: open, db: db).count
        }
    }

    /// Removes those series, and returns how many.
    @discardableResult
    public func removeUnusedSeries(sourceID: String, openVolumeIDs: Set<String>) throws -> Int {
        let open = try Self.encodeJSONIDList(Array(openVolumeIDs))
        return try database.dbQueue.write { db in
            try Self.removeUnusedSeries(sourceID: sourceID, openVolumeIDs: open, db: db)
        }
    }

    /// Stores a source as live and removes, in the same write, its unused series, its libraries and its entries.
    /// A series that stays gets its direction from `directions`, by series ID, unless it has one of its own. Look them up
    /// before the call, because afterwards no series is in a library.
    ///
    /// The directions of the libraries stay stored, for the day when the source is a copy again. The libraries get the same
    /// keys then. Until a complete crawl has ended, nothing tells which of them the server still has.
    public func storeAsLive(
        _ source: Source, openVolumeIDs: Set<String>, directions: [String: ReadingDirection]
    ) throws {
        var source = source
        source.browsesLive = true
        let open = try Self.encodeJSONIDList(Array(openVolumeIDs))
        try database.dbQueue.write { db in
            try Self.upsertSource(source, db: db)
            try Self.removeUnusedSeries(sourceID: source.id, openVolumeIDs: open, db: db)

            // Takes the places of the series in them along.
            try db.execute(sql: "DELETE FROM opds_libraries WHERE sourceID = ?", arguments: [source.id])
            try db.deleteOPDSEntries(sourceID: source.id)

            let keptSeriesIDs = try String.fetchAll(
                db, sql: "SELECT id FROM series WHERE sourceID = ?", arguments: [source.id]
            )
            for id in keptSeriesIDs {
                if let direction = directions[id] {
                    try db.addDirection(direction, ofSeries: id, sourceID: source.id)
                }
            }
        }
    }

    /// `openVolumeIDs` is a JSON list.
    private static func unusedSeriesIDs(sourceID: String, openVolumeIDs: String, db: Database) throws -> [String] {
        try String.fetchAll(
            db,
            sql: """
            SELECT id FROM series
            WHERE sourceID = :source AND NOT EXISTS (
                SELECT 1 FROM volumes
                WHERE volumes.seriesID = series.id
                    AND (volumes.id IN (SELECT value FROM json_each(:open)) OR NOT (\(isNotInUse)))
            )
            """,
            arguments: ["source": sourceID, "open": openVolumeIDs]
        )
    }

    @discardableResult
    private static func removeUnusedSeries(sourceID: String, openVolumeIDs: String, db: Database) throws -> Int {
        let seriesIDs = try unusedSeriesIDs(sourceID: sourceID, openVolumeIDs: openVolumeIDs, db: db)
        let encodedSeriesIDs = try encodeJSONIDList(seriesIDs)
        let volumeIDs = try String.fetchAll(
            db,
            sql: "SELECT id FROM volumes WHERE seriesID IN (SELECT value FROM json_each(?))",
            arguments: [encodedSeriesIDs]
        )
        try db.deleteOPDSVolumes(encodeJSONIDList(volumeIDs), sourceID: sourceID)
        try db.execute(
            sql: "DELETE FROM series WHERE id IN (SELECT value FROM json_each(?))", arguments: [encodedSeriesIDs]
        )
        try db.deleteDirections(ofRemovedSeries: seriesIDs, sourceID: sourceID)
        return seriesIDs.count
    }
}
