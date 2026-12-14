import Foundation
import CoreModels
import GRDB

/// Persists and queries sources, series, volumes, editions, and Continue Reading state.
public struct CatalogStore: Sendable {
    private let database: DatabaseManager

    public init(database: DatabaseManager) {
        self.database = database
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
    /// `true`, stale series, volumes, and editions belonging to `sourceID` that are absent from
    /// this full snapshot are deleted without touching `reading_progress` or `downloads`.
    public func upsertCatalog(
        sourceID: String,
        series: [Series],
        volumes: [Volume],
        editions: [Edition] = [],
        pruneMissing: Bool = true
    ) throws {
        let collectedEditions = Self.collectEditions(from: volumes, explicitEditions: editions)
        let encoder = JSONEncoder()

        try database.dbQueue.write { db in
            for item in series {
                try db.execute(
                    sql: """
                    INSERT INTO series (id, sourceID, title, coverURL, volumeCount, unreadCount, updatedAt)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        sourceID = excluded.sourceID,
                        title = excluded.title,
                        coverURL = excluded.coverURL,
                        volumeCount = excluded.volumeCount,
                        unreadCount = excluded.unreadCount,
                        updatedAt = excluded.updatedAt
                    """,
                    arguments: [
                        item.id,
                        sourceID,
                        item.title,
                        item.coverURL?.absoluteString,
                        item.volumeCount,
                        item.unreadCount,
                        item.updatedAt.timeIntervalSince1970,
                    ]
                )
            }

            for volume in volumes {
                try db.execute(
                    sql: """
                    INSERT INTO volumes (id, sourceID, seriesID, title, volumeNumber, coverURL, mediaKind)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        sourceID = excluded.sourceID,
                        seriesID = excluded.seriesID,
                        title = excluded.title,
                        volumeNumber = excluded.volumeNumber,
                        coverURL = excluded.coverURL,
                        mediaKind = excluded.mediaKind
                    """,
                    arguments: [
                        volume.id,
                        sourceID,
                        volume.seriesID,
                        volume.title,
                        volume.volumeNumber,
                        volume.coverURL?.absoluteString,
                        volume.mediaKind.rawValue,
                    ]
                )
            }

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
                        edition.remoteURL?.absoluteString,
                        streamData,
                    ]
                )
            }

            if pruneMissing {
                let keptEditionIDs = Set(collectedEditions.map { $0.edition.id })
                let existingEditionIDs = try String.fetchAll(
                    db,
                    sql: """
                    SELECT e.id
                    FROM editions e
                    INNER JOIN volumes v ON v.id = e.volumeID
                    WHERE v.sourceID = ?
                    """,
                    arguments: [sourceID]
                )
                for staleID in existingEditionIDs where !keptEditionIDs.contains(staleID) {
                    try db.execute(sql: "DELETE FROM editions WHERE id = ?", arguments: [staleID])
                }

                let keptVolumeIDs = Set(volumes.map(\.id))
                let existingVolumeIDs = try String.fetchAll(
                    db,
                    sql: "SELECT id FROM volumes WHERE sourceID = ?",
                    arguments: [sourceID]
                )
                for staleID in existingVolumeIDs where !keptVolumeIDs.contains(staleID) {
                    try db.execute(sql: "DELETE FROM volumes WHERE id = ?", arguments: [staleID])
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

    /// Fetches series optionally filtered by `sourceID`, excluding EPUB-only series when `includeEPUBOnly` is `false`.
    public func fetchSeries(sourceID: String? = nil, includeEPUBOnly: Bool = false) throws -> [Series] {
        try database.dbQueue.read { db in
            var clauses: [String] = []
            var arguments: StatementArguments = []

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
                SELECT s.id, s.sourceID, s.title, s.coverURL, s.volumeCount, s.unreadCount, s.updatedAt
                FROM series s
                \(whereClause)
                ORDER BY s.updatedAt DESC, s.title ASC, s.id ASC
                """,
                arguments: arguments
            )
            return rows.map(Self.decodeSeries(from:))
        }
    }

    /// Fetches volumes for a series, hydrating editions (with download state) and latest progress.
    public func fetchVolumes(seriesID: String, includeEPUB: Bool = false) throws -> [Volume] {
        try database.dbQueue.read { db in
            var sql = """
            SELECT id, sourceID, seriesID, title, volumeNumber, coverURL, mediaKind
            FROM volumes
            WHERE seriesID = ?
            """
            var arguments: StatementArguments = [seriesID]

            if !includeEPUB {
                sql += " AND mediaKind != ?"
                arguments += [MediaKind.epub.rawValue]
            }

            sql += " ORDER BY COALESCE(volumeNumber, 1e18) ASC, title ASC, id ASC"

            let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
            return try Self.hydrateVolumes(
                rows,
                includeEPUB: includeEPUB,
                onlyIncompleteProgress: false,
                db: db
            )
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
            let editionsMap = try Self.fetchEditionsByVolume(
                volumeIDs: [volumeID],
                sourceIDByVolumeID: sourceMap,
                includeEPUB: includeEPUB,
                db: db
            )
            return editionsMap[volumeID] ?? []
        }
    }

    /// Fetches in-progress volumes ordered by most recent `ReadingProgress.updatedAt` descending.
    public func fetchContinueReading(limit: Int = 20, includeEPUB: Bool = false) throws -> [Volume] {
        guard limit > 0 else { return [] }
        return try database.dbQueue.read { db in
            var whereClauses = ["rp.isCompleted = 0"]
            var arguments: StatementArguments = []

            if !includeEPUB {
                whereClauses.append("v.mediaKind != ?")
                arguments += [MediaKind.epub.rawValue]
            }

            arguments += [limit]

            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT v.id, v.sourceID, v.seriesID, v.title, v.volumeNumber, v.coverURL, v.mediaKind,
                       MAX(rp.updatedAt) AS latestProgressAt
                FROM volumes v
                INNER JOIN reading_progress rp ON rp.volumeID = v.id
                WHERE \(whereClauses.joined(separator: " AND "))
                GROUP BY v.id
                ORDER BY latestProgressAt DESC, v.id ASC
                LIMIT ?
                """,
                arguments: arguments
            )
            return try Self.hydrateVolumes(
                rows,
                includeEPUB: includeEPUB,
                onlyIncompleteProgress: true,
                db: db
            )
        }
    }

    // MARK: - Helpers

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

    private static func hydrateVolumes(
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
        let progressByVolume = try fetchLatestProgressByVolume(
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
                coverURL: coverURLString.flatMap(URL.init(string:)),
                mediaKind: mediaKind,
                editions: editionsByVolume[id] ?? [],
                progress: progressByVolume[id]
            )
        }
    }

    private static func fetchEditionsByVolume(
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
            let state = DownloadStateCodec.decode(from: row)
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
                remoteURL: remoteURLString.flatMap(URL.init(string:)),
                streamMetadata: streamMetadata
            )
            result[volumeID, default: []].append(edition)
        }
        return result
    }

    private static func recalculateSeriesCounts(seriesID: String, db: Database) throws {
        let volumeIDs = try String.fetchAll(
            db,
            sql: """
            SELECT id
            FROM volumes
            WHERE seriesID = ?
            """,
            arguments: [seriesID]
        )
        guard !volumeIDs.isEmpty else { return }

        let progressByVolume = try fetchLatestProgressByVolume(
            volumeIDs: volumeIDs,
            onlyIncomplete: false,
            db: db
        )
        let unreadCount = volumeIDs.filter { progressByVolume[$0]?.isCompleted != true }.count
        try db.execute(
            sql: """
            UPDATE series
            SET volumeCount = ?, unreadCount = ?
            WHERE id = ?
            """,
            arguments: [volumeIDs.count, unreadCount, seriesID]
        )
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

    private static func decodeSeries(from row: Row) -> Series {
        let coverURLString: String? = row["coverURL"]
        return Series(
            id: row["id"],
            sourceID: row["sourceID"],
            title: row["title"],
            coverURL: coverURLString.flatMap(URL.init(string:)),
            volumeCount: row["volumeCount"],
            unreadCount: row["unreadCount"],
            updatedAt: Date(timeIntervalSince1970: row["updatedAt"])
        )
    }
}
