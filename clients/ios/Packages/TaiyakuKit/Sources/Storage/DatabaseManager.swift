import Foundation
import GRDB

/// Errors raised by the SQLite storage layer.
public enum StorageError: Error, Sendable {
    case invalidEnumValue(column: String, value: String)
}

extension DatabaseCollation {
    /// Compares every run of the digits 0 to 9 as a number, so that `#2` comes before `#10`, and all else byte by
    /// byte, as SQLite does. A comparison that follows the device's language is no choice here: in Japanese it puts
    /// 下巻 before 上巻.
    static let digitRuns = DatabaseCollation("digitRuns") { lhs, rhs in
        func isDigit(_ byte: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) }
        func takeNumber(_ text: inout Substring.UTF8View) -> Substring.UTF8View {
            let run = text.prefix(while: isDigit)
            text = text[run.endIndex...]
            return run.drop { $0 == UInt8(ascii: "0") }
        }

        var (left, right) = (lhs[...].utf8, rhs[...].utf8)
        while let l = left.first, let r = right.first {
            if isDigit(l), isDigit(r) {
                let (a, b) = (takeNumber(&left), takeNumber(&right))
                if a.count != b.count { return a.count < b.count ? .orderedAscending : .orderedDescending }
                if a.lexicographicallyPrecedes(b) { return .orderedAscending }
                if b.lexicographicallyPrecedes(a) { return .orderedDescending }
            } else if l != r {
                return l < r ? .orderedAscending : .orderedDescending
            } else {
                left.removeFirst()
                right.removeFirst()
            }
        }
        if left.isEmpty { return right.isEmpty ? .orderedSame : .orderedAscending }
        return .orderedDescending
    }
}

/// Owns the GRDB `DatabaseQueue` and runs schema migrations.
public final class DatabaseManager: Sendable {
    public let dbQueue: DatabaseQueue
    private let saveSequences = SaveSequenceTracker()

    private init(dbQueue: DatabaseQueue) throws {
        self.dbQueue = dbQueue
        try Self.migrator.migrate(dbQueue)
    }

    func nextSaveSequence(forVolumeID volumeID: String, diskMax: Int64) -> Int64 {
        saveSequences.next(forVolumeID: volumeID, diskMax: diskMax)
    }

    private final class SaveSequenceTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var watermarks: [String: Int64] = [:]

        func next(forVolumeID volumeID: String, diskMax: Int64) -> Int64 {
            lock.lock()
            defer { lock.unlock() }
            let nextValue = max(watermarks[volumeID] ?? 0, diskMax) + 1
            watermarks[volumeID] = nextValue
            return nextValue
        }
    }

    private static var configuration: Configuration {
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.prepareDatabase { $0.add(collation: .digitRuns) }
        return config
    }

    /// Creates an ephemeral in-memory database for unit tests.
    public static func inMemory() throws -> DatabaseManager {
        let dbQueue = try DatabaseQueue(configuration: configuration)
        return try DatabaseManager(dbQueue: dbQueue)
    }

    /// Opens or creates a persistent SQLite database at `url`.
    public static func onDisk(url: URL) throws -> DatabaseManager {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let dbQueue = try DatabaseQueue(path: url.path, configuration: configuration)
        return try DatabaseManager(dbQueue: dbQueue)
    }

    /// Not private, so that a test can stop at an earlier version.
    static var migrator: DatabaseMigrator {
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

        migrator.registerMigration("v5_taiyaku_libraries_and_item_metadata") { db in
            let seriesColumns = Set(try db.columns(in: "series").map(\.name))
            if !seriesColumns.contains("itemKind") {
                try db.alter(table: "series") { t in
                    t.add(column: "itemKind", .text).notNull().defaults(to: "series")
                }
            }
            if !seriesColumns.contains("editionCount") {
                try db.alter(table: "series") { t in
                    t.add(column: "editionCount", .integer).notNull().defaults(to: 1)
                }
            }
            if !seriesColumns.contains("standaloneVolumeID") {
                try db.alter(table: "series") { t in
                    t.add(column: "standaloneVolumeID", .text)
                }
            }

            try db.execute(sql: """
                UPDATE series
                SET
                    itemKind = 'book',
                    standaloneVolumeID = (
                        SELECT v.id
                        FROM volumes v
                        WHERE v.seriesID = series.id
                        ORDER BY v.id ASC
                        LIMIT 1
                    ),
                    editionCount = MAX(
                        1,
                        (
                            SELECT COUNT(*)
                            FROM editions e
                            INNER JOIN volumes v ON v.id = e.volumeID
                            WHERE v.seriesID = series.id
                        )
                    )
                WHERE
                    id LIKE '%:unfiled:%'
                    OR id LIKE '%:standalone:%'
                    OR (
                        sourceID IN (SELECT id FROM sources WHERE kind = 'local')
                        AND volumeCount = 1
                        AND (SELECT COUNT(*) FROM volumes v WHERE v.seriesID = series.id) = 1
                    )
                """)

            try db.create(table: "taiyaku_libraries", options: [.ifNotExists]) { t in
                t.primaryKey("id", .text).notNull()
                t.column("sourceID", .text).notNull().references("sources", onDelete: .cascade)
                t.column("remoteID", .integer).notNull()
                t.column("name", .text).notNull()
                t.column("scanned", .boolean).notNull().defaults(to: false)
                t.column("sortOrder", .integer).notNull().defaults(to: 0)
            }
            try db.create(
                index: "idx_taiyaku_libraries_source_remote",
                on: "taiyaku_libraries",
                columns: ["sourceID", "remoteID"],
                unique: true,
                ifNotExists: true
            )
            try db.create(
                index: "idx_taiyaku_libraries_sourceID",
                on: "taiyaku_libraries",
                columns: ["sourceID"],
                ifNotExists: true
            )

            try db.create(table: "taiyaku_library_series", options: [.ifNotExists]) { t in
                t.column("libraryID", .text).notNull().references("taiyaku_libraries", onDelete: .cascade)
                t.column("seriesID", .text).notNull().references("series", onDelete: .cascade)
                t.column("sourceID", .text).notNull().references("sources", onDelete: .cascade)
                t.column("coverURL", .text)
                t.column("volumeCount", .integer).notNull().defaults(to: 0)
                t.column("editionCount", .integer).notNull().defaults(to: 1)
                t.column("unreadCount", .integer).notNull().defaults(to: 0)
                t.column("sortOrder", .integer).notNull().defaults(to: 0)
                t.primaryKey(["libraryID", "seriesID"])
            }
            try db.create(
                index: "idx_taiyaku_library_series_seriesID",
                on: "taiyaku_library_series",
                columns: ["seriesID"],
                ifNotExists: true
            )
            try db.create(
                index: "idx_taiyaku_library_series_sourceID",
                on: "taiyaku_library_series",
                columns: ["sourceID"],
                ifNotExists: true
            )

            try db.create(table: "taiyaku_library_volumes", options: [.ifNotExists]) { t in
                t.column("libraryID", .text).notNull().references("taiyaku_libraries", onDelete: .cascade)
                t.column("volumeID", .text).notNull().references("volumes", onDelete: .cascade)
                t.column("sourceID", .text).notNull().references("sources", onDelete: .cascade)
                t.primaryKey(["libraryID", "volumeID"])
            }
            try db.create(
                index: "idx_taiyaku_library_volumes_volumeID",
                on: "taiyaku_library_volumes",
                columns: ["volumeID"],
                ifNotExists: true
            )
            try db.create(
                index: "idx_taiyaku_library_volumes_sourceID",
                on: "taiyaku_library_volumes",
                columns: ["sourceID"],
                ifNotExists: true
            )
        }

        migrator.registerMigration("v6_catalog_author") { db in
            for table in ["series", "volumes", "taiyaku_library_series"] {
                let columns = Set(try db.columns(in: table).map(\.name))
                if !columns.contains("author") {
                    try db.alter(table: table) { t in
                        t.add(column: "author", .text)
                    }
                }
            }
        }

        migrator.registerMigration("v7_library_volume_author") { db in
            try db.alter(table: "taiyaku_library_volumes") { t in
                t.add(column: "author", .text)
                t.add(column: "hasAuthorProjection", .boolean).notNull().defaults(to: false)
            }
        }

        migrator.registerMigration("v8_download_direction_context") { db in
            let columns = Set(try db.columns(in: "downloads").map(\.name))
            if !columns.contains("directionContext") {
                try db.alter(table: "downloads") { t in
                    t.add(column: "directionContext", .blob)
                }
            }
        }

        migrator.registerMigration("v9_reading_direction_store") { db in
            try db.create(table: "direction_clean_choices", options: [.ifNotExists]) { t in
                t.column("scopeKey", .text).notNull()
                t.column("sourceID", .text).notNull()
                t.column("targetKey", .text).notNull()
                t.column("direction", .text)
                t.column("revision", .integer)
                t.primaryKey(["scopeKey", "targetKey"])
            }
            try db.create(
                index: "idx_direction_clean_choices_sourceID",
                on: "direction_clean_choices",
                columns: ["sourceID"],
                ifNotExists: true
            )

            try db.create(table: "direction_writers", options: [.ifNotExists]) { t in
                t.primaryKey("scopeKey", .text).notNull()
                t.column("sourceID", .text).notNull()
                t.column("writer", .text).notNull()
                t.column("lastSequence", .integer).notNull().defaults(to: 0)
            }
            try db.create(
                index: "idx_direction_writers_sourceID",
                on: "direction_writers",
                columns: ["sourceID"],
                ifNotExists: true
            )

            try db.create(table: "direction_frozen_writes", options: [.ifNotExists]) { t in
                t.primaryKey("scopeKey", .text).notNull()
                t.column("sourceID", .text).notNull()
                t.column("targetKey", .text).notNull()
                t.column("direction", .text)
                t.column("seed", .boolean).notNull()
                t.column("writer", .text).notNull()
                t.column("sequence", .integer).notNull()
                t.column("payloadJSON", .blob).notNull()
            }
            try db.create(
                index: "idx_direction_frozen_writes_sourceID",
                on: "direction_frozen_writes",
                columns: ["sourceID"],
                ifNotExists: true
            )

            try db.create(table: "direction_pending_edits", options: [.ifNotExists]) { t in
                t.column("scopeKey", .text).notNull()
                t.column("sourceID", .text).notNull()
                t.column("targetKey", .text).notNull()
                t.column("direction", .text)
                t.column("seed", .boolean).notNull().defaults(to: false)
                t.column("orderSeq", .integer).notNull()
                t.primaryKey(["scopeKey", "targetKey"])
            }
            try db.create(
                index: "idx_direction_pending_edits_scope_order",
                on: "direction_pending_edits",
                columns: ["scopeKey", "orderSeq"],
                ifNotExists: true
            )
            try db.create(
                index: "idx_direction_pending_edits_sourceID",
                on: "direction_pending_edits",
                columns: ["sourceID"],
                ifNotExists: true
            )
        }

        migrator.registerMigration("v10_checked_position_saves") { db in
            let progressColumns = Set(try db.columns(in: "reading_progress").map(\.name))
            if !progressColumns.contains("saveID") {
                try db.alter(table: "reading_progress") { t in
                    t.add(column: "saveID", .text)
                }
            }
            if !progressColumns.contains("knewJSON") {
                try db.alter(table: "reading_progress") { t in
                    t.add(column: "knewJSON", .blob)
                }
            }
            if !progressColumns.contains("mayHaveArrived") {
                try db.alter(table: "reading_progress") { t in
                    t.add(column: "mayHaveArrived", .boolean).notNull().defaults(to: false)
                }
            }
            if !progressColumns.contains("atJSON") {
                try db.alter(table: "reading_progress") { t in
                    t.add(column: "atJSON", .blob)
                }
            }
            if !progressColumns.contains("saveSeq") {
                try db.alter(table: "reading_progress") { t in
                    t.add(column: "saveSeq", .integer).notNull().defaults(to: 0)
                }
            }

            try db.create(table: "position_known_saves", options: [.ifNotExists]) { t in
                t.column("volumeID", .text).notNull()
                t.column("sourceID", .text).notNull()
                t.column("editionKey", .text).notNull()
                t.column("saveID", .text).notNull()
                t.column("isConfirmed", .boolean).notNull().defaults(to: false)
                t.column("isOwn", .boolean).notNull().defaults(to: false)
                t.column("seq", .integer).notNull().defaults(to: 0)
                t.primaryKey(["volumeID", "editionKey", "saveID"])
            }
            try db.create(
                index: "idx_position_known_saves_sourceID",
                on: "position_known_saves",
                columns: ["sourceID"],
                ifNotExists: true
            )
            try db.create(
                index: "idx_position_known_saves_volume_seq",
                on: "position_known_saves",
                columns: ["volumeID", "seq"],
                ifNotExists: true
            )

            try db.create(table: "pending_position_offers", options: [.ifNotExists]) { t in
                t.column("volumeID", .text).notNull()
                t.column("sourceID", .text).notNull()
                t.column("refusedEditionKey", .text).notNull()
                t.column("offeredEditionKey", .text).notNull()
                t.column("offeredSaveID", .text).notNull()
                t.column("offeredPositionJSON", .blob).notNull()
                t.column("answerJSON", .blob).notNull()
                t.primaryKey(["volumeID", "refusedEditionKey"])
            }
            try db.create(
                index: "idx_pending_position_offers_sourceID",
                on: "pending_position_offers",
                columns: ["sourceID"],
                ifNotExists: true
            )

            try db.create(table: "taiyaku_edition_layouts", options: [.ifNotExists]) { t in
                t.column("volumeID", .text).notNull()
                t.column("sourceID", .text).notNull()
                t.column("editionKey", .text).notNull()
                t.column("layoutJSON", .blob).notNull()
                t.primaryKey(["volumeID", "editionKey"])
            }
            try db.create(
                index: "idx_taiyaku_edition_layouts_sourceID",
                on: "taiyaku_edition_layouts",
                columns: ["sourceID"],
                ifNotExists: true
            )
        }

        migrator.registerMigration("v11_read_unread_marks") { db in
            let volumeColumns = Set(try db.columns(in: "volumes").map(\.name))
            if !volumeColumns.contains("remoteWorkID") {
                try db.alter(table: "volumes") { t in
                    t.add(column: "remoteWorkID", .integer)
                }
            }
            if !volumeColumns.contains("serverReadState") {
                try db.alter(table: "volumes") { t in
                    t.add(column: "serverReadState", .text)
                }
            }

            try db.create(table: "pending_library_marks", options: [.ifNotExists]) { t in
                t.column("volumeID", .text).primaryKey().notNull()
                t.column("sourceID", .text).notNull()
                t.column("remoteWorkID", .integer).notNull()
                t.column("action", .text).notNull()
                t.column("updatedAt", .double).notNull()
            }
            try db.create(
                index: "idx_pending_library_marks_sourceID",
                on: "pending_library_marks",
                columns: ["sourceID"],
                ifNotExists: true
            )
        }

        migrator.registerMigration("v12_landscape_pages") { db in
            try db.create(table: "landscape_pages", options: [.ifNotExists]) { t in
                t.column("volumeID", .text).notNull()
                t.column("editionKey", .text).notNull()
                t.column("pagesJSON", .text).notNull()
                t.column("updatedAt", .double).notNull()
                t.primaryKey(["volumeID", "editionKey"])
            }
        }

        migrator.registerMigration("v13_pending_offer_seq_floor") { db in
            let offerColumns = Set(try db.columns(in: "pending_position_offers").map(\.name))
            if !offerColumns.contains("seqFloor") {
                try db.alter(table: "pending_position_offers") { t in
                    t.add(column: "seqFloor", .integer).notNull().defaults(to: 0)
                }
            }
        }

        migrator.registerMigration("v14_sidecar_alignments_and_companion") { db in
            try db.create(table: "taiyaku_work_details", options: [.ifNotExists]) { t in
                t.column("volumeID", .text).primaryKey().notNull()
                t.column("sourceID", .text).notNull()
                t.column("detailJSON", .text).notNull()
                t.column("updatedAt", .double).notNull()
            }
            try db.create(
                index: "idx_taiyaku_work_details_sourceID",
                on: "taiyaku_work_details",
                columns: ["sourceID"],
                ifNotExists: true
            )

            try db.create(table: "companion_editions", options: [.ifNotExists]) { t in
                t.column("volumeID", .text).primaryKey().notNull()
                t.column("sourceID", .text).notNull()
                t.column("companionEditionKey", .text).notNull()
                t.column("updatedAt", .double).notNull()
            }
            try db.create(
                index: "idx_companion_editions_sourceID",
                on: "companion_editions",
                columns: ["sourceID"],
                ifNotExists: true
            )
        }

        migrator.registerMigration("v15_position_clear_tracking") { db in
            let progressColumns = Set(try db.columns(in: "reading_progress").map(\.name))
            if !progressColumns.contains("knewClear") {
                try db.alter(table: "reading_progress") { t in
                    t.add(column: "knewClear", .text)
                }
            }
            let offerColumns = Set(try db.columns(in: "pending_position_offers").map(\.name))
            if !offerColumns.contains("offeredClearedID") {
                try db.alter(table: "pending_position_offers") { t in
                    t.add(column: "offeredClearedID", .text)
                }
            }
            try db.create(table: "position_known_clears", options: [.ifNotExists]) { t in
                t.column("volumeID", .text).primaryKey().notNull()
                t.column("sourceID", .text).notNull()
                t.column("clearID", .text).notNull()
                t.column("seq", .integer).notNull().defaults(to: 0)
            }
            try db.create(
                index: "idx_position_known_clears_sourceID",
                on: "position_known_clears",
                columns: ["sourceID"],
                ifNotExists: true
            )
        }

        migrator.registerMigration("v16_taiyaku_book_cache") { db in
            try db.create(table: "taiyaku_book_cache", options: [.ifNotExists]) { t in
                t.column("volumeID", .text).primaryKey().notNull()
                t.column("sourceID", .text).notNull()
                t.column("workSlug", .text).notNull()
                t.column("etag", .text)
                t.column("isPinned", .integer).notNull().defaults(to: 0)
                t.column("pinnedEditionsJSON", .text).notNull().defaults(to: "[]")
                t.column("streamedBytes", .integer).notNull().defaults(to: 0)
                t.column("updatedAt", .double).notNull()
                t.column("lastAccessedAt", .double).notNull()
            }
            try db.create(
                index: "idx_taiyaku_book_cache_sourceID",
                on: "taiyaku_book_cache",
                columns: ["sourceID"],
                ifNotExists: true
            )
        }

        migrator.registerMigration("v17_opds_libraries") { db in
            try db.create(table: "opds_libraries", options: [.ifNotExists]) { t in
                t.primaryKey("id", .text).notNull()
                t.column("sourceID", .text).notNull().references("sources", onDelete: .cascade)
                t.column("remoteKey", .text).notNull()
                t.column("name", .text).notNull()
                t.column("sortOrder", .integer).notNull().defaults(to: 0)
            }
            try db.create(
                index: "idx_opds_libraries_sourceID",
                on: "opds_libraries",
                columns: ["sourceID"],
                ifNotExists: true
            )
            try db.create(
                index: "idx_opds_libraries_source_remoteKey",
                on: "opds_libraries",
                columns: ["sourceID", "remoteKey"],
                unique: true,
                ifNotExists: true
            )

            try db.create(table: "opds_library_series", options: [.ifNotExists]) { t in
                t.column("libraryID", .text).notNull().references("opds_libraries", onDelete: .cascade)
                t.column("seriesID", .text).notNull().references("series", onDelete: .cascade)
                t.column("sourceID", .text).notNull().references("sources", onDelete: .cascade)
                t.primaryKey(["libraryID", "seriesID"])
            }
            try db.create(
                index: "idx_opds_library_series_seriesID",
                on: "opds_library_series",
                columns: ["seriesID"],
                ifNotExists: true
            )
            try db.create(
                index: "idx_opds_library_series_sourceID",
                on: "opds_library_series",
                columns: ["sourceID"],
                ifNotExists: true
            )

            for table in ["series", "taiyaku_library_series"] {
                let columns = Set(try db.columns(in: table).map(\.name))
                if !columns.contains("addedOrder") {
                    try db.alter(table: table) { t in
                        t.add(column: "addedOrder", .integer)
                    }
                }
                if !columns.contains("finishedCount") {
                    try db.alter(table: table) { t in
                        t.add(column: "finishedCount", .integer)
                    }
                }
            }
        }

        migrator.registerMigration("v18_server_place") { db in
            let volumeColumns = Set(try db.columns(in: "volumes").map(\.name))
            if !volumeColumns.contains("volumeEnd") {
                try db.alter(table: "volumes") { t in
                    t.add(column: "volumeEnd", .double)
                }
            }
            if !volumeColumns.contains("serverPlacePage") {
                try db.alter(table: "volumes") { t in
                    t.add(column: "serverPlacePage", .integer)
                }
            }
            if !volumeColumns.contains("serverPlacePercent") {
                try db.alter(table: "volumes") { t in
                    t.add(column: "serverPlacePercent", .integer)
                }
            }
        }

        migrator.registerMigration("v19_page_matches") { db in
            try db.create(table: "page_match_files", options: [.ifNotExists]) { t in
                t.column("lowSHA256", .text).notNull()
                t.column("highSHA256", .text).notNull()
                t.column("matcherVersion", .integer).notNull()
                t.column("usedAt", .double).notNull()
                t.primaryKey(["lowSHA256", "highSHA256"])
            }

            try db.create(table: "page_matches", options: [.ifNotExists]) { t in
                t.column("lowSHA256", .text).notNull()
                t.column("highSHA256", .text).notNull()
                t.column("lowPage", .integer).notNull()
                t.column("highPage", .integer).notNull()
                t.column("kind", .text).notNull()
                t.column("score", .double)
                t.column("s", .double)
                t.column("dx", .double)
                t.column("dy", .double)
                t.column("aspectLow", .double).notNull()
                t.column("aspectHigh", .double).notNull()
                t.column("measuredAt", .double).notNull()
                t.primaryKey(["lowSHA256", "highSHA256", "lowPage", "highPage"])
                t.foreignKey(["lowSHA256", "highSHA256"], references: "page_match_files", onDelete: .cascade)
            }
        }

        migrator.registerMigration("v20_library_groups") { db in
            try db.create(table: "taiyaku_library_groups", options: [.ifNotExists]) { t in
                t.primaryKey("id", .text).notNull()
                t.column("sourceID", .text).notNull().references("sources", onDelete: .cascade)
                t.column("remoteID", .integer).notNull()
                t.column("name", .text).notNull()
                t.column("position", .integer).notNull()
            }
            try db.create(
                index: "idx_taiyaku_library_groups_source_remote",
                on: "taiyaku_library_groups",
                columns: ["sourceID", "remoteID"],
                unique: true,
                ifNotExists: true
            )

            let libraryColumns = Set(try db.columns(in: "taiyaku_libraries").map(\.name))
            if !libraryColumns.contains("groupID") {
                try db.alter(table: "taiyaku_libraries") { t in
                    t.add(column: "groupID", .text).references("taiyaku_library_groups", onDelete: .setNull)
                }
            }
            try db.create(
                index: "idx_taiyaku_libraries_groupID",
                on: "taiyaku_libraries",
                columns: ["groupID"],
                ifNotExists: true
            )

            // Apart from `taiyaku_library_series`, whose rows each count as one library holding a series.
            try db.create(table: "taiyaku_group_series", options: [.ifNotExists]) { t in
                t.column("groupID", .text).notNull().references("taiyaku_library_groups", onDelete: .cascade)
                t.column("seriesID", .text).notNull().references("series", onDelete: .cascade)
                t.column("sourceID", .text).notNull().references("sources", onDelete: .cascade)
                t.column("coverURL", .text)
                t.column("volumeCount", .integer).notNull().defaults(to: 0)
                t.column("editionCount", .integer).notNull().defaults(to: 1)
                t.column("unreadCount", .integer).notNull().defaults(to: 0)
                t.column("sortOrder", .integer).notNull().defaults(to: 0)
                t.column("author", .text)
                t.column("addedOrder", .integer)
                t.column("finishedCount", .integer)
                t.primaryKey(["groupID", "seriesID"])
            }
            try db.create(
                index: "idx_taiyaku_group_series_seriesID",
                on: "taiyaku_group_series",
                columns: ["seriesID"],
                ifNotExists: true
            )
        }

        migrator.registerMigration("v21_opds_series_entries") { db in
            try db.create(table: "opds_series_entries", options: [.ifNotExists]) { t in
                t.column("sourceID", .text).notNull().references("sources", onDelete: .cascade)
                // Refers to no library, because it is "" for a series outside the libraries.
                t.column("libraryID", .text).notNull()
                t.column("address", .text).notNull()
                t.column("title", .text).notNull()
                t.column("updated", .text)
                t.column("count", .integer)
                // When a list had it last.
                t.column("listedAt", .double).notNull()
                t.column("booksReadAt", .double)
                t.primaryKey(["sourceID", "libraryID", "address"])
            }

            // Its address refers to no entry, because a series in two libraries has two, and a sighting outlasts them.
            try db.create(table: "opds_volume_sightings", options: [.ifNotExists]) { t in
                t.primaryKey("volumeID", .text).notNull().references("volumes", onDelete: .cascade)
                t.column("sourceID", .text).notNull().references("sources", onDelete: .cascade)
                t.column("address", .text)
                t.column("foundAt", .double).notNull()
                t.column("goneAt", .double)
            }
            try db.create(
                index: "idx_opds_volume_sightings_sourceID",
                on: "opds_volume_sightings",
                columns: ["sourceID"],
                ifNotExists: true
            )
        }

        migrator.registerMigration("v22_volume_read_here") { db in
            let volumeColumns = Set(try db.columns(in: "volumes").map(\.name))
            if !volumeColumns.contains("readHereAt") {
                try db.alter(table: "volumes") { t in
                    // When the volume was last read on this device, kept for when its places are deleted.
                    t.add(column: "readHereAt", .double)
                }
            }
            // Few volumes have a date, and Continue Reading looks for those on the main actor.
            try db.create(
                index: "idx_volumes_readHere",
                on: "volumes",
                columns: ["seriesID"],
                options: .ifNotExists,
                condition: Column("readHereAt") != nil
            )
        }

        migrator.registerMigration("v23_live_sources") { db in
            try db.alter(table: "sources") { t in
                t.add(column: "browsesLive", .boolean).notNull().defaults(to: false)
            }
        }

        migrator.registerMigration("v24_server_continue") { db in
            try db.create(table: "server_continue", options: [.ifNotExists]) { t in
                // Refers to no volume, because the list can name one that is not stored yet.
                t.primaryKey("volumeID", .text).notNull()
                t.column("sourceID", .text).notNull().references("sources", onDelete: .cascade)
                t.column("seriesID", .text)
                t.column("date", .double).notNull()
                t.column("isUpNext", .boolean).notNull()
                t.column("placePage", .integer)
                t.column("placePercent", .integer)
                // Something newer than the list is known of the series, so the row has no say in its next volume.
                t.column("isOvertaken", .boolean).notNull().defaults(to: false)
            }
            for column in ["sourceID", "seriesID"] {
                try db.create(
                    index: "idx_server_continue_\(column)",
                    on: "server_continue",
                    columns: [column],
                    ifNotExists: true
                )
            }
        }

        return migrator
    }
}
