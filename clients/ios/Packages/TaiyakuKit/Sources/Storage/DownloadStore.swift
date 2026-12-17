import Foundation
import CoreModels
import GRDB

/// Persisted download queue and offline file record keyed by `(sourceID, volumeID, editionKey)`.
public struct DownloadRecord: Identifiable, Sendable, Hashable, Codable {
    public var id: String { "\(sourceID):\(volumeID):\(editionKey)" }
    public let sourceID: String
    public let volumeID: String
    public let editionKey: String
    public var remoteURL: URL?
    public var state: DownloadState
    public var updatedAt: Date
    public var directionContext: DirectionContext?

    public init(
        sourceID: String,
        volumeID: String,
        editionKey: String,
        remoteURL: URL? = nil,
        state: DownloadState,
        updatedAt: Date = Date(),
        directionContext: DirectionContext? = nil
    ) {
        self.sourceID = sourceID
        self.volumeID = volumeID
        self.editionKey = editionKey
        self.remoteURL = remoteURL
        self.state = state
        self.updatedAt = updatedAt
        self.directionContext = directionContext
    }
}

enum DownloadStateCodec {
    struct Columns {
        let stateKind: String
        let bytesReceived: Int64
        let totalBytes: Int64?
        let localPath: String?
        let byteSize: Int64
        let errorReason: String?
    }

    static func encode(
        _ state: DownloadState,
        sourceID: String,
        volumeID: String,
        editionKey: String,
        files: AppFileDirectories
    ) -> Columns {
        switch state {
        case .remote:
            return Columns(
                stateKind: "remote",
                bytesReceived: 0,
                totalBytes: nil,
                localPath: nil,
                byteSize: 0,
                errorReason: nil
            )
        case .queued:
            return Columns(
                stateKind: "queued",
                bytesReceived: 0,
                totalBytes: nil,
                localPath: nil,
                byteSize: 0,
                errorReason: nil
            )
        case let .downloading(bytesReceived, totalBytes):
            return Columns(
                stateKind: "downloading",
                bytesReceived: bytesReceived,
                totalBytes: totalBytes,
                localPath: nil,
                byteSize: 0,
                errorReason: nil
            )
        case .paused:
            return Columns(
                stateKind: "paused",
                bytesReceived: 0,
                totalBytes: nil,
                localPath: nil,
                byteSize: 0,
                errorReason: nil
            )
        case let .completed(localPath, byteSize):
            return Columns(
                stateKind: "completed",
                bytesReceived: byteSize,
                totalBytes: byteSize,
                localPath: files.storedDownloadPath(
                    localPath,
                    sourceID: sourceID,
                    volumeID: volumeID,
                    editionKey: editionKey
                ),
                byteSize: byteSize,
                errorReason: nil
            )
        case let .failed(reason):
            return Columns(
                stateKind: "failed",
                bytesReceived: 0,
                totalBytes: nil,
                localPath: nil,
                byteSize: 0,
                errorReason: reason
            )
        }
    }

    static func decode(from row: Row, files: AppFileDirectories) -> DownloadState {
        let kind: String = row["stateKind"]
        switch kind {
        case "remote":
            return .remote
        case "queued":
            return .queued
        case "downloading":
            let bytesReceived: Int64 = row["bytesReceived"]
            let totalBytes: Int64? = row["totalBytes"]
            return .downloading(bytesReceived: bytesReceived, totalBytes: totalBytes)
        case "paused":
            return .paused
        case "completed":
            let localPath: String = row["localPath"] ?? ""
            let byteSize: Int64 = row["byteSize"]
            return files.completedDownload(
                storedPath: localPath,
                byteSize: byteSize,
                sourceID: row["sourceID"],
                volumeID: row["volumeID"],
                editionKey: row["editionKey"]
            )
        case "failed":
            let reason: String = row["errorReason"] ?? "Download failed"
            return .failed(reason: reason)
        default:
            return .remote
        }
    }
}

/// Manages the persistent download queue and offline storage accounting.
public struct DownloadStore: Sendable {
    private let database: DatabaseManager
    private let files: AppFileDirectories

    /// Without `files`, paths are read and written exactly as given.
    public init(database: DatabaseManager, files: AppFileDirectories = AppFileDirectories()) {
        self.database = database
        self.files = files
    }

    /// The same store, reading and writing the paths of downloads that live in `files`.
    public func resolvingFiles(in files: AppFileDirectories) -> DownloadStore {
        DownloadStore(database: database, files: files)
    }

    /// Rewrites the app's own download paths that are still stored as absolute ones.
    ///
    /// Reading resolves both forms, so nothing is lost when this fails or never runs.
    public func storeRelativePaths() throws {
        try database.rewrite("localPath", of: "downloads", startingWith: "/") { path, row in
            files.storedDownloadPath(
                path,
                sourceID: row["sourceID"],
                volumeID: row["volumeID"],
                editionKey: row["editionKey"]
            )
        }
    }

    /// Enqueues an edition download (or resets an existing entry to `.queued`).
    /// Passing a `nil` `directionContext` preserves any previously saved context for retries.
    public func enqueue(
        sourceID: String,
        volumeID: String,
        editionKey: String,
        remoteURL: URL? = nil,
        directionContext: DirectionContext? = nil
    ) throws {
        let cols = DownloadStateCodec.encode(
            .queued,
            sourceID: sourceID,
            volumeID: volumeID,
            editionKey: editionKey,
            files: files
        )
        let now = Date().timeIntervalSince1970
        let contextData = try Self.encodeDirectionContext(directionContext)
        try database.dbQueue.write { db in
            try db.execute(
                sql: """
                INSERT INTO downloads (
                    sourceID, volumeID, editionKey, remoteURL,
                    stateKind, bytesReceived, totalBytes, localPath, byteSize, errorReason, updatedAt,
                    directionContext
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(sourceID, volumeID, editionKey) DO UPDATE SET
                    remoteURL = COALESCE(excluded.remoteURL, downloads.remoteURL),
                    stateKind = excluded.stateKind,
                    bytesReceived = excluded.bytesReceived,
                    totalBytes = excluded.totalBytes,
                    localPath = excluded.localPath,
                    byteSize = excluded.byteSize,
                    errorReason = excluded.errorReason,
                    updatedAt = excluded.updatedAt,
                    directionContext = COALESCE(excluded.directionContext, downloads.directionContext)
                """,
                arguments: [
                    sourceID,
                    volumeID,
                    editionKey,
                    remoteURL?.absoluteString,
                    cols.stateKind,
                    cols.bytesReceived,
                    cols.totalBytes,
                    cols.localPath,
                    cols.byteSize,
                    cols.errorReason,
                    now,
                    contextData,
                ]
            )
        }
    }

    /// Updates persisted `directionContext` snapshots on existing download rows in one transaction.
    public func updateDirectionContexts(
        _ updates: [(sourceID: String, volumeID: String, editionKey: String, directionContext: DirectionContext)]
    ) throws {
        guard !updates.isEmpty else { return }
        let encodedUpdates = try updates.map { update in
            (
                sourceID: update.sourceID,
                volumeID: update.volumeID,
                editionKey: update.editionKey,
                data: try Self.encodeDirectionContext(update.directionContext)
            )
        }
        try database.dbQueue.write { db in
            for update in encodedUpdates {
                try db.execute(
                    sql: """
                    UPDATE downloads
                    SET directionContext = ?
                    WHERE sourceID = ? AND volumeID = ? AND editionKey = ?
                    """,
                    arguments: [
                        update.data,
                        update.sourceID,
                        update.volumeID,
                        update.editionKey,
                    ]
                )
            }
        }
    }

    /// Updates the lifecycle state for a download entry (inserting it if absent).
    public func updateState(
        sourceID: String,
        volumeID: String,
        editionKey: String,
        state: DownloadState
    ) throws {
        let cols = DownloadStateCodec.encode(
            state,
            sourceID: sourceID,
            volumeID: volumeID,
            editionKey: editionKey,
            files: files
        )
        let now = Date().timeIntervalSince1970
        try database.dbQueue.write { db in
            try db.execute(
                sql: """
                INSERT INTO downloads (
                    sourceID, volumeID, editionKey, remoteURL,
                    stateKind, bytesReceived, totalBytes, localPath, byteSize, errorReason, updatedAt
                ) VALUES (?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(sourceID, volumeID, editionKey) DO UPDATE SET
                    stateKind = excluded.stateKind,
                    bytesReceived = excluded.bytesReceived,
                    totalBytes = excluded.totalBytes,
                    localPath = excluded.localPath,
                    byteSize = excluded.byteSize,
                    errorReason = excluded.errorReason,
                    updatedAt = excluded.updatedAt
                """,
                arguments: [
                    sourceID,
                    volumeID,
                    editionKey,
                    cols.stateKind,
                    cols.bytesReceived,
                    cols.totalBytes,
                    cols.localPath,
                    cols.byteSize,
                    cols.errorReason,
                    now,
                ]
            )
        }
    }

    /// Changes where a download is fetched from.
    public func updateRemoteURL(_ remoteURL: URL, sourceID: String, volumeID: String, editionKey: String) throws {
        try database.dbQueue.write { db in
            try db.execute(
                sql: """
                UPDATE downloads SET remoteURL = ?
                WHERE sourceID = ? AND volumeID = ? AND editionKey = ?
                """,
                arguments: [remoteURL.absoluteString, sourceID, volumeID, editionKey]
            )
        }
    }

    /// The addresses at which the catalog has the files of these volumes' downloads now, by the ID of the
    /// download, where they are not those the downloads have. Runs off the caller's thread.
    public func movedRemoteURLs(sourceID: String, volumeIDs: Set<String>) async throws -> [String: URL] {
        try await database.dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT d.volumeID, d.editionKey, d.remoteURL AS oldURL, e.remoteURL AS newURL
                FROM downloads d
                INNER JOIN editions e ON e.volumeID = d.volumeID AND e.editionKey = d.editionKey
                WHERE d.sourceID = ? AND d.remoteURL != e.remoteURL
                """,
                arguments: [sourceID]
            )
            var moved: [String: URL] = [:]
            for row in rows {
                let (volumeID, editionKey): (String, String) = (row["volumeID"], row["editionKey"])
                let (oldURL, newURL): (String, String) = (row["oldURL"], row["newURL"])
                // A server can sign its addresses anew in every answer.
                guard volumeIDs.contains(volumeID), oldURL.prefix(while: { $0 != "?" }) != newURL.prefix(while: { $0 != "?" })
                else {
                    continue
                }
                moved["\(sourceID):\(volumeID):\(editionKey)"] = URL(string: newURL)
            }
            return moved
        }
    }

    /// Removes the download file record without touching `reading_progress`.
    public func deleteDownloadFileRecord(
        sourceID: String,
        volumeID: String,
        editionKey: String
    ) throws {
        try database.dbQueue.write { db in
            try db.execute(
                sql: """
                DELETE FROM downloads
                WHERE sourceID = ? AND volumeID = ? AND editionKey = ?
                """,
                arguments: [sourceID, volumeID, editionKey]
            )
        }
    }

    /// Fetches a single download record if present.
    public func fetchDownload(
        sourceID: String,
        volumeID: String,
        editionKey: String
    ) throws -> DownloadRecord? {
        try database.dbQueue.read { db in
            let row = try Row.fetchOne(
                db,
                sql: """
                SELECT sourceID, volumeID, editionKey, remoteURL,
                       stateKind, bytesReceived, totalBytes, localPath, byteSize, errorReason, updatedAt,
                       directionContext
                FROM downloads
                WHERE sourceID = ? AND volumeID = ? AND editionKey = ?
                """,
                arguments: [sourceID, volumeID, editionKey]
            )
            return row.map(decodeRecord(from:))
        }
    }

    /// Fetches a single download record for `(sourceID, volumeID)` that carries a saved
    /// `directionContext` without scanning unrelated download rows.
    public func fetchDownloadWithDirectionContext(
        sourceID: String,
        volumeID: String
    ) throws -> DownloadRecord? {
        try database.dbQueue.read { db in
            let row = try Row.fetchOne(
                db,
                sql: """
                SELECT sourceID, volumeID, editionKey, remoteURL,
                       stateKind, bytesReceived, totalBytes, localPath, byteSize, errorReason, updatedAt,
                       directionContext
                FROM downloads
                WHERE sourceID = ? AND volumeID = ? AND directionContext IS NOT NULL
                ORDER BY updatedAt DESC, editionKey ASC
                LIMIT 1
                """,
                arguments: [sourceID, volumeID]
            )
            return row.map(decodeRecord(from:))
        }
    }

    /// Returns all persisted download records, most recently updated first.
    public func fetchAll() throws -> [DownloadRecord] {
        try database.dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT sourceID, volumeID, editionKey, remoteURL,
                       stateKind, bytesReceived, totalBytes, localPath, byteSize, errorReason, updatedAt,
                       directionContext
                FROM downloads
                ORDER BY updatedAt DESC, sourceID ASC, volumeID ASC, editionKey ASC
                """
            )
            return rows.map(decodeRecord(from:))
        }
    }

    /// Returns total completed download byte size grouped by `seriesID`.
    public func storageBytesBySeries() throws -> [String: Int64] {
        try database.dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT v.seriesID AS seriesID, COALESCE(SUM(d.byteSize), 0) AS totalBytes
                FROM downloads d
                INNER JOIN volumes v ON v.id = d.volumeID AND v.sourceID = d.sourceID
                WHERE d.stateKind = 'completed'
                GROUP BY v.seriesID
                """
            )
            var result: [String: Int64] = [:]
            for row in rows {
                let seriesID: String = row["seriesID"]
                let totalBytes: Int64 = row["totalBytes"]
                result[seriesID] = totalBytes
            }
            return result
        }
    }

    private static func encodeDirectionContext(_ context: DirectionContext?) throws -> Data? {
        try context.map { try JSONEncoder().encode($0) }
    }

    private func decodeRecord(from row: Row) -> DownloadRecord {
        let remoteURLString: String? = row["remoteURL"]
        let directionContextData: Data? = row["directionContext"]
        let directionContext = directionContextData.flatMap {
            try? JSONDecoder().decode(DirectionContext.self, from: $0)
        }
        return DownloadRecord(
            sourceID: row["sourceID"],
            volumeID: row["volumeID"],
            editionKey: row["editionKey"],
            remoteURL: remoteURLString.flatMap(URL.init(string:)),
            state: DownloadStateCodec.decode(from: row, files: files),
            updatedAt: Date(timeIntervalSince1970: row["updatedAt"]),
            directionContext: directionContext
        )
    }
}
