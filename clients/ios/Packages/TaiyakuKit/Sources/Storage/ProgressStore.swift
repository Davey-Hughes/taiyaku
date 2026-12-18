import Foundation
import CoreModels
import GRDB

/// Stored reading progress row together with its sync flag and checked-save metadata.
public struct StoredReadingProgress: Sendable, Equatable {
    public let progress: ReadingProgress
    public let needsSync: Bool
    public let metadata: PendingProgressSaveMetadata

    public init(
        progress: ReadingProgress,
        needsSync: Bool,
        metadata: PendingProgressSaveMetadata
    ) {
        self.progress = progress
        self.needsSync = needsSync
        self.metadata = metadata
    }
}

/// Persists and queries reading progress, checked-save ledgers, pending offers, and offline layouts.
public struct ProgressStore: Sendable {
    private let database: DatabaseManager

    public init(database: DatabaseManager) {
        self.database = database
    }

    /// Saves or updates reading progress for a volume and edition.
    public func saveProgress(
        _ progress: ReadingProgress,
        needsSync: Bool = false,
        metadata: PendingProgressSaveMetadata? = nil
    ) throws {
        let encoder = JSONEncoder()
        let locatorData = try progress.bookLocator.map { try encoder.encode($0) }
        let knewData = try metadata?.turnKnew.map { try encoder.encode($0) }
        let atData = try metadata?.anchor.map { try encoder.encode($0) }
        let saveID = metadata?.saveID
        let mayHaveArrived = metadata?.mayHaveArrived ?? false
        let saveSeq = metadata?.saveSeq ?? 0

        try database.dbQueue.write { db in
            let volumeID = try db.volumeID(openedAs: progress.volumeID, editionKey: progress.editionKey)
            try db.execute(
                sql: """
                INSERT INTO reading_progress (
                    volumeID, editionKey, pageIndex, totalPages, isCompleted, updatedAt, needsSync, bookLocator,
                    saveID, knewJSON, mayHaveArrived, atJSON, saveSeq
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(volumeID, editionKey) DO UPDATE SET
                    pageIndex = excluded.pageIndex,
                    totalPages = excluded.totalPages,
                    isCompleted = excluded.isCompleted,
                    updatedAt = excluded.updatedAt,
                    needsSync = excluded.needsSync,
                    bookLocator = excluded.bookLocator,
                    saveID = excluded.saveID,
                    knewJSON = excluded.knewJSON,
                    mayHaveArrived = excluded.mayHaveArrived,
                    atJSON = excluded.atJSON,
                    saveSeq = excluded.saveSeq
                """,
                arguments: [
                    volumeID,
                    progress.editionKey,
                    progress.pageIndex,
                    progress.totalPages,
                    progress.isCompleted,
                    progress.updatedAt.timeIntervalSince1970,
                    needsSync,
                    locatorData,
                    saveID,
                    knewData,
                    mayHaveArrived,
                    atData,
                    saveSeq,
                ]
            )
        }
    }

    /// Fetches reading progress for a specific volume and edition.
    public func fetchProgress(volumeID: String, editionKey: String) throws -> ReadingProgress? {
        try database.dbQueue.read { db in
            let row = try Row.fetchOne(
                db,
                sql: """
                SELECT volumeID, editionKey, pageIndex, totalPages, isCompleted, updatedAt, bookLocator
                FROM reading_progress
                WHERE volumeID = ? AND editionKey = ?
                """,
                arguments: [volumeID, editionKey]
            )
            return row.map(Self.decodeProgress(from:))
        }
    }

    /// Fetches stored reading progress with its sync flag and checked-save metadata.
    public func fetchStoredProgress(volumeID: String, editionKey: String) throws -> StoredReadingProgress? {
        try database.dbQueue.read { db in
            let row = try Row.fetchOne(
                db,
                sql: """
                SELECT volumeID, editionKey, pageIndex, totalPages, isCompleted, updatedAt, needsSync, bookLocator,
                       saveID, knewJSON, mayHaveArrived, atJSON, saveSeq
                FROM reading_progress
                WHERE volumeID = ? AND editionKey = ?
                """,
                arguments: [volumeID, editionKey]
            )
            return row.map(Self.decodeStoredProgress(from:))
        }
    }

    /// Fetches all recorded progress entries for `volumeID`, newest `updatedAt` first.
    public func fetchProgress(volumeID: String) throws -> [ReadingProgress] {
        try database.dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT volumeID, editionKey, pageIndex, totalPages, isCompleted, updatedAt, bookLocator
                FROM reading_progress
                WHERE volumeID = ?
                ORDER BY updatedAt DESC, editionKey ASC
                """,
                arguments: [volumeID]
            )
            return rows.map(Self.decodeProgress(from:))
        }
    }

    /// Returns all progress entries queued for server sync, oldest first.
    public func fetchUnsyncedProgress() throws -> [ReadingProgress] {
        try database.dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT volumeID, editionKey, pageIndex, totalPages, isCompleted, updatedAt, bookLocator
                FROM reading_progress
                WHERE needsSync = 1
                ORDER BY updatedAt ASC, volumeID ASC, editionKey ASC
                """
            )
            return rows.map(Self.decodeProgress(from:))
        }
    }

    /// Returns all progress entries queued for server sync together with checked-save metadata, oldest first.
    public func fetchUnsyncedStoredProgress() throws -> [StoredReadingProgress] {
        try database.dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT volumeID, editionKey, pageIndex, totalPages, isCompleted, updatedAt, needsSync, bookLocator,
                       saveID, knewJSON, mayHaveArrived, atJSON, saveSeq
                FROM reading_progress
                WHERE needsSync = 1
                ORDER BY updatedAt ASC, volumeID ASC, editionKey ASC
                """
            )
            return rows.map(Self.decodeStoredProgress(from:))
        }
    }

    /// Returns the entry for `volumeID` and `editionKey` while it is still queued for server sync.
    public func fetchUnsyncedProgress(volumeID: String, editionKey: String) throws -> ReadingProgress? {
        try database.dbQueue.read { db in
            let row = try Row.fetchOne(
                db,
                sql: """
                SELECT volumeID, editionKey, pageIndex, totalPages, isCompleted, updatedAt, bookLocator
                FROM reading_progress
                WHERE volumeID = ? AND editionKey = ? AND needsSync = 1
                """,
                arguments: [volumeID, editionKey]
            )
            return row.map(Self.decodeProgress(from:))
        }
    }

    /// Returns the stored entry for `volumeID` and `editionKey` while it is still queued for server sync.
    public func fetchUnsyncedStoredProgress(volumeID: String, editionKey: String) throws -> StoredReadingProgress? {
        try database.dbQueue.read { db in
            let row = try Row.fetchOne(
                db,
                sql: """
                SELECT volumeID, editionKey, pageIndex, totalPages, isCompleted, updatedAt, needsSync, bookLocator,
                       saveID, knewJSON, mayHaveArrived, atJSON, saveSeq
                FROM reading_progress
                WHERE volumeID = ? AND editionKey = ? AND needsSync = 1
                """,
                arguments: [volumeID, editionKey]
            )
            return row.map(Self.decodeStoredProgress(from:))
        }
    }

    /// Records that a send with `saveID` may have reached the server so retries carry `turnKnew`.
    public func markMayHaveArrived(volumeID: String, editionKey: String, saveID: String) throws {
        try database.dbQueue.write { db in
            try db.execute(
                sql: """
                UPDATE reading_progress
                SET mayHaveArrived = 1
                WHERE volumeID = ? AND editionKey = ? AND saveID = ?
                """,
                arguments: [volumeID, editionKey, saveID]
            )
        }
    }

    /// Replaces pending turn metadata when `expectedSaveID` still matches the queued row.
    public func updatePendingTurnMetadata(
        volumeID: String,
        editionKey: String,
        expectedSaveID: String,
        newSaveID: String,
        newKnew: PositionSaveKnewMap,
        newSeq: Int64,
        mayHaveArrived: Bool
    ) throws -> Bool {
        let knewData = try JSONEncoder().encode(newKnew)
        return try database.dbQueue.write { db in
            try db.execute(
                sql: """
                UPDATE reading_progress
                SET saveID = ?, knewJSON = ?, saveSeq = ?, mayHaveArrived = ?
                WHERE volumeID = ? AND editionKey = ? AND needsSync = 1 AND saveID = ?
                """,
                arguments: [newSaveID, knewData, newSeq, mayHaveArrived, volumeID, editionKey, expectedSaveID]
            )
            return db.changesCount > 0
        }
    }

    /// Deletes a reading progress row for `(volumeID, editionKey)`.
    public func deleteProgress(volumeID: String, editionKey: String) throws {
        try database.dbQueue.write { db in
            try db.execute(
                sql: """
                DELETE FROM reading_progress
                WHERE volumeID = ? AND editionKey = ?
                """,
                arguments: [volumeID, editionKey]
            )
        }
    }

    /// Deletes all reading progress rows across every edition of `volumeID`.
    public func deleteAllProgress(volumeID: String) throws {
        try database.dbQueue.write { db in
            try db.execute(
                sql: "DELETE FROM reading_progress WHERE volumeID = ?",
                arguments: [volumeID]
            )
        }
    }

    /// Deletes a pending reading progress row only when its `saveID` still matches `expectedSaveID`.
    @discardableResult
    public func deleteProgress(volumeID: String, editionKey: String, ifSaveID expectedSaveID: String) throws -> Bool {
        try database.dbQueue.write { db in
            try db.execute(
                sql: """
                DELETE FROM reading_progress
                WHERE volumeID = ? AND editionKey = ? AND needsSync = 1 AND saveID = ?
                """,
                arguments: [volumeID, editionKey, expectedSaveID]
            )
            return db.changesCount > 0
        }
    }

    /// Clears the `needsSync` flag after a successful server sync.
    ///
    /// When `ifUpdatedAtAtMost` is provided, rows written more recently stay marked `needsSync = 1`.
    ///
    /// A row waiting to be sent can carry a time ahead of this device's clock, to keep it later than the
    /// position it was read on from. A sent row does not need that, and left in place the time would hide
    /// what other devices read until the clock caught up with it.
    public func markSynced(
        volumeID: String,
        editionKey: String,
        ifUpdatedAtAtMost expectedUpdatedAt: Date? = nil
    ) throws {
        try database.dbQueue.write { db in
            if let expectedUpdatedAt {
                // Allow 1 microsecond tolerance for Date <-> timeIntervalSince1970 IEEE-754 round-trip.
                try db.execute(
                    sql: """
                    UPDATE reading_progress
                    SET needsSync = 0, updatedAt = MIN(updatedAt, ?)
                    WHERE volumeID = ? AND editionKey = ? AND updatedAt <= ?
                    """,
                    arguments: [
                        Date().timeIntervalSince1970,
                        volumeID,
                        editionKey,
                        expectedUpdatedAt.timeIntervalSince1970 + 1e-6,
                    ]
                )
            } else {
                try db.execute(
                    sql: """
                    UPDATE reading_progress
                    SET needsSync = 0
                    WHERE volumeID = ? AND editionKey = ?
                    """,
                    arguments: [volumeID, editionKey]
                )
            }
        }
    }

    // MARK: - Per-volume known saves & sequence ledger

    /// Allocates the next monotonically increasing save sequence for `volumeID`.
    public func nextSaveSequence(volumeID: String) throws -> Int64 {
        let diskMax = try database.dbQueue.read { db in
            try Self.maxSequenceOnDisk(db, volumeID: volumeID)
        }
        return database.nextSaveSequence(forVolumeID: volumeID, diskMax: diskMax)
    }

    /// Builds the bounded `knew` map for a turn on `volumeID` from persisted known saves.
    public func buildTurnKnew(volumeID: String, excluding saveID: String? = nil) throws -> PositionSaveKnewMap {
        let (confirmed, unconfirmed) = try database.dbQueue.read { db -> ([String: String], [UnconfirmedOwnSave]) in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT editionKey, saveID, isConfirmed, isOwn, seq
                FROM position_known_saves
                WHERE volumeID = ?
                ORDER BY seq ASC, editionKey ASC, saveID ASC
                """,
                arguments: [volumeID]
            )
            var confirmed: [String: String] = [:]
            var unconfirmed: [UnconfirmedOwnSave] = []
            for row in rows {
                let edition: String = row["editionKey"]
                let id: String = row["saveID"]
                let isConfirmed: Bool = row["isConfirmed"]
                let isOwn: Bool = row["isOwn"]
                let seq: Int64 = row["seq"]
                if isConfirmed {
                    confirmed[edition] = id
                } else if isOwn {
                    unconfirmed.append(UnconfirmedOwnSave(edition: edition, saveID: id, seq: seq))
                }
            }
            return (confirmed, unconfirmed)
        }
        return PositionSaveCheck.buildKnew(
            confirmed: confirmed,
            unconfirmed: unconfirmed,
            excluding: saveID
        )
    }

    /// Records an own save as in-flight (`unconfirmed_own`) and bounds stored unconfirmed rows to `maxKnewIDs`.
    public func recordOwnSaveSent(
        volumeID: String,
        sourceID: String,
        editionKey: String,
        saveID: String,
        seq: Int64
    ) throws {
        try database.dbQueue.write { db in
            try db.execute(
                sql: """
                INSERT INTO position_known_saves (volumeID, sourceID, editionKey, saveID, isConfirmed, isOwn, seq)
                VALUES (?, ?, ?, ?, 0, 1, ?)
                ON CONFLICT(volumeID, editionKey, saveID) DO UPDATE SET
                    sourceID = excluded.sourceID,
                    isOwn = 1,
                    seq = MAX(position_known_saves.seq, excluded.seq)
                """,
                arguments: [volumeID, sourceID, editionKey, saveID, seq]
            )
            try db.execute(
                sql: """
                DELETE FROM position_known_saves
                WHERE volumeID = ?
                  AND isConfirmed = 0
                  AND isOwn = 1
                  AND rowid NOT IN (
                      SELECT rowid FROM position_known_saves
                      WHERE volumeID = ? AND isConfirmed = 0 AND isOwn = 1
                      ORDER BY seq DESC, editionKey DESC, saveID DESC
                      LIMIT ?
                  )
                """,
                arguments: [volumeID, volumeID, PositionSaveCheck.maxKnewIDs]
            )
        }
    }

    /// Promotes a `204`-confirmed own save to confirmed for `editionKey` and drops older unconfirmed own saves (`seq <= saveSeq`).
    public func recordOwnSaveConfirmed(
        volumeID: String,
        sourceID: String,
        editionKey: String,
        saveID: String,
        seq: Int64
    ) throws {
        try database.dbQueue.write { db in
            let existingConfirmedSeq = try Int64.fetchOne(
                db,
                sql: """
                SELECT MAX(seq)
                FROM position_known_saves
                WHERE volumeID = ? AND editionKey = ? AND isConfirmed = 1
                """,
                arguments: [volumeID, editionKey]
            )
            if existingConfirmedSeq == nil || existingConfirmedSeq! < seq {
                try db.execute(
                    sql: """
                    DELETE FROM position_known_saves
                    WHERE volumeID = ? AND editionKey = ? AND isConfirmed = 1
                    """,
                    arguments: [volumeID, editionKey]
                )
                try db.execute(
                    sql: """
                    INSERT INTO position_known_saves (volumeID, sourceID, editionKey, saveID, isConfirmed, isOwn, seq)
                    VALUES (?, ?, ?, ?, 1, 1, ?)
                    ON CONFLICT(volumeID, editionKey, saveID) DO UPDATE SET
                        sourceID = excluded.sourceID,
                        isConfirmed = 1,
                        isOwn = 1,
                        seq = excluded.seq
                    """,
                    arguments: [volumeID, sourceID, editionKey, saveID, seq]
                )
            }
            try db.execute(
                sql: """
                DELETE FROM position_known_saves
                WHERE volumeID = ? AND editionKey = ? AND isConfirmed = 0 AND isOwn = 1 AND seq <= ?
                """,
                arguments: [volumeID, editionKey, seq]
            )
        }
    }

    /// Withdraws an unconfirmed own save that definitely did not land on the server (`409` or pre-flight error).
    public func withdrawUnconfirmedOwnSave(volumeID: String, editionKey: String, saveID: String) throws {
        try database.dbQueue.write { db in
            try db.execute(
                sql: """
                DELETE FROM position_known_saves
                WHERE volumeID = ? AND editionKey = ? AND saveID = ? AND isConfirmed = 0 AND isOwn = 1
                """,
                arguments: [volumeID, editionKey, saveID]
            )
        }
    }

    /// Records a server position as confirmed-known for `editionKey` when no newer save supersedes `seqFloor`.
    public func recordServerPositionKnown(
        volumeID: String,
        sourceID: String,
        editionKey: String,
        saveID: String,
        seqFloor: Int64
    ) throws {
        try database.dbQueue.write { db in
            let existingConfirmedSeq = try Int64.fetchOne(
                db,
                sql: """
                SELECT MAX(seq)
                FROM position_known_saves
                WHERE volumeID = ? AND editionKey = ? AND isConfirmed = 1
                """,
                arguments: [volumeID, editionKey]
            )
            if existingConfirmedSeq == nil || existingConfirmedSeq! <= seqFloor {
                try db.execute(
                    sql: """
                    DELETE FROM position_known_saves
                    WHERE volumeID = ? AND editionKey = ? AND isConfirmed = 1
                    """,
                    arguments: [volumeID, editionKey]
                )
                try db.execute(
                    sql: """
                    INSERT INTO position_known_saves (volumeID, sourceID, editionKey, saveID, isConfirmed, isOwn, seq)
                    VALUES (?, ?, ?, ?, 1, 0, ?)
                    ON CONFLICT(volumeID, editionKey, saveID) DO UPDATE SET
                        sourceID = excluded.sourceID,
                        isConfirmed = 1,
                        isOwn = 0,
                        seq = excluded.seq
                    """,
                    arguments: [volumeID, sourceID, editionKey, saveID, seqFloor]
                )
            }
            try db.execute(
                sql: """
                DELETE FROM position_known_saves
                WHERE volumeID = ? AND editionKey = ? AND isConfirmed = 0 AND isOwn = 1 AND seq <= ?
                """,
                arguments: [volumeID, editionKey, seqFloor]
            )
        }
    }

    /// Removes known saves for `editions` on `volumeID`, optionally bounded to `seq <= seqFloor`.
    public func dropKnownEditions(volumeID: String, editions: [String], seqFloor: Int64? = nil) throws {
        guard !editions.isEmpty else { return }
        try database.dbQueue.write { db in
            for edition in editions {
                if let seqFloor {
                    try db.execute(
                        sql: """
                        DELETE FROM position_known_saves
                        WHERE volumeID = ? AND editionKey = ? AND seq <= ?
                        """,
                        arguments: [volumeID, edition, seqFloor]
                    )
                } else {
                    try db.execute(
                        sql: """
                        DELETE FROM position_known_saves
                        WHERE volumeID = ? AND editionKey = ?
                        """,
                        arguments: [volumeID, edition]
                    )
                }
            }
        }
    }

    /// Queries the refusal classification context (`laterOwn`, `unconfirmedOwn`, `isNewest`) for a `409`.
    public func fetchRefusalContext(
        volumeID: String,
        saveSeq: Int64,
        excludingSaveID: String
    ) throws -> (laterOwn: [String], unconfirmedOwn: PositionSaveKnewMap, isNewest: Bool) {
        try database.dbQueue.read { db in
            let laterOwn = try String.fetchAll(
                db,
                sql: """
                SELECT DISTINCT saveID
                FROM position_known_saves
                WHERE volumeID = ? AND isOwn = 1 AND seq > ?
                ORDER BY seq ASC, saveID ASC
                """,
                arguments: [volumeID, saveSeq]
            )
            let unconfirmedRows = try Row.fetchAll(
                db,
                sql: """
                SELECT editionKey, saveID
                FROM position_known_saves
                WHERE volumeID = ? AND isConfirmed = 0 AND isOwn = 1 AND saveID != ?
                ORDER BY seq ASC, editionKey ASC, saveID ASC
                """,
                arguments: [volumeID, excludingSaveID]
            )
            var unconfirmedOwn: PositionSaveKnewMap = [:]
            for row in unconfirmedRows {
                let edition: String = row["editionKey"]
                let id: String = row["saveID"]
                unconfirmedOwn[edition, default: []].append(id)
            }
            let maxOwnSeq = try Self.maxOwnSequenceOnDisk(db, volumeID: volumeID)
            return (laterOwn: laterOwn, unconfirmedOwn: unconfirmedOwn, isNewest: saveSeq >= maxOwnSeq)
        }
    }

    // MARK: - Persisted waiting offers

    /// Persists a waiting background `409` offer keyed by `(volumeID, refusedEditionKey)`.
    public func savePendingOffer(_ offer: PendingPositionOffer) throws {
        let encoder = JSONEncoder()
        let positionJSON = try encoder.encode(offer.offeredPosition)
        let answerJSON = try encoder.encode(offer.answerPositions)
        try database.dbQueue.write { db in
            try db.execute(
                sql: """
                INSERT INTO pending_position_offers (
                    volumeID, sourceID, refusedEditionKey, offeredEditionKey, offeredSaveID,
                    offeredPositionJSON, answerJSON
                ) VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(volumeID, refusedEditionKey) DO UPDATE SET
                    sourceID = excluded.sourceID,
                    offeredEditionKey = excluded.offeredEditionKey,
                    offeredSaveID = excluded.offeredSaveID,
                    offeredPositionJSON = excluded.offeredPositionJSON,
                    answerJSON = excluded.answerJSON
                """,
                arguments: [
                    offer.volumeID,
                    offer.sourceID,
                    offer.refusedEditionKey,
                    offer.offeredPosition.editionKey,
                    offer.offeredSaveID,
                    positionJSON,
                    answerJSON,
                ]
            )
        }
    }

    /// Fetches persisted waiting `409` offers for `volumeID`.
    public func fetchPendingOffers(volumeID: String) throws -> [PendingPositionOffer] {
        try database.dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT volumeID, sourceID, refusedEditionKey, offeredSaveID, offeredPositionJSON, answerJSON
                FROM pending_position_offers
                WHERE volumeID = ?
                ORDER BY refusedEditionKey ASC
                """,
                arguments: [volumeID]
            )
            let decoder = JSONDecoder()
            return try rows.map { row in
                let positionData: Data = row["offeredPositionJSON"]
                let answerData: Data = row["answerJSON"]
                return PendingPositionOffer(
                    volumeID: row["volumeID"],
                    sourceID: row["sourceID"],
                    refusedEditionKey: row["refusedEditionKey"],
                    offeredPosition: try decoder.decode(ReadingProgress.self, from: positionData),
                    offeredSaveID: row["offeredSaveID"],
                    answerPositions: try decoder.decode([PositionSaveAnswerEntry].self, from: answerData)
                )
            }
        }
    }

    /// Removes persisted waiting offers for `volumeID`, or for a single `refusedEditionKey`.
    public func clearPendingOffer(volumeID: String, refusedEditionKey: String? = nil) throws {
        try database.dbQueue.write { db in
            if let refusedEditionKey {
                try db.execute(
                    sql: """
                    DELETE FROM pending_position_offers
                    WHERE volumeID = ? AND refusedEditionKey = ?
                    """,
                    arguments: [volumeID, refusedEditionKey]
                )
            } else {
                try db.execute(
                    sql: "DELETE FROM pending_position_offers WHERE volumeID = ?",
                    arguments: [volumeID]
                )
            }
        }
    }

    // MARK: - Offline edition layouts

    /// Persists edition layouts for `volumeID` so offline turns capture member-page anchors.
    public func saveEditionLayouts(
        _ layouts: [String: PersistedEditionLayout],
        volumeID: String,
        sourceID: String
    ) throws {
        guard !layouts.isEmpty else { return }
        let encoder = JSONEncoder()
        let encoded = try layouts.map { (editionKey: $0.key, data: try encoder.encode($0.value)) }
        try database.dbQueue.write { db in
            for entry in encoded {
                try db.execute(
                    sql: """
                    INSERT INTO taiyaku_edition_layouts (volumeID, sourceID, editionKey, layoutJSON)
                    VALUES (?, ?, ?, ?)
                    ON CONFLICT(volumeID, editionKey) DO UPDATE SET
                        sourceID = excluded.sourceID,
                        layoutJSON = excluded.layoutJSON
                    """,
                    arguments: [volumeID, sourceID, entry.editionKey, entry.data]
                )
            }
        }
    }

    /// Fetches a persisted edition layout for `(volumeID, editionKey)`.
    public func fetchEditionLayout(volumeID: String, editionKey: String) throws -> PersistedEditionLayout? {
        try database.dbQueue.read { db in
            guard let data = try Data.fetchOne(
                db,
                sql: """
                SELECT layoutJSON
                FROM taiyaku_edition_layouts
                WHERE volumeID = ? AND editionKey = ?
                """,
                arguments: [volumeID, editionKey]
            ) else {
                return nil
            }
            return try JSONDecoder().decode(PersistedEditionLayout.self, from: data)
        }
    }

    // MARK: - Server read-state reconciliation & edition pruning

    /// Summary of local progress rows removed while reconciling server read states.
    public struct ReconciledProgressDelta: Sendable, Equatable {
        public let deletedEditions: [(volumeID: String, editionKey: String)]
        public let changedVolumeIDs: Set<String>

        public init(
            deletedEditions: [(volumeID: String, editionKey: String)] = [],
            changedVolumeIDs: Set<String> = []
        ) {
            self.deletedEditions = deletedEditions
            self.changedVolumeIDs = changedVolumeIDs
        }

        public static func == (lhs: ReconciledProgressDelta, rhs: ReconciledProgressDelta) -> Bool {
            lhs.changedVolumeIDs == rhs.changedVolumeIDs
                && lhs.deletedEditions.count == rhs.deletedEditions.count
                && zip(lhs.deletedEditions, rhs.deletedEditions).allSatisfy {
                    $0.volumeID == $1.volumeID && $0.editionKey == $1.editionKey
                }
        }
    }

    /// Clears `position_known_saves` and `pending_position_offers` for `volumeID` while keeping
    /// offline `taiyaku_edition_layouts` intact.
    public func clearCheckedSaveState(forVolumeID volumeID: String) throws {
        try database.dbQueue.write { db in
            try db.execute(
                sql: "DELETE FROM position_known_saves WHERE volumeID = ?",
                arguments: [volumeID]
            )
            try db.execute(
                sql: "DELETE FROM pending_position_offers WHERE volumeID = ?",
                arguments: [volumeID]
            )
        }
    }

    /// Reconciles local synced `reading_progress` and O916 checked-save state against server card
    /// read states without fabricating synthetic `reading_progress` rows.
    ///
    /// Volumes with a queued row in `pending_library_marks` are skipped so unsent local marks win
    /// over stale server cards. Checked-save state (`position_known_saves` and
    /// `pending_position_offers`) is cleared only when zero `needsSync = 1` rows remain so O916
    /// conflict detection keeps its `knew` ledger for unsent local turns.
    public func reconcileServerReadStates(
        _ states: [(volumeID: String, state: ServerReadState?)]
    ) throws -> ReconciledProgressDelta {
        guard !states.isEmpty else { return ReconciledProgressDelta() }
        return try database.dbQueue.write { db in
            var deletedEditions: [(volumeID: String, editionKey: String)] = []
            var changedVolumeIDs: Set<String> = []

            for (volumeID, state) in states {
                guard state == .finished || state == .unread else { continue }
                let hasPendingMark = try Int.fetchOne(
                    db,
                    sql: "SELECT 1 FROM pending_library_marks WHERE volumeID = ? LIMIT 1",
                    arguments: [volumeID]
                ) != nil
                if hasPendingMark {
                    continue
                }

                let deletedKeys: [String]
                if state == .finished {
                    deletedKeys = try String.fetchAll(
                        db,
                        sql: """
                        SELECT editionKey
                        FROM reading_progress
                        WHERE volumeID = ? AND needsSync = 0 AND isCompleted = 0
                        ORDER BY editionKey ASC
                        """,
                        arguments: [volumeID]
                    )
                    if !deletedKeys.isEmpty {
                        try db.execute(
                            sql: """
                            DELETE FROM reading_progress
                            WHERE volumeID = ? AND needsSync = 0 AND isCompleted = 0
                            """,
                            arguments: [volumeID]
                        )
                    }
                } else {
                    deletedKeys = try String.fetchAll(
                        db,
                        sql: """
                        SELECT editionKey
                        FROM reading_progress
                        WHERE volumeID = ? AND needsSync = 0
                        ORDER BY editionKey ASC
                        """,
                        arguments: [volumeID]
                    )
                    if !deletedKeys.isEmpty {
                        try db.execute(
                            sql: """
                            DELETE FROM reading_progress
                            WHERE volumeID = ? AND needsSync = 0
                            """,
                            arguments: [volumeID]
                        )
                    }
                }

                if !deletedKeys.isEmpty {
                    changedVolumeIDs.insert(volumeID)
                    for key in deletedKeys {
                        deletedEditions.append((volumeID: volumeID, editionKey: key))
                    }
                }

                let hasUnsyncedRow = try Int.fetchOne(
                    db,
                    sql: "SELECT 1 FROM reading_progress WHERE volumeID = ? AND needsSync = 1 LIMIT 1",
                    arguments: [volumeID]
                ) != nil
                if !hasUnsyncedRow {
                    try db.execute(
                        sql: "DELETE FROM position_known_saves WHERE volumeID = ?",
                        arguments: [volumeID]
                    )
                    try db.execute(
                        sql: "DELETE FROM pending_position_offers WHERE volumeID = ?",
                        arguments: [volumeID]
                    )
                }
            }

            return ReconciledProgressDelta(
                deletedEditions: deletedEditions,
                changedVolumeIDs: changedVolumeIDs
            )
        }
    }

    /// Removes synced (`needsSync = 0`) progress rows for editions known to the sidecar that are no
    /// longer present in the server's `GET /api/works/{slug}/progress` response.
    @discardableResult
    public func pruneSyncedEditions(
        volumeID: String,
        inSidecarEditions sidecarEditionKeys: Set<String>,
        absentFromRemoteEditions remoteEditionKeys: Set<String>
    ) throws -> [String] {
        let targetKeys = sidecarEditionKeys.subtracting(remoteEditionKeys).sorted()
        guard !targetKeys.isEmpty else { return [] }
        let encodedKeys = String(decoding: try JSONEncoder().encode(targetKeys), as: UTF8.self)
        return try database.dbQueue.write { db in
            let deletedKeys = try String.fetchAll(
                db,
                sql: """
                SELECT editionKey
                FROM reading_progress
                WHERE volumeID = ?
                  AND needsSync = 0
                  AND editionKey IN (SELECT value FROM json_each(?))
                ORDER BY editionKey ASC
                """,
                arguments: [volumeID, encodedKeys]
            )
            if !deletedKeys.isEmpty {
                try db.execute(
                    sql: """
                    DELETE FROM reading_progress
                    WHERE volumeID = ?
                      AND needsSync = 0
                      AND editionKey IN (SELECT value FROM json_each(?))
                    """,
                    arguments: [volumeID, encodedKeys]
                )
            }
            return deletedKeys
        }
    }

    // MARK: - Source lifecycle cleanup

    /// Clears checked-save tables for `sourceID` and optionally resets queued turns' `knewJSON` to `{}`
    /// with fresh save ids so moved sources do not send stale server ids while keeping pending turns waiting.
    public func clearCheckedSaveState(forSourceID sourceID: String, resetPendingKnewToEmpty: Bool) throws {
        let emptyKnewData = Data("{}".utf8)
        let likePattern = Self.escapedLikePrefix("\(sourceID):work:") + "%"

        try database.dbQueue.write { db in
            try db.execute(
                sql: "DELETE FROM position_known_saves WHERE sourceID = ?",
                arguments: [sourceID]
            )
            try db.execute(
                sql: "DELETE FROM pending_position_offers WHERE sourceID = ?",
                arguments: [sourceID]
            )
            try db.execute(
                sql: "DELETE FROM taiyaku_edition_layouts WHERE sourceID = ?",
                arguments: [sourceID]
            )

            guard resetPendingKnewToEmpty else { return }
            let pendingRows = try Row.fetchAll(
                db,
                sql: """
                SELECT volumeID, editionKey
                FROM reading_progress
                WHERE needsSync = 1
                  AND (
                      volumeID IN (SELECT id FROM volumes WHERE sourceID = ?)
                      OR volumeID LIKE ? ESCAPE '\\'
                  )
                """,
                arguments: [sourceID, likePattern]
            )
            for row in pendingRows {
                let volumeID: String = row["volumeID"]
                let editionKey: String = row["editionKey"]
                let diskMax = try Self.maxSequenceOnDisk(db, volumeID: volumeID)
                let newSeq = database.nextSaveSequence(forVolumeID: volumeID, diskMax: diskMax)
                let newSaveID = PositionSaveID.generate()
                try db.execute(
                    sql: """
                    UPDATE reading_progress
                    SET saveID = ?, knewJSON = ?, mayHaveArrived = 0, saveSeq = ?
                    WHERE volumeID = ? AND editionKey = ? AND needsSync = 1
                    """,
                    arguments: [newSaveID, emptyKnewData, newSeq, volumeID, editionKey]
                )
            }
        }
    }

    // MARK: - Helpers

    private static func maxSequenceOnDisk(_ db: Database, volumeID: String) throws -> Int64 {
        let maxKnown = try Int64.fetchOne(
            db,
            sql: "SELECT MAX(seq) FROM position_known_saves WHERE volumeID = ?",
            arguments: [volumeID]
        ) ?? 0
        let maxProgress = try Int64.fetchOne(
            db,
            sql: "SELECT MAX(saveSeq) FROM reading_progress WHERE volumeID = ?",
            arguments: [volumeID]
        ) ?? 0
        return max(maxKnown, maxProgress)
    }

    private static func maxOwnSequenceOnDisk(_ db: Database, volumeID: String) throws -> Int64 {
        let maxOwnKnown = try Int64.fetchOne(
            db,
            sql: "SELECT MAX(seq) FROM position_known_saves WHERE volumeID = ? AND isOwn = 1",
            arguments: [volumeID]
        ) ?? 0
        let maxProgress = try Int64.fetchOne(
            db,
            sql: "SELECT MAX(saveSeq) FROM reading_progress WHERE volumeID = ?",
            arguments: [volumeID]
        ) ?? 0
        return max(maxOwnKnown, maxProgress)
    }

    private static func escapedLikePrefix(_ prefix: String) -> String {
        prefix
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    static func decodeProgress(from row: Row) -> ReadingProgress {
        let locatorData: Data? = row["bookLocator"]
        let locator = locatorData.flatMap { try? JSONDecoder().decode(BookLocator.self, from: $0) }
        return ReadingProgress(
            volumeID: row["volumeID"],
            editionKey: row["editionKey"],
            pageIndex: row["pageIndex"],
            totalPages: row["totalPages"],
            isCompleted: row["isCompleted"],
            updatedAt: Date(timeIntervalSince1970: row["updatedAt"]),
            bookLocator: locator
        )
    }

    static func decodeStoredProgress(from row: Row) -> StoredReadingProgress {
        let decoder = JSONDecoder()
        let progress = decodeProgress(from: row)
        let needsSync: Bool = row["needsSync"]
        let saveID: String? = row["saveID"]
        let knewData: Data? = row["knewJSON"]
        let turnKnew = knewData.flatMap { try? decoder.decode(PositionSaveKnewMap.self, from: $0) }
        let mayHaveArrived: Bool = row["mayHaveArrived"]
        let atData: Data? = row["atJSON"]
        let anchor = atData.flatMap { try? decoder.decode(MemberPageAnchor.self, from: $0) }
        let saveSeq: Int64 = row["saveSeq"]

        return StoredReadingProgress(
            progress: progress,
            needsSync: needsSync,
            metadata: PendingProgressSaveMetadata(
                saveID: saveID,
                turnKnew: turnKnew,
                mayHaveArrived: mayHaveArrived,
                anchor: anchor,
                saveSeq: saveSeq
            )
        )
    }
}
