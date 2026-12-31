import CoreModels
import Foundation
import GRDB

/// The list of works to go on with that a Taiyaku server gives, kept for Continue Reading (O1081).
///
/// It is as old as the last refresh. What the device has done since is newer, and overtakes it.
extension CatalogStore {
    /// Replaces the list of one source.
    ///
    /// `changedVolumeIDs` are those with a place or mark confirmed since the list was asked for. With those that wait
    /// to be sent, they are what the server may not have known when it made the list.
    ///
    /// Returns whether the stored list is another one than before. One that comes again, and is overtaken again in the
    /// same way, is not.
    @discardableResult
    public func replaceServerContinue(
        _ cards: [ServerContinueCard],
        sourceID: String,
        changedVolumeIDs: Set<String>
    ) throws -> Bool {
        try database.dbQueue.write { db in
            func storedList() throws -> [Row] {
                try Row.fetchAll(
                    db,
                    sql: "SELECT * FROM server_continue WHERE sourceID = ? ORDER BY volumeID",
                    arguments: [sourceID]
                )
            }
            let before = try storedList()
            try Self.forgetServerContinue(sourceID: sourceID, db: db)
            let insert = try db.cachedStatement(sql: """
                INSERT INTO server_continue (volumeID, sourceID, seriesID, date, isUpNext, placePage, placePercent)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """)
            for card in cards {
                try insert.execute(arguments: [
                    card.volumeID,
                    sourceID,
                    card.seriesID,
                    card.date.timeIntervalSince1970,
                    card.isUpNext,
                    card.place?.page,
                    card.place?.percent,
                ])
            }

            let newerHere = try String.fetchAll(
                db,
                sql: """
                SELECT changed.volumeID
                FROM (
                    SELECT value AS volumeID FROM json_each(:changed)
                    UNION
                    \(Self.unsentVolumeIDsSQL)
                ) changed
                WHERE EXISTS (SELECT 1 FROM volumes v WHERE v.id = changed.volumeID AND v.sourceID = :sourceID)
                   OR EXISTS (
                       SELECT 1 FROM server_continue sc
                       WHERE sc.volumeID = changed.volumeID AND sc.sourceID = :sourceID
                   )
                """,
                arguments: ["changed": try Self.encodeJSONIDList(Array(changedVolumeIDs)), "sourceID": sourceID]
            )
            for volumeID in newerHere {
                try db.overtakeServerContinue(volumeID: volumeID)
            }
            return try storedList() != before
        }
    }

    /// The device has news of this volume, so it decides its series' next volume until the next list.
    public func overtakeServerContinue(volumeID: String) throws {
        try database.dbQueue.write { db in
            try db.overtakeServerContinue(volumeID: volumeID)
        }
    }

    /// The server has told a state or place of one volume, which is stored by now. `before` is the volume as it was
    /// stored until then.
    ///
    /// Like an answer for a series, that is newer than the list. A card that says the same stays: a place in an edition
    /// that the device lacks leaves nothing else to show the volume by. For a volume without a card, only a change is
    /// news: the list was made with the rest. The first place stored for a volume is none where the server's card of it
    /// had told as much.
    public func overtakeServerContinue(byNewsOf before: Volume) throws {
        guard let volume = try fetchVolume(id: before.id) else { return }
        let state = volume.progress.map { $0.isCompleted ? .finished : .inProgress } ?? volume.serverReadState
        let hasNewProgress = if before.progress == nil {
            state != before.serverReadState || Self.isElsewhere(volume.progress, than: before.serverPlace)
        } else {
            volume.progress != before.progress
        }
        let hasChanged = volume.serverReadState != before.serverReadState || hasNewProgress
        try database.dbQueue.write { db in
            let listedState = try String.fetchOne(
                db,
                sql: "SELECT \(Self.listedReadStateSQL) FROM server_continue sc WHERE sc.volumeID = ?",
                arguments: [volume.id]
            )
            if listedState.map({ $0 != state?.rawValue }) ?? hasChanged {
                try db.overtakeServerContinue(volumeID: volume.id)
            }
        }
    }

    /// Whether a part-read place is on another page than the server's card had. A card without a place tells of none.
    ///
    /// Not by the percent, which the server takes from a book's text and the device from its blocks.
    private static func isElsewhere(_ progress: ReadingProgress?, than place: ServerPlace?) -> Bool {
        guard let progress, !progress.isCompleted, let place else { return false }
        return progress.pageIndex + 1 != place.page
    }

    static func forgetServerContinue(sourceID: String, db: Database) throws {
        try db.execute(sql: "DELETE FROM server_continue WHERE sourceID = ?", arguments: [sourceID])
    }

    /// The date after which a list has all there is, for `seriesToAskAfterServerList`. Nil for one that was not cut off.
    public static func reach(ofServerList cards: [ServerContinueCard]) -> Date? {
        cards.count < serverListLength ? nil : cards.map(\.date).min()
    }

    /// The most cards that `GET /api/library/home` gives in a list: `LIST_CAP` in crates/taiyaku-library/src/browse.rs.
    /// If the server gave fewer, a list that was cut off would pass for a whole one, and series read before its last
    /// card would be asked for in vain. If it gave more, a whole list of this length would pass for one cut off, and
    /// those series would not be asked for.
    private static let serverListLength = 20

    /// The series of a Taiyaku source where its stored list and the device disagree, the listed ones first, each group by
    /// date, newest first: those with a listed volume that the device lacks or has otherwise, those with a card of the
    /// device that the list lacks, and those read to their end, as in `seriesToAskForNextVolume`.
    ///
    /// `oldest` is what `reach(ofServerList:)` says of the list as it came. The stored one cannot tell, because it is
    /// shorter once a card is overtaken.
    public func seriesToAskAfterServerList(
        sourceID: String,
        listReachesBackTo oldest: Date?,
        except openSeriesID: String? = nil,
        limit: Int = 20
    ) throws -> [Series] {
        guard limit > 0 else { return [] }
        return try database.dbQueue.read { db in
            let listed = try fetchAskableSeries(
                Self.fetchSeriesIDsListedOtherwise(sourceID: sourceID, db: db),
                sourceID: sourceID,
                except: openSeriesID,
                db: db
            )
            let reach = oldest?.timeIntervalSince1970 ?? -.infinity
            let withUnlistedPlace = try Self.fetchSeriesWithUnlistedPlace(sourceID: sourceID, newerThan: reach, db: db)
            let withUnsent = try Self.fetchSeriesWithUnsent(sourceID: sourceID, db: db)
            let isListed = try db.cachedStatement(sql: "SELECT EXISTS (SELECT 1 FROM server_continue WHERE volumeID = ?)")
            let readHere = try fetchReadSeriesToAsk(
                sourceID: sourceID, except: openSeriesID, limit: limit, db: db
            ) { askable, read, next in
                if withUnlistedPlace.contains(askable.rowID) { return true }
                // What a suggestion went by can be what the server has yet to be told.
                guard !read.isDecidedByServer, read.readAt > reach, !withUnsent.contains(askable.rowID) else { return false }
                switch next {
                case .upNext(let volumeID), .partReadElsewhere(let volumeID):
                    return try Bool.fetchOne(isListed, arguments: [volumeID]) == false
                case .noneKnown, nil:
                    return false
                }
            }
            let listedRowIDs = Set(listed.map(\.rowID))
            return (listed + readHere.filter { !listedRowIDs.contains($0.rowID) }).prefix(limit).map(\.series)
        }
    }

    /// The series with a listed volume that the device does not have, or has in another state, with another place or
    /// without the ID by which a mark names it.
    ///
    /// A place on the device decides over the state and the place that are stored for the server, so an answer changes
    /// nothing else for a volume with one, unless the server has it as unread: that deletes the place.
    private static func fetchSeriesIDsListedOtherwise(sourceID: String, db: Database) throws -> [String] {
        try String.fetchAll(
            db,
            sql: """
            SELECT sc.seriesID
            FROM server_continue sc
            LEFT JOIN volumes v ON v.id = sc.volumeID
            WHERE sc.sourceID = ? AND sc.seriesID IS NOT NULL
              AND (
                  v.remoteWorkID IS NULL
                  OR CASE WHEN (\(newestPlaceIsCompletedSQL)) IS NOT NULL THEN sc.isUpNext
                      ELSE v.serverReadState IS NOT \(listedReadStateSQL)
                          OR v.serverPlacePage IS NOT sc.placePage
                          OR v.serverPlacePercent IS NOT sc.placePercent
                      END
              )
            GROUP BY sc.seriesID
            ORDER BY MAX(sc.date) DESC, sc.seriesID
            """,
            arguments: [sourceID]
        )
    }

    /// The row IDs of the series with a volume part-read here that the list lacks, though it reaches back to it, and
    /// that the server knows of.
    private static func fetchSeriesWithUnlistedPlace(
        sourceID: String,
        newerThan reach: Double,
        db: Database
    ) throws -> Set<Int64> {
        try Int64.fetchSet(
            db,
            sql: """
            SELECT s.rowid
            FROM reading_progress rp
            CROSS JOIN volumes v ON v.id = rp.volumeID
            CROSS JOIN series s ON s.id = v.seriesID
            WHERE v.sourceID = ? AND rp.updatedAt > ?
              AND (\(newestPlaceIsCompletedSQL)) = 0
              AND v.id NOT IN (SELECT volumeID FROM server_continue)
              AND v.id NOT IN (\(unsentVolumeIDsSQL))
            """,
            arguments: [sourceID, reach]
        )
    }

    /// The row IDs of the series with a place or mark that the server has yet to be told.
    private static func fetchSeriesWithUnsent(sourceID: String, db: Database) throws -> Set<Int64> {
        try Int64.fetchSet(
            db,
            sql: """
            SELECT s.rowid
            FROM (\(unsentVolumeIDsSQL)) unsent
            CROSS JOIN volumes v ON v.id = unsent.volumeID
            CROSS JOIN series s ON s.id = v.seriesID
            WHERE v.sourceID = ?
            """,
            arguments: [sourceID]
        )
    }

    private static let unsentVolumeIDsSQL = """
    SELECT volumeID FROM pending_library_marks
    UNION
    SELECT volumeID FROM reading_progress WHERE needsSync = 1
    """

    /// The state that a card stands for.
    private static let listedReadStateSQL = """
    CASE WHEN sc.isUpNext THEN '\(ServerReadState.unread.rawValue)' ELSE '\(ServerReadState.inProgress.rawValue)' END
    """

    /// Overtakes the cards that a newer answer of the server contradicts. `volumes` are those of the answer, already
    /// stored: another volume of the series can be stored as it was before the list.
    static func overtakeServerContinue(contradictedBy volumes: [Volume], db: Database) throws {
        let contradicted = try String.fetchAll(
            db.cachedStatement(sql: """
                SELECT sc.volumeID
                FROM server_continue sc
                CROSS JOIN volumes v ON v.id = sc.volumeID
                WHERE sc.volumeID IN (SELECT value FROM json_each(?))
                  AND v.serverReadState IS NOT \(listedReadStateSQL)
                """),
            arguments: [try encodeJSONIDList(volumes.map(\.id))]
        )
        for volumeID in contradicted {
            try db.overtakeServerContinue(volumeID: volumeID)
        }
    }

    /// The listed volumes that Continue Reading can show. There are few, so all are read whatever the length of the row.
    func fetchServerContinueCards(_ cardFilter: ContinueCardFilter, db: Database) throws -> [ContinueCard] {
        let clauses = [Self.isNotFinishedHereSQL] + cardFilter.clauses
        let rows = try Row.fetchAll(
            db,
            sql: """
            SELECT \(cardFilter.columnsSQL), sc.date AS listedAt
            FROM server_continue sc
            CROSS JOIN volumes v ON v.id = sc.volumeID
            \(cardFilter.joinSQL)
            WHERE \(clauses.joined(separator: " AND "))
            """,
            arguments: cardFilter.arguments
        )
        return rows.map { ContinueCard(readAt: $0["listedAt"], row: $0) }
    }

    /// The series whose next volume the list decides. Which library and filter are shown plays no part: a series whose
    /// listed card they hold back gets no other card.
    static let seriesDecidedByServerSQL = """
    SELECT v.seriesID
    FROM server_continue sc
    CROSS JOIN volumes v ON v.id = sc.volumeID
    WHERE sc.isOvertaken = 0 AND \(isNotFinishedHereSQL)
    """

    /// A place on the device decides over what the server says of the volume, as in `Volume.isFinished`.
    private static let isNotFinishedHereSQL = "(\(newestPlaceIsCompletedSQL)) IS NOT 1"
}

private extension Database {
    /// Takes the card of a volume off the list, and the one of the volume that is next in its series, which went by
    /// this one. The other part-read volumes of the series stay, without a say in which one is next.
    ///
    /// The list can name another series for a volume than the one it is stored under, for one that has moved on the
    /// server. A card belongs to both, or the one left would hold the series back.
    func overtakeServerContinue(volumeID: String) throws {
        let seriesIDs = try String.fetchAll(
            self,
            sql: """
            SELECT seriesID FROM server_continue WHERE volumeID = :volumeID AND seriesID IS NOT NULL
            UNION
            SELECT seriesID FROM volumes WHERE id = :volumeID
            """,
            arguments: ["volumeID": volumeID]
        )
        try execute(sql: "DELETE FROM server_continue WHERE volumeID = ?", arguments: [volumeID])
        guard !seriesIDs.isEmpty else { return }
        let isOfSeriesSQL = """
        (
            seriesID IN (SELECT value FROM json_each(:seriesIDs))
            OR volumeID IN (SELECT id FROM volumes WHERE seriesID IN (SELECT value FROM json_each(:seriesIDs)))
        )
        """
        let arguments: StatementArguments = ["seriesIDs": try CatalogStore.encodeJSONIDList(seriesIDs)]
        try execute(sql: "DELETE FROM server_continue WHERE isUpNext AND \(isOfSeriesSQL)", arguments: arguments)
        try execute(sql: "UPDATE server_continue SET isOvertaken = 1 WHERE \(isOfSeriesSQL)", arguments: arguments)
    }
}
