# Checked position saves, iOS PR (O916): Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Teach the iOS client (`TaiyakuKit`) to send every progress save with a random `save` id, its turn's `knew` map, and captured `#473` member-page anchors (including for downloaded comics opened offline), handle `409` refusals via `ReaderPositionGate` and persisted relaunch offers, accept cross-edition and cross-media-kind finishes in both comic and book readers, and stop retrying permanently `404`/emptied works.

**Architecture:** One pure module in `CoreModels` (`PositionSaves.swift`) holds the random save-id generator, 64-id `knew` builder/eviction, refusal classifier matching `docs/contracts/position-saves.json`, and Codable persistence models (`MemberPageAnchor`, `PersistedEditionLayout`, `PendingProgressSaveMetadata`, `PendingPositionOffer`) so `Storage`, `TaiyakuAPI`, and `AppUI` share them without circular dependencies. `TaiyakuClient.putProgress` decodes `save` on positions, encodes `save`/`knew` on `PUT`, and returns `.saved` (204) or `.conflict([TaiyakuPositionDTO])` (409). SQLite migration `v10_checked_position_saves` stores per-row turn metadata (`saveID`, `knewJSON`, `mayHaveArrived`, `atJSON`, `saveSeq`), per-volume known saves (`position_known_saves`), waiting background conflict offers (`pending_position_offers`), and offline edition layouts (`taiyaku_edition_layouts`), all cleaned up on `deleteSource` and source URL/credential change. `AppEnvironment` and `ReaderProgressSession` replace PR 1's timestamp/`SentPositions` heuristics whenever the server sends `save` ids, keeping both for old servers (`save == nil`) and pre-upgrade rows (`saveID == nil && knewJSON == nil`), while `BookReaderView` + `ReaderContainerView` wire cross-edition and cross-media-kind finish acceptance with zero `PUT`s sent back.

**Tech Stack:** Swift 6 / SwiftPM (`TaiyakuKit`), GRDB 7 (SQLite), Swift Testing (`Testing`), SwiftUI/UIKit (`BookReaderView`, `MangaReaderView`, `ServerPositionOffer`), XcodeGen/Simulator for iOS build checks. No new dependency.

**Spec:** [Checked position saves](file:///Users/davey/projects/taiyaku/docs/superpowers/specs/2026-12-16-checked-position-saves-design.md) ("The protocol", "Clients", "iOS", "Known gaps", and iOS lines of "Verification"). Server PR merged as `#478`; web PR built against `docs/contracts/position-saves.json`; PR 1 of the iOS sweep (`#479`) is already on `main`.

## Global Constraints

- `save`: 1 to 64 ASCII characters of `A-Z a-z 0-9 _ -` (16 random bytes as 22-char unpadded base64url). Retry of an uncertain network send reuses the same `save`; a new turn or a 409 `.resend` mints a new `save`.
- `knew`: `[String: [String]]`, at most 64 ids total; oldest unconfirmed own ids drop first when over 64. `{}` encoded as JSON means "nothing known"; `nil` (key omitted on wire) means unchecked (first finish/mark send or old server).
- Old-server detection: any position with `save == nil` in a `GET` or `409` marks that source/volume as old-server; omit `knew` on `PUT` and keep PR 1 (`#479`) timestamp + `SentPositions` fallback. A `204` empty `GET` does not prove an old server — still send `save` and `knew: {}` (old servers ignore both and return `204`).
- Pre-upgrade rows (`saveID == nil && knewJSON == nil` in `reading_progress`): PR 1's comparison decides once, preserving exact `bookLocator` on same-place match, and the compared server position becomes known.
- Known-id rules (strict):
  - Opening: the position the reader opens at plus all older positions in the same `GET` answer; opening elsewhere (`landAtEnd`, `explicitPage`, `explicitBookLocator`, or a waiting turn holding the screen) knows only positions actually on screen.
  - Offer: the offered position and older positions in the `409` answer become known **only once the offer is drawn** (`ServerPositionOffer.onDrawn` -> `ReaderProgressSession.markOfferDrawn()`), never on arrival while unseen.
  - Own saves: added to `unconfirmed_own` when sent (not while merely queued offline). A `204` replaces confirmed id for that edition and drops unconfirmed own ids with `seq <= saveSeq`. A `409` or definite non-`mayHaveArrived` failure removes that `saveID` from `unconfirmed_own`.
  - Background reads make nothing known.
  - Known saves, pending offers, and edition layouts are scoped to `sourceID` and cleared on `deleteSource` or source URL/kind/credential change (preserving pending rows on URL-only move with `knew` reset to `{}`).
- Finishes and marks (`isCompleted == true` via last page, `completeVolumeForHandoff`, or `markVolume`): omit `knew` on first send while keeping `turnKnew` stored on the row; once a send `mayHaveArrived` (timeout, `networkConnectionLost`, HTTP 502/504, task cancellation, or `409`), flip `mayHaveArrived = true` on disk so every retry carries `turnKnew`.
- Offline `#473` anchors: capture `MemberPageAnchor` (`atJSON`) when a turn is recorded from `workDetailCache` or persisted `taiyaku_edition_layouts`, and send that stored `at` (and comic `end.at`) on sync instead of recomputing from a renumbered server sidecar.
- Permanent `404` (on `GET /api/works/{slug}`, `GET /api/works/{slug}/progress`, `PUT /api/works/{slug}/progress`), missing edition after fresh `fetchWorkDetail`, `totalPages == 0`, or `unmappedPosition`: clear `needsSync` (only when `!hasMoved(source)`) while preserving local `reading_progress`. Never clear `needsSync` on `503`/5xx/transport errors.
- Comments say why, never history (`scripts/check-comments.mjs`). Say "directory", never "folder".
- Follow TDD + hand-mutation (`docs/ci.md`, "Hand-mutation, and the two ways it lies"): watch each new test fail before writing code, then apply the defect it guards against by hand, confirm it fails, and restore.

## Review Focus

1. **Offer knowledge timing (`onDrawn`) and unseen closes:** A `409` offer delivered to an open reader must NOT record the offered `save` id into `position_known_saves` until `ServerPositionOffer` is drawn (`markOfferDrawn()`), so closing or crashing before the offer renders leaves the server position unknown and re-offered on next open. (Task 3)
2. **Offline relaunch with persisted `409` offer and `#473` layout:** A background `409` with no reader open persists `PendingPositionOffer` and keeps the waiting turn on disk; after a cold relaunch with the server offline, opening that volume still shows the offer (and downloaded comics opened cold offline still resolve `atJSON` from `taiyaku_edition_layouts`). (Tasks 2 and 3)
3. **Live `409` arriving while `ReaderPositionGate.phase == .settled`:** PR 1's `ReaderPositionGate.answered` returns `.none` when `.settled`. A live turn sent while `.settled` that gets `409` must cancel pending debounced syncs and transition `.settled` -> `.offering(offered)` (or silently record `.acceptOnScreen` without disturbing exact `bookLocator`). (Task 3)
4. **Cross-edition and cross-media-kind finish acceptance sends 0 `PUT`s:** Accepting `"Finished on another device. Go to the last page"` in `BookReaderView` for a different EPUB edition switches archive directly to `bookProgress: 1.0` with `suppressProgressOnReady: true` in one `updateUIViewController` pass; accepting a cross-media-kind finish switches reader mode cleanly (or falls back to current edition's last page if unavailable) with 0 `PUT`s emitted. (Task 4)
5. **Source edit vs delete vs permanent `404` boundaries:** Moving a source URL clears old-server known ids and resets pending rows' `knew` to `{}` without breaking `testMoveKeepsPositionsWaiting`; changing credentials wipes old-account known ids; `deleteSource` wipes by `sourceID` even if `volumes` rows are already gone; permanent `404` clears `needsSync` only when `!hasMoved(source)` and leaves local progress intact. (Tasks 2 and 3)

---

### Task 1: Checked-save state machine (`CoreModels`), wire protocol (`TaiyakuAPI`), and contract tests

**Files:**
- Create: `clients/ios/Packages/TaiyakuKit/Sources/CoreModels/PositionSaves.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuDTOs.swift`, `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuClient.swift`, `docs/contracts/README.md`
- Create: `clients/ios/Packages/TaiyakuKit/Tests/CoreModelsTests/PositionSavesTests.swift`, `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/PositionSaveContractTests.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift`

**Interfaces:**
- Produces, in `Sources/CoreModels/PositionSaves.swift`:

```swift
public typealias PositionSaveKnewMap = [String: [String]]

public enum PositionSaveID {
    public static func generate() -> String
    public static func isValid(_ id: String) -> Bool
}

public struct PositionSaveRefusalPosition: Codable, Sendable, Equatable {
    public let edition: String
    public let save: String
    public let finished: Bool
    public let onScreen: Bool
}

public struct PositionSaveRefusalSave: Codable, Sendable, Equatable {
    public let edition: String
    public let id: String
    public let knew: PositionSaveKnewMap
}

public struct PositionSaveRefusalCase: Codable, Sendable, Equatable {
    public let answer: [PositionSaveRefusalPosition]
    public let save: PositionSaveRefusalSave
    public let laterOwn: [String]
    public let unconfirmedOwn: PositionSaveKnewMap
    public let openReader: Bool
    public let isNewest: Bool
}

public enum PositionSaveRefusalAction: Codable, Sendable, Equatable {
    case ignore
    case acceptOnScreen(edition: String, save: String)
    case offer(edition: String, save: String)
    case resend(dropEditions: [String])
    case drop
}

public struct UnconfirmedOwnSave: Sendable, Equatable {
    public let edition: String
    public let saveID: String
    public let seq: Int64
}

public enum PositionSaveCheck {
    public static let maxKnewIDs = 64
    public static func classifyRefusal(_ input: PositionSaveRefusalCase) -> PositionSaveRefusalAction
    public static func buildKnew(
        confirmed: [String: String],
        unconfirmed: [UnconfirmedOwnSave],
        excluding saveID: String? = nil,
        limit: Int = maxKnewIDs
    ) -> PositionSaveKnewMap
}

public struct MemberPageAnchor: Codable, Sendable, Equatable, Hashable {
    public let sha256: String
    public let nth: Int
    public let page: Int
    public let half: String?
}

public struct PersistedEditionMember: Codable, Sendable, Equatable, Hashable {
    public let sha256: String
    public let pages: Int
}

public struct PersistedEditionLayout: Codable, Sendable, Equatable, Hashable {
    public let isRTL: Bool
    public let members: [PersistedEditionMember]
    public let spreads: [Int]
    public let isBook: Bool
    public var totalPages: Int { get }
    public var epubRevision: String? { get }
    public func slotIndex(forPage pageIndex: Int, isCompleted: Bool) -> Int?
    public func memberPage(forSlot slot: Int) -> MemberPageAnchor?
    public func slotIndex(forAnchor anchor: MemberPageAnchor) -> Int?
}

public struct PendingProgressSaveMetadata: Sendable, Equatable {
    public let saveID: String?
    public let turnKnew: PositionSaveKnewMap?
    public let mayHaveArrived: Bool
    public let anchor: MemberPageAnchor?
    public let saveSeq: Int64
    public var isPreUpgrade: Bool { get }
}

public struct PositionSaveAnswerEntry: Codable, Sendable, Equatable {
    public let edition: String
    public let saveID: String
}

public struct PendingPositionOffer: Codable, Sendable, Equatable {
    public let volumeID: String
    public let sourceID: String
    public let refusedEditionKey: String
    public let offeredPosition: ReadingProgress
    public let offeredSaveID: String
    public let answerPositions: [PositionSaveAnswerEntry]
}
```

- Produces, in `Sources/TaiyakuAPI/TaiyakuDTOs.swift` and `TaiyakuClient.swift`:

```swift
public enum TaiyakuPutProgressResult: Sendable, Equatable {
    case saved
    case conflict([TaiyakuPositionDTO])
}

// TaiyakuPositionDTO gains `public let save: String?` (default nil).
// TaiyakuPutProgressRequestDTO gains `public let save: String?` and `public let knew: PositionSaveKnewMap?` (default nil).
// TaiyakuSidecarEdition gains `public func persistedLayout(reading: TaiyakuReadingDirection) -> PersistedEditionLayout`
//   and `public func slotIndex(forAnchor: TaiyakuMemberPageDTO, reading: TaiyakuReadingDirection) -> Int?`.
// TaiyakuWorkDetail.progressPayload gains optional `anchorOverride: TaiyakuMemberPageDTO? = nil`, `save: String? = nil`, `knew: PositionSaveKnewMap? = nil`.
// All TaiyakuClient.putProgress overloads become `@discardableResult public func putProgress(...) async throws -> TaiyakuPutProgressResult`.
```

- [ ] **Step 1: Write failing tests**
  - `Tests/CoreModelsTests/PositionSavesTests.swift`:
    - `testRandomSaveIDFormatAndUniqueness`: 100 generated ids all satisfy `PositionSaveID.isValid` (1..64 chars `[A-Za-z0-9_-]`) and are distinct; rejects empty, 65-char, and non-base64url strings (`+`, `/`, `=`, space).
    - `testBuildKnewEvictsOldestUnconfirmedOwnFirst`: 60 confirmed + 10 unconfirmed keeps all 60 confirmed and the 4 newest unconfirmed (total 64); excludes `excluding` saveID and deduplicates against `confirmed`.
    - `testPersistedEditionLayoutAnchorRoundTrip`: multi-member comic with duplicate `sha256` (`nth = 1`) and RTL/LTR joined spreads round-trips `slotIndex(forPage:)` -> `memberPage(forSlot:)` -> `slotIndex(forAnchor:)` identically before and after inserting an extra chapter member ahead of the anchored chapter (`#473`).
  - `Tests/TaiyakuAPITests/PositionSaveContractTests.swift`:
    - Locate `docs/contracts/position-saves.json` via `#filePath` walking 7 parent directories up (matching `DirectionAPITests.swift:81-90`).
    - `testWireContractBodies`: decode `wire.get` into `TaiyakuProgressResponseDTO` (asserting `save == "w1"` and `"r1"`), decode & re-encode `wire.put` into `TaiyakuPutProgressRequestDTO` (asserting `save == "p1"` and `knew == ["en": ["w1"], "raw": ["r1"]]`), decode `wire.refusedEmpty` into empty `positions`.
    - `testClientRefusalContract`: iterate all 18 cases in `client`, call `PositionSaveCheck.classifyRefusal`, assert exact match against `case.action`, printing `case.name` on failure.
  - `Tests/TaiyakuAPITests/TaiyakuAPITests.swift`:
    - `testPutProgressReturnsSavedOn204AndConflictPositionsOn409`: `204` -> `.saved`; `409` with populated `positions` (including `save`) -> `.conflict(positions)`; `409` with `{"positions":[]}` -> `.conflict([])`; `409` with malformed JSON or unparseable `updated` -> throws `TaiyakuAPIError.invalidResponse`; `200` proxy redirect -> throws `TaiyakuAPIError.invalidResponse`; `404`/`422`/`500` -> throws `TaiyakuAPIError.httpStatus`; `401` -> throws `.unauthorized`.
    - `testPutProgressEncodesEmptyKnewVsOmittedKnew`: `knew: [:]` serializes `"knew":{}` in JSON body; `knew: nil` omits `"knew"` key completely.
    - `testProgressPayloadWithAnchorOverrideResolvesRenumberedSlot`: when a chapter is inserted before the anchored member in `TaiyakuWorkDetail`, `progressPayload(..., anchorOverride: captured)` preserves `at == captured`, attaches `end.at == captured` on comic completion, and updates `slot` to the anchored member's new slot.

- [ ] **Step 2: Run tests to verify failure**
  Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "PositionSavesTests|PositionSaveContractTests|testPutProgressReturnsSavedOn204|testPutProgressEncodesEmptyKnew|testProgressPayloadWithAnchorOverride"`
  Expected: FAIL (missing types and APIs).

- [ ] **Step 3: Implement `PositionSaves.swift`, `TaiyakuDTOs.swift`, `TaiyakuClient.swift`, and update `docs/contracts/README.md`**
  - Implement `classifyRefusal` in `PositionSaves.swift` following the exact 5-row priority order and unconfirmed-own rule from `web/src/positionSaves.ts:93-155` and `docs/contracts/position-saves.json`.
  - Implement `PersistedEditionLayout` matching `TaiyakuSidecarEdition.expandedSlots`, `slotIndex(forPage:isCompleted:reading:)`, `memberPage(forSlot:reading:)`, and `slot_of` anchor lookup (`TaiyakuSidecarEdition` delegates or converts via `MemberPageAnchor` <-> `TaiyakuMemberPageDTO`).
  - Update `TaiyakuClient.putProgress` to use `performRawRequest`: handle `204` -> `.saved`, `409` -> decode + validate dates -> `.conflict(positions)`, else `validateSuccess` + reject non-204 2xx.
  - Update the `position-saves.json` row in `docs/contracts/README.md` to reference `PositionSaveContractTests.swift`.

- [ ] **Step 4: Run tests and hand-mutate**
  Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "PositionSavesTests|PositionSaveContractTests|TaiyakuAPITests"`
  Expected: PASS.
  Hand-mutate: (1) swap Row 1 and Row 3 in `classifyRefusal`, (2) drop the unconfirmed-own check in Row 4, (3) drop the 64-id cap in `buildKnew`, (4) throw on 409 in `putProgress` — confirm each mutation breaks its test, then restore.

- [ ] **Step 5: Commit** `Add checked position save state machine and wire protocol to TaiyakuKit`

---

### Task 2: SQLite `v10_checked_position_saves` migration, `ProgressStore` persistence, offline `#473` layouts, and source cleanup

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/DatabaseManager.swift`, `clients/ios/Packages/TaiyakuKit/Sources/Storage/ProgressStore.swift`, `clients/ios/Packages/TaiyakuKit/Sources/Storage/CatalogStore.swift`
- Create: `clients/ios/Packages/TaiyakuKit/Tests/StorageTests/PositionSaveStorageTests.swift`

**Interfaces:**
- Consumes: `PositionSaveKnewMap`, `UnconfirmedOwnSave`, `MemberPageAnchor`, `PersistedEditionLayout`, `PendingProgressSaveMetadata`, `PendingPositionOffer` (Task 1, `CoreModels`).
- Produces, in `Sources/Storage/DatabaseManager.swift`:
  - Migration `"v10_checked_position_saves"` (after `"v9_reading_direction_store"`):
    - Idempotently alters `reading_progress` adding `saveID TEXT`, `knewJSON BLOB`, `mayHaveArrived BOOLEAN NOT NULL DEFAULT 0`, `atJSON BLOB`, `saveSeq INTEGER NOT NULL DEFAULT 0`.
    - Creates `position_known_saves(volumeID, sourceID, editionKey, saveID, isConfirmed, isOwn, seq, PRIMARY KEY(volumeID, editionKey, saveID))` + indexes on `(sourceID)` and `(volumeID, seq)`.
    - Creates `pending_position_offers(volumeID, sourceID, refusedEditionKey, offeredEditionKey, offeredSaveID, offeredPositionJSON, answerJSON, PRIMARY KEY(volumeID, refusedEditionKey))` + index on `(sourceID)`.
    - Creates `taiyaku_edition_layouts(volumeID, sourceID, editionKey, layoutJSON, PRIMARY KEY(volumeID, editionKey))` + index on `(sourceID)`.
- Produces, in `Sources/Storage/ProgressStore.swift`:

```swift
public struct StoredReadingProgress: Sendable, Equatable {
    public let progress: ReadingProgress
    public let needsSync: Bool
    public let metadata: PendingProgressSaveMetadata
}

// ProgressStore additions (existing saveProgress/fetchProgress/markSynced signatures stay source-compatible):
public func saveProgress(
    _ progress: ReadingProgress,
    needsSync: Bool = false,
    metadata: PendingProgressSaveMetadata? = nil
) throws
public func fetchStoredProgress(volumeID: String, editionKey: String) throws -> StoredReadingProgress?
public func fetchUnsyncedStoredProgress() throws -> [StoredReadingProgress]
public func fetchUnsyncedStoredProgress(volumeID: String, editionKey: String) throws -> StoredReadingProgress?
public func markMayHaveArrived(volumeID: String, editionKey: String, saveID: String) throws
public func updatePendingTurnMetadata(
    volumeID: String,
    editionKey: String,
    expectedSaveID: String,
    newSaveID: String,
    newKnew: PositionSaveKnewMap,
    newSeq: Int64,
    mayHaveArrived: Bool
) throws -> Bool
public func deleteProgress(volumeID: String, editionKey: String) throws

// Per-volume known saves & sequence ledger:
public func nextSaveSequence(volumeID: String) throws -> Int64
public func buildTurnKnew(volumeID: String, excluding saveID: String? = nil) throws -> PositionSaveKnewMap
public func recordOwnSaveSent(volumeID: String, sourceID: String, editionKey: String, saveID: String, seq: Int64) throws
public func recordOwnSaveConfirmed(volumeID: String, sourceID: String, editionKey: String, saveID: String, seq: Int64) throws
public func withdrawUnconfirmedOwnSave(volumeID: String, editionKey: String, saveID: String) throws
public func recordServerPositionKnown(volumeID: String, sourceID: String, editionKey: String, saveID: String, seqFloor: Int64) throws
public func dropKnownEditions(volumeID: String, editions: [String], seqFloor: Int64? = nil) throws
public func fetchRefusalContext(volumeID: String, saveSeq: Int64, excludingSaveID: String) throws -> (laterOwn: [String], unconfirmedOwn: PositionSaveKnewMap, isNewest: Bool)

// Persisted waiting offers (relaunch survival):
public func savePendingOffer(_ offer: PendingPositionOffer) throws
public func fetchPendingOffers(volumeID: String) throws -> [PendingPositionOffer]
public func clearPendingOffer(volumeID: String, refusedEditionKey: String? = nil) throws

// Offline #473 edition layouts:
public func saveEditionLayouts(_ layouts: [String: PersistedEditionLayout], volumeID: String, sourceID: String) throws
public func fetchEditionLayout(volumeID: String, editionKey: String) throws -> PersistedEditionLayout?

// Source lifecycle cleanup:
public func clearCheckedSaveState(forSourceID sourceID: String, resetPendingKnewToEmpty: Bool) throws
```

- [ ] **Step 1: Write failing tests in `Tests/StorageTests/PositionSaveStorageTests.swift`**
  - `testV10MigrationPreservesPreUpgradeProgressRows`: create a database migrated only through `v9_reading_direction_store` (or seed a `reading_progress` row with `NULL` `saveID`/`knewJSON`), migrate to `v10_checked_position_saves`, verify existing row decodes with `metadata.isPreUpgrade == true` (`saveID == nil && turnKnew == nil && mayHaveArrived == false && anchor == nil`).
  - `testSaveAndFetchCheckedTurnMetadataAndAnchor`: save with `saveID`, `turnKnew: [:]`, `mayHaveArrived: false`, `anchor`, `saveSeq`; verify `turnKnew == [:]` (distinct from pre-upgrade `nil`); flip `markMayHaveArrived`; verify `updatePendingTurnMetadata` updates only when `expectedSaveID` matches.
  - `testKnownSavesLifecycleAnd64Cap`:
    - `recordServerPositionKnown` seeds confirmed id; `recordOwnSaveSent` adds unconfirmed own id; `buildTurnKnew` includes both and evicts oldest unconfirmed own past 64.
    - `recordOwnSaveConfirmed` replaces that edition's confirmed id and drops unconfirmed own ids with `seq <= saveSeq`, while keeping any later in-flight unconfirmed own id with `seq > saveSeq`.
    - `fetchRefusalContext` reports `laterOwn` (any `isOwn == 1` with `seq > saveSeq`, across editions), `unconfirmedOwn` (excluding current `saveID`), and `isNewest` (`saveSeq` >= max `seq` in volume).
    - `dropKnownEditions` removes confirmed & unconfirmed ids for dropped editions without touching other editions.
  - `testPendingOffersPersistAcrossReopen`: on-disk SQLite queue saves a `PendingPositionOffer`, closes, reopens, fetches exact `offeredPosition` (including `bookLocator` and `isCompleted`), `offeredSaveID`, and `answerPositions`; `clearPendingOffer` removes it.
  - `testEditionLayoutsPersistAndCleanUpWithSource`: save multi-member layout, reopen DB, fetch layout; call `CatalogStore.deleteSource(id:)` even after `DELETE FROM volumes` -> verify `position_known_saves`, `pending_position_offers`, and `taiyaku_edition_layouts` for that `sourceID` are all empty while another source's rows remain untouched.
  - `testClearCheckedSaveStateResetsPendingKnewWithoutDroppingPendingRow`: `clearCheckedSaveState(forSourceID:, resetPendingKnewToEmpty: true)` wipes `position_known_saves`, `pending_position_offers`, and `taiyaku_edition_layouts`, resets `needsSync = 1` rows' `knewJSON` to `{}` with fresh `saveID` and `mayHaveArrived = 0`, and preserves `pageIndex`/`isCompleted`.

- [ ] **Step 2: Run tests to verify failure**
  Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter PositionSaveStorageTests`
  Expected: FAIL.

- [ ] **Step 3: Implement `v10_checked_position_saves`, `ProgressStore`, and `CatalogStore.deleteSource` cleanup**
  - Add `"v10_checked_position_saves"` in `DatabaseManager.swift` right after `"v9_reading_direction_store"`.
  - In `ProgressStore.swift`:
    - When `saveProgress(_:needsSync:)` is called without `metadata` (existing callers / local / OPDS / PR 1 paths), keep existing `saveID`/`knewJSON`/`atJSON` cleared to `NULL` (or preserve when repairing `totalPages` via explicit metadata) — note that `AppEnvironment.saveProgress` will pass explicit `metadata` for Taiyaku turns in Task 3.
    - Keep `position_known_saves` bounded: whenever `recordOwnSaveSent` inserts a row, prune unconfirmed own rows beyond the 64 newest for that volume (matching `PositionSaveCheck.maxKnewIDs`), while retaining `confirmed` rows.
    - In `CatalogStore.deleteSource(id:)`, also delete from `position_known_saves`, `pending_position_offers`, and `taiyaku_edition_layouts` `WHERE sourceID = ?` (so orphans are cleared even if `volumes` were pruned first).

- [ ] **Step 4: Run tests and hand-mutate**
  Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "PositionSaveStorageTests|StorageTests"`
  Expected: PASS.
  Hand-mutate: (1) encode `nil` `turnKnew` as `{}` (breaking pre-upgrade detection), (2) omit `seq <= saveSeq` filter in `recordOwnSaveConfirmed` (wiping a later in-flight own save), (3) remove `DELETE FROM position_known_saves` from `CatalogStore.deleteSource` — confirm each fails its test, then restore.

- [ ] **Step 5: Commit** `Persist checked position save state, pending offers, and offline edition layouts (v10)`

---

### Task 3: Checked saves in `AppEnvironment`, `ReaderProgressSession`, and `ReaderPositionGate`

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/ServerPositionOffer.swift`, `clients/ios/Packages/TaiyakuKit/Sources/AppUI/ReaderProgressSession.swift`, `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift`, `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/ProgressSyncTests.swift`

**Interfaces:**
- Consumes: `PositionSaveCheck`, `PositionSaveID`, `PendingProgressSaveMetadata`, `PendingPositionOffer`, `PersistedEditionLayout` (Task 1); `ProgressStore` v10 methods (Task 2); `TaiyakuClient.putProgress` returning `TaiyakuPutProgressResult` (Task 1).
- Produces:
  - In `ServerPositionOffer.swift`:
    - Add `let onDrawn: (@MainActor () -> Void)?` (default `nil`) to `ServerPositionOffer.init(...)`.
    - Trigger `offer.onDrawn?()` from `ServerPositionOfferPill` via `.task(id: offer.title)` / `.onAppear` (once the pill is mounted in either the overlay or the top bar).
  - In `ReaderProgressSession.swift`:
    - Extend `ReaderPositionGate` with `mutating func refused(_ answer: ServerAnswer, isOnScreen: Bool, uptime: TimeInterval) -> Action`: handles a live `409` refusal arriving even when `phase == .settled` (transitioning `.settled` -> `.offering(server)` unless `isOnScreen`, in which case `.settled` stays and `.keepServer(server)` preserves exact `bookLocator`).
    - Register/unregister `ReaderProgressSession` as the active open reader on `AppEnvironment` (weak reference keyed by `volume.id` + `holdOwner`) so live `409` answers route to the open reader (`openReader = true`) and closed/disposed readers drop cleanly (`openReader = false`).
    - Add `func markOfferDrawn()` on `ReaderProgressSession`, wired to `ServerPositionOffer.onDrawn` in `AppRouter.swift` (and invoked automatically on `acceptOffer()` / `dismissOffer()` if drawn wasn't fired in headless tests, while NOT called on `close()` without answering).
    - Carry `remotePositions: [TaiyakuPositionDTO]` and `usesCheckedSaves: Bool` (plus `persistedOffer: PendingPositionOffer?`) on `TaiyakuReaderPreparation`.
  - In `AppRouter.swift` (`AppEnvironment`):
    - Track `@ObservationIgnored private var oldServerSources: Set<String> = []` (cleared on `deleteSource` / `storeSource` URL or credential change).
    - Persist `taiyaku_edition_layouts` whenever `TaiyakuWorkDetail` is fetched (`fetchWorkDetailCached`, `fetchTaiyakuWorkDetailThrowing`, `prepareTaiyakuReader`), and fire a best-effort background `fetchTaiyakuWorkDetail` when `enqueueDownload` enqueues a Taiyaku edition whose layout is not yet stored.
    - Route `saveProgress` for `.taiyaku` sources to capture `saveID` (`PositionSaveID.generate()`), `saveSeq` (`nextSaveSequence`), `turnKnew` (`buildTurnKnew`), and `anchor` (from `workDetailCache` or `progressStore.fetchEditionLayout`) atomically when recording the turn.
    - Clean up checked-save state in `deleteSource` and `storeSource` (`urlOrKindChanged || (replaceCredentials && previousAuthHeader != authHeader(for: source))`): call `progressStore.clearCheckedSaveState(forSourceID: source.id, resetPendingKnewToEmpty: !isDelete)`, clear `oldServerSources`, `workDetailCache`, `sentPositions`.

- [ ] **Step 1: Extend `ProgressServerStub` and write failing tests in `Tests/AppUITests/ProgressSyncTests.swift`**
  - Add `checkedSaves: Bool = false` mode to `ProgressServerStub` implementing the exact `#478` server check table (with `save` ids returned on `GET` and `409`, `overtaken` arrival sequence tracking, `clear(slug:edition:)` / `clearAll(slug:)` for mark-unread, and `setStatus(_ status: Int, for routes: Set<String>)` for `404` testing). Keep `checkedSaves: false` default so all existing PR 1 tests stay green and continue verifying old-server fallback!
  - Add failing tests:
    1. `testCheckedSaveSendsSaveIDAndKnewAndUpdatesOn204`: opening seeds `positions[0]` and older; first turn sends `save` + `knew`; `204` replaces confirmed id; second turn lists first turn's `save` id.
    2. `testLive409WhileSettledOffersOtherDevicePosition`: reader opens and settles; another device saves `w2`; phone turns page -> `PUT` gets `409` -> `reader.offer?.pageIndex == 150` while server keeps `w2`; before `markOfferDrawn()`, `w2` is NOT in `progressStore.buildTurnKnew`; after `markOfferDrawn()`, dismissing sends `PUT` with `w2` in `knew` -> `204`.
    3. `testLive409AcceptOnScreenMarksKnownSilentlyPreservingBookLocator`: book reader gets `409` with `w2` already on screen -> `reader.offer == nil`, exact `bookLocator` preserved, `w2` recorded as known so next turn succeeds with `204`.
    4. `testEqualClockAndDisagreeingClockConflict`: with server clock equal to and 60s behind local clock, checked saves still refuse unknown `w2` with `409` and never overwrite it.
    5. `testConcurrentSameKnewRace`: two saves with identical `knew` (or in-flight earlier own save `p1` unanswered then `p2` sent) — server writes one and refuses the other; `laterOwn` returns `.ignore`, while `unconfirmedOwn` gone on `409 []` returns `.resend`.
    6. `testBackground409PersistsOfferAcrossOfflineRelaunch`: offline turn -> reader closed -> `syncPendingProgress()` hits `409` with `w2` -> server keeps `w2`, turn waits, `PendingPositionOffer` persisted -> cold relaunch with server offline -> opening volume surfaces `reader.offer?.pageIndex == 150`.
    7. `testClearedOnWebDropsWaitingTurnButResendsInOpenReader`:
       - Waiting turn (reader closed) with confirmed `w1` in `knew` hits `409 []` -> `.drop` clears `needsSync` and drops local waiting turn (0 further `PUT`s).
       - Open reader with confirmed `w1` in `knew` hits `409 []` -> `.resend(dropEditions: ["raw"])` sends new save with `knew: {}` -> `204`.
       - Waiting turn whose gone ids were ALL `unconfirmedOwn` hits `409 []` -> `.resend(dropEditions: ["raw"])` -> `204`.
    8. `testFinishOmitsKnewOnFirstSendThenCarriesTurnKnewOnRetryAfterMayHaveArrived`:
       - Offline finish replaces newer unknown place on server (`PUT` has `save`, no `knew` -> `204`, decision 4).
       - Finish that fails with `.networkConnectionLost` (`mayHaveArrived`) persists `mayHaveArrived = true`; after relaunch, retry `PUT` carries `turnKnew`, so if another device read on since, server returns `409` and phone offers the other device's place instead of overwriting it.
       - Finish that fails with `.notConnectedToInternet` (`!mayHaveArrived`) keeps `mayHaveArrived = false` so first real send still omits `knew`.
    9. `testPreUpgradeRowUsesPR1ComparisonOnceThenBecomesKnown`: seed a pre-upgrade `reading_progress` row (`saveID == nil, knewJSON == nil`) on a checked-save server; verify PR 1 comparison runs once, preserves exact `bookLocator` when matching server's rounded slot, and records server's `save` id as known for subsequent turns.
    10. `testOldServerFallsBackToPR1AndOmitsKnew`: server returning positions with `save == nil` causes `PUT` to omit `knew` and keeps PR 1 timestamp/`SentPositions` behavior.
    11. `testOfflineDownloadedComicCapturesAnchorAndSurvivesRenumberedChapters`: persist layout during initial detail fetch -> cold relaunch (empty `workDetailCache`) -> open downloaded comic offline, turn to page 5 of chapter 2 (`sha256: "ch2", page: 5`) -> server inserts a 10-page chapter 1 before chapter 2 -> reconnect and `syncPendingProgress()` -> `PUT` carries `at == (sha256: "ch2", nth: 0, page: 5)` and re-resolved `slot == 15` (NOT page 5 of the new chapter 1!).
    12. `testPermanent404AndEmptiedEditionClearNeedsSyncPreservingLocalProgress`:
        - `404` on `GET /api/works/vol-1`, `404` on `GET /api/works/vol-1/progress`, `404` on `PUT /api/works/vol-1/progress`, missing edition after fresh `fetchWorkDetail`, and `totalPages == 0` edition each clear `needsSync` (subsequent `syncPendingProgress()` makes 0 requests) while keeping local `reading_progress` intact.
        - `503` on the same routes keeps `needsSync = 1`.
        - Changing source URL/credentials wipes persisted known saves & pending offers (while `testMoveKeepsPositionsWaiting` still passes).

- [ ] **Step 2: Run new tests to verify failure**
  Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "testCheckedSaveSendsSaveID|testLive409|testEqualClock|testConcurrentSameKnew|testBackground409Persists|testClearedOnWeb|testFinishOmitsKnew|testPreUpgradeRow|testOldServerFallsBack|testOfflineDownloadedComic|testPermanent404"`
  Expected: FAIL.

- [ ] **Step 3: Implement checked-save sync in `ServerPositionOffer.swift`, `ReaderProgressSession.swift`, and `AppRouter.swift`**
  - **Recording turns (`AppEnvironment.saveProgress`):**
    - For `.taiyaku` sources, generate `saveID = PositionSaveID.generate()`, `seq = nextSaveSequence(volumeID:)`, `turnKnew = buildTurnKnew(volumeID:)`, and `anchor` from `workDetailCache[volumeID]` or `progressStore.fetchEditionLayout(volumeID:editionKey:)`. Persist with `progressStore.saveProgress(progress, needsSync: true, metadata: ...)`.
    - When `isCompleted` is true (via `saveProgress`, `completeVolumeForHandoff`, or `markVolume`), `mayHaveArrived` starts `false` while `turnKnew` is still captured and stored on the row.
  - **Opening (`prepareTaiyakuReader` + `ReaderProgressSession.opened`):**
    - Detect `usesCheckedSaves`: `remotePositions.isEmpty ? !oldServerSources.contains(source.id) : remotePositions.allSatisfy { $0.save != nil }`. If any position has `save == nil`, insert `source.id` into `oldServerSources`.
    - For checked-save servers:
      - Inspect ALL `remotePositions` (including finishes in other editions — do not filter out cross-edition finishes before checking!).
      - If a waiting turn exists with `metadata.isPreUpgrade`: run PR 1's `reconcileServerPosition` once, then record the compared server position's `save` id as known and upgrade the row's `saveID`/`turnKnew`.
      - If a waiting turn exists with `saveID`/`turnKnew`: classify against `remotePositions` with `openReader: false` to detect conflicts (unknown position in turn's edition OR newest unknown finish in another edition -> surface in `conflictingProgress` + clear stale `pendingOffer` if superseded), clears (`.drop` -> remove waiting turn + clear `pendingOffer`), or clean pass-through.
      - If no waiting turn exists in an edition and `remotePositions` has an unknown position: adopt into `adoptedProgress` (without marking known until shown!).
      - Record known ids on open ONLY once shown (`ReaderProgressSession.opened` / `show`): if opening at `remotePositions[index]`, record `remotePositions[index...]` as known; if `opensAtOwnPlace` (`landAtEnd`, explicit page/locator, or holding a waiting turn), record only positions where `isShowing(pos)` is true!
      - If `prepareTaiyakuReader` fails or opens offline and `progressStore.fetchPendingOffers(volumeID:)` has a stored `PendingPositionOffer` for the active edition (or any edition if no newer local turn superseded it), surface `.conflicting(offer.offeredPosition)` in `ReaderPositionGate`!
  - **Sending (`syncProgressEntry`):**
    - Skip pre-PUT `GET /progress` reconciliation (`reconcilingFirst`) when `usesCheckedSaves` and `!metadata.isPreUpgrade` — the server's `PUT` check is atomic! Keep `reconcilingFirst` for old servers and pre-upgrade rows.
    - Before sending `PUT`:
      - Compute `includeKnew = usesCheckedSaves && !oldServerSources.contains(source.id) && !(progress.isCompleted && !metadata.mayHaveArrived)`.
      - Build payload using `detail.progressPayload(..., anchorOverride: metadata.anchor.map(TaiyakuMemberPageDTO.init), save: saveID, knew: includeKnew ? metadata.turnKnew : nil)`.
      - Call `progressStore.recordOwnSaveSent(...)`.
    - Handle `TaiyakuPutProgressResult`:
      - `.saved` (204): if `!hasMoved(source)`, call `progressStore.recordOwnSaveConfirmed(...)`, clear any matching `pendingOffer`, and `markSynced`.
      - `.conflict(answer)` (409):
        - Withdraw `saveID` from `unconfirmed_own` (409 proved it was not stored).
        - If `progress.isCompleted`, call `progressStore.markMayHaveArrived(...)` so any retry carries `turnKnew`.
        - Fetch `(laterOwn, unconfirmedOwn, isNewest)` via `progressStore.fetchRefusalContext(...)`.
        - Check whether an active `ReaderProgressSession` is open for `volume.id`:
          - Build `PositionSaveRefusalCase` (`openReader = activeSession != nil`, `onScreen = activeSession?.isShowing(...) ?? false`).
          - Run `PositionSaveCheck.classifyRefusal(...)`:
            - `.ignore`: mark stale snapshot done without touching newer row.
            - `.acceptOnScreen(edition, save)`: record `(edition, save)` known in `ProgressStore`; clear `needsSync` preserving exact `bookLocator`; clear any `pendingOffer`.
            - `.offer(edition, save)`: map `offered` position via `TaiyakuClient.readingProgress(from:detail:volumeID:)`, build `PendingPositionOffer`. If `activeSession` is open, cancel pending sync tasks for this volume and deliver `.conflicting(offered)` + `PendingPositionOffer` to `activeSession` (which waits for `markOfferDrawn()` before recording `offered` + older answer entries as known!). If no reader is open, call `progressStore.savePendingOffer(offer)` and leave the waiting turn on disk (and stop retrying it in `runPendingProgressSync` while its `PendingPositionOffer` matches `saveID`).
            - `.resend(dropEditions)`: if resend count < 2, call `progressStore.dropKnownEditions(volumeID:, editions: dropEditions)`, rebuild `newKnew`, mint `newSaveID` + `newSeq`, update pending row via `updatePendingTurnMetadata`, and retry `PUT` immediately.
            - `.drop`: if cleared on server (`answer.isEmpty` or edition missing from `answer`) and `isNewest`, delete the dropped waiting turn from `reading_progress`, clear `pendingOffer`, drop gone editions from `position_known_saves`, and reload UI; otherwise just stop retrying stale snapshot.
    - Handle errors:
      - If `!Self.mayHaveArrived(despite: error)`: `progressStore.withdrawUnconfirmedOwnSave(...)`.
      - If `Self.mayHaveArrived(despite: error)` and `progress.isCompleted`: `progressStore.markMayHaveArrived(...)`.
      - Permanent `404` / missing edition (re-verify once with fresh `client.fetchWorkDetail` if `detail` came from cache) / `totalPages == 0` / `unmappedPosition` when `!hasMoved(source)`: call `progressStore.markSynced(volumeID:editionKey:ifUpdatedAtAtMost: progress.updatedAt)` and `clearPendingOffer`, preserving local `reading_progress`.
  - **Source lifecycle (`storeSource`, `deleteSource`):**
    - On `deleteSource`: clear `oldServerSources.remove(source.id)` and `progressStore.clearCheckedSaveState(forSourceID: source.id, resetPendingKnewToEmpty: false)` (alongside `CatalogStore.deleteSource`).
    - On `storeSource` when `urlOrKindChanged || (replaceCredentials && previousAuthHeader != authHeader(for: source))`: clear `oldServerSources.remove(source.id)`, `workDetailCache`, `sentPositions` for `source.id`, and call `progressStore.clearCheckedSaveState(forSourceID: source.id, resetPendingKnewToEmpty: true)`.

- [ ] **Step 4: Run tests and hand-mutate**
  Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter ProgressSyncTests`
  Expected: ALL existing PR 1 tests + all 12 new checked-save tests PASS.
  Hand-mutate: (1) record offered id as known immediately on 409 arrival before `markOfferDrawn()`, (2) omit `mayHaveArrived` persistence on finish `.networkConnectionLost`, (3) recompute `at` from new `workDetail` instead of `anchorOverride`, (4) skip `markSynced` on 404 — confirm each mutation fails its test, then restore.

- [ ] **Step 5: Commit** `Adopt checked position saves, offline anchors, and 404 cleanup in iOS progress sync`

---

### Task 4: Cross-edition and cross-media-kind finish acceptance in `BookReaderView` and `ReaderContainerView`

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderView.swift`, `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderViewController.swift`, `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift`
- Create: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/CrossEditionOfferTests.swift`

**Interfaces:**
- Produces, in `Sources/ReaderEngine/BookReaderViewController.swift`:

```swift
public func switchArchive(
    _ newArchive: EPUBArchive,
    editionKey: String,
    editions updatedEditions: [Edition],
    targetBookProgress: Double? = nil,
    suppressProgressOnReady: Bool = false
)
```

- Produces, in `Sources/AppUI/AppRouter.swift`:

```swift
enum ReconciledOfferDestination: Equatable, Sendable {
    case sameModeTarget(ReconciledReaderTarget)
    case switchBookEdition(Edition, target: ReconciledReaderTarget)
    case switchToBookMode(Edition, target: ReconciledReaderTarget)
    case switchToComicMode(Edition, target: ReconciledReaderTarget)
    case fallbackCurrentEditionEnd(editionKey: String, isBook: Bool)

    static func resolve(
        accepted: ReadingProgress,
        currentEditionKey: String?,
        isBookSession: Bool,
        hydratedEditions: [Edition],
        allVolumeEditions: [Edition]
    ) -> ReconciledOfferDestination
}
```

- [ ] **Step 1: Write failing tests in `Tests/AppUITests/CrossEditionOfferTests.swift`**
  - `testSameEditionOfferResolvesSameModeTargetWithLandAtEndOnFinish`: verifies `landAtEnd == true` and `bookProgress == 1.0` for book finish, `landAtEnd == true` for comic finish.
  - `testCrossEditionBookFinishResolvesSwitchBookEdition`: active edition `"en"` (`.epub`), offered finish in `"jp"` (`.epub`) -> `.switchBookEdition(jp, target: ReconciledReaderTarget(editionKey: "jp", ..., landAtEnd: true, bookProgress: 1.0))`.
  - `testCrossEditionComicFinishResolvesSameModeTarget`: active edition `"raw"` (`.comic`), offered finish in `"en"` (`.comic`) -> `.sameModeTarget(ReconciledReaderTarget(editionKey: "en", ..., landAtEnd: true))`.
  - `testCrossMediaKindFinishSwitchesReaderMode`:
    - Reading comic `"raw"`, offered finish in EPUB `"novel"` (present in `allVolumeEditions`) -> `.switchToBookMode(novel, target: ...)`.
    - Reading EPUB `"novel"`, offered finish in comic `"raw"` (present in `allVolumeEditions`) -> `.switchToComicMode(raw, target: ...)`.
  - `testUnavailableCrossEditionFinishFallsBackToCurrentEditionEnd`: offered edition missing from both `hydratedEditions` and `allVolumeEditions` -> `.fallbackCurrentEditionEnd` (never crashes, never maps book slot into comic page).
  - `testCrossEditionFinishOfferFlowSendsZeroPuts`: end-to-end `ReaderProgressSession` test where phone reads `"raw"` while another device finishes `"en"` (comic) or `"novel"` (book) -> `PUT` gets `409` -> `reader.offer` is `"en"` / `"novel"` with `isCompleted == true` -> `ServerPositionOffer.title(for:)` equals `"Finished on another device. Go to the last page"` -> `acceptOffer()` returns the cross-edition finish and sends `0` `PUT`s -> next turn after accepting sends `PUT` with the finish's `save` id in `knew` -> `204`.

- [ ] **Step 2: Run tests to verify failure**
  Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter CrossEditionOfferTests`
  Expected: FAIL.

- [ ] **Step 3: Implement in `BookReaderViewController.swift`, `BookReaderView.swift`, and `AppRouter.swift`**
  - In `BookReaderViewController.switchArchive(...)`: accept optional `targetBookProgress: Double? = nil` and `suppressProgressOnReady: Bool = false`. When `targetBookProgress` is provided, use it instead of `currentBookFraction`, reset `lastReportedProgress = nil`, and pass `suppressProgressOnReady: suppressProgressOnReady` to `loadChapter(...)`.
  - In `BookReaderRepresentable.updateUIViewController`:
    - When `archive` or `activeEditionKey` changes AND `reconciledTarget` has an unapplied token matching `activeEditionKey`, pass `targetBookProgress: reconciledTarget.landAtEnd ? 1.0 : reconciledTarget.bookProgress` and `suppressProgressOnReady: true` directly into `uiViewController.switchArchive(...)` and record `lastAppliedReconciledToken = reconciledTarget.token` in one pass (no double load, 0 progress emissions).
    - When only `reconciledTarget` changes and matches `activeEditionKey`, apply `reconciledTarget.landAtEnd ? 1.0 : reconciledTarget.bookProgress` via `applyReconciledPosition(bookProgress:)`.
  - In `ReaderContainerView` (`AppRouter.swift`):
    - Add `onDrawn: { progressSession.markOfferDrawn() }` to `ServerPositionOffer(...)`.
    - Replace inline `onAccept` (`AppRouter.swift:7136-7143`) with `acceptOfferedPosition(server)` dispatching on `ReconciledOfferDestination.resolve(...)`:
      - `.sameModeTarget(target)`: set `reconciledTarget = target`.
      - `.switchBookEdition(edition, target)`: invoke `switchBookEdition(to: edition, switchID: switchID, reconciledTarget: target)` so `loadedEPUBArchive`, `loadedEPUBEditionKey`, and `reconciledTarget` update together on MainActor.
      - `.switchToBookMode(edition, target)`: update `hydratedEditions` to book editions, set `resolvedEditionKey = edition.key`, `resolvedInitialLocator = BookLocator(chapterIndex: 0, chapterProgress: 1.0, bookProgress: 1.0)` (landing at end in `loadInitialBookArchive`), and load the EPUB archive without emitting progress.
      - `.switchToComicMode(edition, target)`: clear `loadedEPUBArchive`/`loadedEPUBEditionKey`, update `hydratedEditions` to comic editions, set `resolvedEditionKey = edition.key`, `resolvedInitialPage = max(0, edition.pageCount - 1)`, and `reconciledTarget = target`.
      - `.fallbackCurrentEditionEnd(editionKey, isBook)`: jump to current edition's end (`landAtEnd: true`, `bookProgress: isBook ? 1.0 : nil`) with 0 `PUT`s.

- [ ] **Step 4: Run tests and hand-mutate**
  Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "CrossEditionOfferTests|BookScrubCoordinatorTests|ProgressSyncTests"`
  Expected: PASS.
  Hand-mutate: (1) restore `reconciledTarget.editionKey == activeEditionKey` drop in `BookReaderView` / skip `switchBookEdition` in `ReconciledOfferDestination.resolve`, (2) pass `suppressProgressOnReady: false` on finish accept — confirm the tests fail, then restore.

- [ ] **Step 5: Commit** `Support cross-edition and cross-media-kind finish offers in iOS readers`

---

### Task 5: Randomized multi-device sequence probe, real-library verification, docs, and full gate

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/ProgressSyncTests.swift`, `docs/notes.md`, `clients/ios/README.md`, `docs/status.md`
- Note: PR `#486` is merged on `origin/main`, so Task 5 closes `O916` and records the spec's "Known gaps" open items in `docs/status.md`.

- [ ] **Step 1: Add deterministic randomized multi-device sequence probe in `ProgressSyncTests.swift`**
  - Add `@Test("Checked saves lose zero finishes across randomized multi-device sequences at equal and disagreeing clocks", arguments: [false, true], [TimeInterval(0), 60, -60])` (`isBook`, `serverClockOffset`).
  - Drive a seeded PRNG (e.g., 500+ deterministic sequences covering comics & books across multiple editions, online/offline toggles, unanswered `PUT`s, concurrent other-device turns & finishes, background flushes, foreground/background transitions, and app relaunches against `ProgressServerStub(checkedSaves: true)`).
  - Assert invariant from spec lines 9-12 and 249-252: **0 finishes lost** with nobody touching the reader, at equal clocks (`0`), server ahead (`+60s`), and server behind (`-60s`), and no unknown other-device place silently overwritten.

- [ ] **Step 2: Run full SwiftPM test suite and iOS Simulator build + UIKit on-screen tests**
  Run (logging long outputs to `${XDG_STATE_HOME:-$HOME/.local/state}/agents/taiyaku/position-save-check/scratch/`, never piping through `tail`):
  - `swift test --package-path clients/ios/Packages/TaiyakuKit`
  - `xcodegen generate --spec clients/ios/project.yml`
  - `xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build`
  - `xcodebuild test -scheme TaiyakuKit-Package -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -parallel-testing-enabled NO -only-testing:ReaderOnScreenTests CODE_SIGNING_ALLOWED=NO` (from `clients/ios/Packages/TaiyakuKit`)
  Expected: ALL PASS.

- [ ] **Step 3: Real-library verification against `taiyaku serve`**
  Run `taiyaku serve` against a copy of a real library (scans off; original `library.db` untouched) with the iOS Simulator app (or live loopback integration against `taiyaku serve`) + web browser tab on the same account:
  - Comic & book conflict: turn on web -> turn on iOS -> verify `409` shows `"Continue from page N"` / `"Continue from N%"`, Accept jumps with 0 `PUT`s, Dismiss sends with `knew` -> `204`.
  - Cross-edition finish: finish another edition on web -> turn on iOS -> verify `"Finished on another device. Go to the last page"` opens that edition's last page with 0 `PUT`s (test both comic and multi-edition EPUB).
  - Offline relaunch: airplane/disconnect -> turn page on downloaded comic -> advance on web -> reconnect + background sync (`409`) -> kill & relaunch iOS app offline -> open volume -> verify persisted offer appears.
  - Mark unread on web while iOS has waiting turn -> verify waiting turn drops cleanly.
  Record exact checks run and anything not checked.

- [ ] **Step 4: Update `docs/notes.md` and `clients/ios/README.md`**
  - `clients/ios/README.md`: add a concise "Reading progress sync" section describing checked position saves (offers when another device read further or finished another edition, offline turns & relaunch offers, finish precedence, and old-server compatibility).
  - `docs/notes.md`: add a concise section for the iOS checked position saves PR (`O916`) summarizing the `v10` schema, contract & randomized probe results (0 lost finishes across equal and disagreeing clocks), real-library checks, and what was not checked. Cite the spec; do not repeat it.
  - Update `docs/status.md`: close `O916`, add the spec's "Known gaps" open items, and update the open-item counts per `AGENTS.md`.

- [ ] **Step 5: Run comment guard, diff check, and full branch review**
  Run:
  - `node scripts/check-comments.mjs`
  - `git diff --check`
  - `scripts/check-all.sh` (quote its exact last line when reporting!)
  - Dispatch a fresh review subagent over `origin/main...HEAD`, fix every finding, re-run verification, and report findings before opening the PR.

- [ ] **Step 6: Commit** `Add randomized checked-save probe and document iOS adoption`
