import CoreModels
import Foundation
import GRDB

// What the lists of an OPDS source said of each series, to compare the next crawl with.
//
// An entry with `booksReadAt` promises that the library has every book its lists had at that time, so that a
// refresh may leave the series out while the entry stays the same. That is why the volumes are stored before it, why it
// goes into the database together with the sightings of its books, and why a series gets none when it was not read to the
// end or when the library lacks a book of it. A book that goes later has to go through `deleteOPDSVolumes`, or the promise
// is broken.

/// An entry of a series as it was stored last.
public struct StoredOPDSEntry: Sendable {
    public let entry: OPDSSeriesEntry
    /// When all books of the series were read and stored last, or `nil` while they are still to be read.
    public let booksReadAt: Date?
    /// The IDs in the library of the volumes that were found in the series' own lists.
    public let volumeIDs: Set<String>

    public init(entry: OPDSSeriesEntry, booksReadAt: Date?, volumeIDs: Set<String>) {
        self.entry = entry
        self.booksReadAt = booksReadAt
        self.volumeIDs = volumeIDs
    }
}

/// Where a refresh last saw a volume.
public struct OPDSSighting: Sendable {
    public let volumeID: String
    /// The address of the series whose list had it, as the entry of the series has it, or `nil` if it was in none.
    public let seriesAddress: String?
    /// Whether its server has said that it is gone, and no refresh has found it since.
    public let isNotedAsGone: Bool
}

extension CatalogStore {
    static let leastTimeBetweenAnswers: TimeInterval = 60 * 60
    /// Two weekly full reads. An entry that goes too early costs one more read of its series.
    static let longestTimeUnlisted: TimeInterval = 14 * 24 * 60 * 60

    /// The stored entries of a source. A series in two libraries has one in each, both with all of its volumes.
    public func opdsEntries(sourceID: String) async throws -> [StoredOPDSEntry] {
        try await database.dbQueue.read { db in
            var volumeIDs: [String: Set<String>] = [:]
            let sightings = try Row.fetchCursor(
                db,
                sql: "SELECT volumeID, address FROM opds_volume_sightings WHERE sourceID = ? AND address IS NOT NULL",
                arguments: [sourceID]
            )
            while let row = try sightings.next() {
                volumeIDs[row["address"], default: []].insert(row["volumeID"])
            }
            return try Row.fetchAll(
                db,
                sql: """
                SELECT libraryID, address, title, updated, count, booksReadAt FROM opds_series_entries
                WHERE sourceID = ?
                ORDER BY libraryID, address
                """,
                arguments: [sourceID]
            ).map { row in
                let entry = OPDSSeriesEntry(
                    libraryID: row["libraryID"], address: row["address"], title: row["title"],
                    updated: row["updated"], count: row["count"]
                )
                let booksReadAt: Double? = row["booksReadAt"]
                return StoredOPDSEntry(
                    entry: entry,
                    booksReadAt: booksReadAt.map(Date.init(timeIntervalSince1970:)),
                    volumeIDs: volumeIDs[entry.address] ?? []
                )
            }
        }
    }

    /// When a refresh first found each volume of a source, by its ID in the library. One that no refresh has found yet,
    /// such as a book opened from a search, is not among them.
    public func opdsVolumesFirstSeen(sourceID: String) async throws -> [String: Date] {
        try await database.dbQueue.read { db in
            var dates: [String: Date] = [:]
            let rows = try Row.fetchCursor(
                db, sql: "SELECT volumeID, foundAt FROM opds_volume_sightings WHERE sourceID = ?", arguments: [sourceID]
            )
            while let row = try rows.next() {
                dates[row["volumeID"]] = Date(timeIntervalSince1970: row["foundAt"])
            }
            return dates
        }
    }

    /// The IDs in the library of the volumes that a crawl gave these IDs, before the crawl is stored. A volume that the
    /// library does not have at that address is left out, though it can turn out to have moved there.
    ///
    /// Runs in steps like `addCrawled`, because a read on the main actor waits for each access to end.
    public func opdsVolumeIDs(listedAs listings: [String]) async throws -> [String: String] {
        var ids: [String: String] = [:]
        var remaining = listings[...]
        while !remaining.isEmpty {
            let step = remaining.prefix(200)
            remaining = remaining.dropFirst(200)
            let found = try await database.dbQueue.read { db in
                try step.reduce(into: [:]) { $0[$1] = try db.listedVolumeID($1) }
            }
            ids.merge(found) { $1 }
        }
        return ids
    }

    /// The IDs that a crawl gives the volumes that a refresh has found. A book that moved has its former address for its ID
    /// in the library, and is listed under its present one.
    public func opdsListingsOfFoundVolumes(sourceID: String) async throws -> Set<String> {
        try await database.dbQueue.read { db in
            var listings: Set<String> = []
            let rows = try Row.fetchCursor(
                db,
                sql: """
                SELECT s.volumeID, e.id AS editionID FROM opds_volume_sightings s
                LEFT JOIN editions e ON e.volumeID = s.volumeID AND e.editionKey = 'default'
                WHERE s.sourceID = ?
                """,
                arguments: [sourceID]
            )
            while let row = try rows.next() {
                let editionID: String? = row["editionID"]
                listings.insert(editionID.map { String($0.dropLast(":default".count)) } ?? row["volumeID"])
            }
            return listings
        }
    }

    /// Stores what a crawl read of each series. Call it after the volumes are stored and joined.
    ///
    /// Runs in steps like `addCrawled`. Once the task is cancelled it writes nothing more and throws
    /// `CancellationError`; the entries that it did not reach stay as they were.
    ///
    /// `otherVolumeIDs` are the volumes of the crawl that no reading has. Like the readings, they have the IDs that the
    /// crawl gave them, and `ids` has those in the library. A series with a volume that the library does not have is still
    /// to be read. After a full crawl, `isFull` removes the entries that no reading has, and takes the other volumes out
    /// of the series they were in. Any other crawl may just not have read that series, so it removes only the entries that
    /// no list has had for 14 days. Without that they would pile up for a source whose crawls are never full.
    ///
    /// `unchanged` are the entries whose series the crawl left out. They were listed too, or they would go after 14 days of
    /// such crawls. When their books were read stays as it is.
    public func storeOPDSReadings(
        _ readings: [OPDSSeriesReading],
        unchanged: Set<OPDSSeriesEntry> = [],
        otherVolumeIDs: Set<String>,
        ids: [String: String],
        sourceID: String,
        isFull: Bool,
        at date: Date
    ) async throws {
        let time = date.timeIntervalSince1970
        // Of all steps, because the address that a volume has now can be that of a later reading.
        var addresses: [String: [String]] = [:]
        for reading in readings {
            for id in reading.volumeIDs.compactMap({ ids[$0] }) {
                addresses[id, default: []].append(reading.entry.address)
            }
        }

        var remaining = readings[...]
        while !remaining.isEmpty {
            var step: [OPDSSeriesReading] = []
            var volumeCount = 0
            while volumeCount < 200, let reading = remaining.popFirst() {
                step.append(reading)
                volumeCount += max(1, reading.volumeIDs.count)
            }
            try await database.dbQueue.write { [step, addresses] db in
                try Task.checkCancellation()
                for reading in step {
                    var hasAllBooks = reading.volumeIDs.allSatisfy { ids[$0] != nil }
                    for id in Set(reading.volumeIDs.compactMap { ids[$0] }) {
                        let isStored = try db.storeSighting(
                            ofVolume: id, at: addresses[id] ?? [], sourceID: sourceID, time: time
                        )
                        hasAllBooks = hasAllBooks && isStored
                    }
                    try db.storeEntry(
                        reading.entry, listedAt: time, booksReadAt: reading.isWhole && hasAllBooks ? time : nil,
                        sourceID: sourceID
                    )
                }
                try Task.checkCancellation()
            }
        }

        // Two IDs of the crawl can be one volume in the library, and a reading can have the other.
        var others = Set(otherVolumeIDs.compactMap { ids[$0] }).filter { addresses[$0] == nil }.sorted()[...]
        while !others.isEmpty {
            let step = others.prefix(200)
            others = others.dropFirst(200)
            try await database.dbQueue.write { db in
                try Task.checkCancellation()
                for id in step {
                    try db.storeSighting(ofVolume: id, at: [], keepsAddress: !isFull, sourceID: sourceID, time: time)
                }
                try Task.checkCancellation()
            }
        }

        var listed = Array(unchanged)[...]
        while !listed.isEmpty {
            let step = listed.prefix(200)
            listed = listed.dropFirst(200)
            try await database.dbQueue.write { db in
                try Task.checkCancellation()
                let update = try db.cachedStatement(sql: """
                    UPDATE opds_series_entries SET listedAt = ? WHERE sourceID = ? AND libraryID = ? AND address = ?
                    """)
                for entry in step {
                    try update.execute(arguments: [time, sourceID, entry.libraryID, entry.address])
                }
                try Task.checkCancellation()
            }
        }

        guard isFull else {
            try await database.dbQueue.write { db in
                try Task.checkCancellation()
                try db.execute(
                    sql: "DELETE FROM opds_series_entries WHERE sourceID = ? AND listedAt < ?",
                    arguments: [sourceID, time - Self.longestTimeUnlisted]
                )
                try Task.checkCancellation()
            }
            return
        }
        let read = Dictionary(grouping: readings.map(\.entry), by: \.libraryID).mapValues { Set($0.map(\.address)) }
        try await database.dbQueue.write { db in
            try Task.checkCancellation()
            let stored = try Row.fetchAll(
                db, sql: "SELECT libraryID, address FROM opds_series_entries WHERE sourceID = ?", arguments: [sourceID]
            )
            for row in stored {
                let (libraryID, address): (String, String) = (row["libraryID"], row["address"])
                guard read[libraryID]?.contains(address) != true else { continue }
                try db.execute(
                    sql: "DELETE FROM opds_series_entries WHERE sourceID = ? AND libraryID = ? AND address = ?",
                    arguments: [sourceID, libraryID, address]
                )
            }
            try Task.checkCancellation()
        }
    }

    /// Whether a refresh has found a volume. One that a person only opened from a list of its server is there without that.
    public func hasBeenFound(volumeID: String) throws -> Bool {
        try database.dbQueue.read { try $0.hasSighting(ofVolume: volumeID) }
    }

    /// Where the refreshes last saw the volumes of a source, by the IDs of the volumes. One that no refresh has found is not
    /// among them.
    public func opdsSightings(sourceID: String) async throws -> [OPDSSighting] {
        try await database.dbQueue.read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT volumeID, address, goneAt FROM opds_volume_sightings WHERE sourceID = ? ORDER BY volumeID",
                arguments: [sourceID]
            ).map {
                OPDSSighting(volumeID: $0["volumeID"], seriesAddress: $0["address"], isNotedAsGone: $0["goneAt"] as Double? != nil)
            }
        }
    }

    /// The addresses of the files of a source's volumes. A volume that can only be read page by page has none: neither the
    /// template of its pages nor the address of one of them tells whether the volume is there.
    public func opdsFiles(sourceID: String) async throws -> [String: URL] {
        try await database.dbQueue.read { db in
            var files: [String: URL] = [:]
            let rows = try Row.fetchCursor(
                db,
                sql: """
                SELECT volumeID, remoteURL FROM (
                    SELECT s.volumeID, e.remoteURL, CAST(e.streamMetadata AS TEXT) AS stream FROM opds_volume_sightings s
                    INNER JOIN editions e ON e.volumeID = s.volumeID AND e.editionKey = 'default'
                    WHERE s.sourceID = ? AND e.remoteURL IS NOT NULL
                )
                WHERE CASE WHEN json_valid(stream) THEN
                    json_extract(stream, '$.readingOrder[0].url') IS NOT remoteURL
                ELSE 1 END
                """,
                arguments: [sourceID]
            )
            while let row = try rows.next() {
                let address: String = row["remoteURL"]
                guard !address.contains("{"), address.range(of: "%7B", options: .caseInsensitive) == nil else { continue }
                files[row["volumeID"]] = URL(string: address)
            }
            return files
        }
    }

    /// Those of the volumes that `finishCompleteCrawl` would take away. The others stay whatever their server says.
    public func opdsVolumesNotInUse(among volumeIDs: [String], sourceID: String) async throws -> Set<String> {
        let ids = try Self.encodeJSONIDList(volumeIDs)
        return try await database.dbQueue.read { db in
            try String.fetchSet(
                db,
                sql: """
                SELECT id FROM volumes
                WHERE sourceID = ? AND id IN (SELECT value FROM json_each(?)) AND \(Self.isNotInUse)
                """,
                arguments: [sourceID, ids]
            )
        }
    }

    /// The volumes of which the server had said an hour before `date`, or longer, that they are gone, and that no refresh has
    /// found since. Like `noteGone` it counts no answer from the future.
    public func opdsVolumesNotedAsGone(sourceID: String, anHourBefore date: Date) async throws -> Set<String> {
        try await database.dbQueue.read { db in
            try String.fetchSet(
                db, sql: "SELECT volumeID FROM opds_volume_sightings WHERE sourceID = ? AND goneAt <= ?",
                arguments: [sourceID, date.timeIntervalSince1970 - Self.leastTimeBetweenAnswers]
            )
        }
    }

    /// Notes that the server has just said of these volumes that they are gone, and returns those of which it said so an hour
    /// ago or longer. A drive that is not mounted for a moment makes a server say it of all its books.
    public func noteGone(_ volumeIDs: [String], sourceID: String, at date: Date) async throws -> [String] {
        let time = date.timeIntervalSince1970
        return try await database.dbQueue.write { db in
            try Task.checkCancellation()
            var goneForGood: [String] = []
            for id in volumeIDs {
                let first = try Row.fetchOne(
                    db, sql: "SELECT goneAt FROM opds_volume_sightings WHERE volumeID = ? AND sourceID = ?",
                    arguments: [id, sourceID]
                )
                guard let first else { continue }
                // One from the future means that the clock was set back, and nobody knows how old it is.
                if let goneAt: Double = first["goneAt"], goneAt <= time {
                    if time - goneAt >= Self.leastTimeBetweenAnswers { goneForGood.append(id) }
                } else {
                    try db.execute(
                        sql: "UPDATE opds_volume_sightings SET goneAt = ? WHERE volumeID = ? AND sourceID = ?",
                        arguments: [time, id, sourceID]
                    )
                }
            }
            try Task.checkCancellation()
            return goneForGood
        }
    }

    /// Takes back that the server said of a volume that it is gone.
    public func forgetGone(_ volumeID: String, sourceID: String) async throws {
        try await database.dbQueue.write { db in
            try Task.checkCancellation()
            try db.execute(
                sql: "UPDATE opds_volume_sightings SET goneAt = NULL WHERE volumeID = ? AND sourceID = ?",
                arguments: [volumeID, sourceID]
            )
            try Task.checkCancellation()
        }
    }

    /// Forgets what the lists of a source said, so that every series counts as new, and in which of them each volume was,
    /// because the source can be on another server from now on. When each volume was found stays.
    public func deleteOPDSEntries(sourceID: String) throws {
        try database.dbQueue.write { try $0.deleteOPDSEntries(sourceID: sourceID) }
    }
}

extension Database {
    func deleteOPDSEntries(sourceID: String) throws {
        try execute(sql: "DELETE FROM opds_series_entries WHERE sourceID = ?", arguments: [sourceID])
        try execute(
            sql: "UPDATE opds_volume_sightings SET address = NULL, goneAt = NULL WHERE sourceID = ?",
            arguments: [sourceID]
        )
    }

    /// Whether a refresh has found a volume. One that a person only opened from a feed has none.
    func hasSighting(ofVolume id: String) throws -> Bool {
        try Bool.fetchOne(
            cachedStatement(sql: "SELECT EXISTS (SELECT 1 FROM opds_volume_sightings WHERE volumeID = ?)"), arguments: [id]
        ) ?? false
    }

    /// Deletes volumes of an OPDS source that stays, and has the series read again whose lists had them. Otherwise one
    /// that comes back with the entry it had would be taken for unchanged, and its books would stay away.
    ///
    /// Two volumes that become one need no call, because the library keeps the book.
    func deleteOPDSVolumes(_ encodedIDs: String, sourceID: String) throws {
        // Before the volumes go, because their sightings go with them.
        try execute(
            sql: """
            UPDATE opds_series_entries SET booksReadAt = NULL
            WHERE sourceID = :source AND address IN (
                SELECT address FROM opds_volume_sightings
                WHERE sourceID = :source AND volumeID IN (SELECT value FROM json_each(:ids))
            )
            """,
            arguments: ["source": sourceID, "ids": encodedIDs]
        )
        try execute(
            sql: "DELETE FROM volumes WHERE sourceID = ? AND id IN (SELECT value FROM json_each(?))",
            arguments: [sourceID, encodedIDs]
        )
    }

    /// Gives a volume the sighting of another that is made one with it. The book was found when the first of the two was,
    /// or it would pass for a new one. Call it before the other volume goes, because its sighting goes with it.
    func joinSightings(from oldID: String, to newID: String) throws {
        try execute(
            sql: """
            INSERT INTO opds_volume_sightings (volumeID, sourceID, address, foundAt)
            SELECT :new, sourceID, address, foundAt FROM opds_volume_sightings WHERE volumeID = :old
            ON CONFLICT(volumeID) DO UPDATE SET
                address = COALESCE(address, excluded.address),
                foundAt = MIN(foundAt, excluded.foundAt)
            """,
            arguments: ["old": oldID, "new": newID]
        )
    }
}

private extension Database {
    func storeEntry(_ entry: OPDSSeriesEntry, listedAt: Double, booksReadAt: Double?, sourceID: String) throws {
        try cachedStatement(
            sql: """
            INSERT INTO opds_series_entries (sourceID, libraryID, address, title, updated, count, listedAt, booksReadAt)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(sourceID, libraryID, address) DO UPDATE SET
                title = excluded.title,
                updated = excluded.updated,
                count = excluded.count,
                listedAt = excluded.listedAt,
                booksReadAt = excluded.booksReadAt
            """
        ).execute(arguments: [
            sourceID, entry.libraryID, entry.address, entry.title, entry.updated, entry.count, listedAt, booksReadAt,
        ])
    }

    /// Notes that a crawl found a volume in the lists at `addresses`, or in none of a series. Its address changes only
    /// when it is not among them, so that a book in two series does not go back and forth between them, and never with
    /// `keepsAddress`. Returns whether the library has the volume.
    @discardableResult
    func storeSighting(
        ofVolume id: String, at addresses: [String], keepsAddress: Bool = false, sourceID: String, time: Double
    ) throws -> Bool {
        let present = try Row.fetchOne(
            cachedStatement(
                sql: "SELECT address, goneAt FROM opds_volume_sightings WHERE volumeID = ? AND sourceID = ?"
            ),
            arguments: [id, sourceID]
        )
        let presentAddress = present.flatMap { $0["address"] as String? }
        let address = presentAddress.flatMap { keepsAddress || addresses.contains($0) ? $0 : nil } ?? addresses.first
        // Each refresh comes here with every volume of the source, and nearly all are where they were. One with a sighting
        // is in the library, because the sighting would have gone with it.
        if let present, address == presentAddress, present["goneAt"] as Double? == nil { return true }
        // Reads `volumes` because the volume may be gone by now, and a sighting cannot be without it.
        try cachedStatement(
            sql: """
            INSERT INTO opds_volume_sightings (volumeID, sourceID, address, foundAt)
            SELECT id, sourceID, ?, ? FROM volumes WHERE id = ? AND sourceID = ?
            ON CONFLICT(volumeID) DO UPDATE SET address = excluded.address, goneAt = NULL
            """
        ).execute(arguments: [address, time, id, sourceID])
        return changesCount > 0
    }
}
