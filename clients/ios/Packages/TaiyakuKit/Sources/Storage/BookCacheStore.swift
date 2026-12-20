import CryptoKit
import Foundation
import GRDB

/// Metadata row tracking a volume's cached `/book` payload across the pinned and streamed tiers.
public struct CachedBookRecord: Sendable, Equatable {
    public let volumeID: String
    public let sourceID: String
    public let workSlug: String
    public let etag: String?
    public let isPinned: Bool
    public let pinnedEditions: Set<String>
    public let streamedBytes: Int64
    public let updatedAt: Date
    public let lastAccessedAt: Date

    public init(
        volumeID: String,
        sourceID: String,
        workSlug: String,
        etag: String?,
        isPinned: Bool,
        pinnedEditions: Set<String>,
        streamedBytes: Int64,
        updatedAt: Date,
        lastAccessedAt: Date
    ) {
        self.volumeID = volumeID
        self.sourceID = sourceID
        self.workSlug = workSlug
        self.etag = etag
        self.isPinned = isPinned
        self.pinnedEditions = pinnedEditions
        self.streamedBytes = streamedBytes
        self.updatedAt = updatedAt
        self.lastAccessedAt = lastAccessedAt
    }
}

/// Two-tier offline store for `/book` JSON payloads and edition images.
///
/// Pinned entries live under `pinnedRootDirectory` and survive streamed cache clearing and LRU
/// eviction. Streamed entries live under `streamedRootDirectory` and may be evicted once the
/// streamed byte budget is exceeded. All file mutations run inside the SQLite write queue so
/// directory state and `taiyaku_book_cache` rows stay consistent under concurrent access.
public final class BookCacheStore: Sendable {
    private struct BookMetadata: Codable, Sendable {
        let etag: String?
    }

    private struct ImageMetadata: Codable, Sendable {
        let mimeType: String?
        let imageVersion: String?
    }

    private static let bookFileName = "book.json"
    private static let bookMetadataFileName = "book.meta.json"
    private static let imagesDirectoryName = "images"

    private let database: DatabaseManager
    public let pinnedRootDirectory: URL
    public let streamedRootDirectory: URL
    private let now: @Sendable () -> Date

    public init(
        database: DatabaseManager,
        pinnedRootDirectory: URL,
        streamedRootDirectory: URL,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.database = database
        self.pinnedRootDirectory = pinnedRootDirectory
        self.streamedRootDirectory = streamedRootDirectory
        self.now = now
    }

    /// Saves `/book` JSON to the pinned tier when `pinEditionKey` is non-nil, otherwise to the
    /// streamed tier. Saving a streamed refresh never unpins an already-pinned volume.
    public func saveBookJSON(
        _ data: Data,
        etag: String?,
        volumeID: String,
        sourceID: String,
        workSlug: String,
        pinEditionKey: String?
    ) throws {
        let timestamp = now()
        try database.dbQueue.write { db in
            let existing = try Self.fetchRecord(db, volumeID: volumeID)
            let isPinning = pinEditionKey != nil
            let tierRoot = isPinning ? pinnedRootDirectory : streamedRootDirectory
            let volumeDir = Self.volumeDirectory(root: tierRoot, sourceID: sourceID, volumeID: volumeID)
            try FileManager.default.createDirectory(at: volumeDir, withIntermediateDirectories: true)
            let fileURL = volumeDir.appendingPathComponent(Self.bookFileName, isDirectory: false)
            try data.write(to: fileURL, options: .atomic)
            let metaURL = volumeDir.appendingPathComponent(Self.bookMetadataFileName, isDirectory: false)
            let encodedMeta = try JSONEncoder().encode(BookMetadata(etag: etag))
            try encodedMeta.write(to: metaURL, options: .atomic)

            var pinnedEditions = existing?.pinnedEditions ?? []
            if let pinEditionKey {
                pinnedEditions.insert(pinEditionKey)
            }
            let isPinned = (existing?.isPinned ?? false) || isPinning
            let streamedBytes: Int64
            let activeETag: String?
            if isPinning {
                streamedBytes = existing?.streamedBytes ?? 0
                activeETag = etag
            } else {
                streamedBytes = Self.directoryByteSize(at: volumeDir)
                let pinnedVolumeDir = Self.volumeDirectory(
                    root: pinnedRootDirectory,
                    sourceID: sourceID,
                    volumeID: volumeID
                )
                let pinnedBookURL = pinnedVolumeDir.appendingPathComponent(Self.bookFileName, isDirectory: false)
                if FileManager.default.fileExists(atPath: pinnedBookURL.path) {
                    activeETag = Self.readBookMetadata(in: pinnedVolumeDir)?.etag
                } else {
                    activeETag = etag
                }
            }

            let record = CachedBookRecord(
                volumeID: volumeID,
                sourceID: sourceID,
                workSlug: workSlug,
                etag: activeETag,
                isPinned: isPinned,
                pinnedEditions: pinnedEditions,
                streamedBytes: streamedBytes,
                updatedAt: timestamp,
                lastAccessedAt: timestamp
            )
            try Self.upsertRecord(db, record)
        }
    }

    /// Loads cached `/book` JSON, preferring the pinned tier over the streamed tier, and updates
    /// `lastAccessedAt` on hit so LRU eviction reflects actual reads.
    public func loadBookJSON(volumeID: String) throws -> (data: Data, record: CachedBookRecord)? {
        let timestamp = now()
        return try database.dbQueue.write { db in
            guard let existing = try Self.fetchRecord(db, volumeID: volumeID) else {
                return nil
            }
            let pinnedVolumeDir = Self.volumeDirectory(
                root: pinnedRootDirectory,
                sourceID: existing.sourceID,
                volumeID: existing.volumeID
            )
            let streamedVolumeDir = Self.volumeDirectory(
                root: streamedRootDirectory,
                sourceID: existing.sourceID,
                volumeID: existing.volumeID
            )
            let pinnedURL = pinnedVolumeDir.appendingPathComponent(Self.bookFileName, isDirectory: false)
            let streamedURL = streamedVolumeDir.appendingPathComponent(Self.bookFileName, isDirectory: false)

            let data: Data
            let activeETag: String?
            if let pinnedData = try? Data(contentsOf: pinnedURL) {
                data = pinnedData
                activeETag = Self.readBookMetadata(in: pinnedVolumeDir)?.etag
            } else if let streamedData = try? Data(contentsOf: streamedURL) {
                data = streamedData
                activeETag = Self.readBookMetadata(in: streamedVolumeDir)?.etag
            } else {
                return nil
            }

            try db.execute(
                sql: "UPDATE taiyaku_book_cache SET etag = ?, lastAccessedAt = ? WHERE volumeID = ?",
                arguments: [activeETag, timestamp.timeIntervalSince1970, volumeID]
            )
            let updated = CachedBookRecord(
                volumeID: existing.volumeID,
                sourceID: existing.sourceID,
                workSlug: existing.workSlug,
                etag: activeETag,
                isPinned: existing.isPinned,
                pinnedEditions: existing.pinnedEditions,
                streamedBytes: existing.streamedBytes,
                updatedAt: existing.updatedAt,
                lastAccessedAt: timestamp
            )
            return (data, updated)
        }
    }

    /// Saves an edition image and its metadata sidecar into either the pinned or streamed tier.
    public func saveImage(
        _ data: Data,
        mimeType: String?,
        volumeID: String,
        sourceID: String,
        editionKey: String,
        imageIndex: Int,
        imageVersion: String?,
        pinned: Bool
    ) throws {
        let timestamp = now()
        try database.dbQueue.write { db in
            let tierRoot = pinned ? pinnedRootDirectory : streamedRootDirectory
            let volumeDir = Self.volumeDirectory(root: tierRoot, sourceID: sourceID, volumeID: volumeID)
            let editionDir = Self.editionImagesDirectory(volumeDirectory: volumeDir, editionKey: editionKey)
            try FileManager.default.createDirectory(at: editionDir, withIntermediateDirectories: true)

            let imageURL = Self.imageFileURL(editionDirectory: editionDir, imageIndex: imageIndex)
            let metaURL = Self.imageMetadataURL(editionDirectory: editionDir, imageIndex: imageIndex)
            try data.write(to: imageURL, options: .atomic)
            let encodedMeta = try JSONEncoder().encode(ImageMetadata(mimeType: mimeType, imageVersion: imageVersion))
            try encodedMeta.write(to: metaURL, options: .atomic)

            let existing = try Self.fetchRecord(db, volumeID: volumeID)
            var pinnedEditions = existing?.pinnedEditions ?? []
            if pinned {
                pinnedEditions.insert(editionKey)
            }
            let isPinned = (existing?.isPinned ?? false) || pinned
            let streamedBytes: Int64
            if pinned {
                streamedBytes = existing?.streamedBytes ?? 0
            } else {
                streamedBytes = Self.directoryByteSize(at: volumeDir)
            }

            let record = CachedBookRecord(
                volumeID: volumeID,
                sourceID: sourceID,
                workSlug: existing?.workSlug ?? "",
                etag: existing?.etag,
                isPinned: isPinned,
                pinnedEditions: pinnedEditions,
                streamedBytes: streamedBytes,
                updatedAt: timestamp,
                lastAccessedAt: timestamp
            )
            try Self.upsertRecord(db, record)
        }
    }

    /// Loads an edition image, checking the pinned tier before the streamed tier. Entries whose
    /// stored `imageVersion` disagrees with a non-nil `expectedImageVersion` are ignored.
    public func loadImage(
        volumeID: String,
        editionKey: String,
        imageIndex: Int,
        expectedImageVersion: String?
    ) -> (data: Data, mimeType: String?)? {
        guard let sourceID = try? database.dbQueue.read({ db in
            try String.fetchOne(
                db,
                sql: "SELECT sourceID FROM taiyaku_book_cache WHERE volumeID = ?",
                arguments: [volumeID]
            )
        }) else {
            return nil
        }

        for root in [pinnedRootDirectory, streamedRootDirectory] {
            let volumeDir = Self.volumeDirectory(root: root, sourceID: sourceID, volumeID: volumeID)
            let editionDir = Self.editionImagesDirectory(volumeDirectory: volumeDir, editionKey: editionKey)
            let imageURL = Self.imageFileURL(editionDirectory: editionDir, imageIndex: imageIndex)
            let metaURL = Self.imageMetadataURL(editionDirectory: editionDir, imageIndex: imageIndex)
            guard let data = try? Data(contentsOf: imageURL) else {
                continue
            }
            let metadata = (try? Data(contentsOf: metaURL)).flatMap {
                try? JSONDecoder().decode(ImageMetadata.self, from: $0)
            }
            if let expectedImageVersion, metadata?.imageVersion != expectedImageVersion {
                continue
            }
            return (data, metadata?.mimeType)
        }
        return nil
    }

    /// Deletes a single edition's pinned images. Once no pinned editions remain for the volume,
    /// removes the volume's entire pinned directory and clears `isPinned` on its database row.
    public func unpinEdition(_ editionKey: String, volumeID: String, sourceID: String) throws {
        let timestamp = now()
        try database.dbQueue.write { db in
            let pinnedVolumeDir = Self.volumeDirectory(
                root: pinnedRootDirectory,
                sourceID: sourceID,
                volumeID: volumeID
            )
            let editionDir = Self.editionImagesDirectory(volumeDirectory: pinnedVolumeDir, editionKey: editionKey)
            if FileManager.default.fileExists(atPath: editionDir.path) {
                try FileManager.default.removeItem(at: editionDir)
            }

            guard let existing = try Self.fetchRecord(db, volumeID: volumeID) else {
                return
            }
            var remaining = existing.pinnedEditions
            remaining.remove(editionKey)
            let nextETag: String?
            if remaining.isEmpty {
                if FileManager.default.fileExists(atPath: pinnedVolumeDir.path) {
                    try FileManager.default.removeItem(at: pinnedVolumeDir)
                }
                Self.removeDirectoryIfEmpty(pinnedVolumeDir.deletingLastPathComponent())
                let streamedVolumeDir = Self.volumeDirectory(
                    root: streamedRootDirectory,
                    sourceID: existing.sourceID,
                    volumeID: existing.volumeID
                )
                let streamedBookURL = streamedVolumeDir.appendingPathComponent(Self.bookFileName, isDirectory: false)
                if FileManager.default.fileExists(atPath: streamedBookURL.path) {
                    nextETag = Self.readBookMetadata(in: streamedVolumeDir)?.etag
                } else {
                    nextETag = nil
                }
            } else {
                nextETag = existing.etag
            }
            let updated = CachedBookRecord(
                volumeID: existing.volumeID,
                sourceID: existing.sourceID,
                workSlug: existing.workSlug,
                etag: nextETag,
                isPinned: !remaining.isEmpty,
                pinnedEditions: remaining,
                streamedBytes: existing.streamedBytes,
                updatedAt: timestamp,
                lastAccessedAt: existing.lastAccessedAt
            )
            try Self.upsertRecord(db, updated)
        }
    }

    /// Removes all streamed cache files and non-pinned database rows while preserving pinned files
    /// and pinned rows intact.
    public func clearStreamedCache() throws {
        try database.dbQueue.write { db in
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM taiyaku_book_cache")
            for row in rows {
                let record = try Self.decodeRecord(from: row)
                if record.isPinned {
                    let pinnedVolumeDir = Self.volumeDirectory(
                        root: pinnedRootDirectory,
                        sourceID: record.sourceID,
                        volumeID: record.volumeID
                    )
                    let pinnedBookURL = pinnedVolumeDir.appendingPathComponent(Self.bookFileName, isDirectory: false)
                    let nextETag = FileManager.default.fileExists(atPath: pinnedBookURL.path)
                        ? Self.readBookMetadata(in: pinnedVolumeDir)?.etag
                        : nil
                    try db.execute(
                        sql: "UPDATE taiyaku_book_cache SET etag = ?, streamedBytes = 0 WHERE volumeID = ?",
                        arguments: [nextETag, record.volumeID]
                    )
                } else {
                    try db.execute(
                        sql: "DELETE FROM taiyaku_book_cache WHERE volumeID = ?",
                        arguments: [record.volumeID]
                    )
                }
            }
            try Self.removeContents(of: streamedRootDirectory)
        }
    }

    /// LRU-evicts oldest `lastAccessedAt` non-pinned streamed volumes until total tracked streamed
    /// bytes fit within `limitBytes`. Pinned volumes are never evicted.
    public func enforceStreamedLimit(_ limitBytes: Int64) throws {
        let clampedLimit = max(0, limitBytes)
        try database.dbQueue.write { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT * FROM taiyaku_book_cache
                ORDER BY lastAccessedAt ASC, volumeID ASC
                """
            ).map(Self.decodeRecord(from:))

            // Exclude pinned rows from the streamed budget so un-evictable streamed files on a
            // pinned volume cannot force eviction of non-pinned streamed volumes.
            var totalBytes = rows.reduce(Int64(0)) { sum, record in
                guard !record.isPinned else { return sum }
                return sum + max(0, record.streamedBytes)
            }
            guard totalBytes > clampedLimit else { return }

            for record in rows {
                guard totalBytes > clampedLimit else { break }
                guard !record.isPinned, record.streamedBytes > 0 else { continue }
                let streamedVolumeDir = Self.volumeDirectory(
                    root: streamedRootDirectory,
                    sourceID: record.sourceID,
                    volumeID: record.volumeID
                )
                if FileManager.default.fileExists(atPath: streamedVolumeDir.path) {
                    try FileManager.default.removeItem(at: streamedVolumeDir)
                }
                Self.removeDirectoryIfEmpty(streamedVolumeDir.deletingLastPathComponent())
                try db.execute(
                    sql: "DELETE FROM taiyaku_book_cache WHERE volumeID = ?",
                    arguments: [record.volumeID]
                )
                totalBytes -= max(0, record.streamedBytes)
            }
        }
    }

    /// Purges both pinned and streamed directories and all database rows belonging to `sourceID`.
    public func removeAll(forSourceID sourceID: String) throws {
        try database.dbQueue.write { db in
            let sourceDirName = Self.sourceDirectoryName(forSourceID: sourceID)
            for root in [pinnedRootDirectory, streamedRootDirectory] {
                let sourceDir = root.appendingPathComponent(sourceDirName, isDirectory: true)
                if FileManager.default.fileExists(atPath: sourceDir.path) {
                    try FileManager.default.removeItem(at: sourceDir)
                }
            }
            try db.execute(
                sql: "DELETE FROM taiyaku_book_cache WHERE sourceID = ?",
                arguments: [sourceID]
            )
        }
    }

    // MARK: - Helpers

    private static func sourceDirectoryName(forSourceID sourceID: String) -> String {
        let digest = SHA256.hash(data: Data("source:\(sourceID)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func volumeDirectoryName(forVolumeID volumeID: String) -> String {
        let digest = SHA256.hash(data: Data("volume:\(volumeID)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func volumeDirectory(root: URL, sourceID: String, volumeID: String) -> URL {
        root
            .appendingPathComponent(sourceDirectoryName(forSourceID: sourceID), isDirectory: true)
            .appendingPathComponent(volumeDirectoryName(forVolumeID: volumeID), isDirectory: true)
    }

    private static func editionImagesDirectory(volumeDirectory: URL, editionKey: String) -> URL {
        volumeDirectory
            .appendingPathComponent(imagesDirectoryName, isDirectory: true)
            .appendingPathComponent(AppFileDirectories.sanitizePathComponent(editionKey), isDirectory: true)
    }

    private static func imageFileURL(editionDirectory: URL, imageIndex: Int) -> URL {
        editionDirectory.appendingPathComponent("\(imageIndex).bin", isDirectory: false)
    }

    private static func imageMetadataURL(editionDirectory: URL, imageIndex: Int) -> URL {
        editionDirectory.appendingPathComponent("\(imageIndex).meta.json", isDirectory: false)
    }

    private static func readBookMetadata(in volumeDirectory: URL) -> BookMetadata? {
        let metaURL = volumeDirectory.appendingPathComponent(bookMetadataFileName, isDirectory: false)
        guard let data = try? Data(contentsOf: metaURL) else { return nil }
        return try? JSONDecoder().decode(BookMetadata.self, from: data)
    }

    private static func directoryByteSize(at directory: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize
            else {
                continue
            }
            total += Int64(size)
        }
        return total
    }

    private static func removeContents(of directory: URL) throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: directory.path) else { return }
        let entries = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: []
        )
        for entry in entries {
            try fileManager.removeItem(at: entry)
        }
    }

    private static func removeDirectoryIfEmpty(_ directory: URL) {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(atPath: directory.path),
              entries.isEmpty
        else {
            return
        }
        try? fileManager.removeItem(at: directory)
    }

    private static func fetchRecord(_ db: Database, volumeID: String) throws -> CachedBookRecord? {
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT * FROM taiyaku_book_cache WHERE volumeID = ?",
            arguments: [volumeID]
        ) else {
            return nil
        }
        return try decodeRecord(from: row)
    }

    private static func upsertRecord(_ db: Database, _ record: CachedBookRecord) throws {
        let encodedEditionsData = try JSONEncoder().encode(record.pinnedEditions.sorted())
        let encodedEditions = String(decoding: encodedEditionsData, as: UTF8.self)
        try db.execute(
            sql: """
            INSERT INTO taiyaku_book_cache (
                volumeID,
                sourceID,
                workSlug,
                etag,
                isPinned,
                pinnedEditionsJSON,
                streamedBytes,
                updatedAt,
                lastAccessedAt
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(volumeID) DO UPDATE SET
                sourceID = excluded.sourceID,
                workSlug = excluded.workSlug,
                etag = excluded.etag,
                isPinned = excluded.isPinned,
                pinnedEditionsJSON = excluded.pinnedEditionsJSON,
                streamedBytes = excluded.streamedBytes,
                updatedAt = excluded.updatedAt,
                lastAccessedAt = excluded.lastAccessedAt
            """,
            arguments: [
                record.volumeID,
                record.sourceID,
                record.workSlug,
                record.etag,
                record.isPinned ? 1 : 0,
                encodedEditions,
                record.streamedBytes,
                record.updatedAt.timeIntervalSince1970,
                record.lastAccessedAt.timeIntervalSince1970,
            ]
        )
    }

    private static func decodeRecord(from row: Row) throws -> CachedBookRecord {
        let editionsJSON: String = row["pinnedEditionsJSON"]
        let editions = (try? JSONDecoder().decode([String].self, from: Data(editionsJSON.utf8))) ?? []
        let isPinnedInt: Int = row["isPinned"]
        let updatedAt: Double = row["updatedAt"]
        let lastAccessedAt: Double = row["lastAccessedAt"]
        return CachedBookRecord(
            volumeID: row["volumeID"],
            sourceID: row["sourceID"],
            workSlug: row["workSlug"],
            etag: row["etag"],
            isPinned: isPinnedInt != 0,
            pinnedEditions: Set(editions),
            streamedBytes: row["streamedBytes"],
            updatedAt: Date(timeIntervalSince1970: updatedAt),
            lastAccessedAt: Date(timeIntervalSince1970: lastAccessedAt)
        )
    }
}
