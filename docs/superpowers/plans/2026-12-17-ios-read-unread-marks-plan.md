# iOS Read/Unread Marks ↔ Web (O915) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Implement the iOS half of O915 so web read/unread marks flow into iOS library badges, series lists, "Download Unread", Continue Reading, and reader open, and iOS "Mark as Read" / "Mark as Unread" routes through `POST /api/library/marks` with offline queueing and legacy fallback.

**Architecture:** Rebase `.worktrees/o915-read-unread-marks` onto O916 (which adds `v10_checked_position_saves` and already has the server half for O915). Persist `remoteWorkID` and `serverReadState` on `volumes` plus a last-write-wins `pending_library_marks` table in migration `v11_read_unread_marks`, reconcile server cards on series/catalog refresh and `GET /api/works/{slug}/progress` without fabricating synthetic `reading_progress` rows or breaking O916 `409` detection, and switch series count recalculation and SwiftUI views to `Volume.isFinished`.

**Tech Stack:** Swift 6 / SwiftPM (`TaiyakuKit`: `CoreModels`, `TaiyakuAPI`, `Storage`, `AppUI`), GRDB / SQLite3, SwiftUI, Swift Testing (`@Test`, `#expect`), XcodeGen + `xcodebuild` (iOS Simulator).

**Spec:** `docs/superpowers/specs/2026-12-17-ios-read-unread-marks-design.md` (server half on this branch: `WorkCard.finished: bool`, `SeriesCard.finished: i64`, `POST /api/library/marks`).

## Global Constraints

- **Rebase prerequisite:** O915's iOS half MUST be implemented on top of O916 (`v10_checked_position_saves`) via `git rebase` (never a merge commit). Migration identifier is `v11_read_unread_marks`.
- **Server wire contract (`crates/taiyaku-serve/src/library_api/marks.rs`):** `POST /api/library/marks` uses `#[serde(deny_unknown_fields)]` and requires exact JSON `{"action": "read" | "unread", "works": [Int64], "series": []}` (`series` MUST be encoded as `[]`, never omitted). Only HTTP `204` counts as applied (HTTP `200` proxy redirects throw `TaiyakuAPIError.invalidResponse`).
- **No synthetic `reading_progress` rows for server-finished works:** Server-reported `.finished` lives only in `volumes.serverReadState` so O916's `knew` / `position_known_saves` state is never polluted.
- **Canonical finished predicate:** `Volume.isFinished = progress?.isCompleted ?? (serverReadState == .finished)` everywhere (storage count recalculation, `VolumeProgressFormatter`, `SeriesDetailView`, `LibraryView`).
- **Existing tests stay green:** `Volume.init` defaults `remoteWorkID = nil` and `serverReadState = nil`; Taiyaku volumes with `remoteWorkID == nil` keep the legacy `PUT /api/works/{slug}/progress` fallback so existing `AppUITests` and `ProgressSyncTests` pass unmodified.
- **Repo conventions:** Say "directory", never "folder", in UI text, docs, and new code. No history markers in code comments (`scripts/check-comments.mjs`). Hand-mutate each new test before trusting it (`docs/ci.md`). Run SwiftPM tests via `swift test --package-path clients/ios/Packages/TaiyakuKit` (plus Simulator build).

## Review Focus

1. **Offline Mark as Unread followed by offline page turn:** `saveProgress` keeps a pending `.unread` mark; on reconnect `POST /api/library/marks` (`"unread"`) MUST flush before `PUT /api/works/{slug}/progress` (`knew: {}`), and if the mark flush fails (transport/5xx), the `PUT` MUST wait rather than overtaking the mark and being wiped when the mark later lands. *(Pinned in Task 3)*
2. **Rapid Read ↔ Unread toggle while the first `POST /api/library/marks` is in flight:** A `204` from the superseded first request MUST NOT delete the newer `pending_library_marks` row; conditional deletion checks `updatedAt` (and generation/revision), so the newer action still lands last. *(Pinned in Task 3)*
3. **Source URL change or account credential change in `storeSource` with queued marks:** `pending_library_marks`, `legacyMarksSources`, and `volumes.serverReadState` (plus `volumes.remoteWorkID` on URL/kind change) MUST be cleared so stale integer work IDs or old-account marks are never sent to a different server or account. *(Pinned in Task 2 & Task 3)*
4. **Non-refresh partial volume writes (`prepareTaiyakuReader` updating `mediaKind`) or server refresh while a mark is pending:** `CatalogStore.upsertVolumes` MUST preserve `remoteWorkID` via `COALESCE` and MUST NOT overwrite `serverReadState` on non-refresh writes or while a row exists in `pending_library_marks`; series badges MUST still reflect pending local marks after refresh. *(Pinned in Task 2 & Task 3)*
5. **Reverse-proxy `200 OK` HTML redirect on `POST /api/library/marks`:** `TaiyakuClient.postLibraryMarks` MUST treat only `204` as `.applied` and throw `TaiyakuAPIError.invalidResponse` on `200`, leaving the pending mark queued. *(Pinned in Task 1)*

---

### Task 1: CoreModels & TaiyakuAPI (`ServerReadState`, `finished` DTOs, `postLibraryMarks`)

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/CoreModels/Models.swift:317-356`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuDTOs.swift:41-172,690-720`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuClient.swift:310-356,560-615,680-887`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/CoreModelsTests/CoreModelsTests.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift`

**Interfaces:**
- Produces (`CoreModels`):
  - `public enum ServerReadState: String, Sendable, Hashable, Codable, CaseIterable { case unread, inProgress, finished }`
  - `public enum LibraryMarkAction: String, Sendable, Hashable, Codable, CaseIterable { case read, unread }`
  - `public struct PendingLibraryMark: Sendable, Hashable, Codable` with `volumeID: String`, `sourceID: String`, `remoteWorkID: Int64`, `action: LibraryMarkAction`, `updatedAt: Date`
  - `Volume.remoteWorkID: Int64?` (default `nil`), `Volume.serverReadState: ServerReadState?` (default `nil`)
  - `Volume.isFinished: Bool` (`progress?.isCompleted ?? (serverReadState == .finished)`)
  - `Volume.isInProgress: Bool` (`progress.map { !$0.isCompleted } ?? (serverReadState == .inProgress)`)
  - `Volume.canMarkUnread: Bool` (`isFinished || progress != nil || serverReadState == .inProgress`)
- Produces (`TaiyakuAPI`):
  - `TaiyakuSeriesCardDTO.finished: Int?` (default `nil`)
  - `TaiyakuWorkCardDTO.finished: Bool?` (default `nil`)
  - `TaiyakuLibraryMarksRequestDTO: Codable, Sendable, Equatable` (`action: LibraryMarkAction`, `works: [Int64]`, `series: [Int64]`)
  - `TaiyakuPostLibraryMarksResult: Sendable, Equatable` (`.applied`, `.notSupported`, `.conflict(String)`, `.invalid(String)`)
  - `TaiyakuClient.postLibraryMarks(action: LibraryMarkAction, works: [Int64], series: [Int64] = []) async throws -> TaiyakuPostLibraryMarksResult`

- [ ] **Step 1: Write failing `CoreModelsTests` and `TaiyakuAPITests`**

In `CoreModelsTests.swift`, add:
```swift
@Test func testVolumeReadStatePredicates() {
    // Unread / nil server state -> not finished, not in progress, cannot mark unread.
    // serverReadState == .finished with progress == nil -> isFinished == true, isInProgress == false, canMarkUnread == true.
    // serverReadState == .inProgress with progress == nil -> isFinished == false, isInProgress == true, canMarkUnread == true.
    // Local progress(isCompleted: false) overrides serverReadState == .finished -> isFinished == false, isInProgress == true, canMarkUnread == true.
    // Local progress(isCompleted: true) overrides serverReadState == .unread -> isFinished == true, isInProgress == false, canMarkUnread == true.
}
```
In `TaiyakuAPITests.swift`, add:
1. `testSeriesAndWorkCardsDecodeOptionalFinishedAndMapUnfinishedCounts`:
   - New server (`SeriesCard(works: 10, unread: 4, finished: 3)`, `WorkCard` finished/inProgress/unread): `Series.unreadCount == 7`, `TaiyakuLibrarySeriesMembership.unreadCount == 7`, unfiled finished `unreadCount == 0` / `serverReadState == .finished` / `remoteWorkID == Int64(card.id)`, unfiled in-progress `unreadCount == 1` / `serverReadState == .inProgress`, unfiled unread `unreadCount == 1` / `serverReadState == .unread`; `fetchSeriesVolumes` maps `detail.series` (`works - finished`) and each work's `remoteWorkID` + `serverReadState` identically.
   - Old server (`finished` omitted in JSON): decodes cleanly (`finished == nil`), `Series.unreadCount` falls back to `card.unread`, unfiled `unreadCount` falls back to `workCard.unread ? 1 : 0`, `serverReadState` is `.unread` when `unread == true` and `nil` when `unread == false`.
   - Clamps `max(0, card.works - finished)` if `finished > works`.
2. `testPostLibraryMarksWireContractAndStatusMapping`:
   - Encodes exact JSON keys `["action", "works", "series"]` with `series: []` (verify decoded JSON dictionary has exact key set and `Authorization: Basic` header).
   - `204` → `.applied`; `404` → `.notSupported`; `409` → `.conflict(body)`; `400` → `.invalid(body)`; `401` → throws `TaiyakuAPIError.unauthorized`; `500` → throws `TaiyakuAPIError.httpStatus(500, _)`; `200` (proxy HTML redirect, Review Focus #5) → throws `TaiyakuAPIError.invalidResponse`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "CoreModelsTests|TaiyakuAPITests"`
Expected: FAIL to compile (`ServerReadState`, `postLibraryMarks`, `finished` not defined).

- [ ] **Step 3: Implement `CoreModels` types and `Volume` fields/predicates**

In `Sources/CoreModels/Models.swift`:
- Add `ServerReadState`, `LibraryMarkAction`, and `PendingLibraryMark`.
- Extend `Volume` with `public var remoteWorkID: Int64?` and `public var serverReadState: ServerReadState?` (defaulting both to `nil` in `init`), plus computed `isFinished`, `isInProgress`, and `canMarkUnread`.

- [ ] **Step 4: Implement `TaiyakuDTOs` and `TaiyakuClient` mapping + `postLibraryMarks`**

In `Sources/TaiyakuAPI/TaiyakuDTOs.swift`:
- Add `public let finished: Int?` (default `nil`) to `TaiyakuSeriesCardDTO` and `public let finished: Bool?` (default `nil`) to `TaiyakuWorkCardDTO` (including `case finished` in `TaiyakuWorkCardDTO.CodingKeys`).
- Add `TaiyakuLibraryMarksRequestDTO` and `TaiyakuPostLibraryMarksResult`.

In `Sources/TaiyakuAPI/TaiyakuClient.swift`:
- Add private helpers:
  - `unfinishedCount(for card: TaiyakuSeriesCardDTO) -> Int`: `card.finished.map { max(0, card.works - $0) } ?? card.unread`.
  - `unfinishedCount(for workCard: TaiyakuWorkCardDTO) -> Int`: `workCard.finished.map { $0 ? 0 : 1 } ?? (workCard.unread ? 1 : 0)`.
  - `serverReadState(for workCard: TaiyakuWorkCardDTO) -> ServerReadState?`: `.finished` if `workCard.finished == true`, else `.unread` if `workCard.unread`, else `.inProgress` if `workCard.finished == false`, else `nil`.
- Update all 7 `unreadCount` sites (`fetchSeriesVolumes` line 340; `buildCatalogSnapshot` lines 691, 717, 749, 767, 797, 825) to use `unfinishedCount`.
- Update `buildVolume(from:sourceID:seriesID:)` (line 857) to set `remoteWorkID: Int64(workCard.id)` and `serverReadState: Self.serverReadState(for: workCard)`.
- Implement `postLibraryMarks(action:works:series:)`: `POST /api/library/marks` via `metadataRequest(for: url, method: "POST")`, `Content-Type: application/json`, body encoded from `TaiyakuLibraryMarksRequestDTO`. Map `204` → `.applied`, `404` → `.notSupported`, `409` → `.conflict(body)`, `400` → `.invalid(body)`, otherwise `try validateSuccess(response, data: data)` then `throw TaiyakuAPIError.invalidResponse`.

- [ ] **Step 5: Run tests + hand-mutation check and commit**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "CoreModelsTests|TaiyakuAPITests"`
Expected: PASS.
Hand-mutate: temporarily drop `case 204` or change `series: []` / `max(0, card.works - $0)` to `card.unread` and confirm the new tests fail, then revert.
Commit: `git commit -m "Add read-state models, finished card fields, and marks client"`

---

### Task 2: Storage Migration `v11_read_unread_marks`, `CatalogStore` & `ProgressStore` Reconciliation

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/DatabaseManager.swift:460-468`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/CatalogStore.swift:83-245,982-1098,1280-1405,1630-1930,2000-2055,2140-2355`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/ProgressStore.swift:238-265,694-747`
- Create: `clients/ios/Packages/TaiyakuKit/Tests/StorageTests/ReadUnreadMarksStorageTests.swift`

**Interfaces:**
- Consumes: `ServerReadState`, `LibraryMarkAction`, `PendingLibraryMark` from `CoreModels` (Task 1).
- Produces (`CatalogStore`):
  - `public enum VolumeServerReadStateUpdate: Sendable { case preserveExisting, replaceFromServer }`
  - `upsertCatalog(..., volumeServerReadStateUpdate: VolumeServerReadStateUpdate = .preserveExisting)`
  - `upsertTaiyakuCatalog(...)` passes `.replaceFromServer` internally; `upsertSeriesDetail` / `upsertSeriesDetailAsync` passes `.replaceFromServer` internally.
  - `public func setServerReadState(_ state: ServerReadState?, forVolumeID volumeID: String) throws`
  - `public func clearServerReadState(forSourceID sourceID: String, clearRemoteWorkIDs: Bool) throws`
  - `public func upsertPendingLibraryMark(_ mark: PendingLibraryMark) throws`
  - `public func fetchPendingLibraryMarks(sourceID: String) throws -> [PendingLibraryMark]` (ordered `updatedAt ASC, volumeID ASC`)
  - `public func fetchPendingLibraryMark(volumeID: String) throws -> PendingLibraryMark?`
  - `public func hasPendingLibraryMark(volumeID: String) throws -> Bool`
  - `@discardableResult public func deletePendingLibraryMark(volumeID: String, ifUpdatedAtAtMost: Date? = nil, onlyAction: LibraryMarkAction? = nil) throws -> Bool`
  - `public func clearPendingLibraryMarks(sourceID: String) throws`
  - `public func fetchSeriesIDsWithPendingLibraryMarks(sourceID: String) throws -> Set<String>`
- Produces (`ProgressStore`):
  - `public func deleteAllProgress(volumeID: String) throws`
  - `public func clearCheckedSaveState(forVolumeID volumeID: String) throws` (deletes `position_known_saves` and `pending_position_offers` for `volumeID`, keeping `taiyaku_edition_layouts`)
  - `public struct ReconciledProgressDelta: Sendable, Equatable` (`deletedEditions: [(volumeID: String, editionKey: String)]`, `changedVolumeIDs: Set<String>`)
  - `public func reconcileServerReadStates(_ states: [(volumeID: String, state: ServerReadState?)]) throws -> ReconciledProgressDelta`
  - `@discardableResult public func pruneSyncedEditions(volumeID: String, inSidecarEditions sidecarEditionKeys: Set<String>, absentFromRemoteEditions remoteEditionKeys: Set<String>) throws -> [String]` (returns deleted edition keys)

- [ ] **Step 1: Write failing `ReadUnreadMarksStorageTests.swift`**

Create `Tests/StorageTests/ReadUnreadMarksStorageTests.swift` covering:
1. `testV11MigrationUpgradesV10DatabaseIdempotently`:
   - Build a raw SQLite `v10` DB (matching `PositionSaveStorageTests.swift`'s pattern with all `v1`..`v10` tables + an existing `volumes` row), open via `DatabaseManager.onDisk`, assert `volumes.remoteWorkID == nil`, `volumes.serverReadState == nil`, and `pending_library_marks` + `idx_pending_library_marks_sourceID` exist and accept inserts.
2. `testCatalogStoreHydratesAndPreservesRemoteWorkIDAndServerReadState`:
   - Assert ALL 5 volume fetch paths (`fetchVolume(id:)`, `fetchVolumes(seriesID:)`, `fetchStandaloneVolumes(for:)`, `fetchVolumesWithSeries(volumeIDs:)`, `fetchContinueReading()`) hydrate `remoteWorkID` and `serverReadState`.
   - Partial write (`upsertCatalog` default `.preserveExisting`, matching `prepareTaiyakuReader` updating `mediaKind`) with `remoteWorkID: nil, serverReadState: nil` preserves both columns (Review Focus #4).
   - Server refresh (`upsertTaiyakuCatalog` / `upsertSeriesDetail`) updates `serverReadState` when no pending mark exists, and **preserves** `serverReadState` while a `pending_library_marks` row exists for that volume (Review Focus #4).
3. `testPendingLibraryMarksCRUDLastWriteWinsConditionalDeleteAndSourceCleanup`:
   - Upserting `.read` then `.unread` for the same `volumeID` collapses to one `.unread` row.
   - `deletePendingLibraryMark(volumeID:ifUpdatedAtAtMost:)` deletes when timestamp matches (with `1e-6` tolerance) and leaves a newer row intact.
   - `deletePendingLibraryMark(volumeID:onlyAction: .read)` deletes `.read` and leaves `.unread` intact.
   - `deleteSource(id:)` deletes `pending_library_marks` for that source (including rows whose `volumes` row is absent) without touching another source's rows.
   - `clearServerReadState(forSourceID:clearRemoteWorkIDs:)` clears `serverReadState` (and `remoteWorkID` only when `clearRemoteWorkIDs == true`) (Review Focus #3).
4. `testRecalculateSeriesCountsUsesServerReadStateAcrossAllBranches`:
   - Standalone `.book`: `progress == nil, serverReadState == .finished` → `series.unreadCount == 0` and `taiyaku_library_series.unreadCount == 0`; `progress(isCompleted: false)` overrides `.finished` → `unreadCount == 1`.
   - Single-library & no-library series: 3 volumes (1 `.finished` with `progress == nil`, 1 local `isCompleted: false`, 1 `.unread`) → `unreadCount == 2`.
   - Multi-library partial hydration: Lib A hydrated (Vol 1 `.finished` no local progress, Vol 2 `.unread` → `libA.unreadCount == 1`), Lib B unhydrated (`taiyaku_library_series.unreadCount == 2` from server `works - finished`) → `series.unreadCount == 3`, `libB.unreadCount` untouched.
5. `testProgressStoreReconcileServerReadStatesAndPruneEditions`:
   - `.finished`: does NOT insert synthetic `reading_progress`; deletes `needsSync == 0 && isCompleted == 0`; keeps `needsSync == 0 && isCompleted == 1` (preserving `bookLocator`); leaves `needsSync == 1` rows intact and keeps `position_known_saves` / `pending_position_offers` while any `needsSync == 1` row exists; clears `position_known_saves` / `pending_position_offers` when zero `needsSync == 1` rows remain.
   - `.unread`: deletes ALL `needsSync == 0` rows across all editions (both `isCompleted == 0` and `isCompleted == 1`); preserves `needsSync == 1` rows and `position_known_saves` / `pending_position_offers` when a `needsSync == 1` row exists; clears them when zero `needsSync == 1` rows remain.
   - Skips reconciliation completely when a row exists in `pending_library_marks` for `volumeID`.
   - `.inProgress` / `nil`: leaves local rows and O916 state untouched.
   - `pruneSyncedEditions`: deletes only `needsSync == 0` rows whose edition is in `sidecarEditionKeys` and absent from `remoteEditionKeys` (leaves `needsSync == 1` rows and editions outside `sidecarEditionKeys` untouched).
   - `deleteAllProgress(volumeID:)` removes rows across all editions; `clearCheckedSaveState(forVolumeID:)` clears `position_known_saves` and `pending_position_offers` while keeping `taiyaku_edition_layouts`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter ReadUnreadMarksStorageTests`
Expected: FAIL to compile.

- [ ] **Step 3: Implement `v11_read_unread_marks`, `CatalogStore`, and `ProgressStore`**

1. In `Sources/Storage/DatabaseManager.swift`:
   - Register `v11_read_unread_marks` right after `v10_checked_position_saves`: add `remoteWorkID` (`.integer`) and `serverReadState` (`.text`) to `volumes` with `db.columns(in: "volumes")` idempotency checks; create `pending_library_marks` (`volumeID` PK NOT NULL, `sourceID` TEXT NOT NULL, `remoteWorkID` INTEGER NOT NULL, `action` TEXT NOT NULL, `updatedAt` DOUBLE NOT NULL) + `idx_pending_library_marks_sourceID`.
2. In `Sources/Storage/CatalogStore.swift`:
   - In `deleteSource(id:)`: execute `DELETE FROM pending_library_marks WHERE sourceID = ?` alongside the O916 table deletes.
   - Add `VolumeServerReadStateUpdate` enum and thread it into `upsertCatalog` (default `.preserveExisting`) and `upsertVolumes`:
     - Always `remoteWorkID = COALESCE(excluded.remoteWorkID, volumes.remoteWorkID)`.
     - For `.preserveExisting`: `serverReadState = COALESCE(volumes.serverReadState, excluded.serverReadState)`.
     - For `.replaceFromServer`: `serverReadState = CASE WHEN EXISTS (SELECT 1 FROM pending_library_marks pm WHERE pm.volumeID = volumes.id) THEN volumes.serverReadState ELSE excluded.serverReadState END`.
   - Pass `.replaceFromServer` in `upsertTaiyakuCatalog` and `upsertSeriesDetail`.
   - Add `remoteWorkID, serverReadState` (or `v.remoteWorkID, v.serverReadState`) to ALL 5 `volumes` SELECT queries (`fetchStandaloneVolumes` line 1282, `fetchVolumesWithSeries` line 1382, `fetchVolumes` line 1640, `fetchVolume` line 1704, `fetchContinueReading` line 1805) and hydrate both in `hydrateVolumes` (validating non-nil `serverReadState` with `ServerReadState(rawValue:)`).
   - Add `setServerReadState`, `clearServerReadState`, and `pending_library_marks` CRUD methods.
   - In `recalculateSeriesCounts(seriesID:db:)`: fetch `SELECT id, serverReadState FROM volumes WHERE seriesID = ?` (and for `.book` with explicit `standaloneVolumeID`, fetch `serverReadState` for `targetVolumeIDs`), define `isFinished(id) = progressByVolume[id]?.isCompleted ?? (serverReadStateByVolume[id] == .finished)`, and replace all 4 `progressByVolume[$0]?.isCompleted` checks (lines 2178, 2206, 2252, 2277).
3. In `Sources/Storage/ProgressStore.swift`:
   - Add `deleteAllProgress(volumeID:)`, `clearCheckedSaveState(forVolumeID:)`, `reconcileServerReadStates(_:)`, and `pruneSyncedEditions(volumeID:inSidecarEditions:absentFromRemoteEditions:)`.
   - In `reconcileServerReadStates`, run in one `dbQueue.write` transaction; skip any `volumeID` present in `pending_library_marks`; collect deleted `(volumeID, editionKey)` via `RETURNING editionKey` (or prior `SELECT`) so callers can prune `unshownPositions`; only delete from `position_known_saves` and `pending_position_offers` when `SELECT 1 FROM reading_progress WHERE volumeID = ? AND needsSync = 1 LIMIT 1` returns `nil`.

- [ ] **Step 4: Run tests + hand-mutation check and commit**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter StorageTests`
Expected: PASS (all existing `StorageTests` + new `ReadUnreadMarksStorageTests`).
Hand-mutate: omit `serverReadState` from one of the 5 `SELECT`s or remove the `pending_library_marks` guard in `reconcileServerReadStates` and verify the test fails, then revert.
Commit: `git commit -m "Add v11 read/unread marks schema, reconciliation, and count logic"`

---

### Task 3: `AppEnvironment` Mark Sync, Flush Ordering, Reconciliation & SwiftUI Views

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift:1204-1215,2117-2198,2528-2598,2667-2730,3480-3820,4320-4415,6363-6700`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibraryView.swift:156-230,948-1005`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/SeriesDetailView.swift:368-382,528-664,692-751,963-981`
- Create: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/ReadUnreadMarksTests.swift`

**Interfaces:**
- Consumes: Task 1 (`ServerReadState`, `LibraryMarkAction`, `PendingLibraryMark`, `Volume.isFinished`/`isInProgress`/`canMarkUnread`, `TaiyakuClient.postLibraryMarks`), Task 2 (`CatalogStore` mark & read-state APIs, `ProgressStore` reconciliation & delete-all APIs).
- Produces (`AppUI`):
  - `AppEnvironment.flushPendingLibraryMarks(forSourceID: String) async` (internal/public testable entry point, also invoked automatically by `syncPendingProgress`, `fetchAndStoreCatalog`, `refreshSeriesDetail`).
  - `SeriesVolumeSelector` (pure Swift, outside `#if canImport(UIKit)` in `LibraryView.swift`):
    - `public static func unreadVolumes(in volumes: [Volume]) -> [Volume]`
    - `public static func nextReadableVolume(in volumes: [Volume]) -> Volume?`
  - Updated `VolumeProgressFormatter.progressFraction(for:)` and `VolumeProgressFormatter.seriesVolumeSubtitle(for:editions:)` respecting `volume.isFinished`.

- [ ] **Step 1: Write failing `ReadUnreadMarksTests.swift`**

Create `Tests/AppUITests/ReadUnreadMarksTests.swift` using `AppUITestURLProtocol` (matching `ProgressSyncTests.swift`) testing:
1. `testMarkVolumeTaiyakuReadAndUnreadPostsLibraryMarksClearsProgressAndUpdatesBadge`:
   - `markVolume(completed: true)` cancels in-flight progress syncs, deletes all local `reading_progress` rows across multiple editions, clears `position_known_saves`/`pending_position_offers`, sets `serverReadState = .finished`, recalculates `series.unreadCount`, sends `POST /api/library/marks` `{"action":"read","works":[42],"series":[]}`, deletes pending mark on `204`, leaves zero synthetic `reading_progress` rows.
   - `markVolume(completed: false)` sets `serverReadState = .unread`, sends `"action":"unread"`, removes volume from `continueReading`, restores `series.unreadCount`.
2. `testOfflineMarkToggleCollapsesAndRapidToggleDoesNotDropNewerMark` *(Review Focus #2)*:
   - Offline Read → Unread collapses in `pending_library_marks` to one `"unread"` entry; reconnect flushes single `"unread"` POST.
   - Hold first Read POST in flight, tap Unread before first returns `204`: first `204` does NOT delete the newer `"unread"` row; `"unread"` lands last on server.
3. `testOfflineUnreadFollowedByPageTurnFlushesMarkBeforePutAndHoldsPutOnMarkFailure` *(Review Focus #1)*:
   - Mark Unread offline (`pending_library_marks` has `.unread`, `position_known_saves` cleared), then `saveProgress` page 5 offline (`serverReadState` → `.inProgress`, `.unread` mark stays queued, `turnKnew == [:]`).
   - While `/api/library/marks` returns `503`, `syncPendingProgress` MUST NOT send `PUT /api/works/{slug}/progress`.
   - When `/api/library/marks` succeeds (`204`), `syncPendingProgress` sends `POST /api/library/marks` first, then `PUT /api/works/{slug}/progress` (`knew: {}`), in strict order.
   - Conversely, offline Read followed by local page turn deletes the superseded `.read` mark so only `PUT` is sent.
4. `testMarkVolume404LegacyFallback409SingleRetryAnd400Drop`:
   - `404` caches source in `legacyMarksSources`, drops pending row, falls back to `PUT /api/works/{slug}/progress`; subsequent mark goes straight to legacy `PUT`; editing/re-saving source credentials clears `legacyMarksSources`.
   - `409` on user tap retries once; if second attempt also returns `409`, drops pending row (no spin-retry on next `syncPendingProgress`), sets `lastErrorMessage`, and refreshes the series.
   - `400` drops pending row immediately without retry.
5. `testOPDSAndLocalMarkUnreadDeletesAllLocalProgressRows`:
   - OPDS and Local volumes with multi-edition `reading_progress` marked unread (`completed: false`) have zero rows in `reading_progress`, vanish from `continueReading`, and increment `series.unreadCount`.
6. `testWebReadAndUnreadReconciliationOnSeriesAndCatalogRefreshPreservesO916Conflict`:
   - `refreshSeriesDetail` flushes `pending_library_marks` BEFORE `GET /api/library/series/{id}`.
   - Web Read (`finished: true`): deletes `needsSync == 0 && isCompleted == 0` (clears Continue Reading), keeps synced `isCompleted == 1` `bookLocator`, creates zero synthetic rows, updates `serverReadState == .finished`, preserves `needsSync == 1` row + `position_known_saves` so O916 `409` still triggers.
   - Web Unread (`unread: true`, including old server where `finished == nil`): deletes all `needsSync == 0` rows across multiple editions, preserves `needsSync == 1` row + `knew` for O916 `409` clear-detection.
   - Unfiled book in `fetchCatalogSnapshot`: applies identical reconciliation + unfinished count.
   - Pending offline mark survives a refresh where mark flush fails (server returns stale `unreadCount`), keeping local `serverReadState` and recalculated `series.unreadCount` *(Review Focus #4)*.
7. `testPrepareTaiyakuReader204ClearAndEditionPruningAndReaderCloseBadge`:
   - Direct `prepareTaiyakuReader` receiving `204` deletes all `needsSync == 0` rows across editions, clears `position_known_saves`/`pending_position_offers` (when no `needsSync == 1` remains), sets `serverReadState = .unread`, and opens at page 0.
   - Non-empty `remotePositions` prunes `needsSync == 0` rows present in `detail.editions` and absent from `remotePositions`, and updates `serverReadState` from newest remote position (`.finished` vs `.inProgress`).
   - Closing reader on Vol 2 of a 5-volume series where Vol 1 & Vol 3 are server-finished (`progress == nil, serverReadState == .finished`) preserves `series.unreadCount == 3` (never clobbers to 5).
8. `testStoreSourceCredentialOrURLChangeWipesPendingMarksAndServerReadState` *(Review Focus #3)*:
   - Queued `pending_library_marks` + `legacyMarksSources` + `serverReadState` are wiped on credential change (keeping `remoteWorkID`) and on URL change (also clearing `remoteWorkID`).

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter ReadUnreadMarksTests`
Expected: FAIL.

- [ ] **Step 3: Implement `AppEnvironment` changes in `Sources/AppUI/AppRouter.swift`**

1. State fields (around line 1213):
   - `@ObservationIgnored private var legacyMarksSources: Set<String> = []`
   - `@ObservationIgnored private var libraryMarkTasks: [String: Task<Void, Never>] = [:]`
   - `@ObservationIgnored private var libraryMarkGeneration: [String: UInt64] = [:]`
   - `@ObservationIgnored private var libraryMarkSourceByVolume: [String: String] = [:]`
   - `@ObservationIgnored private var activePendingMarkFlushTasks: [String: ActivePendingSync] = [:]`
2. Source lifecycle cleanup:
   - In `endWorkOnSource(id:)`: cancel `libraryMarkTasks` whose `libraryMarkSourceByVolume[volID] == id` and bump their `libraryMarkGeneration`.
   - In `storeSource` (inside `if urlOrKindChanged || (replaceCredentials && previousAuthHeader != authHeader(for: source))`, line 2126): remove `source.id` from `legacyMarksSources`, call `try? catalogStore.clearPendingLibraryMarks(sourceID: source.id)` and `try? catalogStore.clearServerReadState(forSourceID: source.id, clearRemoteWorkIDs: urlOrKindChanged)`.
   - In `deleteSource` (line 2181): remove `source.id` from `legacyMarksSources` (`catalogStore.deleteSource` already deletes `pending_library_marks`).
3. `markVolume(_ volume: Volume, completed: Bool)` (line 3666):
   - Resolve `source = source(id: volume.sourceID)`.
   - **Non-Taiyaku (OPDS / Local):** if `completed`, keep existing `saveProgress(isCompleted: true, refreshUI: true)`; if `!completed`, `try? progressStore.deleteAllProgress(volumeID: volume.id)`, `recalculateUnreadCount(forSeriesID: volume.seriesID)`, `reloadFromStore()`.
   - **Taiyaku:** resolve `remoteWorkID = volume.remoteWorkID ?? (try? catalogStore.fetchVolume(id: volume.id, includeEPUB: true))?.remoteWorkID`. If `remoteWorkID == nil` or `legacyMarksSources.contains(source.id)` or `source.baseURL == nil`: run extracted `markVolumeLegacy(volume, completed: completed)` (existing body).
   - **Taiyaku marks API path:**
     - Cancel all progress syncs for `volume.id` (bump `progressSyncGeneration` for all editions in `progressSyncTasks`, `pendingRowSends`, `volume.editions`, and `progressStore.fetchProgress(volumeID: volume.id)`), clear `progressHolds[volume.id]`, `turnBaselines`/`sentPositions`/`unshownPositions` for `"\(volume.id)\0"`.
     - Cancel existing `libraryMarkTasks[volume.id]` and bump `libraryMarkGeneration[volume.id]`.
     - Synchronously: `progressStore.deleteAllProgress(volumeID: volume.id)`, `progressStore.clearCheckedSaveState(forVolumeID: volume.id)`, `catalogStore.setServerReadState(completed ? .finished : .unread, forVolumeID: volume.id)`, `catalogStore.upsertPendingLibraryMark(mark)`, `recalculateUnreadCount(forSeriesID: volume.seriesID)`, `reloadFromStore()`.
     - Spawn tracked `libraryMarkTasks[volume.id]` task: await any in-flight `pendingRowSends` for `"\(volume.id)\0"`, verify generation + `sourceRevision`, call `sendLibraryMark(mark, volume: volume, source: source, isUserTap: true, expectedGeneration: generation, revision: revision)`:
       - `.applied`: `catalogStore.deletePendingLibraryMark(volumeID: mark.volumeID, ifUpdatedAtAtMost: mark.updatedAt, onlyAction: mark.action)`.
       - `.notSupported`: insert `source.id` in `legacyMarksSources`, delete pending mark conditionally, call `markVolumeLegacy(volume, completed: completed)`.
       - `.conflict(let msg)`: retry once when `isUserTap`, else delete pending mark conditionally, set `lastErrorMessage` when `isUserTap`, and trigger series/catalog refresh.
       - `.invalid(let msg)`: delete pending mark conditionally, set `lastErrorMessage` when `isUserTap`, and trigger series/catalog refresh.
       - Transport / 5xx / `401`: keep queued.
4. `flushPendingLibraryMarks(forSourceID sourceID: String) async`:
   - Coalesce concurrent callers per `sourceID` via `activePendingMarkFlushTasks` (matching `syncPendingProgressForSource`).
   - Await all in-flight `libraryMarkTasks` belonging to `sourceID`.
   - Fetch `catalogStore.fetchPendingLibraryMarks(sourceID: sourceID)`; send each sequentially via `sendLibraryMark(..., isUserTap: false, ...)` (checking `sourceRevision` before/after each send; breaking early on transport/unreachable failure so an offline source doesn't stall; falling back to `markVolumeLegacy` on `404` when the volume can be loaded).
5. Flush order & `saveProgress` / `syncProgressEntry` integration:
   - In `saveProgress` (line 3492, inside `if needsSync`): call `try? catalogStore.setServerReadState(progress.isCompleted ? .finished : .inProgress, forVolumeID: progress.volumeID)` and `try? catalogStore.deletePendingLibraryMark(volumeID: progress.volumeID, onlyAction: .read)`.
   - In `scheduleRemoteProgressSync` / `syncProgressEntry`: before sending `PUT` for `progress.volumeID`, await any `libraryMarkTasks[progress.volumeID]` and if `catalogStore.hasPendingLibraryMark(volumeID: progress.volumeID)` is `true`, call `await flushPendingLibraryMarks(forSourceID: source.id)`; if a pending mark STILL remains for `progress.volumeID` after the flush, return `.unreachable` without sending `PUT`.
   - In `runPendingProgressSync(forSourceID:)` (line 3744): call `await flushPendingLibraryMarks(forSourceID: sourceID)` at the VERY TOP before checking `fetchUnsyncedStoredProgress().isEmpty`. Inside `pendingLoop`, skip any entry whose `volumeID` still has a row in `pending_library_marks`.
   - In `syncProgressEntry` `.drop` branch (line 4328): when `answer.isEmpty` and `progressStore.fetchProgress(volumeID: progress.volumeID).isEmpty`, set `serverReadState = .unread` and recalculate unread count for the volume's series.
   - In `waitForPendingProgressSyncs()` (line 3617): loop awaiting `libraryMarkTasks.values` and `progressSyncTasks.values` until both are empty.
6. Refresh & `prepareTaiyakuReader` reconciliation:
   - In `runRefreshSeriesDetail` (line 2566): call `await flushPendingLibraryMarks(forSourceID: source.id)` and check `isStillCurrent()` BEFORE `client.fetchSeriesVolumes(...)`. After `upsertSeriesDetailAsync`, run `progressStore.reconcileServerReadStates(hydrated.volumes.map { ($0.id, $0.serverReadState) })`, strip deleted keys from `unshownPositions`, and if any volume in `hydrated.volumes` has a pending mark or local `needsSync == 1` progress, call `recalculateUnreadCount(forSeriesID: series.id)`.
   - In `fetchAndStoreCatalog` (line 2705): after `upsertTaiyakuCatalog` + `checkUnchanged`, run `progressStore.reconcileServerReadStates(snapshot.volumes.map { ($0.id, $0.serverReadState) })`, strip deleted keys from `unshownPositions`, and for every `seriesID` in `catalogStore.fetchSeriesIDsWithPendingLibraryMarks(sourceID: source.id)`, call `recalculateUnreadCount(forSeriesID: seriesID)`.
   - In `prepareTaiyakuReader` (line 6435, inside `if let detail, progressFetchError == nil`, AFTER O916's `unsyncedForVolume` loop and adoption loop): skip if `catalogStore.hasPendingLibraryMark(volumeID: volume.id)`; otherwise:
     - If `remotePositions.isEmpty`: run `progressStore.reconcileServerReadStates([(volume.id, .unread)])`, strip deleted keys from `unshownPositions`, set `catalogStore.setServerReadState(.unread, forVolumeID: volume.id)`, and `recalculateUnreadCount(forSeriesID: volume.seriesID)`.
     - Else: call `progressStore.pruneSyncedEditions(volumeID: volume.id, inSidecarEditions: Set(detail.editions.keys), absentFromRemoteEditions: Set(remotePositions.map(\.edition)))`, strip pruned keys from `unshownPositions`, set `serverReadState` to `(remotePositions.first?.end != nil) ? .finished : .inProgress`, and `recalculateUnreadCount(forSeriesID: volume.seriesID)`.

- [ ] **Step 4: Implement UI & Formatter updates in `LibraryView.swift` and `SeriesDetailView.swift`**

1. In `Sources/AppUI/LibraryView.swift`:
   - Update `VolumeProgressFormatter.progressFraction(for volume: Volume)` to return `volume.isFinished ? 1.0 : 0.0` when `volume.progress == nil`.
   - Update `VolumeProgressFormatter.seriesVolumeSubtitle(for:editions:)` to return `"Completed"` when `volume.isFinished` (even when `volume.progress == nil`).
   - Add pure-Swift `public enum SeriesVolumeSelector: Sendable` with `unreadVolumes(in:)` (`volumes.filter { !$0.isFinished }`) and `nextReadableVolume(in:)` (first volume with `!$0.isFinished && ($0.progress != nil || $0.serverReadState == .inProgress)`, falling back to `unreadVolumes.first ?? volumes.first`).
   - In standalone book context menu (lines 951, 991–1003): change `"Continue Reading"` check to `volume?.isInProgress == true`, show `"Mark as Read"` when `!volume.isFinished`, and show `"Mark as Unread"` when `volume.canMarkUnread` (both shown for in-progress books).
2. In `Sources/AppUI/SeriesDetailView.swift`:
   - Replace `volume.progress?.isCompleted == true` with `volume.isFinished` at grid checkmark (529), grid dimmed title (541), list dimmed title (589), list checkmark (623).
   - Update `volumeProgressBar` (642) to `if !volume.isFinished, let progress = volume.progress`.
   - Update `readPrimaryButton` (372) and `volumeContextMenu` Read label (697) to use `volume.isInProgress`.
   - Update `volumeContextMenu` (735–749) to show `"Mark as Read"` when `!volume.isFinished` and `"Mark as Unread"` when `volume.canMarkUnread` (both shown for in-progress volumes).
   - Update `unreadVolumes` (964) and `nextReadableVolume` (976) to delegate to `SeriesVolumeSelector`.

- [ ] **Step 5: Run tests + hand-mutation check and commit**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "ReadUnreadMarksTests|ProgressSyncTests|AppUITests|OPDSRefreshTests"`
Expected: PASS.
Hand-mutate: reverse the flush order in `runPendingProgressSync` (sync progress before marks) or remove `204` cleanup in `prepareTaiyakuReader` and confirm `ReadUnreadMarksTests` fails, then revert.
Commit: `git commit -m "Sync read/unread marks through /api/library/marks and update iOS views"`

---

### Task 4: UI Formatter/Selector Tests, Simulator Build, Full Gate & `docs/status.md` Closeout

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppUITests.swift:3768-3840`
- Modify: `docs/status.md` (close O915 row, update closed list and open-item counts per `AGENTS.md`)

**Interfaces:**
- Consumes: `VolumeProgressFormatter`, `SeriesVolumeSelector` (Task 3), full `TaiyakuKit` package.

- [ ] **Step 1: Add unit tests for `VolumeProgressFormatter` and `SeriesVolumeSelector` with `serverReadState`**

In `Tests/AppUITests/AppUITests.swift` (next to `testVolumeProgressFormatter` at line 3768):
- Add assertions / test `testVolumeProgressFormatterAndSelectorRespectServerReadState`:
  - `Volume(progress: nil, serverReadState: .finished)` → `progressFraction == 1.0`, `seriesVolumeSubtitle == "Completed"`, excluded from `SeriesVolumeSelector.unreadVolumes(in:)`.
  - `SeriesVolumeSelector.nextReadableVolume(in:)` skips server-finished Vol 1, prefers server-in-progress Vol 3 (`progress: nil, serverReadState: .inProgress`) over unread Vol 2 (`serverReadState: .unread`), and falls back to first unread when none are in progress, then `volumes.first` when all are finished.
  - `Volume(progress: nil, serverReadState: .inProgress)` has `!isFinished && canMarkUnread` (both menu items shown); `Volume(progress: nil, serverReadState: .unread)` has `!isFinished && !canMarkUnread` (only "Mark as Read").

- [ ] **Step 2: Run full SwiftPM test suite (including loopback tests) and iOS Simulator build**

Run:
1. `swift test --package-path clients/ios/Packages/TaiyakuKit` (with loopback tests enabled — do NOT set `TAIYAKU_SKIP_LOOPBACK_TESTS=1`).
2. `xcodegen generate` in `clients/ios` (if needed) and `xcodebuild build -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO` (verifying `#if canImport(UIKit)` views `LibraryView.swift` and `SeriesDetailView.swift` compile with zero warnings/errors).
Expected: All SwiftPM tests pass and Simulator build succeeds.

- [ ] **Step 3: Run full repository gate and real-library smoke check**

Run:
1. `scripts/check-all.sh` (redirecting full log to scratch, inspecting summary + quoting final line `all green` or `all green, except NOT MEASURED: ...`).
2. Real-library smoke check against `taiyaku serve`: verify `GET /api/library/series` and `GET /api/library/series/{id}` return `finished`, web Mark as Read/Unread reflects in iOS series detail & "Download Unread", and iOS Mark as Unread calls `POST /api/library/marks` clearing Continue Reading on web.

- [ ] **Step 4: Update `docs/status.md` to close O915 and commit**

Per `AGENTS.md`:
- Rewrite O915's row to `[x]` summarizing what was done on both server and iOS and any remaining notes.
- Add `O915` to the `"are now closed ... leaving"` sentence and decrement both open-item counts (in that sentence and under `"What comes next"`).
- Re-run `scripts/status-test-count.mjs` and `scripts/check-comments.mjs` (or full `scripts/check-all.sh`) after editing `docs/status.md`.
- Commit: `git commit -m "Add UI selector tests and close O915 in docs/status.md"`
