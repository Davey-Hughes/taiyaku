import Foundation
import CoreModels
import GRDB

/// Persists and queries sources, series, volumes, editions, and Continue Reading state.
public struct CatalogStore: Sendable {
    /// Controls which author is written when a volume ID already exists.
    public enum VolumeAuthorUpdate: Sendable {
        case replace
        case preserveExisting
        case preserveIfMissing
    }

    private let database: DatabaseManager
    private let files: AppFileDirectories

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
                try db.execute(
                    sql: """
                    INSERT INTO sources (id, kind, name, baseURL, authRef)
                    VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        kind = excluded.kind,
                        name = excluded.name,
                        baseURL = excluded.baseURL,
                        authRef = excluded.authRef
                    """,
                    arguments: [
                        source.id,
                        source.kind.rawValue,
                        source.name,
                        source.baseURL?.absoluteString,
                        source.authRef,
                    ]
                )
            }
        }
    }

    /// Returns all configured sources with Taiyaku servers first, then OPDS, then Local,
    /// sorted alphabetically within each kind.
    public func fetchSources() throws -> [Source] {
        try database.dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, kind, name, baseURL, authRef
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
        try database.dbQueue.write { db in
            try db.execute(
                sql: "DELETE FROM downloads WHERE sourceID = ?",
                arguments: [id]
            )
            try db.execute(
                sql: """
                DELETE FROM reading_progress
                WHERE volumeID IN (SELECT id FROM volumes WHERE sourceID = ?)
                """,
                arguments: [id]
            )
            try db.execute(
                sql: "DELETE FROM sources WHERE id = ?",
                arguments: [id]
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
    public func upsertCatalog(
        sourceID: String,
        series: [Series],
        volumes: [Volume],
        editions: [Edition] = [],
        pruneMissing: Bool = true,
        pruneVolumesOnlyForSeriesIDs: Set<String>? = nil,
        volumeAuthorUpdate: VolumeAuthorUpdate = .replace
    ) throws {
        let collectedEditions = Self.collectEditions(from: volumes, explicitEditions: editions)
        let encoder = JSONEncoder()

        try database.dbQueue.write { db in
            for item in series {
                try upsertSeriesRow(item, sourceID: sourceID, db: db)
            }

            try upsertVolumes(volumes, sourceID: sourceID, authorUpdate: volumeAuthorUpdate, db: db)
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
    }

    /// Upserts Taiyaku server libraries and their series/volume membership tables for `sourceID`.
    ///
    /// Surviving `taiyaku_libraries` rows are updated in place via `ON CONFLICT(id) DO UPDATE`
    /// so existing `taiyaku_library_volumes` rows are not cascade-wiped. Stale volume
    /// memberships are pruned only for `pruneVolumeMembershipsForSeriesIDs` (or across the
    /// whole source when `nil`), plus any orphaned `volumeID`s.
    public func upsertTaiyakuLibraries(
        sourceID: String,
        libraries: [TaiyakuLibrary],
        seriesMemberships: [TaiyakuLibrarySeriesMembership],
        volumeMemberships: [TaiyakuLibraryVolumeMembership],
        pruneVolumeMembershipsForSeriesIDs: Set<String>? = nil
    ) throws {
        try database.dbQueue.write { db in
            let keptLibraryIDs = Set(libraries.map(\.id))
            let existingLibraryIDs = try String.fetchAll(
                db,
                sql: "SELECT id FROM taiyaku_libraries WHERE sourceID = ?",
                arguments: [sourceID]
            )
            for staleID in existingLibraryIDs where !keptLibraryIDs.contains(staleID) {
                try db.execute(sql: "DELETE FROM taiyaku_libraries WHERE id = ?", arguments: [staleID])
            }

            for library in libraries {
                try db.execute(
                    sql: """
                    INSERT INTO taiyaku_libraries (id, sourceID, remoteID, name, scanned, sortOrder)
                    VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        sourceID = excluded.sourceID,
                        remoteID = excluded.remoteID,
                        name = excluded.name,
                        scanned = excluded.scanned,
                        sortOrder = excluded.sortOrder
                    """,
                    arguments: [
                        library.id,
                        sourceID,
                        library.remoteID,
                        library.name,
                        library.scanned,
                        library.sortOrder,
                    ]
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
                        libraryID, seriesID, sourceID, coverURL, volumeCount, editionCount, unreadCount, sortOrder, author
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(libraryID, seriesID) DO UPDATE SET
                        sourceID = excluded.sourceID,
                        coverURL = excluded.coverURL,
                        volumeCount = excluded.volumeCount,
                        editionCount = excluded.editionCount,
                        unreadCount = excluded.unreadCount,
                        sortOrder = excluded.sortOrder,
                        author = excluded.author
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
        let collectedEditions = Self.collectEditions(from: volumes, explicitEditions: editions)
        let encoder = JSONEncoder()
        let keptVolumeIDs = Set(volumes.map(\.id))
        let keptEditionIDs = Set(collectedEditions.map { $0.edition.id })

        try database.dbQueue.write { db in
            if let taiyakuLibraryID {
                try db.execute(
                    sql: """
                    INSERT INTO series (
                        id, sourceID, title, coverURL, volumeCount, unreadCount, updatedAt,
                        itemKind, editionCount, standaloneVolumeID, author
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        title = excluded.title,
                        coverURL = COALESCE(series.coverURL, excluded.coverURL),
                        updatedAt = excluded.updatedAt,
                        author = COALESCE(series.author, excluded.author)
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
                    ]
                )

                try db.execute(
                    sql: """
                    INSERT INTO taiyaku_library_series (
                        libraryID, seriesID, sourceID, coverURL, volumeCount, editionCount, unreadCount, sortOrder, author
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?)
                    ON CONFLICT(libraryID, seriesID) DO UPDATE SET
                        sourceID = excluded.sourceID,
                        coverURL = excluded.coverURL,
                        volumeCount = excluded.volumeCount,
                        editionCount = excluded.editionCount,
                        unreadCount = excluded.unreadCount,
                        author = COALESCE(excluded.author, taiyaku_library_series.author)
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
                    ]
                )

                try upsertVolumes(volumes, sourceID: sourceID, authorUpdate: .preserveExisting, db: db)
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
                try upsertSeriesRow(series, sourceID: sourceID, db: db)
                try upsertVolumes(volumes, sourceID: sourceID, db: db)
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
        }
    }

    /// Fetches synced Taiyaku server libraries, optionally filtered by `sourceID`.
    public func fetchTaiyakuLibraries(sourceID: String? = nil) throws -> [TaiyakuLibrary] {
        try database.dbQueue.read { db in
            var sql = """
            SELECT id, sourceID, remoteID, name, scanned, sortOrder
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
                    sortOrder: row["sortOrder"]
                )
            }
        }
    }

    /// Returns all Taiyaku remote library IDs containing `seriesID` under `sourceID`.
    /// Reads series-wide projections from `taiyaku_library_series` (including synthetic unfiled
    /// series) so disjoint volume distributions or scoped detail refreshes do not narrow the set.
    public func directionLibraryIDs(forSeriesID seriesID: String, sourceID: String) throws -> Set<Int> {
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
    public func recalculateUnreadCount(seriesID: String) throws {
        try database.dbQueue.write { db in
            try Self.recalculateSeriesCounts(seriesID: seriesID, db: db)
        }
    }

    /// Fetches the distinct `MediaKind` values present in each series in a single SQLite read.
    ///
    /// Uses edition media kinds when editions exist for a volume, falling back to the volume's
    /// own `mediaKind` when a volume has no edition rows yet.
    public func fetchMediaKindsBySeriesID() throws -> [String: Set<MediaKind>] {
        try database.dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT DISTINCT v.seriesID, COALESCE(e.mediaKind, v.mediaKind) AS mediaKind
                FROM volumes v
                LEFT JOIN editions e ON e.volumeID = v.id
                """
            )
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
    }

    /// Fetches series optionally filtered by `sourceID` and/or `taiyakuLibraryID`,
    /// excluding EPUB-only series when `includeEPUBOnly` is `false`.
    public func fetchSeries(
        sourceID: String? = nil,
        taiyakuLibraryID: String? = nil,
        includeEPUBOnly: Bool = false,
        fallbackToGlobalAuthor: Bool = true
    ) throws -> [Series] {
        try database.dbQueue.read { db in
            var clauses: [String] = []
            var arguments: StatementArguments = []

            if let taiyakuLibraryID {
                arguments += [taiyakuLibraryID]

                if let sourceID {
                    clauses.append("s.sourceID = ?")
                    arguments += [sourceID]
                }

                if !includeEPUBOnly {
                    clauses.append("""
                    (
                        NOT EXISTS (
                            SELECT 1
                            FROM volumes v
                            WHERE v.seriesID = s.id
                              AND (
                                  EXISTS (
                                      SELECT 1
                                      FROM taiyaku_library_volumes lv3
                                      WHERE lv3.libraryID = ? AND lv3.volumeID = v.id
                                  )
                                  OR (
                                      NOT EXISTS (
                                          SELECT 1
                                          FROM taiyaku_library_volumes lv2
                                          INNER JOIN volumes v2 ON v2.id = lv2.volumeID
                                          WHERE lv2.libraryID = ? AND v2.seriesID = s.id
                                      )
                                      AND NOT EXISTS (
                                          SELECT 1
                                          FROM taiyaku_library_volumes lv_other
                                          WHERE lv_other.volumeID = v.id AND lv_other.libraryID != ?
                                      )
                                  )
                              )
                        )
                        OR EXISTS (
                            SELECT 1
                            FROM volumes v
                            WHERE v.seriesID = s.id
                              AND v.mediaKind != ?
                              AND (
                                  EXISTS (
                                      SELECT 1
                                      FROM taiyaku_library_volumes lv3
                                      WHERE lv3.libraryID = ? AND lv3.volumeID = v.id
                                  )
                                  OR (
                                      NOT EXISTS (
                                          SELECT 1
                                          FROM taiyaku_library_volumes lv2
                                          INNER JOIN volumes v2 ON v2.id = lv2.volumeID
                                          WHERE lv2.libraryID = ? AND v2.seriesID = s.id
                                      )
                                      AND NOT EXISTS (
                                          SELECT 1
                                          FROM taiyaku_library_volumes lv_other
                                          WHERE lv_other.volumeID = v.id AND lv_other.libraryID != ?
                                      )
                                  )
                              )
                        )
                    )
                    """)
                    arguments += [
                        taiyakuLibraryID,
                        taiyakuLibraryID,
                        taiyakuLibraryID,
                        MediaKind.epub.rawValue,
                        taiyakuLibraryID,
                        taiyakuLibraryID,
                        taiyakuLibraryID,
                    ]
                }

                let whereClause = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
                let seriesAuthor = fallbackToGlobalAuthor ? "COALESCE(ls.author, s.author)" : "ls.author"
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
                        CASE WHEN s.itemKind = 'book' AND lv.hasAuthorProjection
                             THEN lv.author ELSE \(seriesAuthor) END AS author
                    FROM series s
                    INNER JOIN taiyaku_library_series ls
                        ON ls.seriesID = s.id AND ls.libraryID = ?
                    LEFT JOIN taiyaku_library_volumes lv
                        ON lv.volumeID = s.standaloneVolumeID AND lv.libraryID = ls.libraryID
                    \(whereClause)
                    ORDER BY ls.sortOrder ASC, s.title COLLATE NOCASE ASC, s.id ASC
                    """,
                    arguments: arguments
                )
                return try rows.map(decodeSeries(from:))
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
                    s.author
                FROM series s
                \(whereClause)
                ORDER BY s.updatedAt DESC, s.title ASC, s.id ASC
                """,
                arguments: arguments
            )
            return try rows.map(decodeSeries(from:))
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
        taiyakuLibraryID: String?
    ) throws -> [VolumeSearchMetadata] {
        try database.dbQueue.read { db in
            let authorSQL = taiyakuLibraryID == nil ? "v.author" : Self.scopedVolumeAuthorSQL
            var sql = "SELECT v.seriesID, v.title, \(authorSQL) AS author FROM volumes v"
            var arguments: StatementArguments = []
            if let taiyakuLibraryID {
                // A cached volume with no membership may have been loaded in a wider scope.
                sql += "\n" + Self.scopedVolumeJoinSQL + " WHERE lv.volumeID IS NOT NULL"
                arguments += [taiyakuLibraryID]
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

    /// Fetches volumes for a series, optionally scoped to `taiyakuLibraryID` when library-volume
    /// memberships exist for `(taiyakuLibraryID, seriesID)`, hydrating editions and latest progress.
    public func fetchVolumes(
        seriesID: String,
        taiyakuLibraryID: String? = nil,
        includeEPUB: Bool = false
    ) throws -> [Volume] {
        try database.dbQueue.read { db in
            let authorSQL = taiyakuLibraryID == nil ? "v.author" : Self.scopedVolumeAuthorSQL
            var sql = """
            SELECT v.id, v.sourceID, v.seriesID, v.title, v.volumeNumber, v.coverURL, v.mediaKind, \(authorSQL) AS author
            FROM volumes v
            """
            var arguments: StatementArguments = []
            if let taiyakuLibraryID {
                sql += "\n" + Self.scopedVolumeJoinSQL
                arguments += [taiyakuLibraryID]
            }
            sql += " WHERE v.seriesID = ?"
            arguments += [seriesID]

            if let taiyakuLibraryID {
                let hasScopedMemberships = try Int.fetchOne(
                    db,
                    sql: """
                    SELECT 1
                    FROM taiyaku_library_volumes lv
                    INNER JOIN volumes v ON v.id = lv.volumeID
                    WHERE lv.libraryID = ? AND v.seriesID = ?
                    LIMIT 1
                    """,
                    arguments: [taiyakuLibraryID, seriesID]
                ) != nil

                if hasScopedMemberships {
                    sql += " AND lv.volumeID IS NOT NULL"
                } else {
                    sql += """
                     AND EXISTS (
                         SELECT 1
                         FROM taiyaku_library_series ls
                         WHERE ls.libraryID = ? AND ls.seriesID = v.seriesID
                     )
                     AND NOT EXISTS (
                         SELECT 1
                         FROM taiyaku_library_volumes lv_other
                         WHERE lv_other.volumeID = v.id AND lv_other.libraryID != ?
                     )
                    """
                    arguments += [taiyakuLibraryID, taiyakuLibraryID]
                }
            }

            if !includeEPUB {
                sql += " AND v.mediaKind != ?"
                arguments += [MediaKind.epub.rawValue]
            }

            sql += " ORDER BY COALESCE(v.volumeNumber, 1e18) ASC, v.title ASC, v.id ASC"

            let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
            return try hydrateVolumes(
                rows,
                includeEPUB: includeEPUB,
                onlyIncompleteProgress: false,
                db: db
            )
        }
    }

    /// Fetches a single volume by `id`, hydrating editions (with download state) and latest progress.
    public func fetchVolume(id: String, includeEPUB: Bool = true) throws -> Volume? {
        try database.dbQueue.read { db in
            var sql = """
            SELECT id, sourceID, seriesID, title, volumeNumber, coverURL, mediaKind, author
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
                onlyIncompleteProgress: false,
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

    /// Fetches in-progress volumes ordered by most recent `ReadingProgress.updatedAt` descending,
    /// optionally scoped to `sourceID` and/or `taiyakuLibraryID`.
    public func fetchContinueReading(
        limit: Int = 20,
        sourceID: String? = nil,
        taiyakuLibraryID: String? = nil,
        includeEPUB: Bool = false
    ) throws -> [Volume] {
        guard limit > 0 else { return [] }
        return try database.dbQueue.read { db in
            var whereClauses = ["rp.isCompleted = 0"]
            var arguments: StatementArguments = []

            let authorSQL = taiyakuLibraryID == nil ? "v.author" : Self.scopedVolumeAuthorSQL
            let libraryJoin = taiyakuLibraryID == nil ? "" : Self.scopedVolumeJoinSQL
            if let taiyakuLibraryID {
                arguments += [taiyakuLibraryID]
            }

            if let sourceID {
                whereClauses.append("v.sourceID = ?")
                arguments += [sourceID]
            }

            if let taiyakuLibraryID {
                whereClauses.append("""
                (
                    lv.volumeID IS NOT NULL
                    OR (
                        EXISTS (
                            SELECT 1
                            FROM taiyaku_library_series ls
                            WHERE ls.libraryID = ? AND ls.seriesID = v.seriesID
                        )
                        AND NOT EXISTS (
                            SELECT 1
                            FROM taiyaku_library_volumes lv_self
                            INNER JOIN volumes v_self ON v_self.id = lv_self.volumeID
                            WHERE lv_self.libraryID = ? AND v_self.seriesID = v.seriesID
                        )
                        AND NOT EXISTS (
                            SELECT 1
                            FROM taiyaku_library_volumes lv_other
                            WHERE lv_other.volumeID = v.id AND lv_other.libraryID != ?
                        )
                    )
                )
                """)
                arguments += [taiyakuLibraryID, taiyakuLibraryID, taiyakuLibraryID]
            }

            if !includeEPUB {
                whereClauses.append("v.mediaKind != ?")
                arguments += [MediaKind.epub.rawValue]
            }

            arguments += [limit]

            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT v.id, v.sourceID, v.seriesID, v.title, v.volumeNumber, v.coverURL, v.mediaKind, \(authorSQL) AS author,
                       MAX(rp.updatedAt) AS latestProgressAt
                FROM volumes v
                INNER JOIN reading_progress rp ON rp.volumeID = v.id
                \(libraryJoin)
                WHERE \(whereClauses.joined(separator: " AND "))
                GROUP BY v.id
                ORDER BY latestProgressAt DESC, v.id ASC
                LIMIT ?
                """,
                arguments: arguments
            )
            return try hydrateVolumes(
                rows,
                includeEPUB: includeEPUB,
                onlyIncompleteProgress: true,
                db: db
            )
        }
    }

    // MARK: - Helpers

    private static let scopedVolumeJoinSQL = """
        LEFT JOIN taiyaku_library_volumes lv ON lv.volumeID = v.id AND lv.libraryID = ?
        """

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

    private func upsertSeriesRow(_ item: Series, sourceID: String, db: Database) throws {
        try db.execute(
            sql: """
            INSERT INTO series (
                id, sourceID, title, coverURL, volumeCount, unreadCount, updatedAt,
                itemKind, editionCount, standaloneVolumeID, author
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                sourceID = excluded.sourceID,
                title = excluded.title,
                coverURL = excluded.coverURL,
                volumeCount = excluded.volumeCount,
                unreadCount = excluded.unreadCount,
                updatedAt = excluded.updatedAt,
                itemKind = excluded.itemKind,
                editionCount = excluded.editionCount,
                standaloneVolumeID = excluded.standaloneVolumeID,
                author = excluded.author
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
            ]
        )
    }

    private func upsertVolumes(
        _ volumes: [Volume],
        sourceID: String,
        authorUpdate: VolumeAuthorUpdate = .replace,
        db: Database
    ) throws {
        let authorOnConflict = switch authorUpdate {
        case .replace: "excluded.author"
        case .preserveExisting: "volumes.author"
        case .preserveIfMissing: "COALESCE(excluded.author, volumes.author)"
        }
        for volume in volumes {
            try db.execute(
                sql: """
                INSERT INTO volumes (id, sourceID, seriesID, title, volumeNumber, coverURL, mediaKind, author)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    sourceID = excluded.sourceID,
                    seriesID = excluded.seriesID,
                    title = excluded.title,
                    volumeNumber = excluded.volumeNumber,
                    coverURL = excluded.coverURL,
                    mediaKind = excluded.mediaKind,
                    author = \(authorOnConflict)
                """,
                arguments: [
                    volume.id,
                    sourceID,
                    volume.seriesID,
                    volume.title,
                    volume.volumeNumber,
                    volume.coverURL.map(files.storedURLString),
                    volume.mediaKind.rawValue,
                    volume.author,
                ]
            )
        }
    }

    private func upsertEditions(
        _ collectedEditions: [(volumeID: String, edition: Edition)],
        encoder: JSONEncoder,
        db: Database
    ) throws {
        for (volumeID, edition) in collectedEditions {
            // Clear any stale row claiming the same (volumeID, editionKey) under a different ID.
            try db.execute(
                sql: """
                DELETE FROM editions
                WHERE volumeID = ? AND editionKey = ? AND id != ?
                """,
                arguments: [volumeID, edition.key, edition.id]
            )
            let streamData = try edition.streamMetadata.map { try encoder.encode($0) }
            try db.execute(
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
                """,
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
        onlyIncompleteProgress: Bool,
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
            onlyIncomplete: onlyIncompleteProgress,
            db: db
        )

        return try volumeRows.map { row in
            let id: String = row["id"]
            let mediaKindRaw: String = row["mediaKind"]
            guard let mediaKind = MediaKind(rawValue: mediaKindRaw) else {
                throw StorageError.invalidEnumValue(column: "volumes.mediaKind", value: mediaKindRaw)
            }
            let coverURLString: String? = row["coverURL"]
            return Volume(
                id: id,
                sourceID: row["sourceID"],
                seriesID: row["seriesID"],
                title: row["title"],
                volumeNumber: row["volumeNumber"],
                coverURL: coverURLString.flatMap(files.url(fromStored:)),
                mediaKind: mediaKind,
                editions: editionsByVolume[id] ?? [],
                progress: progressByVolume[id],
                author: row["author"]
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

        let placeholders = Array(repeating: "?", count: volumeIDs.count).joined(separator: ", ")
        var editionSQL = """
        SELECT id, volumeID, editionKey, label, pageCount, isDefault, mediaKind, remoteURL, streamMetadata
        FROM editions
        WHERE volumeID IN (\(placeholders))
        """
        var editionArgs = StatementArguments(volumeIDs)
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
            WHERE volumeID IN (\(placeholders))
            """,
            arguments: StatementArguments(volumeIDs)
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

    private static func recalculateSeriesCounts(seriesID: String, db: Database) throws {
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

        let volumeIDs = try String.fetchAll(
            db,
            sql: """
            SELECT id
            FROM volumes
            WHERE seriesID = ?
            """,
            arguments: [seriesID]
        )

        if itemKind == .book {
            let targetVolumeIDs: [String]
            if let standaloneVolumeID {
                targetVolumeIDs = [standaloneVolumeID]
            } else if !volumeIDs.isEmpty {
                targetVolumeIDs = volumeIDs
            } else {
                return
            }

            let progressByVolume = try fetchLatestProgressByVolume(
                volumeIDs: targetVolumeIDs,
                onlyIncomplete: false,
                db: db
            )
            let isCompleted = targetVolumeIDs.contains { progressByVolume[$0]?.isCompleted == true }
            let unreadCount = isCompleted ? 0 : 1
            try db.execute(
                sql: """
                UPDATE series
                SET volumeCount = 1, unreadCount = ?
                WHERE id = ?
                """,
                arguments: [unreadCount, seriesID]
            )
            try db.execute(
                sql: """
                UPDATE taiyaku_library_series
                SET volumeCount = 1, unreadCount = ?
                WHERE seriesID = ?
                """,
                arguments: [unreadCount, seriesID]
            )
            return
        }

        guard !volumeIDs.isEmpty else { return }

        let progressByVolume = try fetchLatestProgressByVolume(
            volumeIDs: volumeIDs,
            onlyIncomplete: false,
            db: db
        )
        let unreadCount = volumeIDs.filter { progressByVolume[$0]?.isCompleted != true }.count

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
                SET volumeCount = ?, unreadCount = ?
                WHERE id = ?
                """,
                arguments: [volumeIDs.count, unreadCount, seriesID]
            )
            return
        }

        let hydratedLibraryRows = try Row.fetchAll(
            db,
            sql: """
            SELECT lv.libraryID, lv.volumeID
            FROM taiyaku_library_volumes lv
            INNER JOIN volumes v ON v.id = lv.volumeID
            WHERE v.seriesID = ?
            """,
            arguments: [seriesID]
        )
        var volumeIDsByLibrary: [String: [String]] = [:]
        for row in hydratedLibraryRows {
            let libraryID: String = row["libraryID"]
            let volumeID: String = row["volumeID"]
            volumeIDsByLibrary[libraryID, default: []].append(volumeID)
        }

        let memberLibraryIDs = Set(memberLibraryRows.map { $0["libraryID"] as String })
        let hydratedMemberLibraryIDs = Set(volumeIDsByLibrary.keys).intersection(memberLibraryIDs)

        for libraryID in hydratedMemberLibraryIDs {
            let libVolumeIDs = volumeIDsByLibrary[libraryID] ?? []
            let libUnreadCount = libVolumeIDs.filter { progressByVolume[$0]?.isCompleted != true }.count
            try db.execute(
                sql: """
                UPDATE taiyaku_library_series
                SET unreadCount = ?
                WHERE libraryID = ? AND seriesID = ?
                """,
                arguments: [libUnreadCount, libraryID, seriesID]
            )
        }

        if hydratedMemberLibraryIDs.count == memberLibraryRows.count {
            try db.execute(
                sql: """
                UPDATE series
                SET volumeCount = ?, unreadCount = ?
                WHERE id = ?
                """,
                arguments: [volumeIDs.count, unreadCount, seriesID]
            )
        } else if !hydratedMemberLibraryIDs.isEmpty {
            let hydratedVolumeIDs = Set(
                hydratedMemberLibraryIDs.flatMap { volumeIDsByLibrary[$0] ?? [] }
            )
            let hydratedUnreadCount = hydratedVolumeIDs.filter {
                progressByVolume[$0]?.isCompleted != true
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
                SET unreadCount = ?
                WHERE id = ?
                """,
                arguments: [cappedUnread, seriesID]
            )
        } else {
            try db.execute(
                sql: """
                UPDATE series
                SET volumeCount = ?, unreadCount = ?
                WHERE id = ?
                """,
                arguments: [volumeIDs.count, unreadCount, seriesID]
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
                        SET unreadCount = ?
                        WHERE libraryID = ? AND seriesID = ?
                        """,
                        arguments: [unreadCount, libraryID, seriesID]
                    )
                }
            }
        }
    }

    private static func fetchLatestProgressByVolume(
        volumeIDs: [String],
        onlyIncomplete: Bool,
        db: Database
    ) throws -> [String: ReadingProgress] {
        guard !volumeIDs.isEmpty else { return [:] }

        let placeholders = Array(repeating: "?", count: volumeIDs.count).joined(separator: ", ")
        var sql = """
        SELECT volumeID, editionKey, pageIndex, totalPages, isCompleted, updatedAt, bookLocator
        FROM reading_progress
        WHERE volumeID IN (\(placeholders))
        """
        if onlyIncomplete {
            sql += " AND isCompleted = 0"
        }
        sql += " ORDER BY updatedAt DESC, editionKey ASC"

        let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(volumeIDs))
        var result: [String: ReadingProgress] = [:]
        for row in rows {
            let volumeID: String = row["volumeID"]
            if result[volumeID] == nil {
                result[volumeID] = ProgressStore.decodeProgress(from: row)
            }
        }
        return result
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
            authRef: row["authRef"]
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
            author: row["author"]
        )
    }
}
