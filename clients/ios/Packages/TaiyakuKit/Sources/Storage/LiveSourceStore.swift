import CoreModels
import GRDB

/// What an OPDS source that is browsed live keeps in the library: the series with a volume in use or open in the
/// reader. What is in use is read inside each write, because a download or a read can begin after a caller looked.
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
    /// A series that stays gets its direction from `directions`, by series ID, unless it has one of its own.
    public func storeAsLive(
        _ source: Source, openVolumeIDs: Set<String>, directions: [String: ReadingDirection]
    ) throws {
        var source = source
        source.browsesLive = true
        let open = try Self.encodeJSONIDList(Array(openVolumeIDs))
        try database.dbQueue.write { db in
            try db.upsertSource(source)
            try Self.removeUnusedSeries(sourceID: source.id, openVolumeIDs: open, db: db)

            let protectedTargets = try db.directionTargetsOfDownloadsWithoutVolume(sourceID: source.id)
            try db.deleteAllOPDSLibraryDirections(sourceID: source.id, protectedTargets: protectedTargets)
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

extension Database {
    /// Inserts or updates a source. `INSERT OR REPLACE` would delete its catalog through the foreign keys.
    func upsertSource(_ source: Source) throws {
        try execute(
            sql: """
            INSERT INTO sources (id, kind, name, baseURL, authRef, browsesLive)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                kind = excluded.kind,
                name = excluded.name,
                baseURL = excluded.baseURL,
                authRef = excluded.authRef,
                browsesLive = excluded.browsesLive
            """,
            arguments: [
                source.id,
                source.kind.rawValue,
                source.name,
                source.baseURL?.absoluteString,
                source.authRef,
                source.browsesLive,
            ]
        )
    }
}
