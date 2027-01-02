import Foundation
import CoreModels
import GRDB

/// Outcome of deleting volumes from a `.local` source inside a single transaction.
public struct LocalVolumeDeletionResult: Sendable, Equatable {
    public let deletedVolumeIDs: Set<String>
    public let deletedSeriesIDs: Set<String>
    public let demotedSeriesIDs: Set<String>
    public let removedFileURLs: [URL]
    public let remainingSourceVolumeCount: Int

    public init(
        deletedVolumeIDs: Set<String> = [],
        deletedSeriesIDs: Set<String> = [],
        demotedSeriesIDs: Set<String> = [],
        removedFileURLs: [URL] = [],
        remainingSourceVolumeCount: Int = 0
    ) {
        self.deletedVolumeIDs = deletedVolumeIDs
        self.deletedSeriesIDs = deletedSeriesIDs
        self.demotedSeriesIDs = demotedSeriesIDs
        self.removedFileURLs = removedFileURLs
        self.remainingSourceVolumeCount = remainingSourceVolumeCount
    }
}

/// Persists and queries sources, series, volumes, editions, and Continue Reading state.
public struct CatalogStore: Sendable {
    /// Controls which author is written when a volume ID already exists.
    public enum VolumeAuthorUpdate: Sendable {
        case replace
        case preserveExisting
        case preserveIfMissing
    }

    /// Controls whether an existing volume's `serverReadState` and the `serverPlace` that came with it are
    /// preserved or replaced from server data.
    public enum VolumeServerReadStateUpdate: Sendable {
        case preserveExisting
        case replaceFromServer
    }

    let database: DatabaseManager
    let files: AppFileDirectories

    /// Without `files`, file URLs are read and written exactly as given.
    public init(database: DatabaseManager, files: AppFileDirectories = AppFileDirectories()) {
        self.database = database
        self.files = files
    }

    /// Rewrites the URLs of locally imported files that are still stored as absolute ones.
    ///
    /// Reading resolves both forms, so nothing is lost when this fails or never runs.
    public func storeRelativePaths() throws {
        for (table, column) in [("series", "coverURL"), ("volumes", "coverURL"), ("editions", "remoteURL")] {
            try database.rewrite(column, of: table, startingWith: "file:") { string, _ in
                URL(string: string).map(files.storedURLString) ?? string
            }
        }
    }

    /// Inserts or updates library sources without triggering cascade deletes.
    public func upsertSources(_ sources: [Source]) throws {
        try database.dbQueue.write { db in
            for source in sources {
                try Self.upsertSource(source, db: db)
            }
        }
    }

    /// `INSERT OR REPLACE` would delete the source's catalog through the foreign keys.
    static func upsertSource(_ source: Source, db: Database) throws {
        try db.execute(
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

    /// Returns all configured sources with Taiyaku servers first, then OPDS, then Local,
    /// sorted alphabetically within each kind.
    public func fetchSources() throws -> [Source] {
        try database.dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, kind, name, baseURL, authRef, browsesLive
                FROM sources
                ORDER BY
                    CASE kind
                        WHEN 'taiyaku' THEN 0
                        WHEN 'opds' THEN 1
                        ELSE 2
                    END ASC,
                    name COLLATE NOCASE ASC,
                    id ASC
                """
            )
            return try rows.map(Self.decodeSource(from:))
        }
    }

    /// Deletes a source and all associated catalog, download, and reading progress records.
    public func deleteSource(id: String) throws {
        let args = SourceVolumeMatch.arguments(forSourceID: id)
        let volumeMatch = SourceVolumeMatch.volumePredicate
        try database.dbQueue.write { db in
            // Clean up all volume- and source-scoped records before removing `downloads` and `sources`
            // so pruned/OPDS downloaded volumeIDs remain visible to the subquery.
            try db.execute(
                sql: "DELETE FROM reading_progress WHERE \(volumeMatch)",
                arguments: args
            )
            try db.execute(
                sql: "DELETE FROM regroup_breakpoints WHERE \(volumeMatch)",
                arguments: args
            )
            try db.execute(
                sql: "DELETE FROM landscape_pages WHERE \(volumeMatch)",
                arguments: args
            )
            for table in [
                "position_known_saves",
                "position_known_clears",
                "pending_position_offers",
                "taiyaku_edition_layouts",
                "pending_library_marks",
                "taiyaku_work_details",
                "companion_editions",
                "taiyaku_book_cache",
            ] {
                try db.execute(
                    sql: "DELETE FROM \(table) WHERE sourceID = :sourceID OR \(volumeMatch)",
                    arguments: args
                )
            }
            try db.execute(
                sql: "DELETE FROM downloads WHERE sourceID = ?",
                arguments: [id]
            )
            try db.execute(
                sql: "DELETE FROM sources WHERE id = ?",
                arguments: [id]
            )
        }
    }

    /// Deletes specific volumes belonging to a `.local` source and repairs affected parent series.
    ///
    /// Non-local sources and empty volume sets are ignored without modifying the database.
    /// Existing `updatedAt` timestamps on surviving series are preserved.
    public func deleteLocalVolumes(
        sourceID: String,
        volumeIDs: Set<String>
    ) throws -> LocalVolumeDeletionResult {
        guard !volumeIDs.isEmpty else {
            return LocalVolumeDeletionResult()
        }

        let encodedRequestedVolumeIDs = try Self.encodeJSONIDList(Array(volumeIDs))

        return try database.dbQueue.write { db in
            let sourceKind = try String.fetchOne(
                db,
                sql: "SELECT kind FROM sources WHERE id = ?",
                arguments: [sourceID]
            )
            guard sourceKind == SourceKind.local.rawValue else {
                return LocalVolumeDeletionResult()
            }

            let volumeRows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, seriesID, coverURL
                FROM volumes
                WHERE sourceID = ?
                  AND id IN (SELECT value FROM json_each(?))
                """,
                arguments: [sourceID, encodedRequestedVolumeIDs]
            )

            guard !volumeRows.isEmpty else {
                let remainingCount = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM volumes WHERE sourceID = ?",
                    arguments: [sourceID]
                ) ?? 0
                return LocalVolumeDeletionResult(remainingSourceVolumeCount: remainingCount)
            }

            var deletedVolumeIDs: Set<String> = []
            deletedVolumeIDs.reserveCapacity(volumeRows.count)
            var affectedSeriesIDs: Set<String> = []
            var deletedCoverRawStrings: Set<String> = []
            var deletedCoverURLs: Set<URL> = []
            var removedFileURLs: [URL] = []
            var seenRemovedFileURLs: Set<URL> = []

            @discardableResult
            func recordRemovedURL(fromStored raw: String) -> URL? {
                guard let resolved = files.url(fromStored: raw) else { return nil }
                if seenRemovedFileURLs.insert(resolved).inserted {
                    removedFileURLs.append(resolved)
                }
                return resolved
            }

            for row in volumeRows {
                let volumeID: String = row["id"]
                let seriesID: String = row["seriesID"]
                deletedVolumeIDs.insert(volumeID)
                affectedSeriesIDs.insert(seriesID)
                if let coverRaw: String = row["coverURL"] {
                    deletedCoverRawStrings.insert(coverRaw)
                    if let resolvedCover = recordRemovedURL(fromStored: coverRaw) {
                        deletedCoverURLs.insert(resolvedCover)
                    }
                }
            }

            let encodedDeletedVolumeIDs = try Self.encodeJSONIDList(Array(deletedVolumeIDs))

            let editionURLRows = try Row.fetchAll(
                db,
                sql: """
                SELECT remoteURL
                FROM editions
                WHERE volumeID IN (SELECT value FROM json_each(?))
                  AND remoteURL IS NOT NULL
                """,
                arguments: [encodedDeletedVolumeIDs]
            )
            for row in editionURLRows {
                if let remoteRaw: String = row["remoteURL"] {
                    recordRemovedURL(fromStored: remoteRaw)
                }
            }

            for table in [
                "reading_progress",
                "regroup_breakpoints",
                "landscape_pages",
                "position_known_saves",
                "position_known_clears",
                "pending_position_offers",
                "taiyaku_edition_layouts",
                "pending_library_marks",
                "taiyaku_work_details",
                "companion_editions",
                "taiyaku_book_cache",
                "downloads",
            ] {
                try db.execute(
                    sql: "DELETE FROM \(table) WHERE volumeID IN (SELECT value FROM json_each(?))",
                    arguments: [encodedDeletedVolumeIDs]
                )
            }

            try db.execute(
                sql: """
                DELETE FROM volumes
                WHERE sourceID = ?
                  AND id IN (SELECT value FROM json_each(?))
                """,
                arguments: [sourceID, encodedDeletedVolumeIDs]
            )

            var deletedSeriesIDs: Set<String> = []
            var demotedSeriesIDs: Set<String> = []

            for seriesID in affectedSeriesIDs.sorted() {
                let remainingRows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT id, coverURL, author, serverReadState
                    FROM volumes
                    WHERE seriesID = ?
                    ORDER BY COALESCE(volumeNumber, 1e18) ASC, id ASC
                    """,
                    arguments: [seriesID]
                )

                if remainingRows.isEmpty {
                    try db.execute(
                        sql: "DELETE FROM series WHERE id = ?",
                        arguments: [seriesID]
                    )
                    deletedSeriesIDs.insert(seriesID)
                    continue
                }

                let remainingVolumeIDs: [String] = remainingRows.map { $0["id"] }
                let progressByVolume = try Self.fetchLatestProgressByVolume(
                    volumeIDs: remainingVolumeIDs,
                    db: db
                )
                let unreadCount = remainingRows.filter { row in
                    let id: String = row["id"]
                    let serverReadState = (row["serverReadState"] as String?)
                        .flatMap(ServerReadState.init(rawValue:))
                    return !Self.isFinished(progressByVolume[id], serverReadState: serverReadState)
                }.count

                if remainingRows.count == 1 {
                    let survivor = remainingRows[0]
                    let survivorID: String = survivor["id"]
                    let survivorCoverRaw: String? = survivor["coverURL"]
                    let survivorAuthor: String? = survivor["author"]

                    try db.execute(
                        sql: "UPDATE volumes SET volumeNumber = 1 WHERE id = ?",
                        arguments: [survivorID]
                    )
                    try db.execute(
                        sql: """
                        UPDATE series
                        SET itemKind = 'book',
                            volumeCount = 1,
                            editionCount = 1,
                            unreadCount = ?,
                            standaloneVolumeID = ?,
                            coverURL = ?,
                            author = COALESCE(?, author)
                        WHERE id = ?
                        """,
                        arguments: [unreadCount, survivorID, survivorCoverRaw, survivorAuthor, seriesID]
                    )
                    demotedSeriesIDs.insert(seriesID)
                } else {
                    let existingCoverRaw = try String.fetchOne(
                        db,
                        sql: "SELECT coverURL FROM series WHERE id = ?",
                        arguments: [seriesID]
                    )
                    let keepExistingCover: Bool = {
                        guard let existingCoverRaw else { return false }
                        if deletedCoverRawStrings.contains(existingCoverRaw) {
                            return false
                        }
                        if let resolved = files.url(fromStored: existingCoverRaw),
                           deletedCoverURLs.contains(resolved)
                        {
                            return false
                        }
                        return true
                    }()
                    let nextCoverRaw: String? = keepExistingCover
                        ? existingCoverRaw
                        : remainingRows.lazy.compactMap { $0["coverURL"] as String? }.first

                    try db.execute(
                        sql: """
                        UPDATE series
                        SET itemKind = 'series',
                            volumeCount = ?,
                            unreadCount = ?,
                            standaloneVolumeID = NULL,
                            coverURL = ?
                        WHERE id = ?
                        """,
                        arguments: [remainingRows.count, unreadCount, nextCoverRaw, seriesID]
                    )
                }
            }

            let remainingSourceVolumeCount = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM volumes WHERE sourceID = ?",
                arguments: [sourceID]
            ) ?? 0

            return LocalVolumeDeletionResult(
                deletedVolumeIDs: deletedVolumeIDs,
                deletedSeriesIDs: deletedSeriesIDs,
                demotedSeriesIDs: demotedSeriesIDs,
                removedFileURLs: removedFileURLs,
                remainingSourceVolumeCount: remainingSourceVolumeCount
            )
        }
    }

    /// Upserts normalized catalog entities for a source in a single transaction.
    ///
    /// Uses `ON CONFLICT DO UPDATE` rather than `REPLACE` so existing `reading_progress`
    /// and `downloads` records remain intact across catalog refreshes. When `pruneMissing` is
    /// `true`, stale series belonging to `sourceID` that are absent from this snapshot are
    /// always deleted (cascading to their volumes and editions). When
    /// `pruneVolumesOnlyForSeriesIDs` is `nil`, stale volumes and editions are pruned across
    /// the entire source; when non-nil, stale volumes and editions are pruned only for series
    /// in that set (preserving cached volumes and editions for untouched surviving series).
    /// For partial entries, `volumeAuthorUpdate` can preserve the saved author for the same
    /// volume ID unconditionally or only when the new entry has no author.
    /// Hydrated volume with its parent series, for labelling rows in the Downloads screen.
    public struct DownloadVolumeMetadata: Sendable, Equatable {
        public let series: Series?
        public let volume: Volume

        public init(series: Series?, volume: Volume) {
            self.series = series
            self.volume = volume
        }
    }

    public func upsertCatalog(
        sourceID: String,
        series: [Series],
        volumes: [Volume],
        editions: [Edition] = [],
        pruneMissing: Bool = true,
        pruneVolumesOnlyForSeriesIDs: Set<String>? = nil,
        volumeAuthorUpdate: VolumeAuthorUpdate = .replace,
        volumeServerReadStateUpdate: VolumeServerReadStateUpdate = .preserveExisting
    ) throws {
        try database.dbQueue.write { db in
            try upsertCatalog(
                sourceID: sourceID,
                series: series,
                volumes: volumes,
                editions: editions,
                pruneMissing: pruneMissing,
                pruneVolumesOnlyForSeriesIDs: pruneVolumesOnlyForSeriesIDs,
                volumeAuthorUpdate: volumeAuthorUpdate,
                volumeServerReadStateUpdate: volumeServerReadStateUpdate,
                db: db
            )
        }
    }

    /// Stores a volume with its editions and its series, unless the library has that volume or one with such an edition.
    /// Returns whether it stored them.
    ///
    /// The check is in the write itself, because a refresh can store the book at any moment and knows more of it.
    public func addVolume(_ volume: Volume, in series: Series) throws -> Bool {
        try database.dbQueue.write { db in
            guard try db.seriesID(ofVolume: volume.id) == nil else { return false }
            for edition in volume.editions {
                let isStored = try Bool.fetchOne(
                    db, sql: "SELECT EXISTS (SELECT 1 FROM editions WHERE id = ?)", arguments: [edition.id]
                )
                if isStored == true { return false }
            }
            try upsertCatalog(
                sourceID: volume.sourceID,
                series: [series],
                volumes: [volume],
                editions: [],
                pruneMissing: false,
                pruneVolumesOnlyForSeriesIDs: nil,
                volumeAuthorUpdate: .replace,
                volumeServerReadStateUpdate: .preserveExisting,
                db: db
            )
            return true
        }
    }

    /// Writes a Taiyaku catalog snapshot and its library memberships off the caller's thread in one
    /// atomic transaction. Throws `CancellationError` without committing when `shouldWrite` returns
    /// `false` or `sourceID` is no longer present in `sources`.
    ///
    /// `arrangementIsCurrent` is asked inside the transaction, so an arrangement stored after its
    /// answer lands after this write. When it returns `false`, the stored groups, their series and
    /// each library's place stay, and a library new to the store goes last.
    public func upsertTaiyakuCatalog(
        sourceID: String,
        series: [Series],
        volumes: [Volume],
        editions: [Edition] = [],
        pruneMissing: Bool = true,
        pruneVolumesOnlyForSeriesIDs: Set<String>? = nil,
        volumeAuthorUpdate: VolumeAuthorUpdate = .replace,
        libraries: [TaiyakuLibrary],
        seriesMemberships: [TaiyakuLibrarySeriesMembership],
        volumeMemberships: [TaiyakuLibraryVolumeMembership],
        pruneVolumeMembershipsForSeriesIDs: Set<String>? = nil,
        groups: [TaiyakuLibraryGroup] = [],
        groupSeries: [TaiyakuGroupSeriesMembership] = [],
        arrangementIsCurrent: (@Sendable () -> Bool)? = nil,
        shouldWrite: (@Sendable () -> Bool)? = nil,
        beforeCommit: (@Sendable () -> Bool)? = nil
    ) async throws {
        try await database.dbQueue.write { db in
            try Self.verifySourceWritable(sourceID: sourceID, shouldWrite: shouldWrite, db: db)
            try upsertCatalog(
                sourceID: sourceID,
                series: series,
                volumes: volumes,
                editions: editions,
                pruneMissing: pruneMissing,
                pruneVolumesOnlyForSeriesIDs: pruneVolumesOnlyForSeriesIDs,
                volumeAuthorUpdate: volumeAuthorUpdate,
                volumeServerReadStateUpdate: .replaceFromServer,
                db: db
            )
            // The new list can fail to come, and the old one would keep a book in the row that is finished by now.
            try Self.overtakeServerContinue(contradictedBy: volumes, db: db)
            try upsertTaiyakuLibraries(
                sourceID: sourceID,
                libraries: libraries,
                seriesMemberships: seriesMemberships,
                volumeMemberships: volumeMemberships,
                pruneVolumeMembershipsForSeriesIDs: pruneVolumeMembershipsForSeriesIDs,
                groups: groups,
                groupSeries: groupSeries,
                keepsStoredArrangement: arrangementIsCurrent.map { !$0() } ?? false,
                db: db
            )
            // Re-check before commit so an edit or delete that raced the write rolls back the transaction.
            let finalCheck = beforeCommit ?? shouldWrite
            if let finalCheck, !finalCheck() {
                throw CancellationError()
            }
        }
    }

    private static func verifySourceWritable(
        sourceID: String,
        shouldWrite: (@Sendable () -> Bool)?,
        db: Database
    ) throws {
        try Task.checkCancellation()
        if let shouldWrite, !shouldWrite() {
            throw CancellationError()
        }
        let exists = try Int.fetchOne(
            db,
            sql: "SELECT 1 FROM sources WHERE id = ?",
            arguments: [sourceID]
        ) != nil
        guard exists else {
            throw CancellationError()
        }
    }

    func upsertCatalog(
        sourceID: String,
        series: [Series],
        volumes: [Volume],
        editions: [Edition],
        pruneMissing: Bool,
        pruneVolumesOnlyForSeriesIDs: Set<String>?,
        volumeAuthorUpdate: VolumeAuthorUpdate,
        volumeServerReadStateUpdate: VolumeServerReadStateUpdate,
        db: Database
    ) throws {
        let collectedEditions = Self.collectEditions(from: volumes, explicitEditions: editions)
        let encoder = JSONEncoder()

        for item in series {
            try upsertSeriesRow(item, sourceID: sourceID, db: db)
        }

        try upsertVolumes(
            volumes,
            sourceID: sourceID,
            authorUpdate: volumeAuthorUpdate,
            serverReadStateUpdate: volumeServerReadStateUpdate,
            db: db
        )
        try upsertEditions(collectedEditions, encoder: encoder, db: db)

        if pruneMissing {
            let keptEditionIDs = Set(collectedEditions.map { $0.edition.id })
            let keptVolumeIDs = Set(volumes.map(\.id))

            let shouldPruneVolumesAndEditions = pruneVolumesOnlyForSeriesIDs.map { !$0.isEmpty } ?? true
            if shouldPruneVolumesAndEditions {
                let existingEditionRows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT e.id, v.seriesID
                    FROM editions e
                    INNER JOIN volumes v ON v.id = e.volumeID
                    WHERE v.sourceID = ?
                    """,
                    arguments: [sourceID]
                )
                for row in existingEditionRows {
                    let staleID: String = row["id"]
                    let seriesID: String = row["seriesID"]
                    if let prunable = pruneVolumesOnlyForSeriesIDs, !prunable.contains(seriesID) {
                        continue
                    }
                    if !keptEditionIDs.contains(staleID) {
                        try db.execute(sql: "DELETE FROM editions WHERE id = ?", arguments: [staleID])
                    }
                }

                let existingVolumeRows = try Row.fetchAll(
                    db,
                    sql: "SELECT id, seriesID FROM volumes WHERE sourceID = ?",
                    arguments: [sourceID]
                )
                for row in existingVolumeRows {
                    let staleID: String = row["id"]
                    let seriesID: String = row["seriesID"]
                    if let prunable = pruneVolumesOnlyForSeriesIDs, !prunable.contains(seriesID) {
                        continue
                    }
                    if !keptVolumeIDs.contains(staleID) {
                        try db.execute(sql: "DELETE FROM volumes WHERE id = ?", arguments: [staleID])
                    }
                }
            }

            let keptSeriesIDs = Set(series.map(\.id))
            let existingSeriesIDs = try String.fetchAll(
                db,
                sql: "SELECT id FROM series WHERE sourceID = ?",
                arguments: [sourceID]
            )
            for staleID in existingSeriesIDs where !keptSeriesIDs.contains(staleID) {
                try db.execute(sql: "DELETE FROM series WHERE id = ?", arguments: [staleID])
            }
        }
    }

    /// The servers that the volumes of a source are on, from their files and catalog listings.
    /// Returns `nil` when the source has no volumes with a server origin in the library yet.
    public func volumeServers(sourceID: String) throws -> Set<WebOrigin>? {
        try database.dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT v.id, e.id AS editionID, e.remoteURL
                FROM volumes v
                LEFT JOIN editions e ON e.volumeID = v.id AND e.editionKey = 'default'
                WHERE v.sourceID = ?
                """,
                arguments: [sourceID]
            )
            var origins: Set<WebOrigin> = []
            for row in rows {
                let id: String = row["id"]
                let editionID: String? = row["editionID"]
                let listing = editionID.map { String($0.dropLast(":default".count)) } ?? id
                if let remoteURL = (row["remoteURL"] as String?).flatMap(URL.init(string:)),
                   let origin = WebOrigin(remoteURL)
                {
                    origins.insert(origin)
                }
                if let origin = Self.listingOrigin(listing, sourceID: sourceID) {
                    origins.insert(origin)
                }
            }
            return origins.isEmpty ? nil : origins
        }
    }

    /// The servers in the IDs of a source's stored volumes. Empty when no ID holds an address. Unlike `volumeServers`, it
    /// leaves out servers that only hold the files.
    ///
    /// Nil when a stored volume was last listed on another server than its ID names. If the catalog lists the book on the
    /// first server again, a batch would not find it by that listing and would store it a second time, so the caller
    /// makes no batches then. A volume whose ID or listing holds no address does not count for this.
    public func volumeIDServers(sourceID: String) async throws -> Set<WebOrigin>? {
        let volumes = try await database.dbQueue.read { db in
            try Row.fetchAll(
                db,
                sql: """
                SELECT v.id, e.id AS editionID
                FROM volumes v
                LEFT JOIN editions e ON e.volumeID = v.id AND e.editionKey = 'default'
                WHERE v.sourceID = ?
                """,
                arguments: [sourceID]
            ).map { (id: $0["id"] as String, editionID: $0["editionID"] as String?) }
        }
        var servers: Set<WebOrigin> = []
        for (id, editionID) in volumes {
            guard let server = Self.volumeServer(ofVolumeID: id, sourceID: sourceID) else { continue }
            servers.insert(server)
            if let editionID,
               let lastServer = Self.listingOrigin(String(editionID.dropLast(":default".count)), sourceID: sourceID),
               lastServer != server
            {
                return nil
            }
        }
        return servers
    }

    /// The server in one volume's ID, or nil when that holds no address.
    public static func volumeServer(ofVolumeID id: String, sourceID: String) -> WebOrigin? {
        // A volume gets the ID of its listing, and keeps it when the listing changes.
        listingOrigin(id, sourceID: sourceID)
    }

    /// Adds and updates what a crawl of a source found.
    ///
    /// Runs off the caller's thread, in steps that let the rest of the app use the database in between.
    /// Once the task is cancelled it writes nothing more and throws `CancellationError`. Call
    /// `finishCompleteCrawl` after a complete crawl.
    ///
    /// An incomplete crawl can come across a volume without the list that says which series it is in, or in
    /// another list only. The volume then stays in the series it has. One that no refresh has found goes into the series
    /// that a crawl with `partial` finds it in all the same.
    ///
    /// An ID that holds an address changes with that of the server. A book that is in the library under another
    /// ID keeps that. `formerAddresses` are those the source had before, which tell the path its server was
    /// under. `servers` are those that the catalog has lists on. Volumes that turned out to be one book are left for
    /// `join`. A series gets a new ID, and takes its volumes and the direction chosen for it along. All of them do so in
    /// one step, before anything else is stored, and `seriesDidMove` is called after it.
    ///
    /// `partial` is for a crawl that read only what changed. Without it, the books that such a crawl left out would count as
    /// gone from their servers. It has to be a full crawl if `findsNewServer` says so.
    @discardableResult
    public func addCrawled(
        series: [Series],
        volumes: [Volume],
        sourceID: String,
        isComplete: Bool,
        partial: OPDSPartialCrawl? = nil,
        servers: Set<WebOrigin> = [],
        formerAddresses: [URL] = [],
        serversBeforeMove: Set<WebOrigin>? = nil,
        serverMoveIsConfirmed: Bool = false,
        libraries: [OPDSLibrary] = [],
        seriesLibraryIDs: [String: Set<String>] = [:],
        seriesDidMove: @MainActor () -> Void = {}
    ) async throws -> StoredCrawl {
        let moved = try await movedVolumes(
            among: volumes, series: series, sourceID: sourceID, isComplete: isComplete, partial: partial, servers: servers,
            formerAddresses: formerAddresses, serversBeforeMove: serversBeforeMove,
            serverMoveIsConfirmed: serverMoveIsConfirmed
        )
        let shouldDropAllOPDSLibraryDirections = moved.isOnAnotherServer
        let didMoveOrDropDirections =
            !moved.seriesToDropDirections.isEmpty || !moved.seriesIDs.isEmpty || shouldDropAllOPDSLibraryDirections
        if didMoveOrDropDirections || !libraries.isEmpty {
            try await database.dbQueue.write { db in
                try Task.checkCancellation()
                for id in moved.seriesToDropDirections.sorted() {
                    try db.deleteDirection(ofSeries: id, sourceID: sourceID)
                }
                if !moved.seriesIDs.isEmpty || shouldDropAllOPDSLibraryDirections {
                    let protectedTargets = try db.directionTargetsOfDownloadsWithoutVolume(sourceID: sourceID)
                    if shouldDropAllOPDSLibraryDirections {
                        try db.deleteAllOPDSLibraryDirections(sourceID: sourceID, protectedTargets: protectedTargets)
                    }
                    if !moved.seriesIDs.isEmpty {
                        for (oldID, newID) in moved.seriesIDs.sorted(by: { $0.key < $1.key }) {
                            try db.moveSeries(
                                from: oldID, to: newID, sourceID: sourceID, protectedTargets: protectedTargets
                            )
                        }
                    }
                }
                try Self.upsertOPDSLibraries(libraries, sourceID: sourceID, db: db)
                try Task.checkCancellation()
            }
            if didMoveOrDropDirections {
                await seriesDidMove()
            }
        }
        var stored = StoredCrawl(
            duplicates: moved.duplicates,
            recognisedExistingBook: moved.recognisedExistingBook
        )
        stored.idsByListing = try await addInSteps(
            series: series, volumes: volumes, sourceID: sourceID, isComplete: isComplete, isPartial: partial != nil,
            moved: moved, libraries: libraries, seriesLibraryIDs: seriesLibraryIDs
        )
        stored.volumeIDs = Set(stored.idsByListing.values)
        return stored
    }

    /// Adds and updates series of a first read that is still under way. Moves and joins nothing, and removes no series,
    /// volume or membership. Once the task is cancelled it writes nothing more and throws `CancellationError`.
    ///
    /// Like `addCrawled`, it drops the direction chosen for a single book that turns out to be in a series.
    ///
    /// A book that the library has stays in its series. Only the whole crawl can tell that it belongs in another, and
    /// which libraries a series is no longer in.
    public func addFirstReadBatch(
        series: [Series],
        volumes: [Volume],
        sourceID: String,
        libraries: [OPDSLibrary],
        seriesLibraryIDs: [String: Set<String>]
    ) async throws {
        if !libraries.isEmpty {
            try await database.dbQueue.write { db in
                try Task.checkCancellation()
                try Self.upsertOPDSLibraries(libraries, sourceID: sourceID, db: db)
                try Task.checkCancellation()
            }
        }
        _ = try await addInSteps(
            series: series, volumes: volumes, sourceID: sourceID, isComplete: false, moved: MovedVolumes(),
            libraries: libraries, seriesLibraryIDs: seriesLibraryIDs
        )
    }

    private static func upsertOPDSLibraries(_ libraries: [OPDSLibrary], sourceID: String, db: Database) throws {
        for library in libraries {
            try db.execute(
                sql: """
                INSERT INTO opds_libraries (id, sourceID, remoteKey, name, sortOrder)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    sourceID = excluded.sourceID,
                    remoteKey = excluded.remoteKey,
                    name = excluded.name,
                    sortOrder = excluded.sortOrder
                """,
                arguments: [library.id, sourceID, library.remoteKey, library.name, library.sortOrder]
            )
        }
    }

    /// Stores series with their volumes and their places in libraries, in steps of about 200 volumes, and returns the
    /// IDs that the volumes have in the library, by those that the crawl gave them. The rows of `libraries` have to be
    /// there already.
    private func addInSteps(
        series: [Series],
        volumes: [Volume],
        sourceID: String,
        isComplete: Bool,
        isPartial: Bool = false,
        moved: MovedVolumes,
        libraries: [OPDSLibrary],
        seriesLibraryIDs: [String: Set<String>]
    ) async throws -> [String: String] {
        var storedIDs: [String: String] = [:]
        let hasLibrarySnapshot = !libraries.isEmpty || !seriesLibraryIDs.isEmpty
        var prunedSeriesIDs: Set<String> = []
        let volumesBySeriesID = Dictionary(grouping: volumes, by: \.seriesID)
        var remaining = series[...]
        while !remaining.isEmpty {
            var step: [(series: Series, volumes: [Volume])] = []
            var volumeCount = 0
            while volumeCount < 200, let item = remaining.popFirst() {
                let itemVolumes = volumesBySeriesID[item.id] ?? []
                step.append((item, itemVolumes))
                volumeCount += max(1, itemVolumes.count)
            }
            let (ids, newlyPrunedSeriesIDs) = try await database.dbQueue.write { [step, prunedSeriesIDs] db in
                try Task.checkCancellation()
                var ids: [String: String] = [:]
                var newlyPrunedSeriesIDs: Set<String> = []
                let knownLibraryIDs: Set<String> = hasLibrarySnapshot
                    ? Set(try String.fetchAll(db, sql: "SELECT id FROM opds_libraries WHERE sourceID = ?", arguments: [sourceID]))
                    : []
                for (originalItem, volumes) in step {
                    let originalSeriesID = originalItem.id
                    var (item, volumes) = (originalItem, volumes)
                    for index in volumes.indices {
                        let listing = volumes[index].id
                        let id = try Self.storedID(listing: listing, moved: moved, db: db)
                        ids[listing] = id
                        volumes[index] = volumes[index].named(id)
                        if item.itemKind == .book {
                            item = item.standalone(
                                id: try db.standaloneSeriesID(volumeID: id, sourceID: sourceID), volumeID: id
                            )
                            volumes[index].seriesID = item.id
                        }
                    }
                    let storedSeriesIDs = try addCrawled(
                        item, volumes: volumes, sourceID: sourceID, isComplete: isComplete, isPartial: isPartial, db: db
                    )
                    if hasLibrarySnapshot {
                        let targetLibraryIDs = (seriesLibraryIDs[originalSeriesID] ?? []).intersection(knownLibraryIDs)
                        for targetSeriesID in storedSeriesIDs {
                            if isComplete,
                               !prunedSeriesIDs.contains(targetSeriesID),
                               newlyPrunedSeriesIDs.insert(targetSeriesID).inserted
                            {
                                if targetLibraryIDs.isEmpty {
                                    try db.execute(
                                        sql: "DELETE FROM opds_library_series WHERE sourceID = ? AND seriesID = ?",
                                        arguments: [sourceID, targetSeriesID]
                                    )
                                } else {
                                    let encodedLibraries = try Self.encodeJSONIDList(Array(targetLibraryIDs))
                                    try db.execute(
                                        sql: """
                                        DELETE FROM opds_library_series
                                        WHERE sourceID = ? AND seriesID = ?
                                          AND libraryID NOT IN (SELECT value FROM json_each(?))
                                        """,
                                        arguments: [sourceID, targetSeriesID, encodedLibraries]
                                    )
                                }
                            }
                            for libraryID in targetLibraryIDs {
                                try db.execute(
                                    sql: """
                                    INSERT OR IGNORE INTO opds_library_series (libraryID, seriesID, sourceID)
                                    VALUES (?, ?, ?)
                                    """,
                                    arguments: [libraryID, targetSeriesID, sourceID]
                                )
                            }
                        }
                    }
                }
                try Task.checkCancellation()
                return (ids, newlyPrunedSeriesIDs)
            }
            prunedSeriesIDs.formUnion(newlyPrunedSeriesIDs)
            storedIDs.merge(ids) { $1 }
        }
        return storedIDs
    }

    private struct StoredVolumeRow: Sendable {
        let id: String
        let seriesID: String
        let title: String
        let mediaKind: String
        let author: String?
        let volumeNumber: Double?
        let editionID: String?
        let remoteURL: String?
        let pageCount: Int?
        let seriesTitle: String?
        /// Whether a refresh has found it, and in the list of which series, if any.
        let isSighted: Bool
        let sightedAt: String?
    }

    private static func listingOrigin(_ listing: String, sourceID: String) -> WebOrigin? {
        let prefix = "\(sourceID):vol:"
        guard listing.hasPrefix(prefix) else { return nil }
        return URL(string: String(listing.dropFirst(prefix.count))).flatMap(WebOrigin.init)
    }

    /// Whether a crawl found books on a server that the library has none on, by their addresses.
    ///
    /// Only a crawl that read everything can tell whether other books moved there. Books that one of what changed stored there
    /// as new would show that server as one that was there beside the old, and then no later crawl would recognise the rest.
    public func findsNewServer(among volumes: [Volume], sourceID: String) async throws -> Bool {
        let found = Set(volumes.compactMap { volume -> WebOrigin? in
            guard let server = Self.listingOrigin(volume.id, sourceID: sourceID) else { return nil }
            // An identifier can look like an address too.
            if let file = volume.editions.first?.remoteURL, WebOrigin(file) != server { return nil }
            return server
        })
        guard !found.isEmpty else { return false }
        let listings = try await database.dbQueue.read { db in
            try String.fetchAll(
                db,
                sql: """
                SELECT COALESCE(e.id, v.id) FROM volumes v
                LEFT JOIN editions e ON e.volumeID = v.id AND e.editionKey = 'default'
                WHERE v.sourceID = ?
                """,
                arguments: [sourceID]
            )
        }
        return !found.isSubset(of: listings.lazy.compactMap { Self.listingOrigin($0, sourceID: sourceID) })
    }

    /// Finds the volumes of a crawl that the library has under another address, and the series whose addresses changed
    /// with them. Reads the database first and runs the comparison after releasing it.
    private func movedVolumes(
        among volumes: [Volume],
        series: [Series],
        sourceID: String,
        isComplete: Bool,
        partial: OPDSPartialCrawl?,
        servers: Set<WebOrigin>,
        formerAddresses: [URL],
        serversBeforeMove: Set<WebOrigin>?,
        serverMoveIsConfirmed: Bool
    ) async throws -> MovedVolumes {
        let (address, storedRows): (String?, [StoredVolumeRow]) = try await database.dbQueue.read { db in
            let address = try String.fetchOne(db, sql: "SELECT baseURL FROM sources WHERE id = ?", arguments: [sourceID])
            var storedRows: [StoredVolumeRow] = []
            let rows = try Row.fetchCursor(
                db,
                sql: """
                SELECT v.id, v.seriesID, v.title, v.mediaKind, v.author, v.volumeNumber, e.id AS editionID, e.remoteURL,
                    NULLIF(e.pageCount, 0) AS pageCount,
                    CASE s.itemKind WHEN 'series' THEN s.title END AS seriesTitle,
                    g.volumeID IS NOT NULL AS isSighted, g.address AS sightedAt
                FROM volumes v
                INNER JOIN series s ON s.id = v.seriesID
                LEFT JOIN editions e ON e.volumeID = v.id AND e.editionKey = 'default'
                LEFT JOIN opds_volume_sightings g ON g.volumeID = v.id
                WHERE v.sourceID = ?
                ORDER BY v.id
                """,
                arguments: [sourceID]
            )
            while let row = try rows.next() {
                storedRows.append(StoredVolumeRow(
                    id: row["id"],
                    seriesID: row["seriesID"],
                    title: row["title"],
                    mediaKind: row["mediaKind"],
                    author: row["author"],
                    volumeNumber: row["volumeNumber"],
                    editionID: row["editionID"],
                    remoteURL: row["remoteURL"],
                    pageCount: row["pageCount"],
                    seriesTitle: row["seriesTitle"],
                    isSighted: row["isSighted"],
                    sightedAt: row["sightedAt"]
                ))
            }
            return (address, storedRows)
        }
        guard !storedRows.isEmpty else { return MovedVolumes() }

        let crawledIDs = Set(volumes.map(\.id))
        let catalog = address.flatMap(URL.init(string:))
        var listedIDs: [String: String] = [:]
        var unlisted: [MovedVolumes.Book] = []
        var leftOut: [MovedVolumes.Book] = []
        // One can have its books in another series too, so that the crawl found all of them.
        var seriesLeftOut = partial?.idsOfOthers(sourceID: sourceID) ?? []
        var known: [String: (listing: String, seriesID: String)] = [:]
        var seriesBeforeMove: Set<String> = []
        var volumesBeforeMove: Set<String> = []
        var recognisedListedBook = false
        for row in storedRows {
            let listing = row.editionID.map { String($0.dropLast(":default".count)) } ?? row.id
            let file = row.remoteURL.flatMap(URL.init(string:))
            known[row.id] = (listing, row.seriesID)
            let isBeforeMove: Bool
            if let serversBeforeMove {
                let origins = [
                    file.flatMap(WebOrigin.init),
                    Self.listingOrigin(listing, sourceID: sourceID),
                ].compactMap { $0 }
                isBeforeMove = !origins.isEmpty && origins.allSatisfy { serversBeforeMove.contains($0) }
            } else {
                isBeforeMove = false
            }
            if isBeforeMove {
                seriesBeforeMove.insert(row.seriesID)
                volumesBeforeMove.insert(row.id)
            }
            if crawledIDs.contains(listing) {
                listedIDs[listing] = row.id
                if isBeforeMove {
                    recognisedListedBook = true
                }
            } else if let mediaKind = MediaKind(rawValue: row.mediaKind) {
                let book = MovedVolumes.Book(
                    listing: listing, id: row.id, title: row.title, mediaKind: mediaKind, author: row.author,
                    seriesTitle: row.seriesTitle, number: row.volumeNumber, pageCount: row.pageCount,
                    file: file
                )
                // Nothing tells in which series a book is that no refresh has found, so it can be in one left out.
                if let partial, !(row.isSighted && partial.shows(missingFrom: row.sightedAt)) {
                    leftOut.append(book)
                    seriesLeftOut.insert(row.seriesID)
                } else {
                    unlisted.append(book)
                }
            }
        }
        let seriesTitles = Dictionary(
            series.filter { $0.itemKind == .series }.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first }
        )
        let crawled = volumes.map { volume in
            MovedVolumes.Book(
                listing: volume.id, id: volume.id, title: volume.title, mediaKind: volume.mediaKind,
                author: volume.author, seriesTitle: seriesTitles[volume.seriesID], number: volume.volumeNumber,
                pageCount: volume.editions.first.flatMap { $0.pageCount == 0 ? nil : $0.pageCount },
                file: volume.editions.first?.remoteURL
            )
        }
        var moved = MovedVolumes(
            crawled: crawled, listedIDs: listedIDs, unlisted: unlisted, leftOut: leftOut, sourceID: sourceID, catalog: catalog,
            formerCatalogs: formerAddresses, servers: servers, isComplete: isComplete,
            serversBeforeMove: serversBeforeMove
        )
        if serversBeforeMove != nil {
            let recognisedMoved = moved.storedIDs.values.contains { volumesBeforeMove.contains($0) }
                || moved.duplicates.contains {
                    volumesBeforeMove.contains($0.otherID) || volumesBeforeMove.contains($0.listedID)
                }
            moved.recognisedExistingBook = recognisedListedBook || recognisedMoved
            if isComplete && !serverMoveIsConfirmed && !moved.recognisedExistingBook {
                moved.isOnAnotherServer = !volumesBeforeMove.isEmpty
                // Two servers can have different series of one title, or count theirs from 1.
                // Drop choices only for series that the library already had before the move.
                moved.seriesToDropDirections = Set(
                    series.filter { $0.itemKind == .series && seriesBeforeMove.contains($0.id) }.map(\.id)
                )
            }
        }
        if let catalog {
            moved.findSeries(
                of: volumes, listedIDs: listedIDs, known: known, leftOut: seriesLeftOut, sourceID: sourceID, catalog: catalog,
                formerCatalogs: formerAddresses
            )
        }
        return moved
    }

    /// The ID in the library of a volume that a crawl found.
    private static func storedID(listing: String, moved: MovedVolumes, db: Database) throws -> String {
        if let id = try db.listedVolumeID(listing) {
            return id
        }
        guard let id = moved.storedIDs[listing] else {
            return try db.freeVolumeID(for: listing)
        }
        // The catalog browser may have opened the book before the library had it under this address.
        if try db.freeVolumeID(for: listing) == listing {
            try db.moveReadingState(from: listing, to: id)
        }
        return id
    }

    /// Makes one volume of each two that are the same book, with the later place of the two and the entry of
    /// the one the catalog lists. A volume that is dropped must have no download any more.
    public func join(_ joins: [VolumeJoin]) throws {
        try database.dbQueue.write { db in
            for join in joins {
                let ids: StatementArguments = ["kept": join.keptID, "dropped": join.droppedID]
                let otherID = join.listedID == join.keptID ? join.droppedID : join.keptID
                guard let listedSeriesID = try db.seriesID(ofVolume: join.listedID),
                      let otherSeriesID = try db.seriesID(ofVolume: otherID),
                      let sourceID = try String.fetchOne(
                          db, sql: "SELECT sourceID FROM volumes WHERE id = ?", arguments: [join.listedID]
                      )
                else {
                    continue
                }
                if join.listedID == join.droppedID {
                    try db.execute(
                        sql: """
                        UPDATE volumes SET (seriesID, title, volumeNumber, volumeEnd, coverURL, mediaKind, author) = (
                            SELECT seriesID, title, volumeNumber, volumeEnd, coverURL, mediaKind, author
                            FROM volumes WHERE id = :dropped
                        ) WHERE id = :kept;
                        DELETE FROM editions WHERE volumeID = :kept;
                        UPDATE editions SET volumeID = :kept WHERE volumeID = :dropped;
                        UPDATE series SET standaloneVolumeID = :kept WHERE standaloneVolumeID = :dropped;
                        """,
                        arguments: ids
                    )
                }
                try db.moveReadingState(from: join.droppedID, to: join.keptID)
                try db.joinSightings(from: join.droppedID, to: join.keptID)
                try db.execute(sql: "DELETE FROM downloads WHERE volumeID = ?", arguments: [join.droppedID])
                try db.execute(sql: "DELETE FROM volumes WHERE id = ?", arguments: [join.droppedID])
                try joinDirections(ofSeries: otherSeriesID, with: listedSeriesID, sourceID: sourceID, db: db)
                if otherSeriesID != listedSeriesID {
                    let survivingSeriesID = try db.seriesID(ofVolume: join.keptID) ?? listedSeriesID
                    let droppedSeriesID = survivingSeriesID == listedSeriesID ? otherSeriesID : listedSeriesID
                    try db.execute(
                        sql: """
                        INSERT OR IGNORE INTO opds_library_series (libraryID, seriesID, sourceID)
                        SELECT libraryID, ?, sourceID
                        FROM opds_library_series
                        WHERE seriesID = ?
                        """,
                        arguments: [survivingSeriesID, droppedSeriesID]
                    )
                }
                for seriesID in [listedSeriesID, otherSeriesID] {
                    try db.execute(
                        sql: """
                        DELETE FROM series
                        WHERE id = ? AND NOT EXISTS (SELECT 1 FROM volumes WHERE volumes.seriesID = series.id)
                        """,
                        arguments: [seriesID]
                    )
                    try Self.recalculateSeriesCounts(seriesID: seriesID, db: db)
                }
            }
        }
    }

    /// Gives a book that was there twice and is in no series the direction chosen for either entry, first that of the
    /// one the catalog lists.
    private func joinDirections(ofSeries otherID: String, with listedID: String, sourceID: String, db: Database) throws {
        guard otherID != listedID else { return }
        let others = DirectionTarget(opdsSeriesID: otherID, sourceID: sourceID)
        let listed = DirectionTarget(opdsSeriesID: listedID, sourceID: sourceID)
        switch (others, listed) {
        case (.localTitle, .localTitle):
            try db.copyDirection(ofSeries: otherID, to: listedID, sourceID: sourceID)
            try db.deleteDirection(ofSeries: otherID, sourceID: sourceID)
        case (.localTitle, _):
            try db.deleteDirection(ofSeries: otherID, sourceID: sourceID)
        default:
            // A series goes on under the ID it has.
            break
        }
    }

    /// The IDs that a book has in the library, or would get there, which a feed lists as `listing`: that of its
    /// volume, and that of its series when it is the only one in it.
    public func ids(
        listedAs listing: String,
        title: String,
        sourceID: String
    ) throws -> (volume: String, standaloneSeries: String) {
        try database.dbQueue.read { db in
            let id = try db.listedVolumeID(listing) ?? db.freeVolumeID(for: listing, orVolumeTitled: title)
            return (id, try db.standaloneSeriesID(volumeID: id, sourceID: sourceID))
        }
    }

    /// Gives a book what the person left in it under `listing`, another ID that its server has for it, and recounts its
    /// series. What the book has already stays. Returns whether there was anything.
    ///
    /// Does nothing when a volume or a download has `listing`, because what is there belongs to that one.
    public func takeOverReadingState(listedAs listing: String, for volumeID: String) throws -> Bool {
        guard listing != volumeID else { return false }
        return try database.dbQueue.write { db in
            let isUnowned = try Bool.fetchOne(
                db,
                sql: """
                SELECT NOT EXISTS (SELECT 1 FROM volumes WHERE id = :listing)
                    AND NOT EXISTS (SELECT 1 FROM editions WHERE id = :listing || ':default')
                    AND NOT EXISTS (SELECT 1 FROM downloads WHERE volumeID = :listing)
                    AND (EXISTS (SELECT 1 FROM reading_progress WHERE volumeID = :listing)
                        OR EXISTS (SELECT 1 FROM regroup_breakpoints WHERE volumeID = :listing)
                        OR EXISTS (SELECT 1 FROM landscape_pages WHERE volumeID = :listing))
                """,
                arguments: ["listing": listing]
            )
            guard isUnowned == true else { return false }
            try db.moveReadingState(from: listing, to: volumeID, keepsExisting: true)
            if let seriesID = try db.seriesID(ofVolume: volumeID) {
                try Self.recalculateSeriesCounts(seriesID: seriesID, db: db)
            }
            return true
        }
    }

    /// Whether the library has the book that a feed lists as `listing`.
    public func hasVolume(listedAs listing: String) throws -> Bool {
        try database.dbQueue.read { try $0.listedVolumeID(listing) != nil }
    }

    /// The series of each book that a feed lists as one of `listings` and the library has, by its listing.
    public func seriesIDs(ofListings listings: [String], sourceID: String) async throws -> [String: String] {
        try await database.dbQueue.read { db in
            var seriesIDs: [String: String] = [:]
            for listing in listings {
                guard let id = try db.listedVolumeID(listing) else { continue }
                seriesIDs[listing] = try String.fetchOne(
                    db, sql: "SELECT seriesID FROM volumes WHERE id = ? AND sourceID = ?", arguments: [id, sourceID]
                )
            }
            return seriesIDs
        }
    }

    /// Stores how an edition is streamed. Does nothing when the library has the book at another address by now.
    public func updateStream(of edition: Edition) throws {
        let streamData = try edition.streamMetadata.map { try JSONEncoder().encode($0) }
        try database.dbQueue.write { db in
            try db.execute(
                sql: "UPDATE editions SET pageCount = ?, streamMetadata = ? WHERE id = ?",
                arguments: [edition.pageCount, streamData, edition.id]
            )
        }
    }

    private func addCrawled(
        _ item: Series,
        volumes: [Volume],
        sourceID: String,
        isComplete: Bool,
        isPartial: Bool,
        db: Database
    ) throws -> Set<String> {
        var volumes = volumes
        var seriesLeft: Set<String> = []
        if !isComplete {
            for index in volumes.indices {
                let id = volumes[index].id
                guard let present = try db.seriesID(ofVolume: id), present != item.id else { continue }
                // The series of a book that was only opened is no more than the feed said that it was opened from, and that
                // can have named none. The next complete crawl can be a week away.
                if isPartial, item.itemKind == .series, try !db.hasSighting(ofVolume: id) {
                    seriesLeft.insert(present)
                } else {
                    volumes[index].seriesID = present
                }
            }
        }
        if item.itemKind == .series {
            // A direction chosen for a single book is not one for the series it turns out to be in.
            for volume in volumes where volume.seriesID == item.id {
                let titleID = try db.standaloneSeriesID(volumeID: volume.id, sourceID: sourceID)
                try db.deleteDirection(ofSeries: titleID, sourceID: sourceID)
            }
        }
        if volumes.contains(where: { $0.seriesID == item.id }) {
            try upsertSeriesRow(item, sourceID: sourceID, db: db)
        }
        try upsertVolumes(volumes, sourceID: sourceID, db: db)
        let editions = Self.collectEditions(from: volumes, explicitEditions: [])
        try upsertEditions(editions, encoder: JSONEncoder(), db: db)
        for id in seriesLeft {
            try db.execute(
                sql: """
                DELETE FROM series
                WHERE id = ? AND NOT EXISTS (SELECT 1 FROM volumes WHERE volumes.seriesID = series.id)
                """,
                arguments: [id]
            )
            try Self.recalculateSeriesCounts(seriesID: id, db: db)
        }
        // The crawl counts only the volumes it found itself.
        try Self.recalculateSeriesCounts(seriesID: item.id, db: db)
        return Set(volumes.map(\.seriesID))
    }

    /// The stored volumes of a source that a crawl did not find. Runs off the caller's thread.
    public func missingVolumeIDs(sourceID: String, foundVolumeIDs: Set<String>) async throws -> [String] {
        try await database.dbQueue.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM volumes WHERE sourceID = ?", arguments: [sourceID])
                .filter { !foundVolumeIDs.contains($0) }
        }
    }

    /// For a row of `volumes`: whether the person has it neither downloaded, nor downloading, nor read in.
    static let isNotInUse = """
        NOT EXISTS (
            SELECT 1 FROM downloads WHERE downloads.volumeID = volumes.id AND stateKind != 'remote'
        )
        AND NOT EXISTS (
            SELECT 1
            FROM (SELECT *, CAST(bookLocator AS TEXT) AS locator FROM reading_progress) progress
            WHERE progress.volumeID = volumes.id AND (
                isCompleted OR pageIndex > 0 OR CASE WHEN json_valid(locator) THEN
                    json_extract(locator, '$.chapterIndex') > 0
                    OR json_extract(locator, '$.chapterProgress') > 0
                    OR json_extract(locator, '$.bookProgress') > 0
                END
            )
        )
        """

    /// Removes what complete crawls, or the server itself, have shown to be gone from a source.
    ///
    /// Of `goneVolumeIDs` those stay that the person has downloaded, is downloading, has read in or has
    /// open. Marking a volume as unread puts its progress back to the start, which then no longer counts. The
    /// direction chosen for a series goes with its last volume. The series whose lists had a volume that goes are to be
    /// read again.
    /// Without `crawledLibraryIDs` and `crawledSeriesIDs` nothing else goes but the series that this leaves empty, because
    /// a crawl that did not read everything cannot tell of the others. With them, the directions of libraries that are not
    /// stored go too, as a source has them that was browsed live, unless the crawl found no series: it shows nothing then.
    /// Call it on the main actor, where nothing can start a download or open a volume between reading
    /// `openVolumeIDs` and the deletion.
    public func finishCompleteCrawl(
        sourceID: String,
        goneVolumeIDs: [String],
        openVolumeIDs: Set<String>,
        crawledLibraryIDs: Set<String>? = nil,
        crawledSeriesIDs: Set<String>? = nil
    ) throws {
        let encoder = JSONEncoder()
        let gone = String(decoding: try encoder.encode(goneVolumeIDs.filter { !openVolumeIDs.contains($0) }), as: UTF8.self)
        let encodedCrawledLibraries = try crawledLibraryIDs.map { try Self.encodeJSONIDList(Array($0)) }
        let encodedCrawledSeries = try crawledSeriesIDs.map { try Self.encodeJSONIDList(Array($0)) }
        try database.dbQueue.write { db in
            let goneRows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, seriesID FROM volumes
                WHERE sourceID = ? AND id IN (SELECT value FROM json_each(?))
                    AND \(Self.isNotInUse)
                """,
                arguments: [sourceID, gone]
            )
            let seriesIDsOfGone = Set(goneRows.map { $0["seriesID"] as String })
            try db.deleteOPDSVolumes(Self.encodeJSONIDList(goneRows.map { $0["id"] }), sourceID: sourceID)

            // A series also empties when its volumes move to another one. It can come back then, and has its direction.
            let emptySeriesIDs = try String.fetchAll(
                db,
                sql: """
                DELETE FROM series
                WHERE sourceID = :source AND (:all OR id IN (SELECT value FROM json_each(:gone)))
                    AND NOT EXISTS (SELECT 1 FROM volumes WHERE volumes.seriesID = series.id)
                RETURNING id
                """,
                arguments: [
                    "source": sourceID, "all": crawledSeriesIDs != nil,
                    "gone": try Self.encodeJSONIDList(Array(seriesIDsOfGone)),
                ]
            )
            let emptySeriesOfGone = emptySeriesIDs.filter { seriesIDsOfGone.contains($0) }
            try db.deleteDirections(ofRemovedSeries: emptySeriesOfGone, sourceID: sourceID)
            let changedSeriesIDs = try String.fetchAll(
                db,
                sql: """
                SELECT id FROM series
                WHERE sourceID = ? AND volumeCount != (SELECT COUNT(*) FROM volumes WHERE volumes.seriesID = series.id)
                """,
                arguments: [sourceID]
            )
            for id in changedSeriesIDs {
                try Self.recalculateSeriesCounts(seriesID: id, db: db)
            }
            if let encodedCrawledLibraries {
                if let encodedCrawledSeries, !(crawledSeriesIDs?.isEmpty ?? true) {
                    try db.execute(
                        sql: """
                        DELETE FROM opds_library_series
                        WHERE sourceID = ?
                          AND seriesID IN (SELECT value FROM json_each(?))
                          AND libraryID NOT IN (SELECT value FROM json_each(?))
                        """,
                        arguments: [sourceID, encodedCrawledSeries, encodedCrawledLibraries]
                    )
                }
                var goneRemoteKeys = try String.fetchAll(
                    db,
                    sql: """
                    DELETE FROM opds_libraries
                    WHERE sourceID = ?
                      AND id NOT IN (SELECT value FROM json_each(?))
                      AND NOT EXISTS (
                          SELECT 1 FROM opds_library_series ols WHERE ols.libraryID = opds_libraries.id
                      )
                    RETURNING remoteKey
                    """,
                    arguments: [sourceID, encodedCrawledLibraries]
                )
                if crawledSeriesIDs?.isEmpty == false {
                    goneRemoteKeys += try db.keysOfMissingOPDSLibrariesWithDirection(sourceID: sourceID)
                }
                if !goneRemoteKeys.isEmpty {
                    let protectedTargets = try db.directionTargetsOfDownloadsWithoutVolume(sourceID: sourceID)
                    for remoteKey in goneRemoteKeys where !protectedTargets.contains(.localLibrary(remoteKey)) {
                        try db.deleteDirection(ofOPDSLibrary: remoteKey, sourceID: sourceID)
                    }
                }
            }
        }
    }

    /// Upserts Taiyaku server libraries and their series/volume membership tables for `sourceID`.
    ///
    /// Surviving `taiyaku_libraries` rows are updated in place via `ON CONFLICT(id) DO UPDATE`
    /// so existing `taiyaku_library_volumes` rows are not cascade-wiped. Stale volume
    /// memberships are pruned only for `pruneVolumeMembershipsForSeriesIDs` (or across the
    /// whole source when `nil`), plus any orphaned `volumeID`s. The source is left with no groups.
    public func upsertTaiyakuLibraries(
        sourceID: String,
        libraries: [TaiyakuLibrary],
        seriesMemberships: [TaiyakuLibrarySeriesMembership],
        volumeMemberships: [TaiyakuLibraryVolumeMembership],
        pruneVolumeMembershipsForSeriesIDs: Set<String>? = nil
    ) throws {
        try database.dbQueue.write { db in
            try upsertTaiyakuLibraries(
                sourceID: sourceID,
                libraries: libraries,
                seriesMemberships: seriesMemberships,
                volumeMemberships: volumeMemberships,
                pruneVolumeMembershipsForSeriesIDs: pruneVolumeMembershipsForSeriesIDs,
                groups: [],
                groupSeries: [],
                keepsStoredArrangement: false,
                db: db
            )
        }
    }

    private func upsertTaiyakuLibraries(
        sourceID: String,
        libraries: [TaiyakuLibrary],
        seriesMemberships: [TaiyakuLibrarySeriesMembership],
        volumeMemberships: [TaiyakuLibraryVolumeMembership],
        pruneVolumeMembershipsForSeriesIDs: Set<String>?,
        groups: [TaiyakuLibraryGroup],
        groupSeries: [TaiyakuGroupSeriesMembership],
        keepsStoredArrangement: Bool,
        db: Database
    ) throws {
        let keptLibraryIDs = Set(libraries.map(\.id))
        if keepsStoredArrangement {
            try Self.closeUpGroupPositions(sourceID: sourceID, keeping: keptLibraryIDs, db: db)
        }
        let existingLibraryIDs = try String.fetchAll(
            db,
            sql: "SELECT id FROM taiyaku_libraries WHERE sourceID = ?",
            arguments: [sourceID]
        )
        for staleID in existingLibraryIDs where !keptLibraryIDs.contains(staleID) {
            try db.execute(sql: "DELETE FROM taiyaku_libraries WHERE id = ?", arguments: [staleID])
        }

        // When the stored places stay, only a library new to the store is given one: after the rest, in no group.
        let placeAssignments: String
        let firstSortOrder: Int
        let placeableGroupIDs: Set<String>
        if keepsStoredArrangement {
            placeAssignments = ""
            firstSortOrder = try Int.fetchOne(
                db,
                sql: "SELECT MAX(sortOrder) + 1 FROM taiyaku_libraries WHERE sourceID = ?",
                arguments: [sourceID]
            ) ?? 0
            placeableGroupIDs = []
        } else {
            try Self.replaceLibraryGroups(groups, sourceID: sourceID, db: db)
            placeAssignments = ", sortOrder = excluded.sortOrder, groupID = excluded.groupID"
            firstSortOrder = 0
            placeableGroupIDs = Set(groups.map(\.id))
        }
        for library in libraries {
            try db.execute(
                sql: """
                INSERT INTO taiyaku_libraries (id, sourceID, remoteID, name, scanned, sortOrder, groupID)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    sourceID = excluded.sourceID,
                    remoteID = excluded.remoteID,
                    name = excluded.name,
                    scanned = excluded.scanned\(placeAssignments)
                """,
                arguments: [
                    library.id,
                    sourceID,
                    library.remoteID,
                    library.name,
                    library.scanned,
                    firstSortOrder + library.sortOrder,
                    library.groupID.flatMap { placeableGroupIDs.contains($0) ? $0 : nil },
                ]
            )
        }
        if !keepsStoredArrangement {
            try db.execute(sql: "DELETE FROM taiyaku_group_series WHERE sourceID = ?", arguments: [sourceID])
            try Self.insertGroupSeries(
                groupSeries.filter { placeableGroupIDs.contains($0.groupID) },
                sourceID: sourceID,
                db: db
            )
        }

        try db.execute(
            sql: "DELETE FROM taiyaku_library_series WHERE sourceID = ?",
            arguments: [sourceID]
        )
        for membership in seriesMemberships {
            try db.execute(
                sql: """
                INSERT INTO taiyaku_library_series (
                    libraryID, seriesID, sourceID, coverURL, volumeCount, editionCount, unreadCount, sortOrder, author,
                    addedOrder, finishedCount
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(libraryID, seriesID) DO UPDATE SET
                    sourceID = excluded.sourceID,
                    coverURL = excluded.coverURL,
                    volumeCount = excluded.volumeCount,
                    editionCount = excluded.editionCount,
                    unreadCount = excluded.unreadCount,
                    sortOrder = excluded.sortOrder,
                    author = excluded.author,
                    addedOrder = excluded.addedOrder,
                    finishedCount = excluded.finishedCount
                """,
                arguments: [
                    membership.libraryID,
                    membership.seriesID,
                    sourceID,
                    membership.coverURL?.absoluteString,
                    membership.volumeCount,
                    membership.editionCount,
                    membership.unreadCount,
                    membership.sortOrder,
                    membership.author,
                    membership.addedOrder,
                    membership.finishedCount,
                ]
            )
        }

        for membership in volumeMemberships {
            try Self.upsertLibraryVolumeMembership(
                libraryID: membership.libraryID,
                volumeID: membership.volumeID,
                sourceID: sourceID,
                authorProjection: membership.authorProjection,
                db: db
            )
        }

        let keptVolumePairs = Set(volumeMemberships.map { "\($0.libraryID)\0\($0.volumeID)" })
        let existingVolumeMembershipRows = try Row.fetchAll(
            db,
            sql: """
            SELECT lv.libraryID, lv.volumeID, v.seriesID, ls.seriesID AS memberSeriesID
            FROM taiyaku_library_volumes lv
            LEFT JOIN volumes v ON v.id = lv.volumeID
            LEFT JOIN taiyaku_library_series ls
                ON ls.libraryID = lv.libraryID AND ls.seriesID = v.seriesID
            WHERE lv.sourceID = ?
            """,
            arguments: [sourceID]
        )
        for row in existingVolumeMembershipRows {
            let libraryID: String = row["libraryID"]
            let volumeID: String = row["volumeID"]
            let seriesID: String? = row["seriesID"]
            let memberSeriesID: String? = row["memberSeriesID"]

            let shouldPrune: Bool
            if let seriesID, memberSeriesID != nil {
                if let prunableSeriesIDs = pruneVolumeMembershipsForSeriesIDs {
                    shouldPrune = prunableSeriesIDs.contains(seriesID)
                } else {
                    shouldPrune = true
                }
            } else {
                shouldPrune = true
            }

            if shouldPrune && !keptVolumePairs.contains("\(libraryID)\0\(volumeID)") {
                try db.execute(
                    sql: "DELETE FROM taiyaku_library_volumes WHERE libraryID = ? AND volumeID = ?",
                    arguments: [libraryID, volumeID]
                )
            }
        }
    }

    /// Stores an account's arrangement over the libraries of `sourceID`, and returns the ids of the
    /// stored groups whose set of libraries it changed, new groups included: their stored series no
    /// longer match.
    ///
    /// A library the store lacks is skipped, and a stored library that `items` does not place goes
    /// last, in no group.
    public func storeLibraryArrangement(_ items: [LibraryArrangementItem], sourceID: String) throws -> Set<String> {
        return try database.dbQueue.write { db in
            let libraries = try Self.fetchTaiyakuLibraries(sourceID: sourceID, db: db)
            let rows = LibraryArrangementRows(
                items: items,
                sourceID: sourceID,
                knownLibraries: Set(libraries.map(\.remoteID))
            )
            let before = try Self.fetchLibraryIDsByGroup(sourceID: sourceID, db: db)
            try Self.replaceLibraryGroups(rows.groups, sourceID: sourceID, db: db)
            var nextSortOrder = (rows.places.values.map(\.sortOrder).max() ?? -1) + 1
            for library in libraries {
                let place: LibraryArrangementRows.Place
                if let listed = rows.places[library.remoteID] {
                    place = listed
                } else {
                    place = LibraryArrangementRows.Place(groupID: nil, sortOrder: nextSortOrder)
                    nextSortOrder += 1
                }
                try db.execute(
                    sql: "UPDATE taiyaku_libraries SET groupID = ?, sortOrder = ? WHERE id = ?",
                    arguments: [place.groupID, place.sortOrder, library.id]
                )
            }
            let after = try Self.fetchLibraryIDsByGroup(sourceID: sourceID, db: db)
            return Set(after.keys.filter { after[$0] != before[$0] })
        }
    }

    /// Replaces the stored series of `groupIDs` with `memberships`, leaving other groups alone and
    /// skipping a group the store lacks. Throws `CancellationError` without committing when
    /// `shouldWrite` returns `false` or `sourceID` is no longer present in `sources`.
    ///
    /// Of `series`, only those the store lacks are written: a group's grid carries the group's
    /// counts, and a stored series has those of the whole source.
    public func replaceGroupSeries(
        sourceID: String,
        groupIDs: Set<String>,
        series: [Series],
        memberships: [TaiyakuGroupSeriesMembership],
        shouldWrite: @escaping @Sendable () -> Bool
    ) async throws {
        try await database.dbQueue.write { db in
            try Self.verifySourceWritable(sourceID: sourceID, shouldWrite: shouldWrite, db: db)
            let storedGroupIDs = groupIDs.intersection(
                try Self.fetchTaiyakuLibraryGroups(sourceID: sourceID, db: db).map(\.id)
            )
            let storedSeriesIDs = Set(try String.fetchAll(
                db,
                sql: "SELECT id FROM series WHERE sourceID = ?",
                arguments: [sourceID]
            ))
            for item in series where !storedSeriesIDs.contains(item.id) {
                try upsertSeriesRow(item, sourceID: sourceID, db: db)
            }
            for groupID in storedGroupIDs {
                try db.execute(sql: "DELETE FROM taiyaku_group_series WHERE groupID = ?", arguments: [groupID])
            }
            try Self.insertGroupSeries(
                memberships.filter { storedGroupIDs.contains($0.groupID) },
                sourceID: sourceID,
                db: db
            )
            if !shouldWrite() {
                throw CancellationError()
            }
        }
    }

    /// Deletes the groups of `sourceID` and their series. Their libraries stay, in no group.
    public func clearLibraryGroups(sourceID: String) throws {
        try database.dbQueue.write { db in
            try Self.replaceLibraryGroups([], sourceID: sourceID, db: db)
        }
    }

    /// Makes `groups` the only groups of `sourceID`. A group that stays keeps its series and libraries.
    private static func replaceLibraryGroups(
        _ groups: [TaiyakuLibraryGroup],
        sourceID: String,
        db: Database
    ) throws {
        let keptIDs = Set(groups.map(\.id))
        for stored in try fetchTaiyakuLibraryGroups(sourceID: sourceID, db: db) where !keptIDs.contains(stored.id) {
            try db.execute(sql: "DELETE FROM taiyaku_library_groups WHERE id = ?", arguments: [stored.id])
        }
        for group in groups {
            try db.execute(
                sql: """
                INSERT INTO taiyaku_library_groups (id, sourceID, remoteID, name, position)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    name = excluded.name,
                    position = excluded.position
                """,
                arguments: [group.id, sourceID, group.remoteID, group.name, group.position]
            )
        }
    }

    /// Moves each stored group up past the top-level libraries outside `keptLibraryIDs`. Call it
    /// while those are still stored: once they are gone, the layout fills their positions with the
    /// libraries from below.
    private static func closeUpGroupPositions(
        sourceID: String,
        keeping keptLibraryIDs: Set<String>,
        db: Database
    ) throws {
        let remaining = TaiyakuLibraryLayout.entries(
            libraries: try fetchTaiyakuLibraries(sourceID: sourceID, db: db),
            groups: try fetchTaiyakuLibraryGroups(sourceID: sourceID, db: db),
            keepingEmptyGroups: true
        ).filter { entry in
            if case .library(let library) = entry { return keptLibraryIDs.contains(library.id) }
            return true
        }
        for (position, entry) in remaining.enumerated() {
            if case .group(let group, _) = entry {
                try db.execute(
                    sql: "UPDATE taiyaku_library_groups SET position = ? WHERE id = ?",
                    arguments: [position, group.id]
                )
            }
        }
    }

    private static func insertGroupSeries(
        _ memberships: [TaiyakuGroupSeriesMembership],
        sourceID: String,
        db: Database
    ) throws {
        for membership in memberships {
            try db.execute(
                sql: """
                INSERT OR REPLACE INTO taiyaku_group_series (
                    groupID, seriesID, sourceID, coverURL, volumeCount, editionCount, unreadCount, sortOrder, author,
                    addedOrder, finishedCount
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [
                    membership.groupID,
                    membership.seriesID,
                    sourceID,
                    membership.coverURL?.absoluteString,
                    membership.volumeCount,
                    membership.editionCount,
                    membership.unreadCount,
                    membership.sortOrder,
                    membership.author,
                    membership.addedOrder,
                    membership.finishedCount,
                ]
            )
        }
    }

    /// The libraries of each stored group, an empty group's included.
    private static func fetchLibraryIDsByGroup(sourceID: String, db: Database) throws -> [String: Set<String>] {
        var result: [String: Set<String>] = [:]
        for group in try fetchTaiyakuLibraryGroups(sourceID: sourceID, db: db) {
            result[group.id] = []
        }
        for library in try fetchTaiyakuLibraries(sourceID: sourceID, db: db) {
            if let groupID = library.groupID {
                result[groupID, default: []].insert(library.id)
            }
        }
        return result
    }

    /// Upserts on-demand series detail (series metadata, volumes, and editions).
    ///
    /// When `taiyakuLibraryID` is `nil`, replaces stale volumes and editions for `series.id`
    /// globally. When `taiyakuLibraryID` is provided, updates `series.title` (and `coverURL`
    /// and `author` only when currently `NULL`), updates the `(taiyakuLibraryID, series.id)` projection in
    /// `taiyaku_library_series`, upserts returned volumes and editions without deleting volumes
    /// or editions belonging to sibling libraries, and replaces the memberships and their author
    /// projections for `(taiyakuLibraryID, series.id)`. Existing global volume authors are preserved.
    public func upsertSeriesDetail(
        sourceID: String,
        series: Series,
        volumes: [Volume],
        editions: [Edition] = [],
        taiyakuLibraryID: String? = nil
    ) throws {
        try database.dbQueue.write { db in
            try upsertSeriesDetail(
                sourceID: sourceID,
                series: series,
                volumes: volumes,
                editions: editions,
                taiyakuLibraryID: taiyakuLibraryID,
                db: db
            )
        }
    }

    /// Off-main-actor variant of `upsertSeriesDetail` guarded against mid-write source edits or deletions.
    public func upsertSeriesDetailAsync(
        sourceID: String,
        series: Series,
        volumes: [Volume],
        editions: [Edition] = [],
        taiyakuLibraryID: String? = nil,
        shouldWrite: (@Sendable () -> Bool)? = nil
    ) async throws {
        try await database.dbQueue.write { db in
            try Self.verifySourceWritable(sourceID: sourceID, shouldWrite: shouldWrite, db: db)
            try upsertSeriesDetail(
                sourceID: sourceID,
                series: series,
                volumes: volumes,
                editions: editions,
                taiyakuLibraryID: taiyakuLibraryID,
                db: db
            )
            if let shouldWrite, !shouldWrite() {
                throw CancellationError()
            }
        }
    }

    /// Stores a series' detail from each of several libraries in one transaction, forgets what is stored
    /// for the series of each library in `absent`, which answered that it does not hold it, then counts
    /// the tiles of the groups of the libraries in `details` again. Throws `CancellationError` without
    /// committing when `shouldWrite` returns `false` or `sourceID` is no longer present in `sources`.
    public func upsertSeriesDetails(
        sourceID: String,
        details: [(libraryID: String, series: Series, volumes: [Volume], editions: [Edition])],
        absent: [(libraryID: String, seriesID: String)] = [],
        shouldWrite: @escaping @Sendable () -> Bool
    ) async throws {
        try await database.dbQueue.write { db in
            try Self.verifySourceWritable(sourceID: sourceID, shouldWrite: shouldWrite, db: db)
            for detail in details {
                try upsertSeriesDetail(
                    sourceID: sourceID,
                    series: detail.series,
                    volumes: detail.volumes,
                    editions: detail.editions,
                    taiyakuLibraryID: detail.libraryID,
                    db: db
                )
            }
            // A library's stored rows would go on counting its volumes in the group, at this load and at
            // every later mark.
            for (libraryID, seriesID) in absent {
                try db.execute(
                    sql: "DELETE FROM taiyaku_library_series WHERE libraryID = ? AND seriesID = ?",
                    arguments: [libraryID, seriesID]
                )
                try db.execute(
                    sql: """
                    DELETE FROM taiyaku_library_volumes
                    WHERE libraryID = ? AND volumeID IN (SELECT id FROM volumes WHERE seriesID = ?)
                    """,
                    arguments: [libraryID, seriesID]
                )
            }
            // Another group's stored volumes may be older than the server's counts for its tile.
            let groupIDs = try String.fetchSet(
                db,
                sql: """
                SELECT groupID FROM taiyaku_libraries
                WHERE id IN (SELECT value FROM json_each(?)) AND groupID IS NOT NULL
                """,
                arguments: [try Self.encodeJSONIDList(details.map(\.libraryID))]
            )
            for seriesID in Set(details.map(\.series.id)) {
                for groupID in groupIDs {
                    try Self.recalculateGroupCounts(
                        seriesID: seriesID, groupID: groupID, claimsAreFresh: true, db: db
                    )
                }
            }
            if !shouldWrite() {
                throw CancellationError()
            }
        }
    }

    private func upsertSeriesDetail(
        sourceID: String,
        series: Series,
        volumes: [Volume],
        editions: [Edition],
        taiyakuLibraryID: String?,
        db: Database
    ) throws {
        let collectedEditions = Self.collectEditions(from: volumes, explicitEditions: editions)
        let encoder = JSONEncoder()
        let keptVolumeIDs = Set(volumes.map(\.id))
        let keptEditionIDs = Set(collectedEditions.map { $0.edition.id })

        if let taiyakuLibraryID {
            try db.execute(
                sql: """
                INSERT INTO series (
                    id, sourceID, title, coverURL, volumeCount, unreadCount, updatedAt,
                    itemKind, editionCount, standaloneVolumeID, author, addedOrder, finishedCount
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    title = excluded.title,
                    coverURL = COALESCE(series.coverURL, excluded.coverURL),
                    author = COALESCE(series.author, excluded.author),
                    addedOrder = COALESCE(excluded.addedOrder, series.addedOrder),
                    finishedCount = COALESCE(series.finishedCount, excluded.finishedCount)
                """,
                arguments: [
                    series.id,
                    sourceID,
                    series.title,
                    series.coverURL?.absoluteString,
                    series.volumeCount,
                    series.unreadCount,
                    series.updatedAt.timeIntervalSince1970,
                    series.itemKind.rawValue,
                    series.editionCount,
                    series.standaloneVolumeID,
                    series.author,
                    series.addedOrder,
                    series.finishedCount,
                ]
            )

            try db.execute(
                sql: """
                INSERT INTO taiyaku_library_series (
                    libraryID, seriesID, sourceID, coverURL, volumeCount, editionCount, unreadCount, sortOrder, author,
                    addedOrder, finishedCount
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?)
                ON CONFLICT(libraryID, seriesID) DO UPDATE SET
                    sourceID = excluded.sourceID,
                    coverURL = excluded.coverURL,
                    volumeCount = excluded.volumeCount,
                    editionCount = excluded.editionCount,
                    unreadCount = excluded.unreadCount,
                    author = COALESCE(excluded.author, taiyaku_library_series.author),
                    addedOrder = COALESCE(excluded.addedOrder, taiyaku_library_series.addedOrder),
                    finishedCount = excluded.finishedCount
                """,
                arguments: [
                    taiyakuLibraryID,
                    series.id,
                    sourceID,
                    series.coverURL?.absoluteString,
                    series.volumeCount,
                    series.editionCount,
                    series.unreadCount,
                    series.author,
                    series.addedOrder,
                    series.finishedCount,
                ]
            )

            try upsertVolumes(
                volumes,
                sourceID: sourceID,
                authorUpdate: .preserveExisting,
                serverReadStateUpdate: .replaceFromServer,
                db: db
            )
            try upsertEditions(collectedEditions, encoder: encoder, db: db)

            try db.execute(
                sql: """
                DELETE FROM taiyaku_library_volumes
                WHERE libraryID = ?
                  AND volumeID IN (SELECT id FROM volumes WHERE seriesID = ?)
                """,
                arguments: [taiyakuLibraryID, series.id]
            )
            for volume in volumes {
                try Self.upsertLibraryVolumeMembership(
                    libraryID: taiyakuLibraryID,
                    volumeID: volume.id,
                    sourceID: sourceID,
                    authorProjection: .init(volume.author),
                    db: db
                )
            }
        } else {
            try upsertSeriesRow(series, sourceID: sourceID, preserveUpdatedAtOnConflict: true, db: db)
            try upsertVolumes(
                volumes,
                sourceID: sourceID,
                serverReadStateUpdate: .replaceFromServer,
                db: db
            )
            try upsertEditions(collectedEditions, encoder: encoder, db: db)

            let existingEditionIDs = try String.fetchAll(
                db,
                sql: """
                SELECT e.id
                FROM editions e
                INNER JOIN volumes v ON v.id = e.volumeID
                WHERE v.sourceID = ? AND v.seriesID = ?
                """,
                arguments: [sourceID, series.id]
            )
            for staleID in existingEditionIDs where !keptEditionIDs.contains(staleID) {
                try db.execute(sql: "DELETE FROM editions WHERE id = ?", arguments: [staleID])
            }

            let existingVolumeIDs = try String.fetchAll(
                db,
                sql: "SELECT id FROM volumes WHERE sourceID = ? AND seriesID = ?",
                arguments: [sourceID, series.id]
            )
            for staleID in existingVolumeIDs where !keptVolumeIDs.contains(staleID) {
                try db.execute(sql: "DELETE FROM volumes WHERE id = ?", arguments: [staleID])
            }
        }
        try Self.overtakeServerContinue(contradictedBy: volumes, db: db)
    }

    /// Fetches synced Taiyaku server libraries, optionally filtered by `sourceID`.
    public func fetchTaiyakuLibraries(sourceID: String? = nil) throws -> [TaiyakuLibrary] {
        try database.dbQueue.read { db in
            try Self.fetchTaiyakuLibraries(sourceID: sourceID, db: db)
        }
    }

    private static func fetchTaiyakuLibraries(sourceID: String?, db: Database) throws -> [TaiyakuLibrary] {
        var sql = """
        SELECT id, sourceID, remoteID, name, scanned, sortOrder, groupID
        FROM taiyaku_libraries
        """
        var arguments: StatementArguments = []
        if let sourceID {
            sql += " WHERE sourceID = ?"
            arguments += [sourceID]
        }
        sql += " ORDER BY sortOrder ASC, name COLLATE NOCASE ASC, remoteID ASC, id ASC"
        let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
        return rows.map { row in
            TaiyakuLibrary(
                id: row["id"],
                sourceID: row["sourceID"],
                remoteID: row["remoteID"],
                name: row["name"],
                scanned: row["scanned"],
                sortOrder: row["sortOrder"],
                groupID: row["groupID"]
            )
        }
    }

    /// Fetches the stored groups of Taiyaku libraries, optionally filtered by `sourceID`.
    public func fetchTaiyakuLibraryGroups(sourceID: String? = nil) throws -> [TaiyakuLibraryGroup] {
        try database.dbQueue.read { db in
            try Self.fetchTaiyakuLibraryGroups(sourceID: sourceID, db: db)
        }
    }

    private static func fetchTaiyakuLibraryGroups(sourceID: String?, db: Database) throws -> [TaiyakuLibraryGroup] {
        var sql = "SELECT id, sourceID, remoteID, name, position FROM taiyaku_library_groups"
        var arguments: StatementArguments = []
        if let sourceID {
            sql += " WHERE sourceID = ?"
            arguments += [sourceID]
        }
        sql += " ORDER BY position ASC, remoteID ASC, id ASC"
        return try Row.fetchAll(db, sql: sql, arguments: arguments).map { row in
            TaiyakuLibraryGroup(
                id: row["id"],
                sourceID: row["sourceID"],
                remoteID: row["remoteID"],
                name: row["name"],
                position: row["position"]
            )
        }
    }

    /// Fetches discovered OPDS server libraries, optionally filtered by `sourceID`.
    public func fetchOPDSLibraries(sourceID: String? = nil) throws -> [OPDSLibrary] {
        try database.dbQueue.read { db in
            var sql = """
            SELECT id, sourceID, remoteKey, name, sortOrder
            FROM opds_libraries
            """
            var arguments: StatementArguments = []
            if let sourceID {
                sql += " WHERE sourceID = ?"
                arguments += [sourceID]
            }
            sql += " ORDER BY sortOrder ASC, name COLLATE NOCASE ASC, remoteKey ASC, id ASC"
            let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
            return rows.map { row in
                OPDSLibrary(
                    id: row["id"],
                    sourceID: row["sourceID"],
                    remoteKey: row["remoteKey"],
                    name: row["name"],
                    sortOrder: row["sortOrder"]
                )
            }
        }
    }

    /// Returns all OPDS library remote keys containing `seriesID` under `sourceID`.
    public func fetchOPDSLibraryRemoteKeys(forSeriesID seriesID: String, sourceID: String) throws -> [String] {
        try database.dbQueue.read { db in
            try String.fetchAll(
                db,
                sql: """
                SELECT DISTINCT l.remoteKey
                FROM opds_library_series ols
                INNER JOIN opds_libraries l ON l.id = ols.libraryID
                WHERE ols.seriesID = ? AND ols.sourceID = ? AND l.sourceID = ?
                ORDER BY l.sortOrder ASC, l.name COLLATE NOCASE ASC, l.remoteKey ASC
                """,
                arguments: [seriesID, sourceID, sourceID]
            )
        }
    }

    /// Returns all Taiyaku remote library IDs containing `seriesID` under `sourceID`.
    /// Reads series-wide projections from `taiyaku_library_series` (including synthetic unfiled
    /// series) so disjoint volume distributions or scoped detail refreshes do not narrow the set.
    public func libraryRemoteIDs(holdingSeriesID seriesID: String, sourceID: String) throws -> Set<Int> {
        try database.dbQueue.read { db in
            let remoteIDs = try Int.fetchAll(
                db,
                sql: """
                SELECT DISTINCT l.remoteID
                FROM taiyaku_library_series ls
                INNER JOIN taiyaku_libraries l ON l.id = ls.libraryID
                WHERE ls.seriesID = ? AND ls.sourceID = ? AND l.sourceID = ?
                """,
                arguments: [seriesID, sourceID, sourceID]
            )
            return Set(remoteIDs)
        }
    }

    /// Returns `true` when `series` contains a row matching `(id, sourceID)`.
    public func seriesExists(id: String, sourceID: String) throws -> Bool {
        try database.dbQueue.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM series WHERE id = ? AND sourceID = ? LIMIT 1",
                arguments: [id, sourceID]
            ) != nil
        }
    }

    /// Recomputes `volumeCount` and `unreadCount` for every series in `sourceID` from `reading_progress`.
    public func recalculateUnreadCounts(sourceID: String) throws {
        try database.dbQueue.write { db in
            let seriesIDs = try String.fetchAll(
                db,
                sql: "SELECT id FROM series WHERE sourceID = ?",
                arguments: [sourceID]
            )
            for seriesID in seriesIDs {
                try Self.recalculateSeriesCounts(seriesID: seriesID, db: db)
            }
        }
    }

    /// Recomputes `volumeCount` and `unreadCount` for a single series from `reading_progress`.
    ///
    /// With `keepsVolumeCount` the stored `volumeCount` stays, for one that the server has just sent: it can count
    /// volumes that are not stored here yet, which are then unread.
    public func recalculateUnreadCount(seriesID: String, keepsVolumeCount: Bool = false) throws {
        try database.dbQueue.write { db in
            try Self.recalculateSeriesCounts(seriesID: seriesID, keepsVolumeCount: keepsVolumeCount, db: db)
        }
    }

    /// Recomputes a single series' unread and finished counts in one library group, or in each group
    /// listing it, against the volume count its tile there holds, and leaves that count and the counts
    /// of the series itself and of its libraries alone.
    public func recalculateGroupUnreadCounts(seriesID: String, groupID: String? = nil) throws {
        try database.dbQueue.write { db in
            try Self.recalculateGroupCounts(seriesID: seriesID, groupID: groupID, db: db)
        }
    }

    /// Fetches the distinct `MediaKind` values present in each series in a single SQLite read.
    ///
    /// Uses edition media kinds when editions exist for a volume, falling back to the volume's
    /// own `mediaKind` when a volume has no edition rows yet.
    public func fetchMediaKindsBySeriesID(opdsLibraryID: String? = nil) throws -> [String: Set<MediaKind>] {
        try database.dbQueue.read { db in
            try fetchMediaKindsBySeriesID(opdsLibraryID: opdsLibraryID, db: db)
        }
    }

    private func fetchMediaKindsBySeriesID(
        opdsLibraryID: String? = nil,
        db: Database
    ) throws -> [String: Set<MediaKind>] {
        var sql = """
        SELECT DISTINCT v.seriesID, COALESCE(e.mediaKind, v.mediaKind) AS mediaKind
        FROM volumes v
        LEFT JOIN editions e ON e.volumeID = v.id
        """
        var arguments: StatementArguments = []
        if let opdsLibraryID {
            sql += """
             INNER JOIN opds_library_series ols
                 ON ols.seriesID = v.seriesID AND ols.libraryID = ?
            """
            arguments += [opdsLibraryID]
        }
        let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
        var result: [String: Set<MediaKind>] = [:]
        for row in rows {
            let seriesID: String = row["seriesID"]
            let rawKind: String = row["mediaKind"]
            if let kind = MediaKind(rawValue: rawKind) {
                result[seriesID, default: []].insert(kind)
            }
        }
        return result
    }

    /// Maps each matching volume ID in `volumeIDs` to its `sourceID` in a single query.
    public func fetchSourceIDs(forVolumeIDs volumeIDs: [String]) throws -> [String: String] {
        let uniqueIDs = Array(Set(volumeIDs))
        guard !uniqueIDs.isEmpty else { return [:] }
        let encodedIDs = try Self.encodeJSONIDList(uniqueIDs)
        return try database.dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, sourceID
                FROM volumes
                WHERE id IN (SELECT value FROM json_each(?))
                """,
                arguments: [encodedIDs]
            )
            var result: [String: String] = [:]
            result.reserveCapacity(rows.count)
            for row in rows {
                let id: String = row["id"]
                let sourceID: String = row["sourceID"]
                result[id] = sourceID
            }
            return result
        }
    }

    /// Hydrates the resolved standalone `Volume` for every `.book` entry in `series` in a fixed
    /// number of queries, matching `standaloneVolumeID` first and falling back to the series's first
    /// volume in catalog order.
    public func fetchStandaloneVolumes(
        for series: [Series],
        includeEPUB: Bool = true
    ) throws -> [String: Volume] {
        let books = series.filter { $0.itemKind == .book }
        guard !books.isEmpty else { return [:] }
        return try database.dbQueue.read { db in
            try fetchStandaloneVolumes(forBooks: books, includeEPUB: includeEPUB, db: db)
        }
    }

    /// Loads media-kind sets and hydrated standalone book volumes off the caller's thread in one
    /// read transaction with a fixed number of queries.
    public func fetchLibraryMetadataAsync(
        for series: [Series],
        includeEPUB: Bool = true
    ) async throws -> (mediaKindsBySeriesID: [String: Set<MediaKind>], standaloneVolumesBySeriesID: [String: Volume]) {
        guard !series.isEmpty else { return ([:], [:]) }
        let books = series.filter { $0.itemKind == .book }
        return try await database.dbQueue.read { db in
            let allKinds = try fetchMediaKindsBySeriesID(db: db)
            var mediaKinds: [String: Set<MediaKind>] = [:]
            mediaKinds.reserveCapacity(series.count)
            for item in series {
                mediaKinds[item.id] = allKinds[item.id] ?? []
            }
            let standalone = books.isEmpty
                ? [:]
                : try fetchStandaloneVolumes(forBooks: books, includeEPUB: includeEPUB, db: db)
            return (mediaKinds, standalone)
        }
    }

    private func fetchStandaloneVolumes(
        forBooks books: [Series],
        includeEPUB: Bool,
        db: Database
    ) throws -> [String: Volume] {
        guard !books.isEmpty else { return [:] }
        let explicitVolumeIDs = Array(Set(books.compactMap(\.standaloneVolumeID)))
        let bookSeriesIDs = Array(Set(books.map(\.id)))
        let encodedVolumeIDs = try Self.encodeJSONIDList(explicitVolumeIDs)
        let encodedSeriesIDs = try Self.encodeJSONIDList(bookSeriesIDs)

        var sql = """
        SELECT id, sourceID, seriesID, title, volumeNumber, volumeEnd, coverURL, mediaKind, author, remoteWorkID,
               serverReadState, serverPlacePage, serverPlacePercent
        FROM volumes v
        WHERE (
            id IN (SELECT value FROM json_each(?))
            OR seriesID IN (SELECT value FROM json_each(?))
        )
        """
        var arguments: StatementArguments = [encodedVolumeIDs, encodedSeriesIDs]
        if !includeEPUB {
            sql += " AND mediaKind != ?"
            arguments += [MediaKind.epub.rawValue]
        }
        sql += " ORDER BY \(Self.seriesPageOrderSQL)"

        let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
        guard !rows.isEmpty else { return [:] }

        var rowByVolumeID: [String: Row] = [:]
        var firstRowBySeriesID: [String: Row] = [:]
        rowByVolumeID.reserveCapacity(rows.count)
        for row in rows {
            let id: String = row["id"]
            let seriesID: String = row["seriesID"]
            rowByVolumeID[id] = row
            if firstRowBySeriesID[seriesID] == nil {
                firstRowBySeriesID[seriesID] = row
            }
        }

        var selectedVolumeIDBySeriesID: [String: String] = [:]
        var seenSelectedVolumeIDs: Set<String> = []
        var selectedRows: [Row] = []
        selectedVolumeIDBySeriesID.reserveCapacity(books.count)
        selectedRows.reserveCapacity(books.count)

        for book in books {
            let chosenRow: Row?
            if let volumeID = book.standaloneVolumeID, let direct = rowByVolumeID[volumeID] {
                chosenRow = direct
            } else {
                chosenRow = firstRowBySeriesID[book.id]
            }
            if let chosenRow {
                let chosenID: String = chosenRow["id"]
                selectedVolumeIDBySeriesID[book.id] = chosenID
                if seenSelectedVolumeIDs.insert(chosenID).inserted {
                    selectedRows.append(chosenRow)
                }
            }
        }

        let hydrated = try hydrateVolumes(
            selectedRows,
            includeEPUB: includeEPUB,
            db: db
        )
        let volumeByID = Dictionary(uniqueKeysWithValues: hydrated.map { ($0.id, $0) })
        var result: [String: Volume] = [:]
        result.reserveCapacity(selectedVolumeIDBySeriesID.count)
        for (seriesID, volumeID) in selectedVolumeIDBySeriesID {
            if let volume = volumeByID[volumeID] {
                result[seriesID] = volume
            }
        }
        return result
    }

    /// Fetches hydrated volumes and their parent series for the specified `volumeIDs` in a fixed
    /// number of queries.
    public func fetchVolumesWithSeries(
        volumeIDs: [String],
        includeEPUB: Bool = true
    ) throws -> [String: DownloadVolumeMetadata] {
        let uniqueIDs = Array(Set(volumeIDs))
        guard !uniqueIDs.isEmpty else { return [:] }
        return try database.dbQueue.read { db in
            try fetchVolumesWithSeries(uniqueVolumeIDs: uniqueIDs, includeEPUB: includeEPUB, db: db)
        }
    }

    /// Off-main-actor variant of `fetchVolumesWithSeries`.
    public func fetchVolumesWithSeriesAsync(
        volumeIDs: [String],
        includeEPUB: Bool = true
    ) async throws -> [String: DownloadVolumeMetadata] {
        let uniqueIDs = Array(Set(volumeIDs))
        guard !uniqueIDs.isEmpty else { return [:] }
        return try await database.dbQueue.read { db in
            try fetchVolumesWithSeries(uniqueVolumeIDs: uniqueIDs, includeEPUB: includeEPUB, db: db)
        }
    }

    private func fetchVolumesWithSeries(
        uniqueVolumeIDs: [String],
        includeEPUB: Bool,
        db: Database
    ) throws -> [String: DownloadVolumeMetadata] {
        let encodedVolumeIDs = try Self.encodeJSONIDList(uniqueVolumeIDs)
        var sql = """
        SELECT id, sourceID, seriesID, title, volumeNumber, volumeEnd, coverURL, mediaKind, author, remoteWorkID,
               serverReadState, serverPlacePage, serverPlacePercent
        FROM volumes
        WHERE id IN (SELECT value FROM json_each(?))
        """
        var arguments: StatementArguments = [encodedVolumeIDs]
        if !includeEPUB {
            sql += " AND mediaKind != ?"
            arguments += [MediaKind.epub.rawValue]
        }

        let volumeRows = try Row.fetchAll(db, sql: sql, arguments: arguments)
        guard !volumeRows.isEmpty else { return [:] }

        let volumes = try hydrateVolumes(
            volumeRows,
            includeEPUB: includeEPUB,
            db: db
        )

        let seriesIDs = Array(Set(volumes.map(\.seriesID)))
        var seriesByID: [String: Series] = [:]
        if !seriesIDs.isEmpty {
            let encodedSeriesIDs = try Self.encodeJSONIDList(seriesIDs)
            let seriesRows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, sourceID, title, coverURL, volumeCount, unreadCount, updatedAt,
                       itemKind, editionCount, standaloneVolumeID, author, addedOrder, finishedCount
                FROM series
                WHERE id IN (SELECT value FROM json_each(?))
                """,
                arguments: [encodedSeriesIDs]
            )
            seriesByID.reserveCapacity(seriesRows.count)
            for row in seriesRows {
                let decoded = try decodeSeries(from: row)
                seriesByID[decoded.id] = decoded
            }
        }

        var result: [String: DownloadVolumeMetadata] = [:]
        result.reserveCapacity(volumes.count)
        for volume in volumes {
            result[volume.id] = DownloadVolumeMetadata(
                series: seriesByID[volume.seriesID],
                volume: volume
            )
        }
        return result
    }

    static func encodeJSONIDList(_ ids: [String]) throws -> String {
        let data = try JSONEncoder().encode(ids)
        return String(decoding: data, as: UTF8.self)
    }

    /// Whether a source has any series, those with only EPUBs included.
    public func hasSeries(sourceID: String) throws -> Bool {
        try database.dbQueue.read { db in
            try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS (SELECT 1 FROM series WHERE sourceID = ?)",
                arguments: [sourceID]
            ) ?? false
        }
    }

    /// Fetches series optionally filtered by `sourceID`, `taiyakuLibraryID`, `taiyakuGroupID`,
    /// `opdsLibraryID`, EPUB visibility, and `statusFilter`, ordered deterministically by `sortOrder`.
    public func fetchSeries(
        sourceID: String? = nil,
        taiyakuLibraryID: String? = nil,
        taiyakuGroupID: String? = nil,
        opdsLibraryID: String? = nil,
        includeEPUBOnly: Bool = true,
        fallbackToGlobalAuthor: Bool = true,
        sortOrder: LibrarySortOrder = .default,
        statusFilter: LibraryStatusFilter = .all
    ) throws -> [Series] {
        try database.dbQueue.read { db in
            var clauses: [String] = []
            var arguments: StatementArguments = []

            let scope = VolumeScope(libraryID: taiyakuLibraryID, groupID: taiyakuGroupID)
            let isTaiyakuLibraryScope = scope != nil
            let isScopedToSource = sourceID != nil || scope != nil || opdsLibraryID != nil
            let scopedSourceKind: SourceKind? = try sourceID.flatMap { id in
                try String.fetchOne(db, sql: "SELECT kind FROM sources WHERE id = ?", arguments: [id])
                    .flatMap(SourceKind.init(rawValue:))
            }

            if let scope {
                arguments += [scope.id]
                let opdsJoin = opdsLibraryID.map { _ in
                    "\nINNER JOIN opds_library_series ols ON ols.seriesID = s.id AND ols.libraryID = ?"
                } ?? ""
                if let opdsLibraryID {
                    arguments += [opdsLibraryID]
                }

                if let sourceID {
                    clauses.append("s.sourceID = ?")
                    arguments += [sourceID]
                }

                if !includeEPUBOnly {
                    let scopeA = Self.taiyakuVolumeScopePredicate(volumeAlias: "v", scope: scope)
                    let scopeB = Self.taiyakuVolumeScopePredicate(volumeAlias: "v", scope: scope)
                    clauses.append("""
                    (
                        NOT EXISTS (
                            SELECT 1 FROM volumes v WHERE v.seriesID = s.id AND \(scopeA.sql)
                        )
                        OR EXISTS (
                            SELECT 1 FROM volumes v WHERE v.seriesID = s.id AND v.mediaKind != ? AND \(scopeB.sql)
                        )
                    )
                    """)
                    arguments += scopeA.arguments
                    arguments += [MediaKind.epub.rawValue]
                    arguments += scopeB.arguments
                }

                let statusClause = Self.seriesStatusFilterClause(
                    statusFilter: statusFilter,
                    volumeCountCol: "ls.volumeCount",
                    unreadCountCol: "ls.unreadCount",
                    finishedCountCol: "ls.finishedCount",
                    scope: scope
                )
                if let statusClause {
                    clauses.append(statusClause.sql)
                    arguments += statusClause.arguments
                }

                let whereClause = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
                let seriesAuthor = fallbackToGlobalAuthor ? "COALESCE(ls.author, s.author)" : "ls.author"
                let membershipJoin: String
                let bookAuthor: String
                switch scope {
                case .library:
                    membershipJoin = """
                    INNER JOIN taiyaku_library_series ls
                        ON ls.seriesID = s.id AND ls.libraryID = ?
                    LEFT JOIN taiyaku_library_volumes lv
                        ON lv.volumeID = s.standaloneVolumeID AND lv.libraryID = ls.libraryID
                    """
                    bookAuthor = "CASE WHEN lv.hasAuthorProjection THEN lv.author ELSE \(seriesAuthor) END"
                case .group:
                    membershipJoin = "INNER JOIN taiyaku_group_series ls ON ls.seriesID = s.id AND ls.groupID = ?"
                    // A group's row for a book without an author says that the book is uncredited there.
                    bookAuthor = "ls.author"
                }
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT
                        s.id,
                        s.sourceID,
                        s.title,
                        ls.coverURL AS coverURL,
                        ls.volumeCount AS volumeCount,
                        ls.unreadCount AS unreadCount,
                        s.updatedAt,
                        s.itemKind,
                        ls.editionCount AS editionCount,
                        s.standaloneVolumeID,
                        CASE WHEN s.itemKind = 'book' THEN \(bookAuthor) ELSE \(seriesAuthor) END AS author,
                        ls.addedOrder AS addedOrder,
                        ls.finishedCount AS finishedCount,
                        ls.sortOrder AS librarySortOrder,
                        src.kind AS sourceKind
                    FROM series s
                    INNER JOIN sources src ON src.id = s.sourceID
                    \(membershipJoin)\(opdsJoin)
                    \(whereClause)
                    """,
                    arguments: arguments
                )
                let entries = try rows.map { row -> SortableSeriesRow in
                    let kindRaw: String = row["sourceKind"]
                    guard let kind = SourceKind(rawValue: kindRaw) else {
                        throw StorageError.invalidEnumValue(column: "sources.kind", value: kindRaw)
                    }
                    return SortableSeriesRow(
                        series: try decodeSeries(from: row),
                        sourceKind: kind,
                        librarySortOrder: row["librarySortOrder"]
                    )
                }
                return Self.sortSeriesRows(
                    entries,
                    sortOrder: sortOrder,
                    isTaiyakuLibraryScope: isTaiyakuLibraryScope,
                    isScopedToSource: isScopedToSource,
                    scopedSourceKind: scopedSourceKind
                )
            }

            let opdsJoin: String
            if let opdsLibraryID {
                opdsJoin = "INNER JOIN opds_library_series ols ON ols.seriesID = s.id AND ols.libraryID = ?"
                arguments += [opdsLibraryID]
            } else {
                opdsJoin = ""
            }

            if let sourceID {
                clauses.append("s.sourceID = ?")
                arguments += [sourceID]
            }

            if !includeEPUBOnly {
                clauses.append("""
                (
                    NOT EXISTS (SELECT 1 FROM volumes v WHERE v.seriesID = s.id)
                    OR EXISTS (SELECT 1 FROM volumes v WHERE v.seriesID = s.id AND v.mediaKind != ?)
                )
                """)
                arguments += [MediaKind.epub.rawValue]
            }

            let statusClause = Self.seriesStatusFilterClause(
                statusFilter: statusFilter,
                volumeCountCol: "s.volumeCount",
                unreadCountCol: "s.unreadCount",
                finishedCountCol: "s.finishedCount",
                scope: nil
            )
            if let statusClause {
                clauses.append(statusClause.sql)
                arguments += statusClause.arguments
            }

            let whereClause = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT
                    s.id,
                    s.sourceID,
                    s.title,
                    s.coverURL,
                    s.volumeCount,
                    s.unreadCount,
                    s.updatedAt,
                    s.itemKind,
                    s.editionCount,
                    s.standaloneVolumeID,
                    s.author,
                    s.addedOrder,
                    s.finishedCount,
                    src.kind AS sourceKind
                FROM series s
                INNER JOIN sources src ON src.id = s.sourceID
                \(opdsJoin)
                \(whereClause)
                """,
                arguments: arguments
            )
            let entries = try rows.map { row -> SortableSeriesRow in
                let kindRaw: String = row["sourceKind"]
                guard let kind = SourceKind(rawValue: kindRaw) else {
                    throw StorageError.invalidEnumValue(column: "sources.kind", value: kindRaw)
                }
                return SortableSeriesRow(
                    series: try decodeSeries(from: row),
                    sourceKind: kind,
                    librarySortOrder: nil
                )
            }
            return Self.sortSeriesRows(
                entries,
                sortOrder: sortOrder,
                isTaiyakuLibraryScope: false,
                isScopedToSource: isScopedToSource,
                scopedSourceKind: scopedSourceKind
            )
        }
    }

    /// One series of a source, as `fetchSeries` has it without a library.
    public func fetchSeries(id: String, sourceID: String) throws -> Series? {
        try database.dbQueue.read { db in
            try Row.fetchOne(
                db,
                sql: """
                SELECT id, sourceID, title, coverURL, volumeCount, unreadCount, updatedAt, itemKind, editionCount,
                       standaloneVolumeID, author, addedOrder, finishedCount
                FROM series
                WHERE id = ? AND sourceID = ?
                """,
                arguments: [id, sourceID]
            ).map(decodeSeries(from:))
        }
    }

    public struct VolumeSearchMetadata: Sendable {
        public let seriesID: String
        public let title: String
        public let author: String?
    }

    /// Reads cached volume titles and authors without hydrating editions or progress.
    public func fetchVolumeSearchMetadata(
        sourceID: String?,
        taiyakuLibraryID: String?,
        taiyakuGroupID: String? = nil,
        opdsLibraryID: String? = nil
    ) throws -> [VolumeSearchMetadata] {
        try database.dbQueue.read { db in
            let scope = VolumeScope(libraryID: taiyakuLibraryID, groupID: taiyakuGroupID)
            let authorSQL = scope == nil ? "v.author" : Self.scopedVolumeAuthorSQL
            var sql = "SELECT v.seriesID, v.title, \(authorSQL) AS author FROM volumes v"
            var arguments: StatementArguments = []
            if let scope {
                // A cached volume with no membership may have been loaded in a wider scope.
                sql += "\n" + scope.volumeJoinSQL
                arguments += [scope.id]
            }
            if let opdsLibraryID {
                sql += "\nINNER JOIN opds_library_series ols ON ols.seriesID = v.seriesID AND ols.libraryID = ?"
                arguments += [opdsLibraryID]
            }
            if scope != nil {
                sql += " WHERE lv.volumeID IS NOT NULL"
            } else {
                sql += " WHERE 1"
            }
            if let sourceID {
                sql += " AND v.sourceID = ?"
                arguments += [sourceID]
            }
            return try Row.fetchAll(db, sql: sql, arguments: arguments).map {
                VolumeSearchMetadata(seriesID: $0["seriesID"], title: $0["title"], author: $0["author"])
            }
        }
    }

    /// Fetches volumes for a series, optionally scoped to `taiyakuLibraryID` or `taiyakuGroupID` when
    /// library-volume memberships exist for the series there, hydrating editions and latest progress.
    public func fetchVolumes(
        seriesID: String,
        taiyakuLibraryID: String? = nil,
        taiyakuGroupID: String? = nil,
        includeEPUB: Bool = false
    ) throws -> [Volume] {
        try database.dbQueue.read { db in
            let scope = VolumeScope(libraryID: taiyakuLibraryID, groupID: taiyakuGroupID)
            let authorSQL = scope == nil ? "v.author" : Self.scopedVolumeAuthorSQL
            var sql = """
            SELECT v.id, v.sourceID, v.seriesID, v.title, v.volumeNumber, v.volumeEnd, v.coverURL, v.mediaKind,
                   \(authorSQL) AS author, v.remoteWorkID, v.serverReadState, v.serverPlacePage, v.serverPlacePercent
            FROM volumes v
            """
            var arguments: StatementArguments = []
            if let scope {
                sql += "\n" + scope.volumeJoinSQL
                arguments += [scope.id]
            }
            sql += " WHERE v.seriesID = ?"
            arguments += [seriesID]

            if let scope {
                let hasScopedMemberships = try Int.fetchOne(
                    db,
                    sql: """
                    SELECT 1
                    FROM taiyaku_library_volumes lv
                    INNER JOIN volumes v ON v.id = lv.volumeID
                    WHERE \(scope.holds("lv.libraryID")) AND v.seriesID = ?
                    LIMIT 1
                    """,
                    arguments: [scope.id, seriesID]
                ) != nil

                if hasScopedMemberships {
                    sql += " AND lv.volumeID IS NOT NULL"
                } else {
                    sql += """
                     AND EXISTS (
                         SELECT 1
                         FROM taiyaku_library_series ls
                         WHERE \(scope.holds("ls.libraryID")) AND ls.seriesID = v.seriesID
                     )
                     AND NOT EXISTS (
                         SELECT 1
                         FROM taiyaku_library_volumes lv_other
                         WHERE lv_other.volumeID = v.id AND NOT (\(scope.holds("lv_other.libraryID")))
                     )
                    """
                    arguments += [scope.id, scope.id]
                }
            }

            if !includeEPUB {
                sql += " AND v.mediaKind != ?"
                arguments += [MediaKind.epub.rawValue]
            }

            sql += " ORDER BY \(Self.seriesPageOrderSQL)"

            let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
            return try hydrateVolumes(
                rows,
                includeEPUB: includeEPUB,
                db: db
            )
        }
    }

    /// Fetches a single volume by `id`, hydrating editions (with download state) and latest progress.
    public func fetchVolume(id: String, includeEPUB: Bool = true) throws -> Volume? {
        try database.dbQueue.read { db in
            var sql = """
            SELECT id, sourceID, seriesID, title, volumeNumber, volumeEnd, coverURL, mediaKind, author, remoteWorkID,
                   serverReadState, serverPlacePage, serverPlacePercent
            FROM volumes
            WHERE id = ?
            """
            var arguments: StatementArguments = [id]

            if !includeEPUB {
                sql += " AND mediaKind != ?"
                arguments += [MediaKind.epub.rawValue]
            }

            let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
            return try hydrateVolumes(
                rows,
                includeEPUB: includeEPUB,
                db: db
            ).first
        }
    }

    /// Fetches editions for a volume with their current download state.
    public func fetchEditions(volumeID: String, includeEPUB: Bool = true) throws -> [Edition] {
        try database.dbQueue.read { db in
            let sourceID: String? = try String.fetchOne(
                db,
                sql: "SELECT sourceID FROM volumes WHERE id = ?",
                arguments: [volumeID]
            )
            let sourceMap = sourceID.map { [volumeID: $0] } ?? [:]
            let editionsMap = try fetchEditionsByVolume(
                volumeIDs: [volumeID],
                sourceIDByVolumeID: sourceMap,
                includeEPUB: includeEPUB,
                db: db
            )
            return editionsMap[volumeID] ?? []
        }
    }

    /// Fetches the volumes to go on with, the last read first, optionally scoped to `sourceID`, `taiyakuLibraryID`,
    /// `taiyakuGroupID`, `opdsLibraryID`, and `statusFilter`: those part-read on this device, those a server lists, and
    /// what `NextVolume` adds for each series read here, which has no `progress` and goes by the last read in its
    /// series. Where a server lists a volume of the series, it adds none.
    public func fetchContinueReading(
        limit: Int = 20,
        sourceID: String? = nil,
        taiyakuLibraryID: String? = nil,
        taiyakuGroupID: String? = nil,
        opdsLibraryID: String? = nil,
        includeEPUB: Bool = false,
        statusFilter: LibraryStatusFilter = .all
    ) throws -> [Volume] {
        guard limit > 0 else { return [] }
        let cardFilter = ContinueCardFilter(
            sourceID: sourceID,
            scope: VolumeScope(libraryID: taiyakuLibraryID, groupID: taiyakuGroupID),
            opdsLibraryID: opdsLibraryID,
            includeEPUB: includeEPUB,
            statusFilter: statusFilter
        )
        return try database.dbQueue.read { db in
            var cards = try fetchPartReadCards(cardFilter, limit: limit, db: db)
            let listed = try fetchServerContinueCards(cardFilter, db: db)
            if !listed.isEmpty { cards = Self.newestFirst(cards + listed) }
            // A server knows more than `NextVolume`, such as the order of side stories, so a series it decides gets no
            // suggestion.
            var readSeries = try Self.fetchReadSeries(db: db).filter { !$0.isDecidedByServer }[...]
            // The row is read on the main actor, and all volumes of all series read here can be thousands. Series
            // without a card do not fill the row, so only the cards found say when to stop.
            while let latest = readSeries.first {
                // An older series cannot reach a full row. One of the same date can, by the ID of its card.
                if cards.count >= limit, cards[limit - 1].readAt > latest.readAt { break }
                let suggestions = try fetchSuggestedCards(cardFilter, in: readSeries.prefix(limit), db: db)
                readSeries = readSeries.dropFirst(limit)
                if !suggestions.isEmpty { cards = Self.newestFirst(cards + suggestions) }
            }
            return try hydrateVolumes(
                cards.prefix(limit).map(\.row),
                includeEPUB: includeEPUB,
                db: db
            )
        }
    }

    /// What Continue Reading would add for a series, whether or not it was read on this device and whichever library
    /// is shown.
    public func nextVolume(inSeries seriesID: String) throws -> NextVolume? {
        try database.dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT \(Self.candidateColumnsSQL)
                FROM volumes v
                WHERE v.seriesID = ?
                ORDER BY \(Self.seriesPageOrderSQL)
                """,
                arguments: [seriesID]
            )
            return NextVolume.find(in: rows.map(Self.decodeCandidate(from:)))
        }
    }

    /// The series of a Taiyaku source whose volumes have to be asked for before Continue Reading can go by what the
    /// server has now, the latest read first: a refresh reads the list of series and not their volumes.
    ///
    /// All that were read on this device, also those without a card that `NextVolume` adds: a volume part-read here can
    /// be finished elsewhere, and a new password makes the app forget which volumes the server has as finished. Left out
    /// are those read to the last volume known here of which the server counts as many as are stored.
    ///
    /// For a server that gives no list to go by. After one, `seriesToAskAfterServerList` tells which are worth asking for.
    public func seriesToAskForNextVolume(
        sourceID: String,
        except openSeriesID: String? = nil,
        limit: Int = 20
    ) throws -> [Series] {
        guard limit > 0 else { return [] }
        return try database.dbQueue.read { db in
            try fetchReadSeriesToAsk(sourceID: sourceID, except: openSeriesID, limit: limit, db: db) { _, _, next in
                next != .noneKnown
            }.map(\.series)
        }
    }

    struct AskableSeries {
        /// Its place among the IDs it was looked up by.
        let index: Int
        /// Tells series apart as SQLite does, like `ContinueCard.volumeRowID` for volumes.
        let rowID: Int64
        let series: Series
    }

    /// The series read on this device for which `isToAsk` holds, the latest read first, and with them those read to the
    /// last volume known here of which the server counts another number than are stored. More would not do for that
    /// comparison, because one volume can go and another arrive.
    func fetchReadSeriesToAsk(
        sourceID: String,
        except openSeriesID: String?,
        limit: Int,
        db: Database,
        where isToAsk: (_ askable: AskableSeries, _ read: ReadSeries, _ next: NextVolume?) throws -> Bool
    ) throws -> [AskableSeries] {
        var found: [AskableSeries] = []
        var readSeries = try Self.fetchReadSeries(db: db)[...]
        while found.count < limit, !readSeries.isEmpty {
            let batch = Array(readSeries.prefix(limit))
            readSeries = readSeries.dropFirst(limit)
            let askable = try fetchAskableSeries(batch.map(\.id), sourceID: sourceID, except: openSeriesID, db: db)
            try Self.forEachNextVolume(inSeries: askable.map(\.series.id), db: db) { index, next, storedCount in
                let one = askable[index]
                let hasOtherCount = next == .noneKnown && one.series.volumeCount != storedCount
                if try hasOtherCount || isToAsk(one, batch[one.index], next) { found.append(one) }
            }
        }
        return Array(found.prefix(limit))
    }

    /// Those of `seriesIDs` that a source can be asked for, in their order.
    ///
    /// A standalone book is left out, because the list of series says all about it, and so is `openSeriesID`, the series
    /// in the reader: an answer that has the volume as finished would delete the place that is being read from.
    func fetchAskableSeries(
        _ seriesIDs: [String],
        sourceID: String,
        except openSeriesID: String?,
        db: Database
    ) throws -> [AskableSeries] {
        let statement = try db.cachedStatement(sql: """
            SELECT s.id, s.sourceID, s.title, s.coverURL, s.volumeCount, s.unreadCount, s.updatedAt, s.itemKind,
                   s.editionCount, s.standaloneVolumeID, s.author, s.addedOrder, s.finishedCount,
                   s.rowid AS seriesRowID, listed.key AS listedIndex
            FROM json_each(?) listed
            CROSS JOIN series s ON s.id = listed.value
            WHERE s.sourceID = ? AND s.itemKind = ? AND s.id IS NOT ?
            ORDER BY listed.key
            """)
        return try Row.fetchAll(
            statement,
            arguments: [
                try Self.encodeJSONIDList(seriesIDs), sourceID, CatalogItemKind.series.rawValue, openSeriesID,
            ]
        ).map { AskableSeries(index: $0["listedIndex"], rowID: $0["seriesRowID"], series: try decodeSeries(from: $0)) }
    }

    /// Whether a library is not known to have all volumes of a series: one stored here is not claimed by it, or `series`
    /// counts more than are stored. Right after the library has answered for the series, its answer lacked them.
    public func taiyakuLibraryLacksVolumes(of series: Series, libraryID: String) throws -> Bool {
        try database.dbQueue.read { db in
            // Fewer counted than stored says nothing here: the count can be older than the answer.
            try Bool.fetchOne(
                db,
                sql: """
                SELECT COUNT(lv.volumeID) < COUNT(*) OR COUNT(*) < ?
                FROM volumes v
                LEFT JOIN taiyaku_library_volumes lv ON lv.volumeID = v.id AND lv.libraryID = ?
                WHERE v.seriesID = ?
                """,
                arguments: [series.volumeCount, libraryID, series.id]
            ) ?? false
        }
    }

    struct ContinueCard {
        let volumeID: String
        /// Tells volumes apart as SQLite does: IDs that differ there can be equal in Swift, which compares text without
        /// regard to how its accents are composed.
        let volumeRowID: Int64
        let readAt: Double
        /// Has the columns of `ContinueCardFilter.columnsSQL`.
        let row: Row

        init(readAt: Double, row: Row) {
            volumeID = row["id"]
            volumeRowID = row["volumeRowID"]
            self.readAt = readAt
            self.row = row
        }
    }

    /// In the order of the row, each volume once and with the latest of its dates: a server can list one that has a
    /// card of the device too. Without this a volume would count twice toward a full row.
    private static func newestFirst(_ cards: [ContinueCard]) -> [ContinueCard] {
        var seen: Set<Int64> = []
        return cards
            .sorted { $0.readAt == $1.readAt ? $0.volumeID < $1.volumeID : $0.readAt > $1.readAt }
            .filter { seen.insert($0.volumeRowID).inserted }
    }

    /// Which volumes the library shown, the media filter and Downloaded let into Continue Reading, for a query that
    /// reads `volumes` as `v`. The part-read volumes, the listed and the suggested ones share it, so that no filter
    /// passes one kind and holds back another.
    struct ContinueCardFilter {
        let columnsSQL: String
        private(set) var joinSQL = ""
        private(set) var clauses: [String] = []
        /// Those of `joinSQL`, then those of `clauses`.
        private(set) var arguments: StatementArguments = []

        init(
            sourceID: String?,
            scope: VolumeScope?,
            opdsLibraryID: String?,
            includeEPUB: Bool,
            statusFilter: LibraryStatusFilter
        ) {
            let authorSQL = scope == nil ? "v.author" : CatalogStore.scopedVolumeAuthorSQL
            columnsSQL = """
            v.id, v.sourceID, v.seriesID, v.title, v.volumeNumber, v.volumeEnd, v.coverURL, v.mediaKind,
            \(authorSQL) AS author, v.remoteWorkID, v.serverReadState, v.serverPlacePage, v.serverPlacePercent,
            v.rowid AS volumeRowID
            """

            if let scope {
                joinSQL += scope.volumeJoinSQL
                arguments += [scope.id]
            }
            if let opdsLibraryID {
                joinSQL += "\nINNER JOIN opds_library_series ols ON ols.seriesID = v.seriesID AND ols.libraryID = ?"
                arguments += [opdsLibraryID]
            }

            if let sourceID {
                clauses.append("v.sourceID = ?")
                arguments += [sourceID]
            }

            if let scope {
                clauses.append("""
                (
                    lv.volumeID IS NOT NULL
                    OR (
                        EXISTS (
                            SELECT 1
                            FROM taiyaku_library_series ls
                            WHERE \(scope.holds("ls.libraryID")) AND ls.seriesID = v.seriesID
                        )
                        AND NOT EXISTS (
                            SELECT 1
                            FROM taiyaku_library_volumes lv_self
                            INNER JOIN volumes v_self ON v_self.id = lv_self.volumeID
                            WHERE \(scope.holds("lv_self.libraryID")) AND v_self.seriesID = v.seriesID
                        )
                        AND NOT EXISTS (
                            SELECT 1
                            FROM taiyaku_library_volumes lv_other
                            WHERE lv_other.volumeID = v.id AND NOT (\(scope.holds("lv_other.libraryID")))
                        )
                    )
                )
                """)
                arguments += [scope.id, scope.id, scope.id]
            }

            if !includeEPUB {
                clauses.append("v.mediaKind != ?")
                arguments += [MediaKind.epub.rawValue]
            }

            if statusFilter == .downloaded {
                clauses.append("""
                (
                    EXISTS (
                        SELECT 1
                        FROM downloads d
                        WHERE d.sourceID = v.sourceID AND d.volumeID = v.id AND d.stateKind = 'completed'
                    )
                    OR EXISTS (
                        SELECT 1
                        FROM sources src
                        WHERE src.id = v.sourceID AND src.kind = 'local'
                    )
                )
                """)
            }
        }
    }

    private func fetchPartReadCards(_ cardFilter: ContinueCardFilter, limit: Int, db: Database) throws -> [ContinueCard] {
        // Only the newest progress row per volume (matching fetchLatestProgressByVolume's
        // updatedAt DESC, editionKey ASC tie-break) decides Continue Reading eligibility.
        let clauses = cardFilter.clauses + [
            "rp.isCompleted = 0",
            """
            NOT EXISTS (
                SELECT 1
                FROM reading_progress rp_newer
                WHERE rp_newer.volumeID = rp.volumeID
                  AND (
                      rp_newer.updatedAt > rp.updatedAt
                      OR (rp_newer.updatedAt = rp.updatedAt AND rp_newer.editionKey < rp.editionKey)
                  )
            )
            """,
        ]
        let rows = try Row.fetchAll(
            db,
            sql: """
            SELECT \(cardFilter.columnsSQL), rp.updatedAt AS latestProgressAt
            FROM volumes v
            INNER JOIN reading_progress rp ON rp.volumeID = v.id
            \(cardFilter.joinSQL)
            WHERE \(clauses.joined(separator: " AND "))
            ORDER BY latestProgressAt DESC, v.id ASC
            LIMIT ?
            """,
            arguments: cardFilter.arguments + [limit]
        )
        return rows.map { ContinueCard(readAt: $0["latestProgressAt"], row: $0) }
    }

    private func fetchSuggestedCards(
        _ cardFilter: ContinueCardFilter,
        in readSeries: ArraySlice<ReadSeries>,
        db: Database
    ) throws -> [ContinueCard] {
        // The filter comes after the choice: a series whose next volume it holds back has no card, and not a later
        // volume in its place.
        let suggested = try Self.fetchSuggestedVolumeIDs(in: Array(readSeries), db: db)
        guard !suggested.isEmpty else { return [] }
        let clauses = ["v.id = suggested.value"] + cardFilter.clauses
        let statement = try db.cachedStatement(sql: """
            SELECT \(cardFilter.columnsSQL), suggested.key AS suggestedIndex
            FROM json_each(?) suggested
            CROSS JOIN volumes v
            \(cardFilter.joinSQL)
            WHERE \(clauses.joined(separator: " AND "))
            """)
        let rows = try Row.fetchAll(
            statement,
            arguments: [try Self.encodeJSONIDList(suggested.map(\.volumeID))] + cardFilter.arguments
        )
        return rows.map { ContinueCard(readAt: suggested[$0["suggestedIndex"]].readAt, row: $0) }
    }

    struct ReadSeries {
        let id: String
        let readAt: Double
        let isDecidedByServer: Bool
    }

    /// The series read on this device, each with the date of the last read in it, the latest first.
    private static func fetchReadSeries(db: Database) throws -> [ReadSeries] {
        let rows = try Row.fetchCursor(db, sql: readSeriesSQL)
        return try Array(rows.map { ReadSeries(id: $0[0], readAt: $0[1], isDecidedByServer: $0[2]) })
    }

    /// Not private, so that a test can check that it goes by the index on `readHereAt`.
    static let readSeriesSQL = """
    SELECT seriesID, MAX(readAt) AS readAt, seriesID IN (\(seriesDecidedByServerSQL)) AS isDecidedByServer
    FROM (
        SELECT v.seriesID, rp.updatedAt AS readAt
        FROM reading_progress rp
        INNER JOIN volumes v ON v.id = rp.volumeID
        UNION ALL
        SELECT seriesID, readHereAt FROM volumes WHERE readHereAt IS NOT NULL
    )
    GROUP BY seriesID
    ORDER BY readAt DESC
    """

    /// The volume that `NextVolume` adds for each of `readSeries`, with the date of the last read in its series.
    private static func fetchSuggestedVolumeIDs(
        in readSeries: [ReadSeries],
        db: Database
    ) throws -> [(volumeID: String, readAt: Double)] {
        var suggested: [(volumeID: String, readAt: Double)] = []
        try forEachNextVolume(inSeries: readSeries.map(\.id), db: db) { index, next, _ in
            switch next {
            case .upNext(let volumeID), .partReadElsewhere(let volumeID):
                suggested.append((volumeID, readSeries[index].readAt))
            case .noneKnown, nil:
                break
            }
        }
        return suggested
    }

    /// Calls `body` for each of the series that has volumes, in their order, with the place of the series in the list,
    /// what `NextVolume` finds in it and the number of its volumes that are stored.
    ///
    /// Goes by the place of a series in the list, not by its ID: IDs that SQLite tells apart can be equal in Swift,
    /// which compares text without regard to how its accents are composed.
    private static func forEachNextVolume(
        inSeries seriesIDs: [String],
        db: Database,
        _ body: (_ index: Int, _ next: NextVolume?, _ storedCount: Int) throws -> Void
    ) throws {
        let statement = try db.cachedStatement(sql: """
            SELECT \(candidateColumnsSQL), listed.key
            FROM json_each(?) listed
            CROSS JOIN volumes v ON v.seriesID = listed.value
            ORDER BY listed.key, \(seriesPageOrderSQL)
            """)
        let rows = try Row.fetchCursor(statement, arguments: [try encodeJSONIDList(seriesIDs)])

        var currentIndex: Int?
        var candidates: [NextVolume.Candidate] = []
        func finishSeries() throws {
            guard let currentIndex else { return }
            try body(currentIndex, NextVolume.find(in: candidates), candidates.count)
            candidates.removeAll(keepingCapacity: true)
        }
        while let row = try rows.next() {
            let index: Int = row[candidateColumnCount]
            if index != currentIndex {
                try finishSeries()
                currentIndex = index
            }
            candidates.append(decodeCandidate(from: row))
        }
        try finishSeries()
    }

    /// What `decodeCandidate` reads, in its order. A volume's newest place says whether it is finished, as in
    /// `fetchLatestProgressByVolume`.
    private static let candidateColumnsSQL = """
    v.id, v.volumeNumber, v.volumeEnd, v.serverReadState, (\(newestPlaceIsCompletedSQL))
    """
    /// NULL for a volume without a place on this device.
    static let newestPlaceIsCompletedSQL = """
    SELECT rp_latest.isCompleted
    FROM reading_progress rp_latest
    WHERE rp_latest.volumeID = v.id
    ORDER BY rp_latest.updatedAt DESC, rp_latest.editionKey ASC
    LIMIT 1
    """
    private static let candidateColumnCount = 5

    /// Reads the columns by position, because the row is read on the main actor and a look-up by name for every
    /// volume of every series read would slow it.
    private static func decodeCandidate(from row: Row) -> NextVolume.Candidate {
        let state: NextVolume.Candidate.State
        if let isCompleted: Bool = row[4] {
            state = isCompleted ? .finished : .partReadHere
        } else {
            state = switch (row[3] as String?).flatMap(ServerReadState.init(rawValue:)) {
            case .finished: .finished
            case .inProgress: .partReadElsewhere
            case .unread, nil: .unread
            }
        }
        return NextVolume.Candidate(id: row[0], number: row[1], end: row[2], state: state)
    }

    // MARK: - Server read state & pending library marks

    /// Sets when a volume was last read on this device, because a mark deletes the places that say so. Nil forgets it,
    /// for a volume marked unread.
    public func setReadHere(_ date: Date?, forVolumeID volumeID: String) throws {
        try database.dbQueue.write { db in
            try db.execute(
                sql: "UPDATE volumes SET readHereAt = ? WHERE id = ?",
                arguments: [date?.timeIntervalSince1970, volumeID]
            )
        }
    }

    /// When a volume was last read on this device, by its places and by `setReadHere`.
    public func fetchReadHere(volumeID: String) throws -> Date? {
        try database.dbQueue.read { db in
            try Double.fetchOne(
                db,
                sql: """
                SELECT MAX(readAt) FROM (
                    SELECT updatedAt AS readAt FROM reading_progress WHERE volumeID = :volumeID
                    UNION ALL
                    SELECT readHereAt FROM volumes WHERE id = :volumeID
                )
                """,
                arguments: ["volumeID": volumeID]
            ).map(Date.init(timeIntervalSince1970:))
        }
    }

    /// Updates `volumes.serverReadState` for a single volume, dropping the `serverPlace` of the state it replaces.
    public func setServerReadState(_ state: ServerReadState?, forVolumeID volumeID: String) throws {
        try database.dbQueue.write { db in
            try db.execute(
                sql: """
                UPDATE volumes
                SET serverReadState = ?, serverPlacePage = NULL, serverPlacePercent = NULL
                WHERE id = ?
                """,
                arguments: [state?.rawValue, volumeID]
            )
        }
    }

    /// Clears `serverReadState` and `serverPlace` (and optionally `remoteWorkID`) across all volumes belonging to
    /// `sourceID`, and forgets the works it listed to go on with.
    public func clearServerReadState(forSourceID sourceID: String, clearRemoteWorkIDs: Bool) throws {
        try database.dbQueue.write { db in
            try Self.forgetServerContinue(sourceID: sourceID, db: db)
            if clearRemoteWorkIDs {
                try db.execute(
                    sql: """
                    UPDATE volumes
                    SET serverReadState = NULL, serverPlacePage = NULL, serverPlacePercent = NULL,
                        remoteWorkID = NULL
                    WHERE sourceID = ?
                    """,
                    arguments: [sourceID]
                )
            } else {
                try db.execute(
                    sql: """
                    UPDATE volumes
                    SET serverReadState = NULL, serverPlacePage = NULL, serverPlacePercent = NULL
                    WHERE sourceID = ?
                    """,
                    arguments: [sourceID]
                )
            }
        }
    }

    /// Persists a last-write-wins pending library mark for `mark.volumeID`.
    public func upsertPendingLibraryMark(_ mark: PendingLibraryMark) throws {
        try database.dbQueue.write { db in
            try db.execute(
                sql: """
                INSERT INTO pending_library_marks (volumeID, sourceID, remoteWorkID, action, updatedAt)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(volumeID) DO UPDATE SET
                    sourceID = excluded.sourceID,
                    remoteWorkID = excluded.remoteWorkID,
                    action = excluded.action,
                    updatedAt = excluded.updatedAt
                """,
                arguments: [
                    mark.volumeID,
                    mark.sourceID,
                    mark.remoteWorkID,
                    mark.action.rawValue,
                    mark.updatedAt.timeIntervalSince1970,
                ]
            )
        }
    }

    /// Fetches queued library marks for `sourceID`, ordered oldest-first for deterministic flush ordering.
    public func fetchPendingLibraryMarks(sourceID: String) throws -> [PendingLibraryMark] {
        try database.dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT volumeID, sourceID, remoteWorkID, action, updatedAt
                FROM pending_library_marks
                WHERE sourceID = ?
                ORDER BY updatedAt ASC, volumeID ASC
                """,
                arguments: [sourceID]
            )
            return try rows.map(Self.decodePendingLibraryMark(from:))
        }
    }

    /// Fetches the queued library mark for `volumeID`, if any.
    public func fetchPendingLibraryMark(volumeID: String) throws -> PendingLibraryMark? {
        try database.dbQueue.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT volumeID, sourceID, remoteWorkID, action, updatedAt
                FROM pending_library_marks
                WHERE volumeID = ?
                """,
                arguments: [volumeID]
            ) else {
                return nil
            }
            return try Self.decodePendingLibraryMark(from: row)
        }
    }

    /// Returns whether a queued library mark currently exists for `volumeID`.
    public func hasPendingLibraryMark(volumeID: String) throws -> Bool {
        try database.dbQueue.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM pending_library_marks WHERE volumeID = ? LIMIT 1",
                arguments: [volumeID]
            ) != nil
        }
    }

    /// Deletes a queued library mark for `volumeID`, optionally guarded by `updatedAt` and/or `action`.
    @discardableResult
    public func deletePendingLibraryMark(
        volumeID: String,
        ifUpdatedAtAtMost expectedUpdatedAt: Date? = nil,
        onlyAction: LibraryMarkAction? = nil
    ) throws -> Bool {
        try database.dbQueue.write { db in
            var clauses = ["volumeID = ?"]
            var arguments: StatementArguments = [volumeID]
            if let expectedUpdatedAt {
                // Allow 1 microsecond tolerance for Date <-> Double IEEE-754 round-trip.
                clauses.append("updatedAt <= ?")
                arguments += [expectedUpdatedAt.timeIntervalSince1970 + 1e-6]
            }
            if let onlyAction {
                clauses.append("action = ?")
                arguments += [onlyAction.rawValue]
            }
            try db.execute(
                sql: "DELETE FROM pending_library_marks WHERE \(clauses.joined(separator: " AND "))",
                arguments: arguments
            )
            return db.changesCount > 0
        }
    }

    /// Deletes all queued library marks belonging to `sourceID`.
    public func clearPendingLibraryMarks(sourceID: String) throws {
        try database.dbQueue.write { db in
            try db.execute(
                sql: "DELETE FROM pending_library_marks WHERE sourceID = ?",
                arguments: [sourceID]
            )
        }
    }

    /// Returns the distinct `seriesID` values for volumes under `sourceID` that have a queued library mark.
    public func fetchSeriesIDsWithPendingLibraryMarks(sourceID: String) throws -> Set<String> {
        try database.dbQueue.read { db in
            let ids = try String.fetchAll(
                db,
                sql: """
                SELECT DISTINCT v.seriesID
                FROM pending_library_marks pm
                INNER JOIN volumes v ON v.id = pm.volumeID
                WHERE pm.sourceID = ?
                """,
                arguments: [sourceID]
            )
            return Set(ids)
        }
    }

    // MARK: - Helpers

    /// The Taiyaku libraries a read is narrowed to. Each use of its SQL binds `id` once.
    enum VolumeScope {
        case library(String)
        case group(String)

        /// `nil` when neither narrows the read. A library is the narrower of the two, so it wins.
        init?(libraryID: String?, groupID: String?) {
            if let libraryID {
                self = .library(libraryID)
            } else if let groupID {
                self = .group(groupID)
            } else {
                return nil
            }
        }

        var id: String {
            switch self {
            case .library(let id), .group(let id):
                return id
            }
        }

        /// Whether the library named by `column` is in the scope.
        func holds(_ column: String) -> String {
            switch self {
            case .library:
                return "\(column) = ?"
            case .group:
                return "\(column) IN (SELECT id FROM taiyaku_libraries WHERE groupID = ?)"
            }
        }

        /// Joins the membership `lv` that credits volume `v`. Two libraries of a group can hold one
        /// volume, so the first of them that does stands for the group, and the volume has one row.
        var volumeJoinSQL: String {
            switch self {
            case .library:
                return "LEFT JOIN taiyaku_library_volumes lv ON lv.volumeID = v.id AND lv.libraryID = ?"
            case .group:
                return """
                LEFT JOIN taiyaku_library_volumes lv ON lv.volumeID = v.id AND lv.libraryID = (
                    SELECT lv_first.libraryID
                    FROM taiyaku_library_volumes lv_first
                    INNER JOIN taiyaku_libraries tl ON tl.id = lv_first.libraryID
                    WHERE lv_first.volumeID = v.id AND tl.groupID = ?
                    ORDER BY tl.sortOrder ASC, tl.id ASC
                    LIMIT 1
                )
                """
            }
        }
    }

    /// The order of a series' volumes on its page, for a query that reads `volumes` as `v`. Continue Reading has to
    /// share it, or its next volume would not be the one that comes next on the page.
    private static let seriesPageOrderSQL =
        "COALESCE(v.volumeNumber, 1e18) ASC, v.title COLLATE \(DatabaseCollation.digitRuns.name) ASC, v.id ASC"

    private static let scopedVolumeAuthorSQL = "CASE WHEN lv.hasAuthorProjection THEN lv.author ELSE v.author END"

    private static func upsertLibraryVolumeMembership(
        libraryID: String,
        volumeID: String,
        sourceID: String,
        authorProjection: TaiyakuLibraryVolumeMembership.AuthorProjection?,
        db: Database
    ) throws {
        try db.execute(
            sql: """
            INSERT INTO taiyaku_library_volumes (libraryID, volumeID, sourceID, author, hasAuthorProjection)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(libraryID, volumeID) DO UPDATE SET
                sourceID = excluded.sourceID,
                author = excluded.author,
                hasAuthorProjection = excluded.hasAuthorProjection
            """,
            arguments: [libraryID, volumeID, sourceID, authorProjection?.name, authorProjection != nil]
        )
    }

    private struct SortableSeriesRow {
        let series: Series
        let sourceKind: SourceKind
        let librarySortOrder: Int?
    }

    private static func taiyakuVolumeScopePredicate(
        volumeAlias: String,
        scope: VolumeScope
    ) -> (sql: String, arguments: StatementArguments) {
        let sql = """
        (
            EXISTS (
                SELECT 1
                FROM taiyaku_library_volumes lv_s
                WHERE \(scope.holds("lv_s.libraryID")) AND lv_s.volumeID = \(volumeAlias).id
            )
            OR (
                EXISTS (
                    SELECT 1
                    FROM taiyaku_library_series ls_s
                    WHERE \(scope.holds("ls_s.libraryID")) AND ls_s.seriesID = \(volumeAlias).seriesID
                )
                AND NOT EXISTS (
                    SELECT 1
                    FROM taiyaku_library_volumes lv_self
                    INNER JOIN volumes v_self ON v_self.id = lv_self.volumeID
                    WHERE \(scope.holds("lv_self.libraryID")) AND v_self.seriesID = \(volumeAlias).seriesID
                )
                AND NOT EXISTS (
                    SELECT 1
                    FROM taiyaku_library_volumes lv_other
                    WHERE lv_other.volumeID = \(volumeAlias).id AND NOT (\(scope.holds("lv_other.libraryID")))
                )
            )
        )
        """
        return (sql, [scope.id, scope.id, scope.id, scope.id])
    }

    private static func seriesStatusFilterClause(
        statusFilter: LibraryStatusFilter,
        volumeCountCol: String,
        unreadCountCol: String,
        finishedCountCol: String,
        scope: VolumeScope?
    ) -> (sql: String, arguments: StatementArguments)? {
        switch statusFilter {
        case .all:
            return nil

        case .unread:
            return ("\(unreadCountCol) > 0", [])

        case .inProgress:
            var arguments: StatementArguments = []
            let rpScope: String
            let srScope: String
            if let scope {
                let s1 = taiyakuVolumeScopePredicate(volumeAlias: "v_rp", scope: scope)
                let s2 = taiyakuVolumeScopePredicate(volumeAlias: "v_sr", scope: scope)
                rpScope = " AND \(s1.sql)"
                arguments += s1.arguments
                srScope = " AND \(s2.sql)"
                arguments += s2.arguments
            } else {
                rpScope = ""
                srScope = ""
            }
            // The server's state counts only for a volume without a place here, as in `isFinished`. An answer from before
            // a finish is stored over it, and would keep a series that is read to the end in this list.
            let sql = """
            (
                s.id IN (
                    SELECT v_rp.seriesID
                    FROM reading_progress rp
                    INNER JOIN volumes v_rp ON v_rp.id = rp.volumeID
                    WHERE rp.isCompleted = 0
                      AND NOT EXISTS (
                          SELECT 1
                          FROM reading_progress rp_newer
                          WHERE rp_newer.volumeID = rp.volumeID
                            AND (
                                rp_newer.updatedAt > rp.updatedAt
                                OR (rp_newer.updatedAt = rp.updatedAt AND rp_newer.editionKey < rp.editionKey)
                            )
                      )\(rpScope)
                )
                OR s.id IN (
                    SELECT v_sr.seriesID
                    FROM volumes v_sr
                    WHERE v_sr.serverReadState = 'inProgress'
                      AND NOT EXISTS (SELECT 1 FROM reading_progress rp_sr WHERE rp_sr.volumeID = v_sr.id)\(srScope)
                )
                OR (
                    \(finishedCountCol) IS NOT NULL
                    AND (
                        (\(volumeCountCol) - \(unreadCountCol) - \(finishedCountCol)) > 0
                        OR (\(finishedCountCol) > 0 AND \(unreadCountCol) > 0)
                    )
                )
                OR (
                    \(finishedCountCol) IS NULL
                    AND \(unreadCountCol) > 0
                    AND \(unreadCountCol) < \(volumeCountCol)
                )
            )
            """
            return (sql, arguments)

        case .downloaded:
            var arguments: StatementArguments = []
            let dlScope: String
            if let scope {
                let downloaded = taiyakuVolumeScopePredicate(volumeAlias: "v_dl", scope: scope)
                dlScope = " AND \(downloaded.sql)"
                arguments += downloaded.arguments
            } else {
                dlScope = ""
            }
            let sql = """
            (
                s.id IN (
                    SELECT v_dl.seriesID
                    FROM downloads d
                    INNER JOIN volumes v_dl ON v_dl.id = d.volumeID AND v_dl.sourceID = d.sourceID
                    WHERE d.stateKind = 'completed'\(dlScope)
                )
                OR src.kind = 'local'
            )
            """
            return (sql, arguments)
        }
    }

    private static func compareTitleAscending(_ lhs: Series, _ rhs: Series) -> Bool {
        let comparison = lhs.title.localizedStandardCompare(rhs.title)
        if comparison != .orderedSame {
            return comparison == .orderedAscending
        }
        return lhs.id < rhs.id
    }

    private static func compareOptionalIntDescending(_ lhs: Int?, _ rhs: Int?) -> ComparisonResult {
        switch (lhs, rhs) {
        case let (l?, r?):
            if l > r { return .orderedAscending }
            if l < r { return .orderedDescending }
            return .orderedSame
        case (.some, .none):
            return .orderedAscending
        case (.none, .some):
            return .orderedDescending
        case (.none, .none):
            return .orderedSame
        }
    }

    private static func sortSeriesRows(
        _ rows: [SortableSeriesRow],
        sortOrder: LibrarySortOrder,
        isTaiyakuLibraryScope: Bool,
        isScopedToSource: Bool,
        scopedSourceKind: SourceKind?
    ) -> [Series] {
        rows.sorted { lhs, rhs in
            switch sortOrder {
            case .default:
                if isTaiyakuLibraryScope {
                    let lo = lhs.librarySortOrder ?? Int.max
                    let ro = rhs.librarySortOrder ?? Int.max
                    if lo != ro { return lo < ro }
                }
                return compareTitleAscending(lhs.series, rhs.series)

            case .titleAscending:
                return compareTitleAscending(lhs.series, rhs.series)

            case .titleDescending:
                let comparison = lhs.series.title.localizedStandardCompare(rhs.series.title)
                if comparison != .orderedSame {
                    return comparison == .orderedDescending
                }
                return lhs.series.id < rhs.series.id

            case .recentlyUpdated:
                let usesTaiyakuOrder = isTaiyakuLibraryScope || scopedSourceKind == .taiyaku
                if usesTaiyakuOrder {
                    let order = compareOptionalIntDescending(lhs.series.addedOrder, rhs.series.addedOrder)
                    if order != .orderedSame { return order == .orderedAscending }
                    return compareTitleAscending(lhs.series, rhs.series)
                }
                if !isScopedToSource {
                    let lhsIsTaiyaku = lhs.sourceKind == .taiyaku
                    let rhsIsTaiyaku = rhs.sourceKind == .taiyaku
                    if lhsIsTaiyaku != rhsIsTaiyaku {
                        return !lhsIsTaiyaku
                    }
                    if lhsIsTaiyaku {
                        let order = compareOptionalIntDescending(lhs.series.addedOrder, rhs.series.addedOrder)
                        if order != .orderedSame { return order == .orderedAscending }
                        return compareTitleAscending(lhs.series, rhs.series)
                    }
                }
                if lhs.series.updatedAt != rhs.series.updatedAt {
                    return lhs.series.updatedAt > rhs.series.updatedAt
                }
                return compareTitleAscending(lhs.series, rhs.series)

            case .mostUnread:
                if lhs.series.unreadCount != rhs.series.unreadCount {
                    return lhs.series.unreadCount > rhs.series.unreadCount
                }
                return compareTitleAscending(lhs.series, rhs.series)
            }
        }.map(\.series)
    }

    func upsertSeriesRow(
        _ item: Series,
        sourceID: String,
        preserveUpdatedAtOnConflict: Bool = false,
        db: Database
    ) throws {
        let updatedAtAssignment = preserveUpdatedAtOnConflict ? "" : "updatedAt = excluded.updatedAt,\n                "
        let addedOrderAssignment = preserveUpdatedAtOnConflict
            ? "COALESCE(excluded.addedOrder, series.addedOrder)"
            : "excluded.addedOrder"
        try db.execute(
            sql: """
            INSERT INTO series (
                id, sourceID, title, coverURL, volumeCount, unreadCount, updatedAt,
                itemKind, editionCount, standaloneVolumeID, author, addedOrder, finishedCount
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                sourceID = excluded.sourceID,
                title = excluded.title,
                coverURL = excluded.coverURL,
                volumeCount = excluded.volumeCount,
                unreadCount = excluded.unreadCount,
                \(updatedAtAssignment)itemKind = excluded.itemKind,
                editionCount = excluded.editionCount,
                standaloneVolumeID = excluded.standaloneVolumeID,
                author = excluded.author,
                addedOrder = \(addedOrderAssignment),
                finishedCount = excluded.finishedCount
            """,
            arguments: [
                item.id,
                sourceID,
                item.title,
                item.coverURL.map(files.storedURLString),
                item.volumeCount,
                item.unreadCount,
                item.updatedAt.timeIntervalSince1970,
                item.itemKind.rawValue,
                item.editionCount,
                item.standaloneVolumeID,
                item.author,
                item.addedOrder,
                item.finishedCount,
            ]
        )
    }

    private func upsertVolumes(
        _ volumes: [Volume],
        sourceID: String,
        authorUpdate: VolumeAuthorUpdate = .replace,
        serverReadStateUpdate: VolumeServerReadStateUpdate = .preserveExisting,
        db: Database
    ) throws {
        let authorOnConflict = switch authorUpdate {
        case .replace: "excluded.author"
        case .preserveExisting: "volumes.author"
        case .preserveIfMissing: "COALESCE(excluded.author, volumes.author)"
        }
        let keepsStoredReadState = switch serverReadStateUpdate {
        case .preserveExisting:
            "volumes.serverReadState IS NOT NULL"
        case .replaceFromServer:
            "EXISTS (SELECT 1 FROM pending_library_marks pm WHERE pm.volumeID = volumes.id)"
        }
        // The state and its place share one condition: chosen column by column, a stored state without a place
        // would take the place of another refresh.
        func storedOrIncoming(_ column: String) -> String {
            "CASE WHEN \(keepsStoredReadState) THEN volumes.\(column) ELSE excluded.\(column) END"
        }
        guard !volumes.isEmpty else { return }
        // A catalog refresh comes through here with every volume of a source, and `db.execute(sql:)` compiles
        // its statement at each call.
        let upsert = try db.cachedStatement(
            sql: """
            INSERT INTO volumes (
                id, sourceID, seriesID, title, volumeNumber, volumeEnd, coverURL, mediaKind, author,
                remoteWorkID, serverReadState, serverPlacePage, serverPlacePercent
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                sourceID = excluded.sourceID,
                seriesID = excluded.seriesID,
                title = excluded.title,
                volumeNumber = excluded.volumeNumber,
                volumeEnd = excluded.volumeEnd,
                coverURL = excluded.coverURL,
                mediaKind = excluded.mediaKind,
                author = \(authorOnConflict),
                remoteWorkID = COALESCE(excluded.remoteWorkID, volumes.remoteWorkID),
                serverReadState = \(storedOrIncoming("serverReadState")),
                serverPlacePage = \(storedOrIncoming("serverPlacePage")),
                serverPlacePercent = \(storedOrIncoming("serverPlacePercent"))
            """
        )
        for volume in volumes {
            try upsert.execute(
                arguments: [
                    volume.id,
                    sourceID,
                    volume.seriesID,
                    volume.title,
                    volume.volumeNumber,
                    volume.volumeEnd,
                    volume.coverURL.map(files.storedURLString),
                    volume.mediaKind.rawValue,
                    volume.author,
                    volume.remoteWorkID,
                    volume.serverReadState?.rawValue,
                    volume.serverPlace?.page,
                    volume.serverPlace?.percent,
                ]
            )
        }
    }

    func upsertEditions(
        _ collectedEditions: [(volumeID: String, edition: Edition)],
        encoder: JSONEncoder,
        db: Database
    ) throws {
        guard !collectedEditions.isEmpty else { return }
        // As for the volumes: both statements are compiled once for all the rows.
        let deleteStale = try db.cachedStatement(
            sql: """
            DELETE FROM editions
            WHERE volumeID = ? AND editionKey = ? AND id != ?
            """
        )
        let upsert = try db.cachedStatement(
            sql: """
            INSERT INTO editions (id, volumeID, editionKey, label, pageCount, isDefault, mediaKind, remoteURL, streamMetadata)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                volumeID = excluded.volumeID,
                editionKey = excluded.editionKey,
                label = excluded.label,
                pageCount = excluded.pageCount,
                isDefault = excluded.isDefault,
                mediaKind = excluded.mediaKind,
                remoteURL = excluded.remoteURL,
                streamMetadata = excluded.streamMetadata
            """
        )
        for (volumeID, edition) in collectedEditions {
            // Clear any stale row claiming the same (volumeID, editionKey) under a different ID.
            try deleteStale.execute(arguments: [volumeID, edition.key, edition.id])
            let streamData = try edition.streamMetadata.map { try encoder.encode($0) }
            try upsert.execute(
                arguments: [
                    edition.id,
                    volumeID,
                    edition.key,
                    edition.label,
                    edition.pageCount,
                    edition.isDefault,
                    edition.mediaKind.rawValue,
                    edition.remoteURL.map(files.storedURLString),
                    streamData,
                ]
            )
        }
    }

    private static func collectEditions(
        from volumes: [Volume],
        explicitEditions: [Edition]
    ) -> [(volumeID: String, edition: Edition)] {
        var byID: [String: (volumeID: String, edition: Edition)] = [:]
        var orderedIDs: [String] = []

        func record(volumeID: String, edition: Edition) {
            if byID[edition.id] == nil {
                orderedIDs.append(edition.id)
            }
            byID[edition.id] = (volumeID: volumeID, edition: edition)
        }

        for volume in volumes {
            for edition in volume.editions {
                record(volumeID: edition.volumeID ?? volume.id, edition: edition)
            }
        }
        for edition in explicitEditions {
            guard let volumeID = edition.volumeID else { continue }
            record(volumeID: volumeID, edition: edition)
        }

        return orderedIDs.compactMap { byID[$0] }
    }

    private func hydrateVolumes(
        _ volumeRows: [Row],
        includeEPUB: Bool,
        db: Database
    ) throws -> [Volume] {
        guard !volumeRows.isEmpty else { return [] }

        var volumeIDs: [String] = []
        var sourceIDByVolumeID: [String: String] = [:]
        volumeIDs.reserveCapacity(volumeRows.count)

        for row in volumeRows {
            let id: String = row["id"]
            let sourceID: String = row["sourceID"]
            volumeIDs.append(id)
            sourceIDByVolumeID[id] = sourceID
        }

        let editionsByVolume = try fetchEditionsByVolume(
            volumeIDs: volumeIDs,
            sourceIDByVolumeID: sourceIDByVolumeID,
            includeEPUB: includeEPUB,
            db: db
        )
        let progressByVolume = try Self.fetchLatestProgressByVolume(
            volumeIDs: volumeIDs,
            db: db
        )

        return try volumeRows.map { row in
            let id: String = row["id"]
            let mediaKindRaw: String = row["mediaKind"]
            guard let mediaKind = MediaKind(rawValue: mediaKindRaw) else {
                throw StorageError.invalidEnumValue(column: "volumes.mediaKind", value: mediaKindRaw)
            }
            let coverURLString: String? = row["coverURL"]
            let serverReadStateRaw: String? = row["serverReadState"]
            let serverReadState: ServerReadState?
            if let serverReadStateRaw {
                guard let parsed = ServerReadState(rawValue: serverReadStateRaw) else {
                    throw StorageError.invalidEnumValue(
                        column: "volumes.serverReadState",
                        value: serverReadStateRaw
                    )
                }
                serverReadState = parsed
            } else {
                serverReadState = nil
            }
            var serverPlace: ServerPlace?
            if let page: Int = row["serverPlacePage"], let percent: Int = row["serverPlacePercent"] {
                serverPlace = ServerPlace(page: page, percent: percent)
            }
            return Volume(
                id: id,
                sourceID: row["sourceID"],
                seriesID: row["seriesID"],
                title: row["title"],
                volumeNumber: row["volumeNumber"],
                volumeEnd: row["volumeEnd"],
                coverURL: coverURLString.flatMap(files.url(fromStored:)),
                mediaKind: mediaKind,
                editions: editionsByVolume[id] ?? [],
                progress: progressByVolume[id],
                author: row["author"],
                remoteWorkID: row["remoteWorkID"],
                serverReadState: serverReadState,
                serverPlace: serverPlace
            )
        }
    }

    private func fetchEditionsByVolume(
        volumeIDs: [String],
        sourceIDByVolumeID: [String: String],
        includeEPUB: Bool,
        db: Database
    ) throws -> [String: [Edition]] {
        guard !volumeIDs.isEmpty else { return [:] }

        let encodedVolumeIDs = try Self.encodeJSONIDList(volumeIDs)
        var editionSQL = """
        SELECT id, volumeID, editionKey, label, pageCount, isDefault, mediaKind, remoteURL, streamMetadata
        FROM editions
        WHERE volumeID IN (SELECT value FROM json_each(?))
        """
        var editionArgs: StatementArguments = [encodedVolumeIDs]
        if !includeEPUB {
            editionSQL += " AND mediaKind != ?"
            editionArgs += [MediaKind.epub.rawValue]
        }
        editionSQL += " ORDER BY isDefault DESC, label ASC, id ASC"

        let editionRows = try Row.fetchAll(db, sql: editionSQL, arguments: editionArgs)

        let downloadRows = try Row.fetchAll(
            db,
            sql: """
            SELECT sourceID, volumeID, editionKey, stateKind, bytesReceived, totalBytes, localPath, byteSize, errorReason
            FROM downloads
            WHERE volumeID IN (SELECT value FROM json_each(?))
            """,
            arguments: [encodedVolumeIDs]
        )

        var downloadStateByFullKey: [String: DownloadState] = [:]
        var downloadStateByVolumeEdition: [String: DownloadState] = [:]
        for row in downloadRows {
            let sourceID: String = row["sourceID"]
            let volumeID: String = row["volumeID"]
            let editionKey: String = row["editionKey"]
            let state = DownloadStateCodec.decode(from: row, files: files)
            downloadStateByFullKey["\(sourceID)\0\(volumeID)\0\(editionKey)"] = state
            downloadStateByVolumeEdition["\(volumeID)\0\(editionKey)"] = state
        }

        let decoder = JSONDecoder()
        var result: [String: [Edition]] = [:]
        for row in editionRows {
            let volumeID: String = row["volumeID"]
            let editionKey: String = row["editionKey"]
            let mediaKindRaw: String = row["mediaKind"]
            guard let mediaKind = MediaKind(rawValue: mediaKindRaw) else {
                throw StorageError.invalidEnumValue(column: "editions.mediaKind", value: mediaKindRaw)
            }

            let downloadState: DownloadState
            if let sourceID = sourceIDByVolumeID[volumeID],
               let matched = downloadStateByFullKey["\(sourceID)\0\(volumeID)\0\(editionKey)"]
            {
                downloadState = matched
            } else if sourceIDByVolumeID[volumeID] == nil,
                      let fallback = downloadStateByVolumeEdition["\(volumeID)\0\(editionKey)"]
            {
                downloadState = fallback
            } else {
                downloadState = .remote
            }

            let remoteURLString: String? = row["remoteURL"]
            let streamData: Data? = row["streamMetadata"]
            let streamMetadata = streamData.flatMap { try? decoder.decode(OPDSStreamMetadata.self, from: $0) }
            let edition = Edition(
                id: row["id"],
                key: editionKey,
                label: row["label"],
                pageCount: row["pageCount"],
                isDefault: row["isDefault"],
                mediaKind: mediaKind,
                downloadState: downloadState,
                volumeID: volumeID,
                remoteURL: remoteURLString.flatMap(files.url(fromStored:)),
                streamMetadata: streamMetadata
            )
            result[volumeID, default: []].append(edition)
        }
        return result
    }

    /// This device's latest place decides whether a volume is finished. Without one, the server's state does.
    private static func isFinished(_ progress: ReadingProgress?, serverReadState: ServerReadState?) -> Bool {
        progress?.isCompleted ?? (serverReadState == .finished)
    }

    /// A series' volumes, the libraries claiming them, and what says whether each is finished.
    private struct SeriesVolumeStates {
        var volumeIDs: [String]
        var volumeIDsByLibrary: [String: [String]]
        var serverReadStates: [String: ServerReadState]
        var progress: [String: ReadingProgress]

        func isFinished(_ volumeID: String) -> Bool {
            CatalogStore.isFinished(progress[volumeID], serverReadState: serverReadStates[volumeID])
        }
    }

    private static func fetchSeriesVolumeStates(seriesID: String, db: Database) throws -> SeriesVolumeStates {
        let rows = try Row.fetchAll(
            db,
            sql: """
            SELECT v.id, v.serverReadState, lv.libraryID
            FROM volumes v
            LEFT JOIN taiyaku_library_volumes lv ON lv.volumeID = v.id
            WHERE v.seriesID = ?
            """,
            arguments: [seriesID]
        )
        var volumeIDs: Set<String> = []
        var volumeIDsByLibrary: [String: [String]] = [:]
        var serverReadStates: [String: ServerReadState] = [:]
        for row in rows {
            let volumeID: String = row["id"]
            volumeIDs.insert(volumeID)
            serverReadStates[volumeID] = (row["serverReadState"] as String?).flatMap(ServerReadState.init(rawValue:))
            if let libraryID: String = row["libraryID"] {
                volumeIDsByLibrary[libraryID, default: []].append(volumeID)
            }
        }
        return SeriesVolumeStates(
            volumeIDs: Array(volumeIDs),
            volumeIDsByLibrary: volumeIDsByLibrary,
            serverReadStates: serverReadStates,
            progress: try fetchLatestProgressByVolume(volumeIDs: Array(volumeIDs), db: db)
        )
    }

    static func recalculateSeriesCounts(
        seriesID: String,
        keepsVolumeCount: Bool = false,
        db: Database
    ) throws {
        guard let seriesRow = try Row.fetchOne(
            db,
            sql: "SELECT itemKind, standaloneVolumeID, volumeCount FROM series WHERE id = ?",
            arguments: [seriesID]
        ) else {
            return
        }
        let itemKindRaw: String = seriesRow["itemKind"]
        let itemKind = CatalogItemKind(rawValue: itemKindRaw) ?? .series
        let standaloneVolumeID: String? = seriesRow["standaloneVolumeID"]
        let existingVolumeCount: Int = seriesRow["volumeCount"]

        var states = try fetchSeriesVolumeStates(seriesID: seriesID, db: db)
        let volumeIDs = states.volumeIDs

        if itemKind == .book {
            let targetVolumeIDs: [String]
            if let standaloneVolumeID {
                targetVolumeIDs = [standaloneVolumeID]
                if states.serverReadStates[standaloneVolumeID] == nil,
                   let raw = try String.fetchOne(
                       db,
                       sql: "SELECT serverReadState FROM volumes WHERE id = ?",
                       arguments: [standaloneVolumeID]
                   ),
                   let parsed = ServerReadState(rawValue: raw)
                {
                    states.serverReadStates[standaloneVolumeID] = parsed
                }
                // The standalone volume need not be one of the series' own.
                states.progress.merge(
                    try fetchLatestProgressByVolume(volumeIDs: [standaloneVolumeID], db: db)
                ) { _, latest in latest }
            } else if !volumeIDs.isEmpty {
                targetVolumeIDs = volumeIDs
            } else {
                return
            }

            let isCompleted = targetVolumeIDs.contains { states.isFinished($0) }
            let unreadCount = isCompleted ? 0 : 1
            let finishedCount = isCompleted ? 1 : 0
            try db.execute(
                sql: """
                UPDATE series
                SET volumeCount = 1,
                    unreadCount = ?,
                    finishedCount = CASE WHEN finishedCount IS NOT NULL THEN ? ELSE NULL END
                WHERE id = ?
                """,
                arguments: [unreadCount, finishedCount, seriesID]
            )
            for table in ["taiyaku_library_series", "taiyaku_group_series"] {
                try db.execute(
                    sql: """
                    UPDATE \(table)
                    SET volumeCount = 1,
                        unreadCount = ?,
                        finishedCount = CASE WHEN finishedCount IS NOT NULL THEN ? ELSE NULL END
                    WHERE seriesID = ?
                    """,
                    arguments: [unreadCount, finishedCount, seriesID]
                )
            }
            return
        }

        guard !volumeIDs.isEmpty else { return }

        let unreadCount = volumeIDs.filter { !states.isFinished($0) }.count
        let finishedCount = volumeIDs.count - unreadCount
        let seriesVolumeCount = keepsVolumeCount ? existingVolumeCount : volumeIDs.count
        let seriesFinishedCount = min(finishedCount, seriesVolumeCount)
        let seriesCounts: StatementArguments = [
            seriesVolumeCount, seriesVolumeCount - seriesFinishedCount, seriesFinishedCount, seriesID,
        ]

        let memberLibraryRows = try Row.fetchAll(
            db,
            sql: """
            SELECT libraryID, volumeCount, unreadCount
            FROM taiyaku_library_series
            WHERE seriesID = ?
            """,
            arguments: [seriesID]
        )

        if memberLibraryRows.isEmpty {
            try db.execute(
                sql: """
                UPDATE series
                SET volumeCount = ?,
                    unreadCount = ?,
                    finishedCount = CASE WHEN finishedCount IS NOT NULL THEN ? ELSE NULL END
                WHERE id = ?
                """,
                arguments: seriesCounts
            )
            return
        }

        let volumeIDsByLibrary = states.volumeIDsByLibrary
        let memberLibraryIDs = Set(memberLibraryRows.map { $0["libraryID"] as String })
        let hydratedMemberLibraryIDs = Set(volumeIDsByLibrary.keys).intersection(memberLibraryIDs)

        for libraryID in hydratedMemberLibraryIDs {
            let libVolumeIDs = volumeIDsByLibrary[libraryID] ?? []
            let libUnreadCount = libVolumeIDs.filter { !states.isFinished($0) }.count
            let libFinishedCount = libVolumeIDs.count - libUnreadCount
            try db.execute(
                sql: """
                UPDATE taiyaku_library_series
                SET unreadCount = ?,
                    finishedCount = CASE WHEN finishedCount IS NOT NULL THEN ? ELSE NULL END
                WHERE libraryID = ? AND seriesID = ?
                """,
                arguments: [libUnreadCount, libFinishedCount, libraryID, seriesID]
            )
        }

        if hydratedMemberLibraryIDs.count == memberLibraryRows.count {
            try db.execute(
                sql: """
                UPDATE series
                SET volumeCount = ?,
                    unreadCount = ?,
                    finishedCount = CASE WHEN finishedCount IS NOT NULL THEN ? ELSE NULL END
                WHERE id = ?
                """,
                arguments: seriesCounts
            )
        } else if !hydratedMemberLibraryIDs.isEmpty {
            let hydratedVolumeIDs = Set(
                hydratedMemberLibraryIDs.flatMap { volumeIDsByLibrary[$0] ?? [] }
            )
            let hydratedUnreadCount = hydratedVolumeIDs.filter {
                !states.isFinished($0)
            }.count
            let unhydratedUnreadCount = memberLibraryRows.reduce(0) { partial, row in
                let libraryID: String = row["libraryID"]
                guard !hydratedMemberLibraryIDs.contains(libraryID) else {
                    return partial
                }
                let persistedUnread: Int = row["unreadCount"]
                return partial + max(0, persistedUnread)
            }
            let combinedUnread = hydratedUnreadCount + unhydratedUnreadCount
            let cappedUnread = existingVolumeCount > 0
                ? min(combinedUnread, existingVolumeCount)
                : combinedUnread
            try db.execute(
                sql: """
                UPDATE series
                SET unreadCount = ?,
                    finishedCount = NULL
                WHERE id = ?
                """,
                arguments: [cappedUnread, seriesID]
            )
        } else {
            try db.execute(
                sql: """
                UPDATE series
                SET volumeCount = ?,
                    unreadCount = ?,
                    finishedCount = CASE WHEN finishedCount IS NOT NULL THEN ? ELSE NULL END
                WHERE id = ?
                """,
                arguments: seriesCounts
            )
            if memberLibraryRows.count == 1,
               let onlyRow = memberLibraryRows.first
            {
                let libraryID: String = onlyRow["libraryID"]
                let libVolumeCount: Int = onlyRow["volumeCount"]
                if libVolumeCount == volumeIDs.count {
                    try db.execute(
                        sql: """
                        UPDATE taiyaku_library_series
                        SET unreadCount = ?,
                            finishedCount = CASE WHEN finishedCount IS NOT NULL THEN ? ELSE NULL END
                        WHERE libraryID = ? AND seriesID = ?
                        """,
                        arguments: [unreadCount, finishedCount, libraryID, seriesID]
                    )
                }
            }
        }
        try recalculateGroupCounts(seriesID: seriesID, loaded: states, db: db)
    }

    /// Counts a series' unread and finished volumes again for each group listing it, or for `groupID`
    /// alone, a volume in two of the group's libraries once.
    ///
    /// The tile's volume count is written only when `claimsAreFresh`, by the store of a group load:
    /// stored claims can be older than the tile, so otherwise a volume the tile counts and they lack
    /// is unread.
    ///
    /// Until the volumes of every library of the group that holds the series are stored, the union is
    /// not known, and the group keeps the server's counts.
    private static func recalculateGroupCounts(
        seriesID: String,
        groupID: String? = nil,
        loaded: SeriesVolumeStates? = nil,
        claimsAreFresh: Bool = false,
        db: Database
    ) throws {
        let tileRows = try Row.fetchAll(
            db,
            sql: """
            SELECT groupID, volumeCount FROM taiyaku_group_series
            WHERE seriesID = ? AND groupID = IFNULL(?, groupID)
            """,
            arguments: [seriesID, groupID]
        )
        guard !tileRows.isEmpty else { return }

        let holderRows = try Row.fetchAll(
            db,
            sql: """
            SELECT tl.id, tl.groupID
            FROM taiyaku_library_series ls
            INNER JOIN taiyaku_libraries tl ON tl.id = ls.libraryID
            WHERE ls.seriesID = ?
            """,
            arguments: [seriesID]
        )
        var holderIDsByGroup: [String: [String]] = [:]
        for row in holderRows {
            if let groupID: String = row["groupID"] {
                holderIDsByGroup[groupID, default: []].append(row["id"])
            }
        }
        let states = try loaded ?? fetchSeriesVolumeStates(seriesID: seriesID, db: db)

        for tileRow in tileRows {
            let groupID: String = tileRow["groupID"]
            guard let holderIDs = holderIDsByGroup[groupID] else { continue }

            let union: Set<String>
            if holderIDs.allSatisfy({ states.volumeIDsByLibrary[$0] != nil }) {
                union = holderIDs.reduce(into: []) { $0.formUnion(states.volumeIDsByLibrary[$1] ?? []) }
            } else if states.volumeIDsByLibrary.isEmpty,
                      holderIDs.count == holderRows.count,
                      tileRow["volumeCount"] == states.volumeIDs.count
            {
                // Loaded without a library, so the volumes name none, and no library outside the group has any.
                union = Set(states.volumeIDs)
            } else {
                continue
            }

            let volumeCount: Int = claimsAreFresh ? union.count : tileRow["volumeCount"]
            // Claims older than the tile can hold a finished volume that it no longer counts.
            let finishedCount = min(union.filter { states.isFinished($0) }.count, volumeCount)
            try db.execute(
                sql: """
                UPDATE taiyaku_group_series
                SET volumeCount = ?,
                    unreadCount = ?,
                    finishedCount = CASE WHEN finishedCount IS NOT NULL THEN ? ELSE NULL END
                WHERE groupID = ? AND seriesID = ?
                """,
                arguments: [volumeCount, volumeCount - finishedCount, finishedCount, groupID, seriesID]
            )
        }
    }

    private static func fetchLatestProgressByVolume(
        volumeIDs: [String],
        db: Database
    ) throws -> [String: ReadingProgress] {
        guard !volumeIDs.isEmpty else { return [:] }

        let encodedVolumeIDs = try Self.encodeJSONIDList(volumeIDs)
        let sql = """
        SELECT volumeID, editionKey, pageIndex, totalPages, isCompleted, updatedAt, bookLocator
        FROM reading_progress
        WHERE volumeID IN (SELECT value FROM json_each(?))
        ORDER BY updatedAt DESC, editionKey ASC
        """

        let rows = try Row.fetchAll(db, sql: sql, arguments: [encodedVolumeIDs])
        var result: [String: ReadingProgress] = [:]
        for row in rows {
            let volumeID: String = row["volumeID"]
            if result[volumeID] == nil {
                result[volumeID] = ProgressStore.decodeProgress(from: row)
            }
        }
        return result
    }

    private static func decodePendingLibraryMark(from row: Row) throws -> PendingLibraryMark {
        let actionRaw: String = row["action"]
        guard let action = LibraryMarkAction(rawValue: actionRaw) else {
            throw StorageError.invalidEnumValue(
                column: "pending_library_marks.action",
                value: actionRaw
            )
        }
        return PendingLibraryMark(
            volumeID: row["volumeID"],
            sourceID: row["sourceID"],
            remoteWorkID: row["remoteWorkID"],
            action: action,
            updatedAt: Date(timeIntervalSince1970: row["updatedAt"])
        )
    }

    private static func decodeSource(from row: Row) throws -> Source {
        let kindRaw: String = row["kind"]
        guard let kind = SourceKind(rawValue: kindRaw) else {
            throw StorageError.invalidEnumValue(column: "sources.kind", value: kindRaw)
        }
        let baseURLString: String? = row["baseURL"]
        return Source(
            id: row["id"],
            kind: kind,
            name: row["name"],
            baseURL: baseURLString.flatMap(URL.init(string:)),
            authRef: row["authRef"],
            browsesLive: row["browsesLive"]
        )
    }

    private func decodeSeries(from row: Row) throws -> Series {
        let coverURLString: String? = row["coverURL"]
        let itemKindRaw: String = row["itemKind"]
        guard let itemKind = CatalogItemKind(rawValue: itemKindRaw) else {
            throw StorageError.invalidEnumValue(column: "series.itemKind", value: itemKindRaw)
        }
        return Series(
            id: row["id"],
            sourceID: row["sourceID"],
            title: row["title"],
            coverURL: coverURLString.flatMap(files.url(fromStored:)),
            volumeCount: row["volumeCount"],
            unreadCount: row["unreadCount"],
            updatedAt: Date(timeIntervalSince1970: row["updatedAt"]),
            itemKind: itemKind,
            editionCount: row["editionCount"],
            standaloneVolumeID: row["standaloneVolumeID"],
            author: row["author"],
            addedOrder: row["addedOrder"],
            finishedCount: row["finishedCount"]
        )
    }
}
