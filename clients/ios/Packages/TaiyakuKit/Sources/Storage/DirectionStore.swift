import Foundation
import CoreModels
import GRDB

/// Errors raised by `DirectionStore`.
public enum DirectionStoreError: Error, LocalizedError, Sendable, Equatable {
    case localTargetInRemoteScope(DirectionTarget)
    case invalidTarget(DirectionTarget)
    case invalidNullDirection(target: DirectionTarget, seed: Bool)
    case invalidScopeForSnapshot
    case snapshotUserMismatch(expectedUserID: Int, actualUserID: Int)
    case corruptedRecord(String)

    public var errorDescription: String? {
        switch self {
        case .localTargetInRemoteScope(let target):
            return "Local target \(target) cannot be written to a remote reading-direction scope."
        case .invalidTarget(let target):
            return "Invalid reading-direction target \(target) for remote scope."
        case .invalidNullDirection(let target, let seed):
            return "Null reading direction is not allowed for target \(target) (seed: \(seed))."
        case .invalidScopeForSnapshot:
            return "Remote reading-direction snapshots can only be applied to remote scopes."
        case .snapshotUserMismatch(let expected, let actual):
            return "Snapshot user_id \(actual) does not match remote scope user_id \(expected)."
        case .corruptedRecord(let detail):
            return "Corrupted reading-direction storage record: \(detail)"
        }
    }
}

/// Durable GRDB store for scoped reading-direction choices and retry-safe remote write queues.
///
/// Remote scopes maintain clean server choices, a single durable frozen write (with writer UUID
/// and dispatch sequence), and coalesced pending edits. Local scopes store choices directly
/// without creating outbox state.
public struct DirectionStore: Sendable {
    private let database: DatabaseManager

    public init(database: DatabaseManager) {
        self.database = database
    }

    /// Persists an explicit reading-direction edit or clear before any upload attempt.
    ///
    /// Local scopes persist directly without an outbox. Remote scopes coalesce edits per target
    /// in the pending queue; an explicit edit overrides a pending seed, while a later seed never
    /// downgrades an already-queued explicit edit.
    public func edit(
        _ target: DirectionTarget,
        direction: ReadingDirection?,
        scope: DirectionScope,
        seed: Bool = false
    ) throws {
        let scopeKey = try Self.encodeScopeKey(scope)
        let targetKey = try Self.encodeTargetKey(target)

        switch scope {
        case .local(let sourceID):
            try database.dbQueue.write { db in
                if let direction {
                    try db.execute(
                        sql: """
                        INSERT INTO direction_clean_choices (
                            scopeKey, sourceID, targetKey, direction, revision
                        ) VALUES (?, ?, ?, ?, NULL)
                        ON CONFLICT(scopeKey, targetKey) DO UPDATE SET
                            sourceID = excluded.sourceID,
                            direction = excluded.direction,
                            revision = NULL
                        """,
                        arguments: [scopeKey, sourceID, targetKey, direction.rawValue]
                    )
                } else {
                    try db.execute(
                        sql: """
                        DELETE FROM direction_clean_choices
                        WHERE scopeKey = ? AND targetKey = ?
                        """,
                        arguments: [scopeKey, targetKey]
                    )
                }
            }

        case .remote(let sourceID, _, _):
            guard target.isRemote else {
                throw DirectionStoreError.localTargetInRemoteScope(target)
            }
            guard target.isValidRemoteTarget else {
                throw DirectionStoreError.invalidTarget(target)
            }
            if direction == nil && (seed || target == .global) {
                throw DirectionStoreError.invalidNullDirection(target: target, seed: seed)
            }

            try database.dbQueue.write { db in
                if seed {
                    // Never queue a seed when the server already has a clean row (including a visible clear)
                    // or when a pending or frozen edit already exists for this target.
                    let existingClean = try Int.fetchOne(
                        db,
                        sql: """
                        SELECT COUNT(*)
                        FROM direction_clean_choices
                        WHERE scopeKey = ? AND targetKey = ?
                        """,
                        arguments: [scopeKey, targetKey]
                    ) ?? 0
                    let existingPending = try Int.fetchOne(
                        db,
                        sql: """
                        SELECT COUNT(*)
                        FROM direction_pending_edits
                        WHERE scopeKey = ? AND targetKey = ?
                        """,
                        arguments: [scopeKey, targetKey]
                    ) ?? 0
                    let existingFrozen = try Int.fetchOne(
                        db,
                        sql: """
                        SELECT COUNT(*)
                        FROM direction_frozen_writes
                        WHERE scopeKey = ? AND targetKey = ?
                        """,
                        arguments: [scopeKey, targetKey]
                    ) ?? 0
                    if existingClean > 0 || existingPending > 0 || existingFrozen > 0 {
                        return
                    }
                }

                let nextOrder = (try Int64.fetchOne(
                    db,
                    sql: """
                    SELECT COALESCE(MAX(orderSeq), 0) + 1
                    FROM direction_pending_edits
                    WHERE scopeKey = ?
                    """,
                    arguments: [scopeKey]
                )) ?? 1

                try db.execute(
                    sql: """
                    INSERT INTO direction_pending_edits (
                        scopeKey, sourceID, targetKey, direction, seed, orderSeq
                    ) VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(scopeKey, targetKey) DO UPDATE SET
                        sourceID = excluded.sourceID,
                        direction = excluded.direction,
                        seed = excluded.seed,
                        orderSeq = excluded.orderSeq
                    """,
                    arguments: [scopeKey, sourceID, targetKey, direction?.rawValue, seed, nextOrder]
                )
            }
        }
    }

    /// Returns the active frozen write for `scope`, or freezes the next coalesced pending edit
    /// with a newly allocated positive dispatch sequence and persists it before returning.
    ///
    /// Local scopes never queue writes and always return `nil`.
    public func freezeNext(in scope: DirectionScope) throws -> DirectionWrite? {
        guard case .remote(let sourceID, _, _) = scope else {
            return nil
        }
        let scopeKey = try Self.encodeScopeKey(scope)

        return try database.dbQueue.write { db in
            if let existingRow = try Row.fetchOne(
                db,
                sql: """
                SELECT targetKey, direction, seed, writer, sequence
                FROM direction_frozen_writes
                WHERE scopeKey = ?
                """,
                arguments: [scopeKey]
            ) {
                return try Self.decodeFrozenWrite(from: existingRow)
            }

            guard let pendingRow = try Row.fetchOne(
                db,
                sql: """
                SELECT targetKey, direction, seed
                FROM direction_pending_edits
                WHERE scopeKey = ?
                ORDER BY orderSeq ASC
                LIMIT 1
                """,
                arguments: [scopeKey]
            ) else {
                return nil
            }

            let targetKey: String = pendingRow["targetKey"]
            let target = try Self.decodeTargetKey(targetKey)
            let directionRaw: String? = pendingRow["direction"]
            let direction = try Self.decodeDirection(directionRaw)
            let seed: Bool = pendingRow["seed"]

            let writer: String
            let nextSequence: Int64
            if let writerRow = try Row.fetchOne(
                db,
                sql: """
                SELECT writer, lastSequence
                FROM direction_writers
                WHERE scopeKey = ?
                """,
                arguments: [scopeKey]
            ) {
                writer = writerRow["writer"]
                let lastSequence: Int64 = writerRow["lastSequence"]
                nextSequence = lastSequence + 1
                try db.execute(
                    sql: """
                    UPDATE direction_writers
                    SET lastSequence = ?
                    WHERE scopeKey = ?
                    """,
                    arguments: [nextSequence, scopeKey]
                )
            } else {
                writer = UUID().uuidString.lowercased()
                nextSequence = 1
                try db.execute(
                    sql: """
                    INSERT INTO direction_writers (scopeKey, sourceID, writer, lastSequence)
                    VALUES (?, ?, ?, ?)
                    """,
                    arguments: [scopeKey, sourceID, writer, nextSequence]
                )
            }

            let write = DirectionWrite(
                target: target,
                direction: direction,
                seed: seed,
                writer: writer,
                sequence: nextSequence
            )
            let payloadJSON = try write.encodedWireData()

            try db.execute(
                sql: """
                INSERT INTO direction_frozen_writes (
                    scopeKey, sourceID, targetKey, direction, seed, writer, sequence, payloadJSON
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [
                    scopeKey,
                    sourceID,
                    targetKey,
                    direction?.rawValue,
                    seed,
                    writer,
                    nextSequence,
                    payloadJSON,
                ]
            )

            try db.execute(
                sql: """
                DELETE FROM direction_pending_edits
                WHERE scopeKey = ? AND targetKey = ?
                """,
                arguments: [scopeKey, targetKey]
            )

            return write
        }
    }

    /// Acknowledges `write` only when it matches the scope's currently frozen write identically.
    ///
    /// Ordinary writes (`seed == false`) are promoted into clean choices so they remain visible
    /// until the next canonical snapshot refresh. Seed writes are not promoted because a 204
    /// response does not distinguish an accepted seed from one ignored due to an existing server row.
    public func acknowledge(_ write: DirectionWrite, in scope: DirectionScope) throws {
        guard case .remote(let sourceID, _, _) = scope else {
            return
        }
        let scopeKey = try Self.encodeScopeKey(scope)
        let targetKey = try Self.encodeTargetKey(write.target)

        try database.dbQueue.write { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT targetKey, direction, seed, writer, sequence
                FROM direction_frozen_writes
                WHERE scopeKey = ?
                """,
                arguments: [scopeKey]
            ) else {
                return
            }

            let frozen = try Self.decodeFrozenWrite(from: row)
            guard frozen == write else {
                return
            }

            try db.execute(
                sql: "DELETE FROM direction_frozen_writes WHERE scopeKey = ?",
                arguments: [scopeKey]
            )

            if !write.seed {
                try db.execute(
                    sql: """
                    INSERT INTO direction_clean_choices (
                        scopeKey, sourceID, targetKey, direction, revision
                    ) VALUES (?, ?, ?, ?, NULL)
                    ON CONFLICT(scopeKey, targetKey) DO UPDATE SET
                        sourceID = excluded.sourceID,
                        direction = excluded.direction,
                        revision = NULL
                    """,
                    arguments: [scopeKey, sourceID, targetKey, write.direction?.rawValue]
                )
            }
        }
    }

    /// Discards the currently frozen write when it matches `write` exactly (for example after
    /// the server rejects a deleted or invisible target with PUT 404), without promoting it to
    /// clean choices and without losing the writer counter or newer pending edits.
    public func discardFrozen(_ write: DirectionWrite, in scope: DirectionScope) throws {
        guard scope.isRemote else {
            return
        }
        let scopeKey = try Self.encodeScopeKey(scope)

        try database.dbQueue.write { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT targetKey, direction, seed, writer, sequence
                FROM direction_frozen_writes
                WHERE scopeKey = ?
                """,
                arguments: [scopeKey]
            ) else {
                return
            }

            let frozen = try Self.decodeFrozenWrite(from: row)
            guard frozen == write else {
                return
            }

            try db.execute(
                sql: "DELETE FROM direction_frozen_writes WHERE scopeKey = ?",
                arguments: [scopeKey]
            )
        }
    }

    /// Replaces the clean server snapshot for `scope` without disturbing any frozen or pending edits.
    public func replaceClean(_ snapshot: DirectionSnapshot, in scope: DirectionScope) throws {
        guard case .remote(let sourceID, _, let expectedUserID) = scope else {
            throw DirectionStoreError.invalidScopeForSnapshot
        }
        guard snapshot.userID == expectedUserID else {
            throw DirectionStoreError.snapshotUserMismatch(
                expectedUserID: expectedUserID,
                actualUserID: snapshot.userID
            )
        }

        let scopeKey = try Self.encodeScopeKey(scope)
        var encodedEntries: [(targetKey: String, direction: String?, revision: Int64)] = []
        encodedEntries.reserveCapacity(snapshot.entries.count)
        for entry in snapshot.entries {
            guard entry.target.isRemote else {
                throw DirectionStoreError.localTargetInRemoteScope(entry.target)
            }
            guard entry.target.isValidRemoteTarget else {
                throw DirectionStoreError.invalidTarget(entry.target)
            }
            let targetKey = try Self.encodeTargetKey(entry.target)
            encodedEntries.append((targetKey, entry.direction?.rawValue, entry.revision))
        }

        try database.dbQueue.write { db in
            try db.execute(
                sql: "DELETE FROM direction_clean_choices WHERE scopeKey = ?",
                arguments: [scopeKey]
            )
            for entry in encodedEntries {
                try db.execute(
                    sql: """
                    INSERT INTO direction_clean_choices (
                        scopeKey, sourceID, targetKey, direction, revision
                    ) VALUES (?, ?, ?, ?, ?)
                    """,
                    arguments: [scopeKey, sourceID, entry.targetKey, entry.direction, entry.revision]
                )
            }
        }
    }

    /// Returns effective stored explicit choices for `scope`, overlaying coalesced pending edits
    /// over any frozen write, then over clean choices.
    public func choices(in scope: DirectionScope) throws -> [DirectionTarget: ReadingDirection] {
        let scopeKey = try Self.encodeScopeKey(scope)
        let isRemote = scope.isRemote

        return try database.dbQueue.read { db in
            var result: [DirectionTarget: ReadingDirection] = [:]
            var cleanTargets: Set<DirectionTarget> = []

            let cleanRows = try Row.fetchAll(
                db,
                sql: """
                SELECT targetKey, direction
                FROM direction_clean_choices
                WHERE scopeKey = ?
                """,
                arguments: [scopeKey]
            )
            for row in cleanRows {
                let targetKey: String = row["targetKey"]
                let directionRaw: String? = row["direction"]
                let target = try Self.decodeTargetKey(targetKey)
                cleanTargets.insert(target)
                if let direction = try Self.decodeDirection(directionRaw) {
                    result[target] = direction
                }
            }

            if isRemote {
                if let frozenRow = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT targetKey, direction, seed
                    FROM direction_frozen_writes
                    WHERE scopeKey = ?
                    """,
                    arguments: [scopeKey]
                ) {
                    let targetKey: String = frozenRow["targetKey"]
                    let directionRaw: String? = frozenRow["direction"]
                    let seed: Bool = frozenRow["seed"]
                    let target = try Self.decodeTargetKey(targetKey)
                    if !seed || !cleanTargets.contains(target) {
                        if let direction = try Self.decodeDirection(directionRaw) {
                            result[target] = direction
                        } else {
                            result.removeValue(forKey: target)
                        }
                    }
                }

                let pendingRows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT targetKey, direction, seed
                    FROM direction_pending_edits
                    WHERE scopeKey = ?
                    ORDER BY orderSeq ASC
                    """,
                    arguments: [scopeKey]
                )
                for row in pendingRows {
                    let targetKey: String = row["targetKey"]
                    let directionRaw: String? = row["direction"]
                    let seed: Bool = row["seed"]
                    let target = try Self.decodeTargetKey(targetKey)
                    if !seed || !cleanTargets.contains(target) {
                        if let direction = try Self.decodeDirection(directionRaw) {
                            result[target] = direction
                        } else {
                            result.removeValue(forKey: target)
                        }
                    }
                }
            }

            return result
        }
    }

    /// Returns the currently frozen write for `scope` without mutating queue state.
    public func frozenWrite(in scope: DirectionScope) throws -> DirectionWrite? {
        guard scope.isRemote else { return nil }
        let scopeKey = try Self.encodeScopeKey(scope)
        return try database.dbQueue.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT targetKey, direction, seed, writer, sequence
                FROM direction_frozen_writes
                WHERE scopeKey = ?
                """,
                arguments: [scopeKey]
            ) else {
                return nil
            }
            return try Self.decodeFrozenWrite(from: row)
        }
    }

    /// Returns the exact persisted wire payload bytes for `scope`'s currently frozen write, if any.
    public func frozenPayload(in scope: DirectionScope) throws -> Data? {
        guard scope.isRemote else { return nil }
        let scopeKey = try Self.encodeScopeKey(scope)
        return try database.dbQueue.read { db in
            try Data.fetchOne(
                db,
                sql: """
                SELECT payloadJSON
                FROM direction_frozen_writes
                WHERE scopeKey = ?
                """,
                arguments: [scopeKey]
            )
        }
    }

    /// Returns `true` when `scope` has either a frozen write or at least one pending edit.
    public func hasPendingWrites(in scope: DirectionScope) throws -> Bool {
        guard scope.isRemote else { return false }
        let scopeKey = try Self.encodeScopeKey(scope)
        return try database.dbQueue.read { db in
            let frozenCount = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM direction_frozen_writes WHERE scopeKey = ?",
                arguments: [scopeKey]
            ) ?? 0
            if frozenCount > 0 {
                return true
            }
            let pendingCount = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM direction_pending_edits WHERE scopeKey = ?",
                arguments: [scopeKey]
            ) ?? 0
            return pendingCount > 0
        }
    }

    /// Returns `true` when `scope` has any persisted clean rows (including visible clears).
    public func hasCleanState(in scope: DirectionScope) throws -> Bool {
        let scopeKey = try Self.encodeScopeKey(scope)
        return try database.dbQueue.read { db in
            let count = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM direction_clean_choices WHERE scopeKey = ?",
                arguments: [scopeKey]
            ) ?? 0
            return count > 0
        }
    }

    /// Clears the pending queue, frozen write, and writer counter for `scope` while preserving
    /// clean choices. Deleting the writer row ensures any future recreated queue allocates a
    /// fresh writer UUID and never reuses sequence numbers against an existing server high-water mark.
    public func resetQueue(in scope: DirectionScope) throws {
        let scopeKey = try Self.encodeScopeKey(scope)
        try database.dbQueue.write { db in
            try db.execute(sql: "DELETE FROM direction_frozen_writes WHERE scopeKey = ?", arguments: [scopeKey])
            try db.execute(sql: "DELETE FROM direction_pending_edits WHERE scopeKey = ?", arguments: [scopeKey])
            try db.execute(sql: "DELETE FROM direction_writers WHERE scopeKey = ?", arguments: [scopeKey])
        }
    }

    /// Removes all direction state (clean choices and queue/writer state) for `scope`.
    public func removeScope(_ scope: DirectionScope) throws {
        let scopeKey = try Self.encodeScopeKey(scope)
        try database.dbQueue.write { db in
            try db.execute(sql: "DELETE FROM direction_clean_choices WHERE scopeKey = ?", arguments: [scopeKey])
            try db.execute(sql: "DELETE FROM direction_frozen_writes WHERE scopeKey = ?", arguments: [scopeKey])
            try db.execute(sql: "DELETE FROM direction_pending_edits WHERE scopeKey = ?", arguments: [scopeKey])
            try db.execute(sql: "DELETE FROM direction_writers WHERE scopeKey = ?", arguments: [scopeKey])
        }
    }

    /// Removes all direction state across every local and remote scope belonging to `sourceID`.
    public func removeScopes(forSourceID sourceID: String) throws {
        try database.dbQueue.write { db in
            try db.execute(sql: "DELETE FROM direction_clean_choices WHERE sourceID = ?", arguments: [sourceID])
            try db.execute(sql: "DELETE FROM direction_frozen_writes WHERE sourceID = ?", arguments: [sourceID])
            try db.execute(sql: "DELETE FROM direction_pending_edits WHERE sourceID = ?", arguments: [sourceID])
            try db.execute(sql: "DELETE FROM direction_writers WHERE sourceID = ?", arguments: [sourceID])
        }
    }

    /// Removes persisted reading-direction choices for `targets` in a local scope.
    ///
    /// Remote scopes are ignored so this never touches outbox tables or queued writes.
    public func removeTargets(_ targets: Set<DirectionTarget>, in scope: DirectionScope) throws {
        guard !targets.isEmpty else { return }
        guard case .local = scope else { return }
        let scopeKey = try Self.encodeScopeKey(scope)
        let targetKeys = try targets.map(Self.encodeTargetKey)
        let encodedTargetKeys = String(decoding: try JSONEncoder().encode(targetKeys), as: UTF8.self)
        try database.dbQueue.write { db in
            try db.execute(
                sql: """
                DELETE FROM direction_clean_choices
                WHERE scopeKey = ?
                  AND targetKey IN (SELECT value FROM json_each(?))
                """,
                arguments: [scopeKey, encodedTargetKeys]
            )
        }
    }

    // MARK: - Private Encoding Helpers

    fileprivate static func encodeScopeKey(_ scope: DirectionScope) throws -> String {
        let parts: [String] = switch scope {
        case .local(let sourceID):
            ["local", sourceID]
        case .remote(let sourceID, let serverURL, let userID):
            ["remote", sourceID, DirectionScope.normalizeServerURL(serverURL), String(userID)]
        }
        return try encodeStringArray(parts)
    }

    fileprivate static func encodeTargetKey(_ target: DirectionTarget) throws -> String {
        let parts: [String] = switch target {
        case .global:
            ["global"]
        case .library(let id):
            ["library", String(id)]
        case .series(let id):
            ["series", String(id)]
        case .work(let slug):
            ["work", slug]
        case .localSource:
            ["localSource"]
        case .localLibrary(let key):
            ["local_library", key]
        case .localSeries(let key):
            ["localSeries", key]
        case .localTitle(let key):
            ["localTitle", key]
        }
        return try encodeStringArray(parts)
    }

    fileprivate static func decodeTargetKey(_ raw: String) throws -> DirectionTarget {
        guard let data = raw.data(using: .utf8),
              let parts = try? JSONDecoder().decode([String].self, from: data),
              let kind = parts.first
        else {
            throw DirectionStoreError.corruptedRecord("Invalid targetKey '\(raw)'")
        }

        switch kind {
        case "global" where parts.count == 1:
            return .global
        case "library" where parts.count == 2:
            guard let id = Int(parts[1]) else {
                throw DirectionStoreError.corruptedRecord("Invalid library id in '\(raw)'")
            }
            return .library(id)
        case "series" where parts.count == 2:
            guard let id = Int(parts[1]) else {
                throw DirectionStoreError.corruptedRecord("Invalid series id in '\(raw)'")
            }
            return .series(id)
        case "work" where parts.count == 2:
            return .work(slug: parts[1])
        case "localSource" where parts.count == 1:
            return .localSource
        case "local_library" where parts.count == 2:
            return .localLibrary(parts[1])
        case "localSeries" where parts.count == 2:
            return .localSeries(parts[1])
        case "localTitle" where parts.count == 2:
            return .localTitle(parts[1])
        default:
            throw DirectionStoreError.corruptedRecord("Unknown targetKey '\(raw)'")
        }
    }

    private static func decodeDirection(_ raw: String?) throws -> ReadingDirection? {
        guard let raw else { return nil }
        guard let direction = ReadingDirection(rawValue: raw) else {
            throw DirectionStoreError.corruptedRecord("Invalid direction '\(raw)'")
        }
        return direction
    }

    private static func decodeFrozenWrite(from row: Row) throws -> DirectionWrite {
        let targetKey: String = row["targetKey"]
        let directionRaw: String? = row["direction"]
        let seed: Bool = row["seed"]
        let writer: String = row["writer"]
        let sequence: Int64 = row["sequence"]
        return DirectionWrite(
            target: try decodeTargetKey(targetKey),
            direction: try decodeDirection(directionRaw),
            seed: seed,
            writer: writer,
            sequence: sequence
        )
    }

    private static func encodeStringArray(_ values: [String]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(values)
        guard let text = String(data: data, encoding: .utf8) else {
            throw DirectionStoreError.corruptedRecord("Failed to UTF-8 encode key")
        }
        return text
    }
}

extension DirectionTarget {
    /// What a choice for an OPDS series is stored under, or for the only book in it. `nil` for a placeholder.
    public init?(opdsSeriesID seriesID: String, sourceID: String) {
        func key(after prefix: String) -> String? {
            guard seriesID.hasPrefix(prefix) else { return nil }
            let key = seriesID.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
            return key.isEmpty ? nil : key
        }
        if let key = key(after: "\(sourceID):series:") {
            self = .localSeries(key)
        } else if let key = key(after: "\(sourceID):standalone:") {
            self = .localTitle(key)
        } else {
            return nil
        }
    }
}

extension Database {
    /// Gives an OPDS series the direction chosen for another one, unless it has one of its own.
    func copyDirection(ofSeries oldID: String, to newID: String, sourceID: String) throws {
        guard let old = DirectionTarget(opdsSeriesID: oldID, sourceID: sourceID),
              let new = DirectionTarget(opdsSeriesID: newID, sourceID: sourceID)
        else {
            return
        }
        try execute(
            sql: """
            INSERT OR IGNORE INTO direction_clean_choices (scopeKey, sourceID, targetKey, direction, revision)
            SELECT scopeKey, sourceID, ?, direction, revision FROM direction_clean_choices
            WHERE scopeKey = ? AND targetKey = ?
            """,
            arguments: [
                DirectionStore.encodeTargetKey(new), DirectionStore.encodeScopeKey(.local(sourceID: sourceID)),
                DirectionStore.encodeTargetKey(old),
            ]
        )
    }

    func deleteDirection(ofSeries id: String, sourceID: String) throws {
        guard let target = DirectionTarget(opdsSeriesID: id, sourceID: sourceID) else { return }
        try cachedStatement(sql: "DELETE FROM direction_clean_choices WHERE scopeKey = ? AND targetKey = ?").execute(
            arguments: [
                DirectionStore.encodeScopeKey(.local(sourceID: sourceID)), DirectionStore.encodeTargetKey(target),
            ]
        )
    }

    /// Deletes the directions of series that are gone from the library, but for those that a download without a volume
    /// opens in.
    func deleteDirections(ofRemovedSeries ids: [String], sourceID: String) throws {
        guard !ids.isEmpty else { return }
        let protectedTargets = try directionTargetsOfDownloadsWithoutVolume(sourceID: sourceID)
        for id in ids {
            if DirectionTarget(opdsSeriesID: id, sourceID: sourceID).map({ !protectedTargets.contains($0) }) ?? true {
                try deleteDirection(ofSeries: id, sourceID: sourceID)
            }
        }
    }

    /// Gives an OPDS series a direction, unless it has one of its own.
    func addDirection(_ direction: ReadingDirection, ofSeries id: String, sourceID: String) throws {
        guard let target = DirectionTarget(opdsSeriesID: id, sourceID: sourceID) else { return }
        try cachedStatement(sql: """
        INSERT OR IGNORE INTO direction_clean_choices (scopeKey, sourceID, targetKey, direction, revision)
        VALUES (?, ?, ?, ?, NULL)
        """).execute(
            arguments: [
                DirectionStore.encodeScopeKey(.local(sourceID: sourceID)), sourceID,
                DirectionStore.encodeTargetKey(target), direction.rawValue,
            ]
        )
    }

    func deleteDirection(ofOPDSLibrary remoteKey: String, sourceID: String) throws {
        try cachedStatement(sql: "DELETE FROM direction_clean_choices WHERE scopeKey = ? AND targetKey = ?").execute(
            arguments: [
                DirectionStore.encodeScopeKey(.local(sourceID: sourceID)),
                DirectionStore.encodeTargetKey(.localLibrary(remoteKey)),
            ]
        )
    }

    /// The keys of the libraries that have a direction and are not in the database.
    func keysOfMissingOPDSLibrariesWithDirection(sourceID: String) throws -> Set<String> {
        let targetKeys = try String.fetchAll(
            self,
            sql: "SELECT targetKey FROM direction_clean_choices WHERE scopeKey = ?",
            arguments: [DirectionStore.encodeScopeKey(.local(sourceID: sourceID))]
        )
        let keys = targetKeys.compactMap { targetKey -> String? in
            guard case .localLibrary(let key) = try? DirectionStore.decodeTargetKey(targetKey) else { return nil }
            return key
        }
        return try Set(keys).subtracting(String.fetchAll(
            self, sql: "SELECT remoteKey FROM opds_libraries WHERE sourceID = ?", arguments: [sourceID]
        ))
    }

    func deleteAllOPDSLibraryDirections(
        sourceID: String,
        protectedTargets: Set<DirectionTarget> = []
    ) throws {
        let scopeKey = try DirectionStore.encodeScopeKey(.local(sourceID: sourceID))
        let targetKeys = try String.fetchAll(
            self,
            sql: "SELECT targetKey FROM direction_clean_choices WHERE scopeKey = ?",
            arguments: [scopeKey]
        )
        for targetKey in targetKeys {
            guard let target = try? DirectionStore.decodeTargetKey(targetKey),
                  case .localLibrary = target,
                  !protectedTargets.contains(target)
            else {
                continue
            }
            try cachedStatement(sql: "DELETE FROM direction_clean_choices WHERE scopeKey = ? AND targetKey = ?").execute(
                arguments: [scopeKey, targetKey]
            )
        }
    }

    /// The direction targets of downloads whose volume is not in the library, as a version of the app leaves them
    /// that removes volumes at once. Such a download opens in the direction of the series and libraries it notes itself.
    func directionTargetsOfDownloadsWithoutVolume(sourceID: String) throws -> Set<DirectionTarget> {
        let decoder = JSONDecoder()
        let payloads = try Data.fetchAll(
            self,
            sql: """
            SELECT directionContext FROM downloads
            WHERE sourceID = ? AND stateKind != 'remote' AND directionContext IS NOT NULL
                AND NOT EXISTS (SELECT 1 FROM volumes WHERE volumes.id = downloads.volumeID)
            """,
            arguments: [sourceID]
        )
        var targets: Set<DirectionTarget> = []
        for payload in payloads {
            guard let context = try? decoder.decode(DirectionContext.self, from: payload) else {
                continue
            }
            if let target = context.target {
                targets.insert(target)
            }
            targets.formUnion(context.libraries)
        }
        return targets
    }
}
