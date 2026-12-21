# iOS Per-Item & Multi-Select Deletion for Local Imports

Locally imported `.cbz`, `.zip`, and `.epub` files live under the single **Local Imports** source on iOS, but today the only way to remove any imported archive is to delete the entire **Local Imports** source in **Sources**. Users need to remove local imports one at a time or by multiple selection from both **Sources** and the **Local Imports** library itself, with identical deletion semantics across every entry point.

## Goals, non-goals, and anti-goals

### Goals
- Remove local imports **one at a time** or via **multi-selection** from both the **Sources** screen and the **Local Imports** library (**Library** grid and **Series Detail**).
- Route every deletion surface through **one shared underlying implementation** (`AppEnvironment` + `CatalogStore` + `DirectionCoordinator`) so disk cleanup, SQLite updates, series demotion, empty-source cleanup, reading-direction cleanup, cache invalidation, and re-import behavior stay strictly consistent.
- Tailor each UI surface to its location: a storage-oriented management list pushed from **Sources**, and direct context-menu / cover-grid / volume-list selection inside the **Local Imports** library.

### Non-goals
- Moving local imports into the **Downloads** tab (Downloads remains for offline copies of remote Taiyaku/OPDS items).
- Renaming, re-grouping, or exporting local imports back to the Files app.
- Trash / undo recovery after deletion.

### Anti-goals
- Duplicating file-removal or SQLite cleanup logic across views.
- Deleting local files without an explicit confirmation alert (unlike remote downloads, local imports cannot be re-downloaded and deleting them removes reading progress).
- Allowing deletion to race with an active `importLocalArchives` operation.
- Leaving orphaned archive directories on disk or stale catalog/cover/direction rows behind.

## Constraints

- **On-disk layout:** Each local import lives in `LocalLibrary/<sanitizedSourceID>/<token>/` containing `default.cbz` or `default.epub` and optionally `cover.img`. `volume.id` is `"\(sourceID):vol:\(token)"`, `edition.remoteURL` is the archive's `file://` URL, and `volume.coverURL` is `cover.img` when present.
- **Series/book grouping:** Single-file imports are stored as `Series(itemKind: .book, volumeCount: 1, standaloneVolumeID: volumeID)`. Importing a second archive with the same normalized title/stem promotes the series to `itemKind = .series`, `volumeCount = N`, `standaloneVolumeID = nil` under `localSeriesID(sourceID:filenameStem:)`. Untitled archives use `"\(sourceID):standalone:\(token)"`.
- **No schema migration:** All required SQLite tables already exist (`sources`, `series`, `volumes`, `editions`, `reading_progress`, `regroup_breakpoints`, `landscape_pages`, `downloads`, `taiyaku_book_cache`, `direction_clean_choices`, etc.).
- **Conventions:** Use "directory" (never "folder") in UI text, docs, and new code; match existing `DownloadsView` / `SourcesView` chrome (`TaiyakuChromeMetrics`, `TaiyakuGlassButtonStyle`, `.coordinatedChildModal`).

## Approaches

1. **Shared deletion engine + location-tailored UI in Sources and Library (chosen).** Push a `Downloads`-style **Manage Local Imports** list from `SourcesView`, and add direct context-menu deletion plus in-place **Select** mode in `LibraryView` (when scoped to Local Imports) and `SeriesDetailView` (for local series). Both surfaces call the same `AppEnvironment` deletion API. Trades slightly more view code for native interactions tailored to each location.
2. **Shared management list opened from both Sources and Library (rejected).** Library multi-select would open the list screen via a "Manage" button instead of selecting covers directly in the grid. Rejected because multi-selecting inside the library should act directly on the covers already on screen.
3. **Inline local-import rows inside `SourcesView` (rejected).** Clutters the configured sources list once more than a few files are imported and collides with `SourcesView`'s `+` menu and source-level deletion.

## Shared underlying implementation

Every single-item and multi-select delete path calls one API on `AppEnvironment`:

```swift
public struct LocalImportDeletionResult: Sendable, Equatable {
    public let deletedVolumeIDs: Set<String>
    public let deletedSeriesIDs: Set<String>
    public let demotedSeriesIDs: Set<String>
    public let deletedSourceID: String?
}

@discardableResult
public func deleteLocalImports(
    volumeIDs: Set<String> = [],
    seriesIDs: Set<String> = []
) throws -> LocalImportDeletionResult
```

### Concurrency and validation
- **Active import guard:** If `isImportingLocalArchives` is `true`, throw `AppEnvironmentError.importInProgress` without modifying disk or SQLite. All delete and select-delete controls in the UI are disabled while `isImportingLocalArchives` is `true`.
- **Source scoping:** Resolve the `.local` source(s) and expand `seriesIDs` to their member volumes, unioned with `volumeIDs`. Filter strictly to volumes whose `source.kind == .local` (ignoring non-local or already-missing IDs so stale UI actions cannot touch Taiyaku or OPDS sources). If no local volumes match, return an empty `LocalImportDeletionResult` with no side effects.

### Empty-source rule
- Before modifying individual rows, check whether the resolved target set covers **all** remaining volumes in the `.local` source.
- **If the source becomes empty:** Delegate to `deleteSource(localSource)` so the empty **Local Imports** source, its entire `LocalLibrary/<sanitizedSourceID>/` directory, all database rows, caches, `localImportReport`, and all reading-direction scopes (`.localSource`, `.localSeries`, `.localTitle`) are removed through the existing source-deletion path. Also clear `activeReaderSession` if its open volume (or `volumeIDReachedInReader`) is in the deleted set. Return `deletedSourceID: localSource.id`.
  - Because `ensureLocalSource()` recreates the source on the next import, the app returns cleanly to its pre-import state without an empty "Local Imports" entry in Sources or the sidebar.
  - `reloadFromStore()`'s existing `reconcileSelectedLibraryScope()` automatically resets `selectedLibraryScope` from `.source(localSource.id)` to `.all` when the source disappears.

### Partial deletion (`CatalogStore.deleteLocalVolumes`)
When at least one local import remains after deletion:

1. **Single SQLite write transaction (`CatalogStore.deleteLocalVolumes(sourceID:volumeIDs:)`):**
   - Verify the source row exists and has `kind == .local`.
   - Record the affected `seriesID`s, the target volumes' `coverURL`s, and the target editions' `remoteURL`s (for on-disk cleanup after commit).
   - Delete volume-scoped rows from non-cascading tables (`reading_progress`, `regroup_breakpoints`, `landscape_pages`, `taiyaku_book_cache`, `downloads`, `pending_library_marks`, `position_known_saves`, `position_known_clears`, `pending_position_offers`, `taiyaku_edition_layouts`, `taiyaku_work_details`, `companion_editions`) for the deleted `volumeID`s.
   - Delete the target rows from `volumes` (foreign-key cascade deletes their `editions`).
   - Reconcile each affected `seriesID`:
     - Fetch remaining volumes ordered by `COALESCE(volumeNumber, 1e18) ASC, id ASC`, along with their completion status from `reading_progress`.
     - **0 remaining volumes:** Delete the `series` row and add `seriesID` to `deletedSeriesIDs`.
     - **1 remaining volume (2+ → 1 demotion):** Update the `series` row to `itemKind = .book`, `volumeCount = 1`, `standaloneVolumeID = remaining.id`, `unreadCount = remaining.isCompleted ? 0 : 1`, `coverURL = remaining.coverURL`, and `author = remaining.author ?? existingSeries.author`. Reset the single remaining volume's `volumeNumber = 1` *(designer call: prevents a later re-promotion from starting at Vol. 2 / Vol. 3)*. Record `seriesID` in `demotedSeriesIDs`.
     - **2+ remaining volumes:** Update `series` row to `itemKind = .series`, `volumeCount = remaining.count`, `standaloneVolumeID = nil`, `unreadCount = count of remaining volumes not completed`, and refresh `coverURL` to the first remaining volume's non-nil `coverURL` if the previous `series.coverURL` belonged to a deleted volume (or was `nil`). Preserve remaining volumes' existing `volumeNumber` values (no renumbering).
   - Preserve `series.updatedAt` on surviving series (so deleting a volume does not jump a series to the top of recency sorting).
   - **Future imports into a local series (`AppEnvironment.importLocalArchive`):** Assign `volumeNumber` as `max(Double(existingVolumes.count), existingVolumes.compactMap(\.volumeNumber).max() ?? 0) + 1` instead of `Double(existingVolumes.count + 1)` *(designer call: prevents duplicate volume numbers such as two "Vol. 2" entries after deleting an earlier volume from a multi-volume local series)*.

2. **Reading-direction cleanup (`DirectionStore` + `DirectionCoordinator`):**
   - Add a local-target removal method (`DirectionStore.removeTargets(_:in:)` / `DirectionCoordinator.removeLocalTargets(_:forSourceID:)`).
   - Remove `.localTitle(volumeID)` for every deleted `volumeID` (defensive fallback key).
   - For every completely deleted `seriesID` (`deletedSeriesIDs`), derive its target via `DirectionIdentity` (`.localSeries(key)` for `:series:<key>`, `.localTitle(key)` for `:standalone:<key>`) and remove it.
   - For surviving series — including a 2 → 1 demoted series, which keeps its `seriesID` — preserve the existing `.localSeries(key)` override so the surviving volume keeps its reading-direction choice.

3. **On-disk cleanup (after SQLite commit):**
   - For each deleted volume, derive its per-import directory (`LocalLibrary/<sanitizedSourceID>/<token>/` via the parent directory of `edition.remoteURL` and/or `volumeID`'s `:vol:<token>` suffix).
   - Safety boundary: remove a candidate directory **only** if its standardized path is a direct child of `localImportsDirectory(for: localSource)` (never delete `localImportsDirectory` itself or anything outside it).
   - Remove each matching `<token>/` directory best-effort (cleaning both `default.{cbz,epub}` and `cover.img`). Because SQLite commits first, a database failure never loses user files; if a file deletion fails, the catalog row is already gone and `ImportedCopyIndex` checks `catalogStore.fetchVolume` so re-importing the same file still succeeds.

4. **In-memory and cache cleanup:**
   - If `activeReaderSession` or `volumeIDReachedInReader` references a deleted volume, dismiss/clear `activeReaderSession = nil`.
   - Clear `bookProgressRevisions` and defensive sync memory for deleted `volumeID`s; unpin/evict any `bookCacheStore` / EPUB cache entries for deleted volumes.
   - Clear in-memory cover cache entries for `localSource.id` (`coverCache.removeEntries(forSourceID: localSource.id)`) so updated series covers reload cleanly from disk.
   - Synchronously prune `deletedSeriesIDs` and `demotedSeriesIDs` from `cachedStandaloneVolumesBySeriesID` and `deletedSeriesIDs` from `cachedMediaKindsBySeriesID` to avoid stale-tile flicker before the async metadata reload finishes.
   - Call `reloadFromStore()`, which bumps `dataVersion` (invalidating `LibrarySearch` and triggering metadata reload), refreshes `series` and `continueReading`, and automatically clears `localImportReport` if `localImportReport?.isCurrent == false`.

### Local import inventory helper (for Sources management list & byte counts)
- Add a lightweight read helper (in `AppUI` / `AppEnvironment`) that loads local volumes grouped by series along with per-volume on-disk byte sizes (sum of files inside each volume's `<token>/` directory, computed off the main actor) and total byte size, so `SourcesView` and `LocalImportsManagementView` share consistent grouping and storage reporting.

## UI surfaces

### 1. Sources menu (`SourcesView` + `LocalImportsManagementView`)
- **Entry point in `SourcesView`:**
  - Under the `Local Imports` row, show a `NavigationLink(value: source)` labelled **Manage Local Imports** (matching OPDS's **Browse OPDS Catalog** link in style and placement), plus a concise subtitle/caption showing item count when available.
  - Keep existing swipe-delete and context-menu **Delete Source** on the `Local Imports` row for wiping the entire source in one step (disabled while `isImportingLocalArchives` is `true`).
  - Extend `.navigationDestination(for: Source.self)` so `source.kind == .local` pushes `LocalImportsManagementView(source: source)` (while `.opds` continues pushing `OPDSCatalogBrowserView`).
- **`LocalImportsManagementView`:**
  - Modeled after `DownloadsView` (`.insetGrouped` `List`, navigation title `"Local Imports"`).
  - **Storage summary section** at top: `"Local Storage"` label with item count and total formatted byte size (`TaiyakuFormatters.byteCount`).
  - **Grouping:**
    - Multi-volume local series each get their own `Section` whose header displays the series title, total size, and (outside Select mode) a destructive **Delete All** button.
    - Standalone single-file local imports (1-volume `.book` items) are collected in a single `"Books & Comics"` section (no redundant per-file headers).
  - **Row layout:** Selection circle when in Select mode, cover thumbnail, title, media badge (`CBZ` / `EPUB`), page count (for comics) or author (for books), and file size.
    - Tapping a row outside Select mode opens the reader for that volume.
    - Tapping a row in Select mode toggles its `volume.id` in `selectedVolumeIDs`.
  - **1-at-a-time removal:** Trailing `.swipeActions(edge: .trailing, allowsFullSwipe: false)` with destructive **Delete** button (disabled in Select mode and while importing) + long-press context menu with **Read** and destructive **Delete**. Both open the confirmation alert.
  - **Multi-select removal:**
    - Trailing toolbar button: **Select** / **Done** (disabled while `isImportingLocalArchives` is `true`).
    - Leading toolbar button while selecting: **Select All** / **Deselect All**.
    - Floating bottom bar (`.safeAreaInset(edge: .bottom)` matching `DownloadsView` metrics and `.taiyakuGlassButtonStyle(prominent: true)` + `.tint(.red)`): **Delete Selected (N)** button → opens confirmation alert.
  - **Auto-pop on empty:** When all local imports are deleted (so the local source is removed), dismiss `LocalImportsManagementView` back to `SourcesView`.

### 2. Local Imports library (`LibraryView`)
- **1-at-a-time removal (context menus):**
  - On standalone `.book` tiles (`standaloneBookContextMenu`): when `source.kind == .local`, add a destructive **Delete** action (after a divider) that triggers the confirmation alert and calls `deleteLocalImports(volumeIDs: [volume.id])` (or `seriesIDs: [item.id]`). Works in `Local Imports`, `All Libraries`, and search results.
  - On `.series` tiles in `libraryTile`: when `source.kind == .local`, attach a `.contextMenu` with a destructive **Delete Series** action (and **Open Series** if helpful) that triggers the confirmation alert and calls `deleteLocalImports(seriesIDs: [item.id])`. Works in `Local Imports`, `All Libraries`, and search results.
- **Multi-select removal (Local Imports scope only):**
  - Available when `activeScope` is `.source(sourceID)` where `source.kind == .local`, there is at least one visible item, and the user is not actively searching (`request.query.isEmpty`).
  - **Toolbar:** When in the Local Imports scope, replace the disabled Refresh button with a **Select** / **Done** button (disabled while `isImportingLocalArchives` is `true`). While selecting, show **Select All** / **Deselect All** on the leading toolbar edge (on compact widths where there is no back button; on iPad regular width beside the sidebar toggle, matching `DownloadsView` toolbar placement).
  - **Grid tile behavior in Select mode:**
    - Tapping any tile toggles `item.id` in `selectedSeriesIDs` instead of opening the reader or navigating into `SeriesDetailView`.
    - Suppress context menus while selecting.
    - Render a clear selection indicator overlay on each tile (matching iOS Photos/Files checkmark badge in the top-trailing corner, dimmed border/highlight when selected).
    - Continue Reading shelf is hidden or non-interactive during Select mode so selection unambiguously applies to the visible grid items.
  - **Floating bottom action bar:** Same `.safeAreaInset(edge: .bottom)` red capsule **Delete Selected (N)** bar as `DownloadsView`, opening the confirmation alert and calling `deleteLocalImports(seriesIDs: selectedSeriesIDs)`.
  - **State hygiene:** Automatically exit Select mode and clear `selectedSeriesIDs` if `activeScope` changes, search begins, `selectedMediaFilter` changes (or prune `selectedSeriesIDs` to visible items when `selectedMediaFilter` changes — pruning to currently visible items on filter change, and exiting when visible items become empty or scope/search changes).

### 3. Local series detail (`SeriesDetailView`)
- Only enabled when `environment.source(id: series.sourceID)?.kind == .local`.
- **1-at-a-time removal:**
  - In `volumeContextMenu(volume:editions:)`: for local sources, add a destructive **Delete** action (after a divider) opening the confirmation alert and calling `deleteLocalImports(volumeIDs: [volume.id])`.
- **Multi-select removal:**
  - Toolbar trailing: **Select** / **Done** button (beside the reading-direction menu if shown, disabled while importing). While selecting, leading **Select All** / **Deselect All** (or a menu/leading button that doesn't hide the NavigationStack back button — use `ToolbarItem(placement: .topBarTrailing)` with **Select All** / **Done** or `.navigationBarBackButtonHidden(isSelecting)` so the user can never lose orientation).
  - In Select mode: tapping a volume tile (grid) or volume row (list) toggles `volume.id` in `selectedVolumeIDs`, showing a checkmark selection overlay/indicator; context menus are suppressed; floating bottom **Delete Selected (N)** capsule triggers the confirmation alert and calls `deleteLocalImports(volumeIDs: selectedVolumeIDs)`.
- **Navigation after deletion:**
  - If all volumes of the series are deleted (series removed), call `dismiss()` to pop back to `LibraryView`.
  - If a 2-volume series drops to 1 remaining volume (demoted to `.book` in storage), stay on `SeriesDetailView` showing the 1 remaining volume cleanly without an unexpected pop; navigating back shows it as a standalone book card in `LibraryView`.

## Confirmation alerts

Every deletion (single item, series, or multi-select) presents a `.alert` wrapped in `.coordinatedChildModal` with a destructive **Delete** button and **Cancel**:
- **Single volume / book (or 1-file selection):** Title `"Delete “<title>”?"` (or `"Delete 1 Local Import?"`); message `"Removes only Taiyaku’s copy and its reading progress. The original file stays untouched."`
- **Multi-file series or multi-select (`fileCount > 1`):** Title `"Delete “<title>”?"` (single series) or `"Delete <K> Local Imports?"` (multi-select); message `"Removes only Taiyaku’s copies (<N> files) and their reading progress. The original files stay untouched."`
- **Delete Source on `Local Imports` (`SourcesView`):** Message `"Removes all of Taiyaku’s imported copies and their reading progress. The original files stay untouched."`

## What's left to the builder

- Exact helper types and SwiftUI subview decomposition (e.g. shared floating `DeleteSelectedBar` component reused by `DownloadsView`, `LocalImportsManagementView`, `LibraryView`, and `SeriesDetailView`, and shared `LocalImportDeleteConfirmation` model/copy helper).
- Exact accessibility labels, values, and hints for selection states and badges.
- Sorting order inside `LocalImportsManagementView` (matching `CatalogStore.fetchSeries` / `fetchVolumes` order).
- Updating `clients/ios/README.md` if it documents local imports behavior.
- Comprehensive unit tests in `StorageTests` (partial delete, 2→1 demotion, 3→2 cover refresh, progress/layout/direction cleanup, non-local rejection) and `AppUITests` (shared `deleteLocalImports` disk cleanup, empty-source auto-removal, re-import after delete, concurrent import refusal, `localImportReport` invalidation, active reader dismissal, scope reconciliation, confirmation copy/selection helpers).
