import Foundation
import GRDB

/// Errors raised by the SQLite storage layer.
public enum StorageError: Error, Sendable {
    case invalidEnumValue(column: String, value: String)
}

/// Owns the GRDB `DatabaseQueue` and runs schema migrations.
public final class DatabaseManager: Sendable {
    public let dbQueue: DatabaseQueue

    private init(dbQueue: DatabaseQueue) throws {
        self.dbQueue = dbQueue
        try Self.migrator.migrate(dbQueue)
    }

    /// Creates an ephemeral in-memory database for unit tests.
    public static func inMemory() throws -> DatabaseManager {
        var config = Configuration()
        config.foreignKeysEnabled = true
        let dbQueue = try DatabaseQueue(configuration: config)
        return try DatabaseManager(dbQueue: dbQueue)
    }

    /// Opens or creates a persistent SQLite database at `url`.
    public static func onDisk(url: URL) throws -> DatabaseManager {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        var config = Configuration()
        config.foreignKeysEnabled = true
        let dbQueue = try DatabaseQueue(path: url.path, configuration: config)
        return try DatabaseManager(dbQueue: dbQueue)
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_initial") { db in
            try db.create(table: "sources") { t in
                t.primaryKey("id", .text).notNull()
                t.column("kind", .text).notNull()
                t.column("name", .text).notNull()
                t.column("baseURL", .text)
                t.column("authRef", .text)
            }

            try db.create(table: "series") { t in
                t.primaryKey("id", .text).notNull()
                t.column("sourceID", .text).notNull().references("sources", onDelete: .cascade)
                t.column("title", .text).notNull()
                t.column("coverURL", .text)
                t.column("volumeCount", .integer).notNull().defaults(to: 0)
                t.column("unreadCount", .integer).notNull().defaults(to: 0)
                t.column("updatedAt", .double).notNull()
            }
            try db.create(index: "idx_series_sourceID", on: "series", columns: ["sourceID"])
            try db.create(index: "idx_series_updatedAt", on: "series", columns: ["updatedAt"])

            try db.create(table: "volumes") { t in
                t.primaryKey("id", .text).notNull()
                t.column("sourceID", .text).notNull().references("sources", onDelete: .cascade)
                t.column("seriesID", .text).notNull().references("series", onDelete: .cascade)
                t.column("title", .text).notNull()
                t.column("volumeNumber", .double)
                t.column("coverURL", .text)
                t.column("mediaKind", .text).notNull()
            }
            try db.create(index: "idx_volumes_seriesID", on: "volumes", columns: ["seriesID"])
            try db.create(index: "idx_volumes_sourceID", on: "volumes", columns: ["sourceID"])
            try db.create(index: "idx_volumes_mediaKind", on: "volumes", columns: ["mediaKind"])

            try db.create(table: "editions") { t in
                t.primaryKey("id", .text).notNull()
                t.column("volumeID", .text).notNull().references("volumes", onDelete: .cascade)
                t.column("editionKey", .text).notNull()
                t.column("label", .text).notNull()
                t.column("pageCount", .integer).notNull()
                t.column("isDefault", .boolean).notNull()
                t.column("mediaKind", .text).notNull()
                t.column("remoteURL", .text)
            }
            try db.create(
                index: "idx_editions_volume_key",
                on: "editions",
                columns: ["volumeID", "editionKey"],
                unique: true
            )

            try db.create(table: "reading_progress") { t in
                t.column("volumeID", .text).notNull()
                t.column("editionKey", .text).notNull()
                t.column("pageIndex", .integer).notNull()
                t.column("totalPages", .integer).notNull()
                t.column("isCompleted", .boolean).notNull().defaults(to: false)
                t.column("updatedAt", .double).notNull()
                t.column("needsSync", .boolean).notNull().defaults(to: false)
                t.primaryKey(["volumeID", "editionKey"])
            }
            try db.create(index: "idx_reading_progress_updatedAt", on: "reading_progress", columns: ["updatedAt"])
            try db.create(index: "idx_reading_progress_needsSync", on: "reading_progress", columns: ["needsSync"])

            try db.create(table: "downloads") { t in
                t.column("sourceID", .text).notNull()
                t.column("volumeID", .text).notNull()
                t.column("editionKey", .text).notNull()
                t.column("remoteURL", .text)
                t.column("stateKind", .text).notNull()
                t.column("bytesReceived", .integer).notNull().defaults(to: 0)
                t.column("totalBytes", .integer)
                t.column("localPath", .text)
                t.column("byteSize", .integer).notNull().defaults(to: 0)
                t.column("errorReason", .text)
                t.column("updatedAt", .double).notNull()
                t.primaryKey(["sourceID", "volumeID", "editionKey"])
            }
            try db.create(
                index: "idx_downloads_source_volume_edition",
                on: "downloads",
                columns: ["sourceID", "volumeID", "editionKey"]
            )
            try db.create(
                index: "idx_downloads_volume_edition",
                on: "downloads",
                columns: ["volumeID", "editionKey"]
            )
        }

        migrator.registerMigration("v2_edition_stream_metadata") { db in
            try db.alter(table: "editions") { t in
                t.add(column: "streamMetadata", .blob)
            }
        }

        migrator.registerMigration("v3_regroup_breakpoints") { db in
            try db.create(table: "regroup_breakpoints") { t in
                t.column("volumeID", .text).notNull()
                t.column("editionKey", .text).notNull()
                t.column("breakpointsJSON", .text).notNull()
                t.column("updatedAt", .double).notNull()
                t.primaryKey(["volumeID", "editionKey"])
            }
        }

        migrator.registerMigration("v4_reading_progress_book_locator") { db in
            let columns = try db.columns(in: "reading_progress")
            if !columns.contains(where: { $0.name == "bookLocator" }) {
                try db.alter(table: "reading_progress") { t in
                    t.add(column: "bookLocator", .blob)
                }
            }
        }

        return migrator
    }
}
