# iOS Sidebar Libraries, Web Browse Parity, and Fast Refresh Design

**Date:** 2026-12-14
**Target:** Native iOS/iPadOS app (`clients/ios/App`, `clients/ios/Packages/TaiyakuKit`)
**Reference parity:** Taiyaku Web (`web/src/Shell.tsx`, `web/src/Sidebar.tsx`, `web/src/SeriesGrid.tsx`, `web/src/styles/library.css`)

---

## 1. Intent & Why

The iOS/iPadOS Taiyaku app currently treats an entire Taiyaku server as a single flat `Source` and renders a 4-item root switcher (`Library`, `Downloads`, `Sources`, `Settings`). In practice this causes six user-facing friction points compared to Taiyaku web:

1. **Taiyaku libraries are missing from the sidebar:** Users who have separate libraries on their Taiyaku server (e.g. separate Manga and Book libraries) cannot pick them from the left sidebar.
2. **Sidebar utility chrome sits at the top:** `Downloads`, `Sources`, and `Settings` occupy the main navigation list instead of sitting pinned at the bottom of the sidebar like Taiyaku web's sticky footer (`Shell.tsx` `.sidebar-foot`).
3. **Separate libraries are merged together:** `TaiyakuClient.fetchCatalog` only calls `GET /api/library/series` without `?library=N`, mashing distinct book and manga libraries into one list.
4. **Terminology and standalone-book mismatch:** `LibraryView` turns unfiled works (`grid.unfiled`) into synthetic 1-volume `Series` and renders every grid tile with `"1 vol"` / `"N vols"`, whereas Taiyaku web renders series as `"1 volume"` / `"N volumes"` and standalone unfiled works as `"Book"` (single edition) or `"N editions"` (multi-edition). Users can also encounter `"0 vols"` / `"0 volumes"` states (e.g., when a series has `volumeCount == 0` or before `SeriesDetailView` finishes loading).
5. **Misaligned grid metadata lines:** Because 1-line and 2-line titles have different heights in `LibraryView`'s `LazyVGrid`, the `"volume"` / `"Book"` line below each cover jumps up and down instead of lining up horizontally across each row like Taiyaku web's CSS `subgrid`.
6. **Stale metadata after web renames & slow refreshes:**
   - Returning to iOS after renaming books on the web never triggers a remote catalog sync (`AppDependencies.handleSceneDidBecomeActive` only reads local SQLite).
   - `AppEnvironment.refreshAllSources()` refreshes all remote sources (Taiyaku + Komga/OPDS) **sequentially** and delays `reloadFromStore()` until every source completes, even when refreshing a single library.
   - `TaiyakuClient.fetchCatalog` eagerly fetches `/api/library/series/{id}` for **every series** (1 + N HTTP requests) in a throwing task group — making refreshes slow and aborting the entire SQLite update if any single series fails.
   - `OPDSAdapter.crawlFeed` crawls up to 200 child feeds strictly one at a time with zero concurrency.
   - Neither `TaiyakuClient` nor `OPDSAdapter` sets `.reloadIgnoringLocalCacheData`, `workDetailCache` is never invalidated on refresh, and `SeriesDetailView` holds a static `let series: Series` snapshot.

---

## 2. Goals, Non-Goals & Anti-Goals

### Goals
- Fetch each Taiyaku server's libraries from `GET /api/library/status` and persist both the library list and per-library item memberships/counts in SQLite (`v5` migration) so per-library browsing works offline and switches instantaneously.
- Display actual Taiyaku libraries in the left sidebar on iPad/regular width (`NavigationSplitView`), with `Downloads` (including active count badge), `Sources`, and `Settings` pinned to the bottom of the sidebar.
- Keep the native 4-tab `TabView` on iPhone/compact width, with a library-aware switcher inside `LibraryView` so separated Taiyaku libraries are equally accessible on iPhone.
- Achieve Taiyaku web terminology parity (`1 volume` / `N volumes`, `Book`, `N editions`, book/item-aware grid header counts), eliminate `0 vol` / `0 vols` / transient `0 volumes` displays, and launch standalone books directly into the reader on tap (with a long-press context menu for edition choice, downloads, and read state).
- Align the metadata line horizontally across every card in a row in `LibraryView` (and match alignment in `SeriesDetailView` and Continue Reading).
- Make catalog refreshes fast and reliable: scoped single-source refresh when viewing one source/library, parallel multi-source refresh with incremental UI reload when viewing All, fast Taiyaku grid-only sync with on-demand series detail hydration, bounded-concurrency OPDS crawl, `.reloadIgnoringLocalCacheData`, throttled foreground auto-refresh, `workDetailCache` invalidation, and live-updating `SeriesDetailView`.

### Non-Goals
- No Rust server API changes — every required endpoint (`/api/library/status`, `/api/library/series`, `/api/library/series?library=N`, `/api/library/series/{id}?library=N`) already exists in `crates/taiyaku-serve/src/library_api.rs`.
- No server-side cross-device Continue Reading sync via `/api/library/home` (Continue Reading remains backed by local SQLite `reading_progress` filtered by active scope).
- No in-app metadata editing on iOS (Taiyaku web remains the editor).
- No changes to OPDS direct catalog browsing (`OPDSCatalogBrowserView`) or comic/EPUB reader rendering engines.
- No "Keep series and books apart" browse preference toggle in this iteration (single unified grid per view, matching current iOS layout).

### Anti-Goals
- **Do not** create synthetic `Source` rows per Taiyaku library — that duplicates servers in `SourcesView`, breaks `taiyaku://connect` source matching, and duplicates downloads/reading progress whenever two Taiyaku libraries share a directory.
- **Do not** block sidebar library switching on a live network request when cached data exists.
- **Do not** wipe offline cached volumes/editions or break existing downloads/reading progress when performing a fast grid-only refresh.
- **Do not** let a single failing series detail request prevent updated grid titles from saving to SQLite.

---

## 3. Constraints

- **Deployment target:** iOS 17.0+, Swift 6.0 strict concurrency (`Sendable`, `@MainActor` isolation on UI/observable state).
- **SwiftUI platform constraint:** iOS 18's `TabView(...).tabViewStyle(.sidebarAdaptable)` cannot pin `Tab` destinations (`Downloads`, `Sources`, `Settings`) to the bottom of the sidebar. Using `NavigationSplitView` on regular horizontal size class (iPad / large screens) and `TabView` on compact horizontal size class (iPhone) works uniformly across iOS 17, 18, and 26+ and provides full layout control over the bottom-pinned footer.
- **Shared directories in Taiyaku:** A single Taiyaku `series` or `work` can belong to multiple libraries simultaneously with different per-library `works`, `editions`, `unread`, and `cover` values. Canonical `volumes`, `editions`, `downloads`, and `reading_progress` must stay keyed once per `(sourceID, volumeID)` so offline files and reading positions are shared across libraries.
- **Older Taiyaku servers:** If `/api/library/status` returns `404` (legacy server) or returns an empty library list, the source must degrade gracefully and remain selectable as a single source entry without failing sync.
- **Existing API compatibility:** Keep `AppEnvironment.selectedTab: AppTab` synchronized with the new navigation state so deep-link handling (`taiyaku://connect`), empty-state CTAs, and existing `AppUITests` continue working cleanly.

---

## 4. Approaches Considered

| Approach | Summary | Tradeoffs | Verdict |
|---|---|---|---|
| **A. Persisted per-library index in SQLite (`v5`) + `NavigationSplitView` sidebar** | Persist `taiyaku_libraries`, `taiyaku_library_series`, and `taiyaku_library_volumes` alongside canonical `series`/`volumes`/`editions`. Sync grids fast (`status` + per-library `series` grids in parallel); hydrate `/api/library/series/{id}` on demand. | Full offline per-library browsing, instant sidebar switching, exact per-library counts on shared directories, unified SQLite path for Taiyaku/OPDS/Local. Requires one additive `v5` SQLite migration. | **Chosen** |
| **B. Live-fetched per-library views (no membership tables)** | Cache only `/api/library/status` list; fetch `/api/library/series?library=N` live whenever a library is selected, falling back to merged SQLite when offline. | No membership tables, always live when online — but loses library separation offline, adds network latency to every sidebar tap, and splits Taiyaku browsing from local SQLite. | Rejected |
| **C. Synthetic `Source` per Taiyaku library** | Mint one `Source` row in `sources` per `(server, library)`. | Minimal UI diff — but clutters `SourcesView`, duplicates credentials, breaks `taiyaku://connect` URL matching, and duplicates downloads/progress across shared directories. | Dropped |

---

## 5. Decisions Confirmed by User

- **Architecture:** Approach A (persisted per-library SQLite index + `NavigationSplitView` on regular width + `TabView` on compact width + fast refresh architecture).
- **Standalone Book tap behavior:** Tapping a standalone Book (`itemKind == .book`) in the library grid opens the reader directly (matching Taiyaku web), with download, edition picker, and mark read/unread actions in a long-press context menu.
- **Standalone OPDS & local imports (`2A`):** OPDS standalone publications (`:standalone:`) and single-file local imports also use `itemKind = .book` (showing `"Book"` / `"N editions"` and opening the reader directly on tap). Importing a second local archive with the same title promotes that local `.book` to `.series` (`standaloneVolumeID = nil`).
- **Media filter chips with fast sync (`1A`):** Hide `All / Manga / Books` filter chips whenever the active view contains any unhydrated series (empty media-kind set), relying on actual server libraries in the sidebar for separation rather than hiding unopened Taiyaku series or running background N-request hydration.
- **Cross-client parity contracts:** Include all 5 shared JSON contracts under `docs/contracts/*.json` verified across Swift, Web Vitest, and Rust `cargo test`.
- **Title alignment:** Fixed 2-line reserved title slot (`lineLimit(2, reservesSpace: true)`) so the metadata line aligns horizontally across every card in every row.

---

## 6. Technical Design

### 6.1 Core Models (`CoreModels/Models.swift`)

1. **`CatalogItemKind`**:
   ```swift
   public enum CatalogItemKind: String, Sendable, Hashable, Codable, CaseIterable {
       case series
       case book
   }
   ```
2. **Extend `Series`** (all new fields have defaults so existing initializers stay compatible):
   - `public var itemKind: CatalogItemKind = .series`
   - `public var editionCount: Int = 1`
   - `public var standaloneVolumeID: String? = nil`
   - Note: For `.series` items, `volumeCount` is the series's work count (`card.works`) and `editionCount` is total editions (`card.editions`, or derived for OPDS/Local). For `.book` items, `volumeCount` is `1`, `editionCount` is `max(1, workCard.editions.count)`, and `standaloneVolumeID` is the canonical `Volume.id` (`"\(sourceID):work:\(slug)"`).
3. **`TaiyakuLibrary`**:
   ```swift
   public struct TaiyakuLibrary: Identifiable, Sendable, Hashable, Codable {
       public let id: String          // "\(sourceID):library:\(remoteID)"
       public var sourceID: String
       public var remoteID: Int
       public var name: String
       public var scanned: Bool
       public var sortOrder: Int
   }
   ```
4. **`TaiyakuLibrarySeriesMembership`** (persists one item's appearance in a specific `TaiyakuLibrary`):
   - `libraryID: String`
   - `seriesID: String`
   - `sourceID: String`
   - `coverURL: URL?`
   - `volumeCount: Int`
   - `editionCount: Int`
   - `unreadCount: Int`
   - `sortOrder: Int`
5. **`TaiyakuLibraryVolumeMembership`**:
   - `libraryID: String`
   - `volumeID: String`
   - `sourceID: String`

### 6.2 Storage Schema & Queries (`Storage`)

#### Migration `v5_taiyaku_libraries_and_item_metadata` (`DatabaseManager.swift`)
- Alter `series` (checking `db.columns(in: "series")` before each `add` for idempotency):
  - `itemKind` `.text` `.notNull()` `.defaults(to: "series")`
  - `editionCount` `.integer` `.notNull()` `.defaults(to: 1)`
  - `standaloneVolumeID` `.text`
- Backfill existing rows in migration `v5`:
  - Any existing `series` row with `id LIKE '%:unfiled:%'` (Taiyaku standalone), `id LIKE '%:standalone:%'` (OPDS standalone), or belonging to a `local` source with `volumeCount = 1` (and 1 volume row) gets `itemKind = 'book'`, its `standaloneVolumeID` set from its matching `volumes.id` (if present), and its `editionCount` set from its `editions` count (min 1).
- Create `taiyaku_libraries`:
  - `id TEXT PRIMARY KEY NOT NULL`
  - `sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE`
  - `remoteID INTEGER NOT NULL`
  - `name TEXT NOT NULL`
  - `scanned BOOLEAN NOT NULL DEFAULT 0`
  - `sortOrder INTEGER NOT NULL DEFAULT 0`
  - Unique index `idx_taiyaku_libraries_source_remote` on `(sourceID, remoteID)`
  - Index `idx_taiyaku_libraries_sourceID` on `(sourceID)`
- Create `taiyaku_library_series`:
  - `libraryID TEXT NOT NULL REFERENCES taiyaku_libraries(id) ON DELETE CASCADE`
  - `seriesID TEXT NOT NULL REFERENCES series(id) ON DELETE CASCADE`
  - `sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE`
  - `coverURL TEXT`
  - `volumeCount INTEGER NOT NULL DEFAULT 0`
  - `editionCount INTEGER NOT NULL DEFAULT 1`
  - `unreadCount INTEGER NOT NULL DEFAULT 0`
  - `sortOrder INTEGER NOT NULL DEFAULT 0`
  - Primary key `(libraryID, seriesID)`
  - Indexes on `seriesID` and `sourceID`
- Create `taiyaku_library_volumes`:
  - `libraryID TEXT NOT NULL REFERENCES taiyaku_libraries(id) ON DELETE CASCADE`
  - `volumeID TEXT NOT NULL REFERENCES volumes(id) ON DELETE CASCADE`
  - `sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE`
  - Primary key `(libraryID, volumeID)`
  - Indexes on `volumeID` and `sourceID`

#### `CatalogStore` Operations (`CatalogStore.swift`)
- **Update existing `upsertCatalog`** to also persist `itemKind`, `editionCount`, and `standaloneVolumeID` on `series`, and accept an optional `pruneVolumesOnlyForSeriesIDs: Set<String>? = nil`:
  - When `pruneVolumesOnlyForSeriesIDs` is `nil` (existing behavior for OPDS / full sync), `pruneMissing: true` prunes stale editions, volumes, and series across the entire `sourceID`.
  - When `pruneVolumesOnlyForSeriesIDs` is provided (fast Taiyaku grid-only sync), `pruneMissing: true` prunes:
    1. Stale `series` for `sourceID` not in the incoming `series` list (SQLite `ON DELETE CASCADE` cleans up their volumes/editions automatically).
    2. Stale `volumes` and `editions` **only** for `seriesID`s in `pruneVolumesOnlyForSeriesIDs` (i.e. unfiled books + any series whose detail was included in the snapshot).
    3. Cached `volumes` and `editions` for surviving `.series` rows that were not re-fetched during grid sync are **preserved untouched** so offline series browsing and downloads remain intact!
- **Add `upsertTaiyakuLibraries(sourceID:libraries:seriesMemberships:volumeMemberships:)`**:
  - Upserts `taiyaku_libraries` via `ON CONFLICT(id) DO UPDATE`, then deletes stale library rows for `sourceID` not in `libraries` (avoiding cascade wipes on surviving libraries).
  - Replaces `taiyaku_library_series` for `sourceID` atomically inside the write transaction.
  - Upserts `taiyaku_library_volumes` for incoming `(libraryID, volumeID)` pairs and prunes volume memberships whose `volumeID` belongs to `pruneVolumesOnlyForSeriesIDs` or no longer exists, while preserving hydrated series-volume memberships for untouched series.
- **Add `upsertSeriesDetail(sourceID:series:volumes:editions:taiyakuLibraryID:)`**:
  - Called when `SeriesDetailView` fetches `/api/library/series/{id}` (or `?library=N`).
  - When `taiyakuLibraryID == nil`: upserts the `series` row (title, cover, counts), upserts its `volumes` and `editions`, and prunes stale `volumes`/`editions` belonging to that `series.id`.
  - When `taiyakuLibraryID != nil`: updates `series.title` (and `coverURL` if currently nil), updates that `(libraryID, seriesID)` row's counts/cover in `taiyaku_library_series`, upserts the returned `volumes` and `editions` **without** pruning volumes belonging to other libraries, and replaces `taiyaku_library_volumes` rows for `(libraryID, seriesID)`.
- **New/updated read methods:**
  - `fetchTaiyakuLibraries(sourceID: String? = nil) -> [TaiyakuLibrary]`
  - `fetchSeries(sourceID: String? = nil, taiyakuLibraryID: String? = nil, includeEPUBOnly: Bool = false) -> [Series]`:
    - When `taiyakuLibraryID != nil`, joins `series s` with `taiyaku_library_series ls` on `ls.seriesID = s.id AND ls.libraryID = ?`, returning `Series` projected with `ls.volumeCount`, `ls.editionCount`, `ls.unreadCount`, and `COALESCE(ls.coverURL, s.coverURL)`, ordered by `ls.sortOrder ASC, s.title COLLATE NOCASE ASC`.
  - `fetchVolumes(seriesID: String, taiyakuLibraryID: String? = nil, includeEPUB: Bool = false) -> [Volume]`:
    - When `taiyakuLibraryID != nil`, filters `v.id IN (SELECT volumeID FROM taiyaku_library_volumes WHERE libraryID = ?)` whenever at least one membership row exists for that `(taiyakuLibraryID, seriesID)`.
  - `fetchVolume(id: String, includeEPUB: Bool = true) -> Volume?` (for direct standalone book launch and context menu actions).
  - `fetchContinueReading(limit: Int = 20, sourceID: String? = nil, taiyakuLibraryID: String? = nil, includeEPUB: Bool = false) -> [Volume]`:
    - When `taiyakuLibraryID != nil`, matches volumes present in `taiyaku_library_volumes` for that `libraryID`, OR volumes whose `seriesID` is in `taiyaku_library_series` for that `libraryID` and the volume has no `taiyaku_library_volumes` row pinning it exclusively to other libraries.
- **Note on `recalculateSeriesCounts`:**
  - For `.book` items (`itemKind == 'book'`), keep `volumeCount = 1` and only update `unreadCount` (0 or 1); never set `volumeCount = 0` when local volumes haven't been hydrated yet (the existing `guard !volumeIDs.isEmpty else { return }` already protects unhydrated series).

### 6.3 Networking & Fast Sync (`TaiyakuAPI` & `OPDSClient`)

#### `TaiyakuDTOs.swift`
Add Codable DTOs matching `crates/taiyaku-serve/src/library_api.rs`:
- `TaiyakuLibraryEntryDTO`: `id: Int`, `name: String`, `scanned: Bool`
- `TaiyakuLibraryStatusDTO`: `libraries: [TaiyakuLibraryEntryDTO]`, `restricted: Bool`
- `TaiyakuCatalogSnapshot`:
  - `libraries: [TaiyakuLibrary]`
  - `series: [Series]`
  - `volumes: [Volume]`
  - `editions: [Edition]`
  - `librarySeries: [TaiyakuLibrarySeriesMembership]`
  - `libraryVolumes: [TaiyakuLibraryVolumeMembership]`
  - `prunableVolumeSeriesIDs: Set<String>`

#### `TaiyakuClient.swift`
1. **Disable stale HTTP cache:** Set `request.cachePolicy = .reloadIgnoringLocalCacheData` in `authorizedRequest(for:method:)`.
2. **Library-aware endpoints:**
   - `fetchLibraryStatus() async throws -> TaiyakuLibraryStatusDTO?` (`GET /api/library/status`, `nil` on `404`).
   - `fetchLibraryGrid(libraryID: Int? = nil) async throws -> TaiyakuLibraryGridDTO?` (`GET /api/library/series` with optional `?library=\(libraryID)`, `nil` on `404`).
   - `fetchSeriesDetail(id: Int, libraryID: Int? = nil) async throws -> TaiyakuSeriesDetailDTO?` (`GET /api/library/series/\(id)` with optional `?library=\(libraryID)`, `nil` on `404`).
3. **Fast `fetchCatalogSnapshot(sourceID:)`:**
   - Concurrently fetch `fetchLibraryStatus()` and `fetchLibraryGrid(libraryID: nil)`.
   - If `fetchLibraryGrid(libraryID: nil)` returns `nil` (`404`), fall back to legacy `GET /api/works` (setting `itemKind = .book` and `standaloneVolumeID` on works with `summary.series == nil`, `editionCount = max(1, summary.editions.count)`).
   - If `status?.libraries` is non-empty, fetch `fetchLibraryGrid(libraryID: entry.id)` for every library concurrently (bounded concurrency = 6).
   - **Build canonical `Series` rows from the global grid** (zero `/api/library/series/{id}` calls during grid refresh!):
     - Every `card` in `globalGrid.series` -> `Series(id: "\(sourceID):series:\(card.id)", sourceID: sourceID, title: card.title, coverURL: resolveRelativeURL(card.cover), volumeCount: card.works, unreadCount: card.unread, updatedAt: syncTimestamp, itemKind: .series, editionCount: max(1, card.editions), standaloneVolumeID: nil)`.
     - Every `workCard` in `globalGrid.unfiled` -> `Series(id: "\(sourceID):unfiled:\(workCard.slug)", ..., title: workCard.title, coverURL: volume.coverURL, volumeCount: 1, unreadCount: workCard.unread ? 1 : 0, itemKind: .book, editionCount: max(1, workCard.editions.count), standaloneVolumeID: volume.id)` plus its `Volume` and `[Edition]` rows immediately (so standalone books launch straight into the reader and have edition/mediaKind metadata immediately!).
     - Record `prunableVolumeSeriesIDs` = set of all unfiled book `seriesID`s (preserving already-hydrated series volumes until each series is opened).
   - **Build per-library memberships from each `perLibraryGrid`:**
     - If a series/book appears in a library grid that wasn't in the global grid (edge case), ensure its canonical `Series` (and unfiled `Volume`/`Edition`) is included too.
     - Assign `sortOrder` preserving the server's `digit_run_cmp` ordering: series in order, then unfiled works in order (matching `web/src/library.ts` `tilesOf`).
     - Record `(libraryID, volumeID)` in `libraryVolumes` for every unfiled work in that library.
   - **Series ID helper:** Expose `TaiyakuClient.remoteSeriesID(fromSeriesID:sourceID:) -> Int?` to parse `"\(sourceID):series:\(id)"` cleanly for on-demand detail hydration.
   - **On-demand `fetchSeriesVolumes(sourceID:remoteSeriesID:libraryRemoteID:)`:**
     - Fetches `GET /api/library/series/\(remoteSeriesID)` (with optional `?library=\(libraryRemoteID)`).
     - Maps `detail.series` and `detail.works` into `(Series, [Volume], [Edition])` using the same `buildVolume` helper.
4. **`fetchCatalog(sourceID:)` & `testConnection` (Builder call):**
   - `fetchCatalog(sourceID:)` delegates directly to `fetchCatalogSnapshot(sourceID:)` (returning `(series, volumes, editions)` with zero eager `/api/library/series/{id}` fan-out) so there is a single Taiyaku catalog builder and `testConnection` stays fast.
   - Update `AppEnvironment.testConnection` for `.taiyaku` to use `fetchCatalogSnapshot(sourceID:)` and report counts accurately from the fast snapshot (e.g., libraries + series + standalone books, plus EPUB book count when unfiled books are present), updating the corresponding `AppUITests` and `TaiyakuAPITests` expectations accordingly.
5. **Preserve hand-edited metadata in `prepareTaiyakuReader`:**
   - Remember `web/src/readerTitle.ts`: `/api/library/*` carries hand-edited titles and labels (`title_hand`, `label_hand`), while `/api/works/{slug}` is the sidecar on disk.
   - In `AppEnvironment.prepareTaiyakuReader`, only fill `copy.label = sidecarEdition.label` when `edition.label` is empty or equals `edition.key` (never clobbering a hand-edited label already fetched from `/api/library/*`).

#### `OPDSAdapter.swift` & Local Imports (`AppRouter.swift`)
1. Set `request.cachePolicy = .reloadIgnoringLocalCacheData` in `detectAndFetchFeed` and `fetchPublicationManifest`.
2. Parallelize child-feed crawling in `crawlFeed`:
   - Keep root/page pagination sequential per feed (`nextURL` depends on previous page).
   - For `children` navigation targets (e.g., Komga's list of series feeds), fetch up to **6 child feeds concurrently** using `withThrowingTaskGroup` (reserving `visitedURLs` and enforcing `maxFeeds` on the coordinator before spawning each task).
   - Propagate `OPDSError.unauthorized` and cancellation immediately; swallow non-root individual feed errors as today.
   - Normalize collected publications deterministically (preserving stable order by recording in child-index order) so tests remain 100% deterministic.
3. **Standalone `.book` classification in `OPDSAdapter.normalize` and `AppEnvironment.importLocalArchives`:**
   - In `OPDSAdapter.normalize`: standalone publications (`\(sourceID):standalone:\(pub.id)` when `volumeCount == 1`) are created with `itemKind = .book`, `editionCount = max(1, editions.count)`, and `standaloneVolumeID = volume.id`.
   - In `AppEnvironment.importLocalArchives` (and `indexOPDSPublication` for standalone OPDS downloads): a single imported volume creates a `Series` with `itemKind = .book`, `editionCount = max(1, volume.editions.count)`, `standaloneVolumeID = volume.id`. If a second volume is later imported into the same `seriesID`, promote it to `itemKind = .series` with `standaloneVolumeID = nil`.

### 6.4 Refresh Lifecycle & Stale-Title Fixes (`AppRouter.swift` & `AppDependencies.swift`)

1. **Scoped Refresh:**
   - Add `AppEnvironment.refreshCurrentScope()` (or `refresh(scope: LibraryScope)`):
     - `.taiyakuLibrary(sourceID, _)` or `.source(sourceID)`: refreshes **only** that single `Source` (skipping Komga when refreshing Taiyaku, and vice versa!).
     - `.all`: calls `refreshAllSources()`.
2. **Parallel `refreshAllSources()`:**
   - Run `refreshSourceInternal(source)` concurrently across all non-local sources using `withTaskGroup`.
   - As **each** source finishes its SQLite upsert, immediately call `reloadFromStore()` on `@MainActor` so fast Taiyaku updates render immediately without waiting for Komga's OPDS crawl to finish.
   - Deduplicate concurrent `refreshAllSources()` calls as today; allow a single-source `refreshSource(_:)` to track per-source refreshing state cleanly.
3. **Cache Invalidation on Refresh:**
   - At the start of `refreshSourceInternal(_ source:)` for `.taiyaku`, remove all entries from `workDetailCache` whose key begins with `"\(source.id):work:"` so reopened books fetch fresh sidecar data.
4. **Throttled Foreground Auto-Refresh (`AppDependencies.swift` + `AppEnvironment`):**
   - Track `lastAutoRefreshDate: Date?` and `autoRefreshCooldown: TimeInterval = 60` on `AppEnvironment`.
   - Add `AppEnvironment.refreshOnForegroundIfNeeded()` called from `AppDependencies.handleSceneDidBecomeActive()` (in a `Task` after `syncPendingProgress()`):
     - If there are remote sources and (`lastAutoRefreshDate == nil` or elapsed >= cooldown), run `refreshAllSources()` (silently ignoring offline/network errors on background auto-refresh so launching offline on a plane never pops a modal error alert!).
     - Update `lastAutoRefreshDate` on any successful manual or automatic refresh.
5. **On-Demand Series Detail Hydration (`AppEnvironment.refreshSeriesDetail`):**
   - `func refreshSeriesDetail(series: Series, taiyakuLibraryID: String?) async`
   - Resolves `remoteSeriesID` and optional `libraryRemoteID`, fetches `client.fetchSeriesVolumes(...)`, persists via `catalogStore.upsertSeriesDetail(...)`, and calls `reloadFromStore()`.
   - Triggered automatically by `SeriesDetailView`'s `.task(id:)` on appear and by `.refreshable` inside `SeriesDetailView`.

### 6.5 Sidebar & Navigation Shell (`AppRouter.swift` & `LibraryView.swift`)

#### Navigation State (`AppRouter.swift`)
```swift
public enum LibraryScope: Sendable, Hashable {
    case all
    case taiyakuLibrary(sourceID: String, libraryID: String)
    case source(sourceID: String)
}

public enum SidebarDestination: Sendable, Hashable {
    case library(LibraryScope)
    case downloads
    case sources
    case settings
}
```
- `AppEnvironment` stores:
  - `public var selectedDestination: SidebarDestination = .library(.all)`
  - `public var selectedLibraryScope: LibraryScope` (remembers the last active `.library(scope)` when switching to Downloads/Sources/Settings and back to Library on iPhone!)
  - `public var selectedTab: AppTab` (computed/synced getter & setter backed by `selectedDestination` + `selectedLibraryScope` so existing callers like `environment.selectedTab = .sources` keep working identically!)
  - `public private(set) var taiyakuLibraries: [TaiyakuLibrary] = []` (loaded inside `reloadFromStore()`).
- **Stale selection cleanup:** Inside `reloadFromStore()`, if `selectedLibraryScope` points to a deleted `sourceID` or removed `libraryID`, fall back cleanly to `.all`.

#### Regular Width (iPad / large screens) — `NavigationSplitView`
Used for **all** iOS versions (17, 18, 26+) when `horizontalSizeClass == .regular`:

```text
┌──────────────────────┬───────────────────────────────────────────┐
│ Taiyaku              │  Books                           [↻]      │
│                      │  ───────────────────────────────────────  │
│ LIBRARIES            │  ┌────────┐ ┌────────┐ ┌────────┐         │
│  All Libraries       │  │ Cover  │ │ Cover  │ │ Cover  │         │
│  Manga               │  └────────┘ └────────┘ └────────┘         │
│  Books        ◀──    │  Short      A Longer   Another            │
│  Light Novels        │             Book Title Title              │
│                      │  Book       2 editions 12 volumes         │
│ OTHER SOURCES (if    │  ▲──────────▲──────────▲  (aligned row)   │
│ multiple sources)    │                                           │
│  Komga               │                                           │
│  Local Imports       │                                           │
│                      │                                           │
│                      │                                           │
│ ──────────────────── │                                           │
│ ↓ Downloads      [2] │                                           │
│ ▤ Sources            │                                           │
│ ⚙ Settings           │                                           │
└──────────────────────┴───────────────────────────────────────────┘
```

- **Sidebar top (`List` with `.listStyle(.sidebar)`):**
  - **Single Taiyaku source with libraries, and no other sources:**
    - One `"Libraries"` section containing:
      - `"All Libraries"` (`books.vertical`) -> `.library(.all)`
      - Each `TaiyakuLibrary` (`books.vertical.fill` or `text.book.closed` — builder call: consistent `books.vertical` / `tray.full` / `folder` icon) -> `.library(.taiyakuLibrary(sourceID:, libraryID:))`
  - **Multiple sources (e.g. Taiyaku + Komga OPDS + Local, or 2 Taiyaku servers):**
    - Top row / `"Libraries"` section: `"All Libraries"` -> `.library(.all)`
    - One section per Taiyaku source that has libraries (`Section(source.name)`), listing its `TaiyakuLibrary` entries.
    - `"Other Sources"` section (only shown when non-empty) listing OPDS sources, Local Imports, and any Taiyaku source with 0 discovered libraries -> `.library(.source(source.id))`.
  - **No sources configured yet:**
    - `"All Libraries"` row in `"Libraries"` section (opens `emptyNoSourcesView` in detail pane with CTA to add a source).
- **Sidebar bottom (`.safeAreaInset(edge: .bottom, spacing: 0)`):**
  - Hairline top `Divider()` + vertical stack of 3 full-width selectable rows (`Downloads`, `Sources`, `Settings`) with 44pt minimum height, rounded selection highlight tinted with `TaiyakuTheme.accent` when active, and the active download count pill on `Downloads` when `activeDownloadCount > 0`.
  - Background blends with system sidebar material (`.bar` / system sidebar background) so scrolled libraries pass cleanly underneath without visual clash.
- **Detail column:**
  - `NavigationStack` keyed by `selectedDestination` (so switching sidebar destinations resets pushed series stacks cleanly).

#### Compact Width (iPhone) — Native 4-Tab `TabView`
- Preserves the 4 bottom tabs (`Library`, `Downloads`, `Sources`, `Settings`) across iOS 17, 18, and 26+.
- Inside `LibraryView` when `horizontalSizeClass == .compact`:
  - Shows a horizontal chip bar of library scopes: `All`, each `TaiyakuLibrary` (using `library.name`, disambiguated as `"\(library.name) (\(source.name))"` only if two different Taiyaku sources share the same library name), plus each OPDS / Local source (and any Taiyaku source without libraries).
  - Tapping a chip updates `environment.selectedLibraryScope`.
- Inside `LibraryView` when `horizontalSizeClass == .regular`:
  - Hides the redundant source/library chip bar (the sidebar owns scope selection) and sets `.navigationTitle(...)` to the active scope's name (`"Libraries"`, `library.name`, or `source.name`).

### 6.6 Terminology Parity, Direct Book Launch & Grid Alignment (`LibraryView.swift` & `SeriesDetailView.swift`)

#### Pure-Swift `BrowseLabelFormatter` & Cross-Client Parity Contract
- **Shared contract file (`docs/contracts/browse-terminology.json`):** Single source of truth defining canonical formatting vectors shared between Taiyaku web and iOS:
  - Series volume counts (`1 -> "1 volume"`, `42 -> "42 volumes"`)
  - Standalone book / unfiled work labels (`1 edition -> "Book"`, `2 editions -> "2 editions"`, `3 editions -> "3 editions"`)
  - Volume number prefixes (`0 -> "Vol. 0"`, `3 -> "Vol. 3"`, `1.5 -> "Vol. 1.5"`)
- **Dual verification:** Both Vitest (testing `web/src/SeriesGrid.tsx` and `web/src/readerTitle.ts`) and Swift `AppUITests` (loading the same file via `#filePath` and testing `BrowseLabelFormatter` and `TaiyakuFormatters`) assert every vector so future terminology changes on either client cannot silently drift.

**`BrowseLabelFormatter` (new helper in `AppUI/LibraryView.swift`):**
1. **`tileSubtitle(for series: Series) -> String?`** (exact parity with `web/src/SeriesGrid.tsx:15-23`):
   - `.book`:
     - `series.editionCount > 1` -> `"\(series.editionCount) editions"`
     - otherwise -> `"Book"`
   - `.series`:
     - `series.volumeCount == 1` -> `"1 volume"`
     - `series.volumeCount > 1` -> `"\(series.volumeCount) volumes"`
     - `series.volumeCount <= 0` -> `nil` (never render `"0 vol"` or `"0 vols"`)
2. **`gridCountSummary(for items: [Series]) -> String`**:
   - If empty -> `""`
   - If all items have `itemKind == .book` -> `items.count == 1 ? "1 book" : "\(items.count) books"`
   - If all items have `itemKind == .series` -> `"\(items.count) series"`
   - If mixed -> `items.count == 1 ? "1 item" : "\(items.count) items"`
3. **`seriesDetailVolumeCountText(loadedCount: Int, fallbackCount: Int, isLoading: Bool) -> String?`**:
   - Uses `loadedCount` once loaded (or `fallbackCount` while loading if `loadedCount == 0`).
   - Returns `nil` if the resolved count is `<= 0`, `"1 volume"` if `1`, `"\(n) volumes"` otherwise — eliminating the transient `"0 volumes"` flash in `SeriesDetailView`.
4. **Volume number prefix (`TaiyakuFormatters.volumeNumberText`):**
   - Matches web (`web/src/readerTitle.ts:33`): `"Vol. \(Int(number))"` for whole numbers (including real Volume 0 prequels) and `"Vol. \(formatted)"` for fractional volumes (`1.5`).

#### Direct Reader Launch for Standalone Books
- In `LibraryView`'s grid:
  - When `item.itemKind == .book`:
    - Render a `Button` whose action calls `environment.openStandaloneBook(series: item)` (fetches canonical `Volume` by `item.standaloneVolumeID` or first volume of `item.id`, then calls `openReader(volume:)`).
    - Attach a `.contextMenu` mirroring `SeriesDetailView`'s volume actions:
      - `Read` / `Continue Reading`
      - `Choose Edition` (when book has >1 edition; presents `EditionPickerSheet` via `.coordinatedChildSheet`)
      - `Download` (when remote and downloadable; honors `MultiEditionDownloadPolicy` and opens `EditionPickerSheet` when needed)
      - `Remove Download` (when downloaded)
      - `Mark as Read` / `Mark as Unread`
    - Show the green offline checkmark/arrow badge on the cover's top-trailing corner (or next to unread badge cleanly) when downloaded.
  - When `item.itemKind == .series`:
    - Render `NavigationLink(value: item)` pushing `SeriesDetailView(series: item, taiyakuLibraryID: activeTaiyakuLibraryID)`.

#### Row-Aligned Metadata Line (`2b`)
- In `SeriesGridTile` (`LibraryView.swift`):
  ```swift
  VStack(alignment: .leading, spacing: 3) {
      Text(series.title)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.primary)
          .lineLimit(2, reservesSpace: true)
          .multilineTextAlignment(.leading)
          .frame(maxWidth: .infinity, alignment: .topLeading)

      HStack(spacing: 4) {
          if let subtitle = BrowseLabelFormatter.tileSubtitle(for: series) {
              Text(subtitle)
                  .monospacedDigit()
          }
          if let sourceName {
              if BrowseLabelFormatter.tileSubtitle(for: series) != nil {
                  Text("·")
              }
              Text(sourceName)
                  .lineLimit(1)
          }
      }
      .font(.caption)
      .foregroundStyle(.secondary)
      .lineLimit(1)
  }
  ```
- Because `AuthenticatedCoverImage` has a fixed `2:3` aspect ratio and the title always reserves 2 lines (`lineLimit(2, reservesSpace: true)` with `.topLeading` alignment), the `HStack` containing `"1 volume"` / `"N volumes"` / `"Book"` / `"N editions"` aligns at the exact same vertical baseline across every tile in a row.
- Apply the same `.lineLimit(2, reservesSpace: true)` + `.frame(maxWidth: .infinity, alignment: .topLeading)` alignment to `SeriesDetailView`'s `volumeGridItem` and `ContinueReadingCard` so every cover grid in the app shares clean horizontal meta alignment.
- Note on `sourceName` suffix: Show `· <Source Name>` only when viewing `.all` across multiple sources (never inside a single Taiyaku library or single source).

### 6.7 Media Filter Chips (`All` / `Manga` / `Books`)
- With Taiyaku libraries separated into their own sidebar entries, `hasBothMediaKinds` is evaluated against the **currently scoped** items in `LibraryView` (not globally across all sources).
- **Unhydrated-series guard (confirmed `1A`):** If **any** item in the currently scoped list has an empty media-kind set in `mediaKindsBySeriesID` (such as an unopened Taiyaku `.series` after fast grid-only sync), hide the `All / Manga / Books` chips and keep `selectedMediaFilter = .all` so unopened Taiyaku series are never silently hidden by a media filter. The chips appear automatically on scopes where every item's media kind is known and both `.comic` and `.epub` are present (e.g., Local, OPDS, or a fully hydrated scope).

### 6.8 Cross-Client Parity Contracts (`docs/contracts/*.json`)
To prevent silent drift across Taiyaku Web (TypeScript/CSS), the Rust server (`crates/`), and iOS (`clients/ios/Packages/TaiyakuKit`) without introducing codegen or bundle-loading build steps, add five small JSON contract files under `docs/contracts/` verified directly by each platform's existing test suite:

1. **`docs/contracts/browse-terminology.json`** — Verified by Web Vitest (`web/src/SeriesGrid.tsx`, `web/src/readerTitle.ts`, `web/src/Sidebar.tsx`) and iOS `AppUITests` (`BrowseLabelFormatter`, `TaiyakuFormatters`):
   - Series count strings (`1 -> "1 volume"`, `42 -> "42 volumes"`).
   - Standalone book edition strings (`1 -> "Book"`, `2 -> "2 editions"`, `3 -> "3 editions"`).
   - Volume number prefixes (`0 -> "Vol. 0"`, `3 -> "Vol. 3"`, `1.5 -> "Vol. 1.5"`, range `1..3 -> "Vol. 1–3"`).
   - Shared sidebar navigation heading (`"Libraries"`).
2. **`docs/contracts/reader-palette.json`** — Verified by Web Vitest (`web/src/styles/tokens.css`) and iOS `TaiyakuDesignTests` (`TaiyakuPalette`):
   - Canonical Reader Ink RGB tuples (`ink`, `text`, `muted`, `line`, `readerAccent`).
3. **`docs/contracts/cover-geometry.json`** — Verified by Rust (`crates/taiyaku-serve` `cover::COVER_LONG_EDGES`), Web Vitest (`web/src/library.ts`, `web/src/styles/library.css`), and iOS `TaiyakuDesignTests` (`TaiyakuTheme.coverAspectRatio`, `TaiyakuTheme.coverLongEdges`):
   - Aspect ratio `2:3` (`numerator: 2, denominator: 3`) and server-cached thumbnail long-edges `[256, 512, 768]`.
4. **`docs/contracts/connect-payload.json`** — Verified by Web Vitest (`web/src/qr.ts`) and iOS `TaiyakuAPITests` (`TaiyakuConnectPayload.parse`):
   - Canonical `taiyaku://connect?url=...&key=tyk_...` round-trip vectors (including trailing-slash normalization and percent-encoding) and invalid-input vectors.
5. **`docs/contracts/progress-protocol.json`** — Verified by Rust (`taiyaku_core::slot::expand`, `taiyaku_library::EndObservation::epub_revision`) and iOS `TaiyakuAPITests` (`TaiyakuSidecarEdition.expandedSlots`, `TaiyakuSidecarEdition.epubRevision`):
   - Spread-slot expansion vectors for both `"rtl"` and `"ltr"` reading directions and `epub-v1:<sha256>:<pages>` revision formatting vectors.

Each Swift test locates `docs/contracts/<name>.json` relative to `#filePath` (failing loudly if the file is missing in the repo checkout), Vitest imports the JSON directly, and Rust tests read it via `CARGO_MANIFEST_DIR` (`include_str!`).

---

## 7. Builder Calls & Open Details Left to Builder

Calls made in this design (check while reviewing):
1. **Sidebar grouping with multiple sources:** Single Taiyaku server with no other sources lists its libraries directly under `Libraries` (matching web); multiple sources group each Taiyaku server's libraries under that server's section header plus an `Other Sources` section for OPDS/Local.
2. **Alignment implementation:** Fixed 2-line reserved title slot (`lineLimit(2, reservesSpace: true)`) inside `LazyVGrid` (native Dynamic Type + zero rotation/sidebar-toggle layout jitter) rather than custom row-chunked subgrid collapsing.
3. **Foreground auto-refresh cooldown:** 60 seconds, with silent error suppression on background auto-refresh (manual refresh still surfaces errors via `lastErrorMessage`).
4. **OPDS crawl concurrency:** Bounded to 6 concurrent child-feed requests (matching `TaiyakuClient`'s existing concurrency cap).
5. **Drop unused `/api/library/home` client scaffolding:** Do not add unused `TaiyakuHomeListsDTO`/`fetchHomeLists`; Continue Reading stays backed by local SQLite `reading_progress` filtered by active scope.
6. **Single fast Taiyaku catalog path (`fetchCatalog` & `testConnection`):** `TaiyakuClient.fetchCatalog(sourceID:)` delegates to fast grid-only `fetchCatalogSnapshot(sourceID:)`, and `AppEnvironment.testConnection` uses the fast snapshot (no 1 + N requests) with updated status text and tests.

Left to the builder during implementation planning:
- Exact SF Symbol choices for Taiyaku library rows vs OPDS/Local rows in the sidebar.
- Exact visual spacing/padding/corner radius tokens for the `.safeAreaInset(edge: .bottom)` sidebar footer rows so they feel native on iOS 17, 18, and 26 Liquid Glass.
- Organizing new helper structs/extensions cleanly across existing or focused new files within `CoreModels`, `Storage`, `TaiyakuAPI`, `OPDSClient`, and `AppUI`.

---

## 8. Verification & Test Plan

All pure-Swift logic will be verified via `swift test` in `clients/ios/Packages/TaiyakuKit` (and Xcode build check if available):
1. **`StorageTests`:**
   - `v5` migration from an older database (verifying backfill of `:unfiled:` rows to `itemKind = .book`).
   - Persisting and querying `taiyaku_libraries`, `taiyaku_library_series`, and `taiyaku_library_volumes`, including a single series appearing in two libraries with different `volumeCount`/`unreadCount`/`coverURL`.
   - Grid-only refresh (`pruneVolumesOnlyForSeriesIDs`) updates renamed titles, deletes removed series, updates unfiled books, and **preserves** cached volumes/editions/downloads/progress of untouched series.
   - `upsertSeriesDetail` updates volumes for a series globally and when scoped to a `taiyakuLibraryID` without deleting sibling-library volumes.
2. **`TaiyakuAPITests`:**
   - Decoding `/api/library/status` and `/api/library/series?library=N`.
   - `fetchCatalogSnapshot` (and `fetchCatalog`) fetches status + global grid + per-library grids in parallel with **zero** `/api/library/series/{id}` calls, maps series (`itemKind: .series`) vs unfiled works (`itemKind: .book`, `editionCount`, `standaloneVolumeID`), sets `.reloadIgnoringLocalCacheData`, and degrades cleanly on `404` from `/api/library/status`.
   - `fetchSeriesVolumes` fetches `/api/library/series/{id}` (with and without `?library=N`) and maps filed works.
3. **`OPDSClientTests`:**
   - Parallel child-feed crawling produces the same deterministic catalog while respecting `maxFeeds`, `maxDepth`, deduplication, and `401` propagation, and sets `.reloadIgnoringLocalCacheData`.
4. **`AppUITests`, `TaiyakuDesignTests`, Web Vitest & Rust `cargo test` parity contracts:**
   - All five shared JSON contracts under `docs/contracts/` (`browse-terminology.json`, `reader-palette.json`, `cover-geometry.json`, `connect-payload.json`, `progress-protocol.json`) asserted by Swift (`swift test`), Web (`vitest`), and Rust (`cargo test` for contracts 3 and 5).
   - `BrowseLabelFormatter` unit tests covering `volumeCount == 0` suppression, grid count summaries (`N books`, `N series`, `N items`), and `SeriesDetailView` loading fallback (no `"0 volumes"` flash).
   - `AppEnvironment` navigation tests: `selectedDestination` / `selectedLibraryScope` / `selectedTab` synchronization, stale library fallback on deletion, scoped single-source refresh vs parallel `refreshAllSources()`, `workDetailCache` invalidation on refresh, metadata rename propagation after refresh, foreground auto-refresh cooldown, and `openStandaloneBook` direct reader launch.
