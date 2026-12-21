# iOS Per-Item & Multi-Select Deletion for Local Imports Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Allow iOS users to delete locally imported `.cbz`/`.epub` files one at a time or via multi-selection from both **Sources** and the **Local Imports** library (`LibraryView` and `SeriesDetailView`), routed through one shared deletion implementation.

**Architecture:** `CatalogStore.deleteLocalVolumes` and `DirectionStore.removeTargets` handle atomic SQLite cleanup, series↔book demotion, and local direction cleanup. `AppEnvironment.deleteLocalImports(volumeIDs:seriesIDs:)` orchestrates validation, active-import guarding, empty-source delegation to `deleteSource`, safe `<token>/` disk cleanup, cache/session/report cleanup, and store reload. Three `#if canImport(UIKit)` views (`LocalImportsManagementView` pushed from `SourcesView`, `LibraryView`, and `SeriesDetailView`) tailor single-item and multi-select controls to each location while sharing `LocalImportDeleteConfirmation`, `LocalImportInventory`, and `TaiyakuDeleteSelectedBar`.

**Tech Stack:** Swift 6 (`TaiyakuKit`), GRDB (`Storage`), SwiftUI + UIKit (`AppUI`, `TaiyakuDesign`), Swift Testing (`swift test` on macOS + `xcodebuild` for iOS Simulators).

**Spec:** [2026-12-20-ios-delete-local-imports-design.md](../specs/2026-12-20-ios-delete-local-imports-design.md)

## Global Constraints

- Say "directory", never "folder", in UI text, docs, and new code.
- No SQLite schema migration; operate on existing tables only.
- Never delete local files without an explicit confirmation alert wrapped in `.coordinatedChildModal`.
- Refuse local-import deletion while `isImportingLocalArchives == true` (throw `AppEnvironmentError.importInProgress` and disable delete/select UI controls).
- Never delete any file or directory outside `localImportsDirectory(for: localSource)` (must be a direct child `<token>/` directory).
- Use `TaiyakuDesign` primitives (`TaiyakuTheme`, `TaiyakuChromeMetrics`, `TaiyakuGlassButtonStyle`) matching `DownloadsView` and `SourcesView`; do not duplicate chrome styling.
- Keep cross-platform logic (`LocalImport.swift`, `AppRouter.swift`, `DirectionCoordinator.swift`, `Storage/*`) compiling and testable on macOS (`swift test`), gating UIKit/SwiftUI views with `#if canImport(UIKit)`.
- Comments explain *why* (invariants/reasons), never history or PR stories (`scripts/check-comments.mjs`).

## Review Focus

1. **Missing on-disk files or out-of-bounds paths on delete:** If an import's `<token>/` directory or archive is already missing on disk, SQLite cleanup still succeeds without throwing `ENOENT`; if an `edition.remoteURL` points outside `localImportsDirectory(for: source)`, that external path is never removed (pinned in Task 2).
2. **Mixed-source IDs passed to `deleteLocalImports`:** Passing a Taiyaku or OPDS series/volume ID alongside local IDs ignores the non-local IDs so remote catalog rows, downloads, and progress remain untouched (pinned in Task 1 and Task 2).
3. **2 → 1 demotion and re-import:** Deleting Vol. 1 from a 2-volume local series demotes the survivor to `.book` with `volumeNumber == 1`, updates `coverURL`, preserves `.localSeries(key)` direction override, and re-importing the deleted file promotes cleanly back to Vol. 1 & Vol. 2 with no duplicate volume numbers or false "Already in Local Imports" (pinned in Task 1 and Task 2).
4. **3 → 2 cover refresh with coverless middle volume:** Deleting Vol. 1 (the cover holder) from a 3-volume series where Vol. 2 has no cover and Vol. 3 has a cover updates `series.coverURL` to Vol. 3's cover, preserves `volumeNumber`s `2.0` and `3.0` and `series.updatedAt`, and assigns `4.0` to the next import (pinned in Task 1 and Task 2).
5. **Selective `localImportReport`, `activeReaderSession`, and `selectedLibraryScope` updates:** Deleting an unrelated older import preserves `localImportReport` and an unrelated `activeReaderSession`; deleting a file named in `localImportReport` clears the report; deleting the volume open in `activeReaderSession` dismisses it; deleting the last local import removes the empty source and resets `selectedLibraryScope` from `.source(localSource.id)` to `.all` (pinned in Task 2).

---

### Task 1: Storage-Layer Local Volume & Direction Cleanup

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/CatalogStore.swift:89-135`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/DirectionStore.swift:565-592`
- Test: Create `clients/ios/Packages/TaiyakuKit/Tests/StorageTests/LocalImportDeletionStorageTests.swift`

**Interfaces:**
- Consumes: Existing `CatalogStore`, `DirectionStore`, `DatabaseManager`, `DirectionScope`, `DirectionTarget`, `Series`, `Volume`, `Edition`, `ReadingProgress`
- Produces:
  - `public struct LocalVolumeDeletionResult: Sendable, Equatable` in `Storage`:
    - `public let deletedVolumeIDs: Set<String>`
    - `public let deletedSeriesIDs: Set<String>`
    - `public let demotedSeriesIDs: Set<String>`
    - `public let removedFileURLs: [URL]` (all `edition.remoteURL` and `volume.coverURL` values from deleted volumes)
    - `public let remainingSourceVolumeCount: Int`
  - `CatalogStore.deleteLocalVolumes(sourceID: String, volumeIDs: Set<String>) throws -> LocalVolumeDeletionResult`
  - `DirectionStore.removeTargets(_ targets: Set<DirectionTarget>, in scope: DirectionScope) throws`

- [ ] **Step 1: Write failing tests in `LocalImportDeletionStorageTests.swift`**

Create `clients/ios/Packages/TaiyakuKit/Tests/StorageTests/LocalImportDeletionStorageTests.swift` covering:
1. `testDeleteStandaloneVolumeRemovesSeriesAndNonCascadingRows`: inserts a `.local` source with 2 standalone `.book` series, saves `reading_progress`, `regroup_breakpoints`, `landscape_pages`, `downloads`, and `taiyaku_book_cache` rows on both; calls `deleteLocalVolumes(sourceID: localID, volumeIDs: [vol1.id])`; asserts `deletedVolumeIDs == [vol1.id]`, `deletedSeriesIDs == [series1.id]`, `demotedSeriesIDs.isEmpty`, `remainingSourceVolumeCount == 1`, `removedFileURLs` contains `vol1`'s archive and cover URLs, all non-cascading rows for `vol1` are gone while `vol2` and its rows remain intact.
2. `testDeleteFromTwoVolumeSeriesDemotesSurvivorToBookAndResetsVolumeNumber`: inserts a 2-volume `.series` (Vol. 1 with cover1, Vol. 2 with cover2 and completed progress, fixed `updatedAt`); deletes Vol. 1; asserts `deletedSeriesIDs.isEmpty`, `demotedSeriesIDs == [series.id]`, fetched `Series` has `itemKind == .book`, `volumeCount == 1`, `unreadCount == 0`, `standaloneVolumeID == vol2.id`, `coverURL == cover2`, unchanged `updatedAt`, and fetched `vol2` has `volumeNumber == 1`.
3. `testDeleteCoverHolderFromThreeVolumeSeriesFallsBackToNextCoveredVolume`: inserts a 3-volume `.series` (Vol. 1 cover1, Vol. 2 nil cover, Vol. 3 cover3, `volumeNumber`s `1, 2, 3`, fixed `updatedAt`); deletes Vol. 1; asserts `demotedSeriesIDs.isEmpty`, `series.itemKind == .series`, `series.volumeCount == 2`, `series.standaloneVolumeID == nil`, `series.coverURL == cover3`, `series.updatedAt` unchanged, and remaining volumes keep `volumeNumber`s `2` and `3`.
4. `testDeleteLocalVolumesIgnoresNonLocalSource`: inserts a `.taiyaku` source with 1 volume; calls `deleteLocalVolumes(sourceID: taiyaku.id, volumeIDs: [vol.id])`; asserts empty result (`deletedVolumeIDs.isEmpty`) and volume still exists.
5. `testDirectionStoreRemoveTargetsDeletesOnlyRequestedLocalTargets`: writes `.localSource`, `.localSeries("a")`, `.localSeries("b")`, `.localTitle("t1")` in `.local(sourceID: s)`; calls `removeTargets([.localSeries("a"), .localTitle("t1")], in: .local(sourceID: s))`; asserts `.localSource` and `.localSeries("b")` remain while `.localSeries("a")` and `.localTitle("t1")` are deleted.

- [ ] **Step 2: Run tests to verify failure**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter LocalImportDeletionStorageTests`
Expected: FAIL (compile error: `deleteLocalVolumes` / `removeTargets` undefined).

- [ ] **Step 3: Implement `LocalVolumeDeletionResult` and `CatalogStore.deleteLocalVolumes(sourceID:volumeIDs:)`**

In `clients/ios/Packages/TaiyakuKit/Sources/Storage/CatalogStore.swift`:
- Define `public struct LocalVolumeDeletionResult: Sendable, Equatable`.
- Implement `public func deleteLocalVolumes(sourceID: String, volumeIDs: Set<String>) throws -> LocalVolumeDeletionResult` inside a single `database.dbQueue.write` transaction:
  - Return empty result immediately if `volumeIDs.isEmpty`.
  - Verify `SELECT kind FROM sources WHERE id = ?` equals `SourceKind.local.rawValue`; if not, return empty result.
  - Resolve existing volume rows matching `sourceID = ? AND id IN (...)` to get exact `deletedVolumeIDs`, their `seriesID`s, their `coverURL`s, and their editions' `remoteURL`s. If none match, return empty result with current source volume count.
  - Delete volume-scoped rows for `deletedVolumeIDs` from `reading_progress`, `regroup_breakpoints`, `landscape_pages`, `position_known_saves`, `position_known_clears`, `pending_position_offers`, `taiyaku_edition_layouts`, `pending_library_marks`, `taiyaku_work_details`, `companion_editions`, `taiyaku_book_cache`, and `downloads`.
  - Delete from `volumes` where `sourceID = ? AND id IN (...)` (cascades to `editions`).
  - For each affected `seriesID`, query remaining volumes ordered by `COALESCE(volumeNumber, 1e18) ASC, id ASC` joined/checked against `reading_progress` completion:
    - `0` remaining → `DELETE FROM series WHERE id = ?`, add to `deletedSeriesIDs`.
    - `1` remaining → `UPDATE volumes SET volumeNumber = 1 WHERE id = ?`; `UPDATE series SET itemKind = 'book', volumeCount = 1, unreadCount = ?, standaloneVolumeID = ?, coverURL = ?, author = COALESCE(?, author) WHERE id = ?` (preserving `updatedAt`); add to `demotedSeriesIDs`.
    - `2+` remaining → compute `unreadCount` and keep existing `series.coverURL` only if it is non-nil and not in the deleted volumes' cover URLs, otherwise pick the first remaining volume's non-nil `coverURL`; `UPDATE series SET itemKind = 'series', volumeCount = ?, unreadCount = ?, standaloneVolumeID = NULL, coverURL = ? WHERE id = ?` (preserving `updatedAt` and remaining `volumeNumber`s).
  - Query remaining `COUNT(*)` from `volumes WHERE sourceID = ?` and return `LocalVolumeDeletionResult`.

- [ ] **Step 4: Implement `DirectionStore.removeTargets(_:in:)`**

In `clients/ios/Packages/TaiyakuKit/Sources/Storage/DirectionStore.swift`:
- Add `public func removeTargets(_ targets: Set<DirectionTarget>, in scope: DirectionScope) throws`:
  - Return immediately if `targets.isEmpty`.
  - Only operates on `.local` scopes (guard `case .local = scope` else throw `DirectionStoreError.invalidScopeForSnapshot` or ignore — guard `case .local = scope` and delete matching `(scopeKey, targetKey)` rows from `direction_clean_choices` in one write transaction).

- [ ] **Step 5: Run tests to verify pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter LocalImportDeletionStorageTests`
Expected: PASS (all 5 tests green).

- [ ] **Step 6: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/Storage/CatalogStore.swift \
  clients/ios/Packages/TaiyakuKit/Sources/Storage/DirectionStore.swift \
  clients/ios/Packages/TaiyakuKit/Tests/StorageTests/LocalImportDeletionStorageTests.swift
git commit -m "Add storage support for per-item local import deletion"
```

---

### Task 2: Shared Domain Layer (`AppEnvironment.deleteLocalImports`, `DirectionCoordinator`, `LocalImport` Models & Inventory)

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/DirectionCoordinator.swift:285-315`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/LocalImport.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift:3570-3665` (and add deletion/inventory methods nearby)
- Test: Create `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/LocalImportDeletionTests.swift`

**Interfaces:**
- Consumes: `CatalogStore.deleteLocalVolumes(sourceID:volumeIDs:)`, `DirectionStore.removeTargets(_:in:)`, `DirectionIdentity`, `AppEnvironment.deleteSource(_:)`, `AppEnvironment.reloadFromStore()`
- Produces:
  - `DirectionCoordinator.removeLocalTargets(_ targets: Set<DirectionTarget>, forSourceID sourceID: String)`
  - In `LocalImport.swift` (cross-platform, no `#if canImport(UIKit)`):
    - `public struct LocalImportDeletionResult: Sendable, Equatable` (`deletedVolumeIDs`, `deletedSeriesIDs`, `demotedSeriesIDs`, `deletedSourceID`)
    - `public enum LocalImportDeleteConfirmation: Sendable, Equatable`:
      - `.volume(id: String, title: String)`
      - `.series(id: String, title: String, fileCount: Int)`
      - `.selectedVolumes(ids: [String])`
      - `.selectedSeries(ids: [String], fileCount: Int)`
      - Properties: `var title: String`, `var message: String`, `var actionTitle: String` (exact spec copy)
    - `public struct LocalImportItem: Identifiable, Sendable, Equatable` (`id: String` = `volume.id`, `volume: Volume`, `series: Series`, `byteSize: Int64`)
    - `public struct LocalImportSeriesGroup: Identifiable, Sendable, Equatable` (`id: String` = `series.id`, `series: Series`, `items: [LocalImportItem]`, `totalBytes: Int64`)
    - `public struct LocalImportInventory: Sendable, Equatable`:
      - `public let seriesGroups: [LocalImportSeriesGroup]` (multi-volume series, `items.count >= 2`)
      - `public let standaloneItems: [LocalImportItem]` (single-volume `.book` imports)
      - `public let totalVolumeCount: Int`
      - `public let totalBytes: Int64`
      - `public var allVolumeIDs: [String]`
      - `public var isEmpty: Bool`
      - `public static func build(series: [Series], volumesBySeriesID: [String: [Volume]], byteSize: (Volume) -> Int64) -> LocalImportInventory`
  - On `AppEnvironment`:
    - `@discardableResult public func deleteLocalImports(volumeIDs: Set<String> = [], seriesIDs: Set<String> = []) throws -> LocalImportDeletionResult`
    - `public func loadLocalImportInventory(forSourceID sourceID: String) async -> LocalImportInventory`
    - `public func localImportItemCount(forSourceID sourceID: String) -> Int`
    - Updated `importLocalArchive`: assigns `volumeNumber: max(Double(existingVolumes.count), existingVolumes.compactMap(\.volumeNumber).max() ?? 0) + 1`.

- [ ] **Step 1: Write failing tests in `LocalImportDeletionTests.swift`**

Create `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/LocalImportDeletionTests.swift` covering:
1. `testDeleteSingleStandaloneRemovesDiskDirectoryRowsAndAllowsCleanReimport`: imports 2 comics (`a.cbz`, `b.cbz`), deletes `a`'s volume via `deleteLocalImports(volumeIDs:)`; asserts `a`'s `<token>/` directory is gone while `b` remains, `localSource` still exists, `env.series.map(\.title) == ["b"]`; re-imports `a.cbz` and asserts `report.importedCount == 1` and `report.alreadyImported.isEmpty`.
2. `testDeleteLastLocalImportRemovesEmptySourceAndResetsSelectedScope`: imports 1 comic, sets `env.selectedLibraryScope = .source(localSource.id)`, deletes it via `deleteLocalImports(volumeIDs:)`; asserts `result.deletedSourceID == localSource.id`, `env.sources.isEmpty`, `LocalLibrary/<sourceID>` is deleted on disk, and `env.selectedLibraryScope == .all`.
3. `testDeleteMultiSelectMixedSeriesAndVolumes`: imports 2 files into grouped series `S` + 2 standalone comics `X`, `Y`; calls `deleteLocalImports(volumeIDs: [xVolID], seriesIDs: [sSeriesID])`; asserts `deletedVolumeIDs.count == 3`, `deletedSeriesIDs == [sSeriesID, xSeriesID]`, only `Y` remains on disk and in `env.series`.
4. `testDeleteVolumeFromTwoVolumeSeriesDemotesKeepsDirectionAndReimportDoesNotCollide`: imports 2 distinct comics named `twin.cbz` (Vol. 1, Vol. 2) so they group into `.series`, sets a `.localSeries` direction override to `.ltr`, deletes Vol. 1; asserts survivor demotes to `.book` with `volumeNumber == 1`, `.localSeries` direction choice is still `.ltr`; re-imports Vol. 1 and asserts series re-promotes to `.series` with distinct `volumeNumber`s `[1.0, 2.0]`.
5. `testDeleteVolumeFromThreeVolumeSeriesPreservesNumbersAndNextImportUsesMaxPlusOne`: imports 3 distinct comics named `tri.cbz` (Vol. 1, Vol. 2, Vol. 3), deletes Vol. 1; asserts remaining volumes have `volumeNumber`s `[2.0, 3.0]`; imports a 4th distinct comic named `tri.cbz` and asserts its `volumeNumber == 4.0` (no duplicate `3.0`).
6. `testDeleteWholeSeriesClearsDirectionOverride`: imports 2 comics (`dir.cbz`, `other.cbz`), sets `.localSeries` direction override on `dir`, deletes `dir` via `deleteLocalImports(seriesIDs:)`; asserts `directionStore.choices(in: .local(sourceID:))` no longer contains `dir`'s `.localSeries` key.
7. `testDeleteRefusedWhileImportInProgress`: simulates `isImportingLocalArchives` active (via an in-flight import or test hook) and asserts `deleteLocalImports` throws `AppEnvironmentError.importInProgress` without deleting rows or files.
8. `testDeleteIgnoresNonLocalIDsAndMissingFilesAndNeverDeletesOutsideLocalDirectory`:
   - Adds a Taiyaku source + series/volume alongside a local import; passes both local and Taiyaku IDs to `deleteLocalImports`; asserts Taiyaku source/series/volume untouched.
   - Removes a local import's archive file manually before calling `deleteLocalImports`; asserts deletion succeeds without throwing.
   - Plants an external temp file referenced by a tampered `edition.remoteURL` outside `localImportsDirectory`; asserts `deleteLocalImports` deletes the SQLite row and does NOT delete the external file or its parent directory.
9. `testLocalImportReportAndActiveReaderSessionSelectiveCleanup`:
   - Imports `old.cbz`, then imports `new.cbz` (so `localImportReport` names only `new.cbz`); deletes `old.cbz` while `activeReaderSession` is open on `new.cbz`; asserts `localImportReport != nil` and `activeReaderSession != nil`.
   - Then deletes `new.cbz`; asserts `localImportReport == nil` and `activeReaderSession == nil`.
10. `testLocalImportInventoryGroupingAndConfirmationCopy`:
    - Verifies `LocalImportInventory.build` separates 2+ volume series into `seriesGroups` and 1-volume books into `standaloneItems` with exact byte totals.
    - Verifies `LocalImportDeleteConfirmation` title/message copy for `.volume`, `.series`, `.selectedVolumes` (1 vs N), and `.selectedSeries` (when `fileCount == ids.count` vs `fileCount > ids.count`).

- [ ] **Step 2: Run tests to verify failure**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter LocalImportDeletionTests`
Expected: FAIL (compile error: `deleteLocalImports` / `LocalImportInventory` / `LocalImportDeleteConfirmation` undefined).

- [ ] **Step 3: Implement `DirectionCoordinator.removeLocalTargets`**

In `clients/ios/Packages/TaiyakuKit/Sources/AppUI/DirectionCoordinator.swift`:
- Add `public func removeLocalTargets(_ targets: Set<DirectionTarget>, forSourceID sourceID: String)` that returns immediately if `targets.isEmpty`, calls `try? store.removeTargets(targets, in: .local(sourceID: sourceID))`, calls `clearCachedChoices(forSourceID: sourceID)`, and calls `bumpRevision()`.

- [ ] **Step 4: Add `LocalImportDeletionResult`, `LocalImportDeleteConfirmation`, and `LocalImportInventory` to `LocalImport.swift`**

In `clients/ios/Packages/TaiyakuKit/Sources/AppUI/LocalImport.swift`:
- Implement `LocalImportDeletionResult`, `LocalImportDeleteConfirmation` (exact alert copy from spec), `LocalImportItem`, `LocalImportSeriesGroup`, and `LocalImportInventory.build(...)`.
- Add `nonisolated static func directoryByteSize(at directory: URL) -> Int64` summing regular file sizes inside a volume's `<token>/` directory (bounded, safe on missing directories).

- [ ] **Step 5: Implement `AppEnvironment.deleteLocalImports`, `loadLocalImportInventory`, and monotonic `volumeNumber` in `AppRouter.swift`**

In `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift`:
- In `importLocalArchive` (around line 3621): replace `Double(existingVolumes.count + 1)` with `max(Double(existingVolumes.count), existingVolumes.compactMap(\.volumeNumber).max() ?? 0) + 1`.
- Implement `deleteLocalImports(volumeIDs:seriesIDs:)`:
  1. `guard !isImportingLocalArchives else { throw AppEnvironmentError.importInProgress }`
  2. Find local source (`sources.first { $0.kind == .local }`); if none, return empty `LocalImportDeletionResult`.
  3. Fetch all volumes belonging to `localSource.id` from `catalogStore`; filter target set to volumes whose `id` is in `volumeIDs` OR whose `seriesID` is in `seriesIDs`. If empty, return empty result.
  4. If target set count equals total local volume count: capture deleted volume/series IDs, dismiss `activeReaderSession` if its `volume.id` or `volumeIDReachedInReader` is in deleted IDs, call `try deleteSource(localSource)`, and return `LocalImportDeletionResult(..., deletedSourceID: localSource.id)`.
  5. Otherwise (partial deletion):
     - Call `let storeResult = try catalogStore.deleteLocalVolumes(sourceID: localSource.id, volumeIDs: targetVolumeIDs)`.
     - Build direction targets to remove: `.localTitle(volumeID)` for every deleted volume + `DirectionIdentity` target for every `seriesID` in `storeResult.deletedSeriesIDs`; call `directionCoordinator.removeLocalTargets(targets, forSourceID: localSource.id)`.
     - Compute safe per-import directories to remove: for each deleted volume, gather `localImportsDirectory(for: localSource).appendingPathComponent(token)` (from `:vol:<token>`) and parent directories of `storeResult.removedFileURLs`; only remove a candidate `dir` when `dir.standardizedFileURL.deletingLastPathComponent().path == localImportsDirectory(for: localSource).standardizedFileURL.path` (direct child boundary check). Remove best-effort with `FileManager.default.removeItem`.
     - Dismiss `activeReaderSession` if its `volume.id` or `volumeIDReachedInReader` is in `storeResult.deletedVolumeIDs`.
     - Clear `bookProgressRevisions`, unpin `bookCacheStore` for `"default"` edition, remove any defensive EPUB cache files (`cachedEPUBURL` + meta), call `coverCache.removeEntries(forSourceID: localSource.id)`, prune `storeResult.deletedSeriesIDs` and `storeResult.demotedSeriesIDs` from `cachedStandaloneVolumesBySeriesID` and `storeResult.deletedSeriesIDs` from `cachedMediaKindsBySeriesID`.
     - Call `reloadFromStore()` and return `LocalImportDeletionResult`.
- Also guard `deleteSource(_:)` when `source.kind == .local && isImportingLocalArchives` by throwing `AppEnvironmentError.importInProgress` so source-level delete cannot race with an active import either.
- Implement `loadLocalImportInventory(forSourceID:)` and `localImportItemCount(forSourceID:)`.

- [ ] **Step 6: Run tests to verify pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter 'LocalImportDeletionTests|LocalImportTests|DirectionIdentityTests'`
Expected: PASS (all tests green, no regressions in existing local import or direction tests).

- [ ] **Step 7: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/AppUI/DirectionCoordinator.swift \
  clients/ios/Packages/TaiyakuKit/Sources/AppUI/LocalImport.swift \
  clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift \
  clients/ios/Packages/TaiyakuKit/Tests/AppUITests/LocalImportDeletionTests.swift
git commit -m "Implement shared local import deletion and inventory logic"
```

---

### Task 3: Sources Menu Management Screen (`LocalImportsManagementView` + `SourcesView` + Shared Delete Bar)

**Files:**
- Create: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/LocalImportsManagementView.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/SourcesView.swift:150-165, 295-360`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/DownloadsView.swift:286-325` (reuse shared `TaiyakuDeleteSelectedBar`)

**Interfaces:**
- Consumes: `AppEnvironment.deleteLocalImports(volumeIDs:seriesIDs:)`, `AppEnvironment.loadLocalImportInventory(forSourceID:)`, `AppEnvironment.localImportItemCount(forSourceID:)`, `LocalImportInventory`, `LocalImportDeleteConfirmation`
- Produces:
  - `TaiyakuDeleteSelectedBar` (`#if canImport(UIKit)` internal SwiftUI view reused by `DownloadsView`, `LocalImportsManagementView`, `LibraryView`, and `SeriesDetailView`)
  - `LocalImportsManagementView(source: Source)` (`#if canImport(UIKit)` public SwiftUI view)

- [ ] **Step 1: Create `LocalImportsManagementView.swift` with `TaiyakuDeleteSelectedBar`**

Create `clients/ios/Packages/TaiyakuKit/Sources/AppUI/LocalImportsManagementView.swift` (wrapped in `#if canImport(UIKit)`):
- Define `struct TaiyakuDeleteSelectedBar: View` accepting `selectedCount: Int`, `isDisabled: Bool`, `onDelete: () -> Void` using the exact floating layout and styling from `DownloadsView.swift:288-323` (`TaiyakuChromeMetrics`, `.taiyakuGlassButtonStyle(prominent: true)`, `.buttonBorderShape(.capsule)`, `.tint(.red)`, `.controlSize(.large)`).
- Implement `public struct LocalImportsManagementView: View`:
  - Loads `LocalImportInventory` via `.task(id: environment.dataVersion)`.
  - Auto-calls `dismiss()` via `.onChange(of: environment.sources)` (and after delete) if `environment.source(id: source.id) == nil`.
  - Renders `.insetGrouped` `List` with:
    1. `"Local Storage"` summary row (`totalVolumeCount` items + `TaiyakuFormatters.byteCount(inventory.totalBytes)`).
    2. One `Section` per `group` in `inventory.seriesGroups` with series title, total bytes, and (outside Select mode, disabled while importing) destructive **Delete All** header button.
    3. One `"Books & Comics"` `Section` when `!inventory.standaloneItems.isEmpty`.
  - Each row shows selection checkmark circle (in Select mode), `AuthenticatedCoverImage`, title, media badge (`CBZ` / `EPUB`), page count or author, and `TaiyakuFormatters.byteCount(item.byteSize)`.
  - Tapping a row outside Select mode calls `environment.openReader(volume: item.volume)`; in Select mode toggles `item.id` in `selectedVolumeIDs`.
  - Trailing `.swipeActions(edge: .trailing, allowsFullSwipe: false)` with destructive **Delete** (when `!isSelecting && !environment.isImportingLocalArchives`) + `.contextMenu` with **Read** and destructive **Delete** (suppressed in Select mode).
  - Toolbar: trailing **Select** / **Done** (disabled while `environment.isImportingLocalArchives`); leading **Select All** / **Deselect All** while selecting (`.navigationBarBackButtonHidden(isSelecting)` so leading action never collides with Back).
  - Bottom `.safeAreaInset(edge: .bottom)` showing `TaiyakuDeleteSelectedBar(selectedCount: selectedVolumeIDs.count, isDisabled: selectedVolumeIDs.isEmpty || environment.isImportingLocalArchives)` while `isSelecting && !inventory.isEmpty`.
  - `.alert` + `.coordinatedChildModal` driven by `pendingConfirmation: LocalImportDeleteConfirmation?`, calling `try environment.deleteLocalImports(...)` (and surfacing errors to `environment.lastErrorMessage`).

- [ ] **Step 2: Wire `SourcesView.swift` and reuse `TaiyakuDeleteSelectedBar` in `DownloadsView.swift`**

In `clients/ios/Packages/TaiyakuKit/Sources/AppUI/SourcesView.swift`:
- In `sourceRow(_ source:)` (next to the `.opds` `NavigationLink` around line 308): when `source.kind == .local`, add a `NavigationLink(value: source)` showing `Label("Manage Local Imports", systemImage: "list.bullet.rectangle")` (plus item count caption if `> 0`) in the same style as `"Browse OPDS Catalog"`.
- In `.navigationDestination(for: Source.self)`: if `source.kind == .local`, route to `LocalImportsManagementView(source: source)`; else if `let baseURL = source.baseURL`, route to `OPDSCatalogBrowserView(...)`.
- Disable `.local` source's context-menu and swipe **Delete** buttons while `environment.isImportingLocalArchives` is `true`.

In `clients/ios/Packages/TaiyakuKit/Sources/AppUI/DownloadsView.swift`:
- Replace the inline floating delete bar (lines 288-323) with `TaiyakuDeleteSelectedBar`.

- [ ] **Step 3: Verify macOS unit tests + iPhone Simulator build**

Run:
```bash
swift test --package-path clients/ios/Packages/TaiyakuKit
xcodegen generate --spec clients/ios/project.yml
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPhone 17 Pro' CODE_SIGNING_ALLOWED=NO build
```
Expected: `swift test` PASS and `xcodebuild` SUCCEEDED with 0 errors.

- [ ] **Step 4: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/AppUI/LocalImportsManagementView.swift \
  clients/ios/Packages/TaiyakuKit/Sources/AppUI/SourcesView.swift \
  clients/ios/Packages/TaiyakuKit/Sources/AppUI/DownloadsView.swift
git commit -m "Add Manage Local Imports screen in Sources"
```

---

### Task 4: Local Imports Library & Series Detail Deletion (`LibraryView` + `SeriesDetailView`)

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibraryView.swift:410-530, 640-715, 865-1035`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/SeriesDetailView.swift:40-155, 495-765`

**Interfaces:**
- Consumes: `AppEnvironment.deleteLocalImports(volumeIDs:seriesIDs:)`, `LocalImportDeleteConfirmation`, `TaiyakuDeleteSelectedBar`
- Produces: Single-item context-menu deletion and in-place Select-mode multi-deletion in `LibraryView` and `SeriesDetailView`.

- [ ] **Step 1: Add context-menu delete & Local Imports Select mode to `LibraryView.swift`**

In `clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibraryView.swift`:
- Add `@State` properties: `isSelectingLocalImports = false`, `selectedLocalSeriesIDs: Set<String> = []`, `pendingLocalDeleteConfirmation: LocalImportDeleteConfirmation?`, `localDeleteAlertModalID: UUID?`.
- Helper `private var isViewingLocalScope: Bool`: returns `true` iff `case .source(let id) = activeScope` and `environment.source(id: id)?.kind == .local`.
- **1-at-a-time context menus (work in `Local Imports`, `All Libraries`, and search results; suppressed while `isSelectingLocalImports`):**
  - In `standaloneBookContextMenu(for item:)`: when `environment.source(id: item.sourceID)?.kind == .local`, add a `Divider()` and destructive **Delete** button (disabled while `environment.isImportingLocalArchives`) setting `pendingLocalDeleteConfirmation = .volume(id: volume.id, title: item.title)` (or `.series(id: item.id, title: item.title, fileCount: 1)` if standalone volume is nil).
  - In `libraryTile(_ item:source:)` for `.series` items: when `environment.source(id: item.sourceID)?.kind == .local` and `!isSelectingLocalImports`, add `.contextMenu` with destructive **Delete Series** (disabled while importing) setting `pendingLocalDeleteConfirmation = .series(id: item.id, title: item.title, fileCount: max(1, item.volumeCount))`.
- **In-place Select mode (only when `isViewingLocalScope && snapshot != nil && !(snapshot?.filteredSeries.isEmpty ?? true)`):**
  - Toolbar trailing: when `isViewingLocalScope`, show **Select** / **Done** instead of the disabled Refresh button (disabled when no visible items or `environment.isImportingLocalArchives`).
  - Toolbar leading (while `isSelectingLocalImports`): show **Select All** / **Deselect All** targeting `snapshot.filteredSeries.map(\.id)`.
  - Hide `continueReadingSection` while `isSelectingLocalImports` so selection applies unambiguously to the grid.
  - In `libraryTile`: when `isSelectingLocalImports`, render as a `Button` toggling `item.id` in `selectedLocalSeriesIDs` with a top-trailing checkmark badge overlay (`checkmark.circle.fill` / `circle`) and accent border highlight on selected tiles, suppressing context menus.
  - Bottom `.safeAreaInset(edge: .bottom)`: show `TaiyakuDeleteSelectedBar(selectedCount: selectedLocalSeriesIDs.count, isDisabled: selectedLocalSeriesIDs.isEmpty || environment.isImportingLocalArchives)` when `isSelectingLocalImports` with total file count computed from the selected `Series` items (`max(1, $0.volumeCount)` summed), setting `pendingLocalDeleteConfirmation = .selectedSeries(ids: Array(selectedLocalSeriesIDs), fileCount: totalFiles)`.
  - `.alert` + `.coordinatedChildModal` executing `try environment.deleteLocalImports(...)`, clearing `selectedLocalSeriesIDs` and exiting `isSelectingLocalImports` on multi-select confirm.
  - State hygiene `.onChange`: exit Select mode & clear `selectedLocalSeriesIDs` when `activeScope` changes, when `request.query` becomes non-empty, or when `visibleSeriesIDs` becomes empty; prune `selectedLocalSeriesIDs` to `visibleSeriesIDs` when `selectedMediaFilter` or `dataVersion` changes.

- [ ] **Step 2: Add context-menu delete & Select mode to `SeriesDetailView.swift`**

In `clients/ios/Packages/TaiyakuKit/Sources/AppUI/SeriesDetailView.swift`:
- Add `@Environment(\.dismiss) private var dismiss` and `@State` properties: `isSelectingLocalVolumes = false`, `selectedLocalVolumeIDs: Set<String> = []`, `pendingLocalDeleteConfirmation: LocalImportDeleteConfirmation?`, `localDeleteAlertModalID: UUID?`.
- Helper `private var isLocalSource: Bool`: `environment.source(id: series.sourceID)?.kind == .local`.
- **1-at-a-time context menu:** In `volumeContextMenu(volume:editions:)`: when `isLocalSource`, add `Divider()` and destructive **Delete** button (disabled while importing) setting `pendingLocalDeleteConfirmation = .volume(id: volume.id, title: volume.title)`.
- **In-place Select mode (when `isLocalSource && !volumes.isEmpty`):**
  - Toolbar trailing: **Select** / **Done** button (disabled while importing), alongside `seriesDirectionMenu` when `!isSelectingLocalVolumes`; when `isSelectingLocalVolumes`, show **Select All** / **Deselect All** in toolbar (leading with `.navigationBarBackButtonHidden(isSelectingLocalVolumes)` so orientation stays clear).
  - In `volumeGridTile` and `volumeListRow`: when `isSelectingLocalVolumes`, tapping toggles `volume.id` in `selectedLocalVolumeIDs`, shows checkmark overlay (grid) or leading checkmark circle (list) + selected border highlight, and suppresses `.contextMenu`.
  - Bottom `.safeAreaInset(edge: .bottom)`: `TaiyakuDeleteSelectedBar(selectedCount: selectedLocalVolumeIDs.count, isDisabled: selectedLocalVolumeIDs.isEmpty || environment.isImportingLocalArchives)` setting `pendingLocalDeleteConfirmation = .selectedVolumes(ids: Array(selectedLocalVolumeIDs))`.
  - `.alert` + `.coordinatedChildModal` calling `let result = try environment.deleteLocalImports(volumeIDs: ...)`:
    - If `result.deletedSeriesIDs.contains(series.id) || result.deletedSourceID == series.sourceID`, call `dismiss()`.
    - Otherwise reload volumes cleanly (if demoted 2→1, stay on `SeriesDetailView` displaying the 1 remaining volume) and exit Select mode if it was a multi-select delete.
  - Also prune `selectedLocalVolumeIDs` against `volumes.map(\.id)` on reload, and exit Select mode if `volumes` becomes empty.

- [ ] **Step 3: Verify macOS unit tests + iPhone and iPad Simulator builds**

Run:
```bash
swift test --package-path clients/ios/Packages/TaiyakuKit
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPhone 17 Pro' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' CODE_SIGNING_ALLOWED=NO build
```
Expected: `swift test` PASS and both iPhone and iPad Simulator builds SUCCEEDED.

- [ ] **Step 4: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibraryView.swift \
  clients/ios/Packages/TaiyakuKit/Sources/AppUI/SeriesDetailView.swift
git commit -m "Add single and multi-select local import deletion in Library and Series Detail"
```

---

### Task 5: Documentation & Final Verification

**Files:**
- Modify: `clients/ios/README.md`

**Interfaces:**
- Consumes: Finished feature from Tasks 1–4.
- Produces: Updated iOS README documenting local import removal and verified test/build/comment-guard output.

- [ ] **Step 1: Update `clients/ios/README.md`**

Add a short **Local imports** section (or bullet under existing docs) describing:
- Removing local imports one at a time or via multi-selection from **Sources → Local Imports → Manage Local Imports** (list view with storage sizes, swipe-delete, **Delete All** per series, and **Select**) or directly in the **Local Imports** library and series detail (long-press **Delete** / **Delete Series**, plus **Select** in the toolbar).
- Removing all local imports at once via **Delete Source** in **Sources**, or automatically when the last local import is removed.
- Deleting a local import permanently removes the copied archive, reading progress, and (when a whole series is removed) its reading-direction override, allowing the file to be imported again cleanly later.
- Use "directory" (never "folder") if mentioning storage layout.

- [ ] **Step 2: Run full verification suite**

Run:
```bash
swift test --package-path clients/ios/Packages/TaiyakuKit
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPhone 17 Pro' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' CODE_SIGNING_ALLOWED=NO build
node scripts/check-comments.mjs main
```
Expected: All SwiftPM tests pass, both iPhone and iPad Simulator builds succeed, and `scripts/check-comments.mjs` reports zero violations. Also run `scripts/check-all.sh` before opening a PR (quoting its last line per `AGENTS.md`).

- [ ] **Step 3: Commit**

```bash
git add clients/ios/README.md
git commit -m "Document local import deletion in iOS README"
```
