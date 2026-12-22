# iOS OPDS Libraries, Sorting, and Filtering Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Give OPDS sources first-class per-library navigation (collapsible sidebar sections, iPhone chip menu, per-library reading direction) and add universal Sort & Status Filter controls across all iOS Library scopes.

**Architecture:** `OPDSAdapter` detects server `Libraries` hubs (Komga OPDS 2.0, Stump OPDS 2.0 & 1.2, Kavita, Taiyaku OPDS 1.2), crawls per library while skipping facet groups like Komga's `Publisher` (`?publisher=`), and returns host-independent `OPDSLibrary` records plus series memberships. SQLite migration `v17_opds_libraries` adds `opds_libraries` and `opds_library_series` alongside Taiyaku `addedOrder` and `finishedCount` columns, while `AppUI` adds `.opdsLibrary` scopes, a trailing native Sort & Filter menu, and 4-level OPDS reading-direction resolution.

**Tech Stack:** Swift 6 / SwiftPM (`TaiyakuKit`), GRDB SQLite, SwiftUI (iOS 17+ / iOS 26 `TaiyakuDesign` Liquid Glass), XcodeGen.

**Spec:** `docs/superpowers/specs/2026-12-20-ios-opds-libraries-and-sort-design.md`

## Global Constraints

- Deployment target is iOS 17.0; every UIKit/SwiftUI view change stays gated behind `#if canImport(UIKit)` so `swift test --package-path clients/ios/Packages/TaiyakuKit` runs cleanly on macOS.
- Follow `TaiyakuDesign` / iOS 26 Liquid Glass conventions (`clients/ios/README.md`): no nested glass-on-glass, no custom capsule backgrounds inside iOS 26 toolbar items, native `Menu` / `Form` / `List` styling.
- Preserve `#481` OPDS crawl safety: partial crawls never prune libraries or memberships; complete crawls preserve libraries still referenced by kept downloaded/in-progress volumes; host-independent `remoteKey` survives server moves; unrecognized server moves drop colliding pre-move `.localLibrary` direction choices except orphaned downloads.
- Never sync OPDS library arrangement, sort preferences, or `.localLibrary` reading directions to a Taiyaku server; do not touch `/api/me/library-arrangement` (`O932`).
- Use "directory", never "folder", in UI copy, docs, and new code; keep comments free of history markers (`node scripts/check-comments.mjs`).

## Review Focus

1. **Shared OPDS series listed in two libraries:** A series whose URL was already visited under Library A also appears in Library B; the crawl must skip re-fetching its feed yet record *both* Library A and Library B memberships in `seriesLibraryIDs` (pinned in Task 2).
2. **Unrecognized OPDS server move with colliding integer library IDs (`/libraries/1`):** Pointing an OPDS source at a different Kavita/Taiyaku server whose library `remoteKey` is still `"1"` must drop Server A's `.localLibrary("1")` reading-direction override while keeping any `.localLibrary` still referenced by an orphaned download (pinned in Task 3).
3. **Partial crawl after a user switches into an OPDS library:** If an OPDS refresh fails halfway through, existing `opds_libraries` and `opds_library_series` rows stay intact and the user's active `.opdsLibrary` selection is not kicked back to `.all` (pinned in Task 3 & Task 4).
4. **1-library OPDS server upgrading to 2 libraries:** A Komga/Stump server with 1 library flattens to a single row in sidebar/chips/Settings while still persisting its 1 `opds_libraries` row and `.localLibrary` memberships so adding a 2nd library later expands cleanly without losing data (pinned in Task 2, Task 4, Task 6).
5. **Taiyaku `Recently Added / Updated` and `In Progress` without opening Series Detail:** Opening a series detail must not bump `updatedAt` to reshuffle `Recently Added / Updated`, and a grid-only Taiyaku series started on web (`works = 5, unread = 2, finished = 2` or `works = 5, unread = 4, finished = 1`) must match Filter → `In Progress` without hydrating its volumes (pinned in Task 3 & Task 5).

---

## File Structure

| File | Responsibility |
| --- | --- |
| `CoreModels/Models.swift` | Add `OPDSLibrary`, `LibrarySortOrder`, `LibraryStatusFilter`, `Series.addedOrder`/`finishedCount`, `TaiyakuLibrarySeriesMembership.addedOrder`/`finishedCount` |
| `CoreModels/DirectionChoice.swift` | Add `DirectionTarget.localLibrary(String)` and 4-level OPDS fallback in `DirectionContext.resolve` |
| `OPDSClient/OPDSLibraryIndex.swift` | Add `libraries: [OPDSLibrary]` and `seriesLibraryIDs: [String: Set<String>]` |
| `OPDSClient/CatalogList.swift` | Recognize facet group titles and facet query parameters (`?publisher=`, etc.) plus `/libraries` hubs |
| `OPDSClient/OPDSAdapter.swift` | Detect root `Libraries` hub (OPDS 2.0 group or nav link), crawl per library first, handle Komga `Browse` & Stump 2.0 `All Series`, track multi-library memberships, skip facets |
| `Storage/DatabaseManager.swift` | Register migration `v17_opds_libraries` (`opds_libraries`, `opds_library_series`, `addedOrder` & `finishedCount` columns) |
| `Storage/DirectionStore.swift` | Encode/decode `.localLibrary(String)`, delete library directions on move/prune, include `context.libraries` in `directionTargetsOfDownloadsWithoutVolume` |
| `Storage/CatalogStore.swift` & `Storage/AddressedVolumes.swift` | Persist/prune OPDS libraries & memberships in `addCrawled`/`finishCompleteCrawl`, migrate on `moveSeries` & duplicate joins, add `opdsLibraryID` filtering, `addedOrder`/`finishedCount` persistence, and status/sort queries |
| `TaiyakuAPI/TaiyakuClient.swift` | Map `TaiyakuSeriesCardDTO.added`/`finished` and `TaiyakuWorkCardDTO.id`/`finished` onto `Series` & `TaiyakuLibrarySeriesMembership` |
| `AppUI/AppRouter.swift` | Add `LibraryScope.opdsLibrary`, `opdsLibraries(for:)`, collapsible OPDS sidebar sections (`count >= 2`), collapse persistence, scope fallback, crawl wiring |
| `AppUI/LibrarySearch.swift` | Support `.opdsLibrary` scope for cached OPDS search |
| `AppUI/LibraryView.swift` | Compact OPDS chip menu (`count >= 2`), trailing Sort & Filter `Menu` (suspended during search), `Continue Reading` status filtering, `Comics & Manga` media chip rename, `"Clear Filters"` empty state |
| `AppUI/DirectionIdentity.swift`, `DirectionCoordinator.swift`, `DirectionSettingsView.swift` | Populate `.localLibrary` targets on OPDS contexts & downloads, 4-level resolution, Settings drill-down for OPDS sources with `count >= 2` |
| `clients/ios/README.md` | Document OPDS libraries, universal Sort & Filter controls, and per-OPDS-library reading direction |

---

### Task 1: Core Models and 4-Level Reading Direction Resolution (`CoreModels`)

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/CoreModels/Models.swift:68-165`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/CoreModels/DirectionChoice.swift:1-76`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/CoreModelsTests/CoreModelsTests.swift`

**Interfaces:**
- Consumes: existing `ReadingDirection`, `Series`, `TaiyakuLibrarySeriesMembership`, `DirectionTarget`, `DirectionContext`.
- Produces:
  - `public struct OPDSLibrary: Identifiable, Sendable, Hashable, Codable` with `id`, `sourceID`, `remoteKey`, `name`, `sortOrder`, and `public static func makeID(sourceID: String, remoteKey: String) -> String` (`"\(sourceID):opds-lib:\(remoteKey)"`).
  - `public enum LibrarySortOrder: String, CaseIterable, Sendable, Hashable, Identifiable` (`default`, `titleAscending`, `titleDescending`, `recentlyUpdated`, `mostUnread`).
  - `public enum LibraryStatusFilter: String, CaseIterable, Sendable, Hashable, Identifiable` (`all`, `unread`, `inProgress`, `downloaded`).
  - `Series.addedOrder: Int? = nil`, `Series.finishedCount: Int? = nil` (defaulted in `init` so existing callers keep compiling); matching optional fields on `TaiyakuLibrarySeriesMembership`.
  - `DirectionTarget.localLibrary(String)` (`isItemTarget == false`).
  - `DirectionContext.resolve(global:choices:)` applying `target → localLibrary agreement → localSource → global` for OPDS (while preserving Taiyaku `target → library agreement → global`).

- [ ] **Step 1: Write failing unit tests in `CoreModelsTests.swift`**

Add tests asserting:
1. `OPDSLibrary.makeID(sourceID: "src-1", remoteKey: "0000000COMICS") == "src-1:opds-lib:0000000COMICS"` and Codable round-trip.
2. `DirectionTarget.localLibrary("comics").isItemTarget == false` and Codable round-trip.
3. 4-level `DirectionContext.resolve` matrix:
   - `libraries: [.localLibrary("comics"), .localSource]` with `[.localLibrary("comics"): .ltr, .localSource: .rtl]` and `global: .rtl` → `inherited == .ltr`.
   - `libraries: [.localLibrary("comics"), .localLibrary("manga"), .localSource]` with conflicting `[.localLibrary("comics"): .ltr, .localLibrary("manga"): .rtl]` and `[.localSource: .ltr]` → conflicting libraries fall through to `.localSource` (`.ltr`), or to `global` when `.localSource` is unset.
   - Unconfigured `.localLibrary("comics")` falls back to `.localSource` when set, otherwise `global`.
   - Explicit `.localSeries("s1")` override still wins over `.localLibrary` and `.localSource`.
   - Existing Taiyaku `libraries: [.library(1), .library(2)]` agreement/conflict behavior is unchanged.
4. `LibrarySortOrder.allCases` and `LibraryStatusFilter.allCases` raw values and display labels.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter CoreModelsTests`
Expected: FAIL (missing `OPDSLibrary`, `LibrarySortOrder`, `LibraryStatusFilter`, `.localLibrary`).

- [ ] **Step 3: Implement models and 4-level resolution**

1. In `CoreModels/Models.swift`: add `OPDSLibrary`, `LibrarySortOrder`, `LibraryStatusFilter`, and defaulted `addedOrder: Int? = nil` and `finishedCount: Int? = nil` on `Series` and `TaiyakuLibrarySeriesMembership`.
2. In `CoreModels/DirectionChoice.swift`: add `case localLibrary(String)` to `DirectionTarget` (`isItemTarget` returns `false`). In `DirectionContext.resolve(global:choices:)`:
   - Separate `localLibrary` targets from `.localSource` inside `libraries` (keeping Taiyaku `.library` targets handled identically to today):
   - If non-source library targets (`libraries.filter { $0 != .localSource }`) have configured choices: if all configured ones agree (`count == 1`), that direction is `inherited`; otherwise fall back to `.localSource` (if `.localSource` is in `libraries` and configured) else `global`.
   - If no non-source library target is configured, use `.localSource` (if in `libraries` and configured) else `global`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter CoreModelsTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/CoreModels/Models.swift \
  clients/ios/Packages/TaiyakuKit/Sources/CoreModels/DirectionChoice.swift \
  clients/ios/Packages/TaiyakuKit/Tests/CoreModelsTests/CoreModelsTests.swift
git commit -m "Add OPDS library, sort/filter, and localLibrary direction models"
```

---

### Task 2: OPDS Library Discovery, Per-Library Crawl, and Facet Skipping (`OPDSClient`)

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/OPDSClient/OPDSLibraryIndex.swift:1-25`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/OPDSClient/CatalogList.swift:1-85`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/OPDSClient/OPDSAdapter.swift:210-990`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/OPDSClientTests/OPDSClientTests.swift`

**Interfaces:**
- Consumes: `OPDSLibrary` (`CoreModels`).
- Produces:
  - `OPDSLibraryIndex.libraries: [OPDSLibrary]` (default `[]`) and `OPDSLibraryIndex.seriesLibraryIDs: [String: Set<String>]` (default `[:]`).
  - `OPDSAdapter.libraryRemoteKey(for url: URL, rootURL: URL) -> String` (host-independent key extracted from `/libraries/<id>` or normalized relative path+query).

- [ ] **Step 1: Write failing tests in `OPDSClientTests.swift`**

Add tests covering all server patterns and Review Focus #1 & #4:
1. **Komga OPDS 2.0 root layout (matching live inspection):** Root has `navigation: [Recommended, Browse (/opds/v2/libraries/browse), Collections, Read lists]` and `groups: [Libraries (Comics + Manga), Keep Reading, Latest Books, Latest Series]`. Each library `/opds/v2/libraries/<id>` has `navigation: [Recommended, Browse (/opds/v2/libraries/<id>/browse)]`; each `Browse` has `groups: [Series (paginated), Publisher (links with ?publisher=...)]`. Assert:
   - `index.libraries` returns `[Comics, Manga]` in server order with host-independent `remoteKey`s (`"0000000COMICS"`, `"00000000MANGA"`).
   - `index.seriesLibraryIDs` maps Comics series only to Comics and Manga series only to Manga.
   - **Zero requests** are sent to `?publisher=...` facet links or global `/opds/v2/libraries/browse` (assert against recorded requested URLs!).
2. **Shared series in two libraries (Review Focus #1):** Same `/opds/v2/series/shared` URL appears under both Library A and Library B. Assert the series feed is fetched **once**, and `index.seriesLibraryIDs[seriesID]` contains **both** Library A and Library B IDs.
3. **Stump OPDS 2.0 layout (matching live inspection):** Root has `groups["Libraries"]` (`Manga`, `Comics`); each library has `navigation["All Series"]` → `/opds/v2.0/libraries/<uuid>/series` + preview groups. Assert both libraries and their series memberships are populated without crawling redundant preview groups.
4. **Stump OPDS 1.2 & Kavita OPDS 1.2 layout:** Root has `All series` + `All libraries` (`/opds/v1.2/libraries`); `/libraries` lists `Comics` and `Manga`; each library lists `All books` (`/libraries/<id>/books`) + series entries. Assert `Libraries` is preferred over `All series`, `All books` is skipped, and both libraries + memberships are populated.
5. **Single-library server (`count == 1`, Review Focus #4) & taxonomy server (Calibre-Web/COPS):**
   - Komga/Stump with 1 library returns `index.libraries.count == 1` and populates `seriesLibraryIDs`.
   - Calibre-Web/COPS feed with no `Libraries` hub returns `index.libraries.isEmpty == true` and still crawls normally.
6. **Host-independent `remoteKey` across server moves:** `libraryRemoteKey` returns identical keys for `https://old.example/opds/v2/libraries/0000000COMICS` and `http://198.51.100.9:7070/opds/v2/libraries/0000000COMICS`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter OPDSClientTests`
Expected: FAIL.

- [ ] **Step 3: Implement library hub discovery, per-library crawl, and facet skipping**

1. In `OPDSLibraryIndex.swift`: add `public let libraries: [OPDSLibrary]` and `public let seriesLibraryIDs: [String: Set<String>]` (defaulted in `init` so existing callers compile).
2. In `CatalogList.swift`:
   - Add `static let facetGroupTitles: Set<String>` (`"publisher"`, `"publishers"`, `"author"`, `"authors"`, `"genre"`, `"genres"`, `"tag"`, `"tags"`, `"language"`, `"languages"`).
   - Add `static func isFacetQueryURL(_ url: URL) -> Bool` checking for facet query items (`publisher`, `author`, `genre`, `tag`, `language`, `rating`, `format`).
3. In `OPDSAdapter.swift`:
   - Add `static func libraryRemoteKey(for url: URL, rootURL: URL) -> String`: if path components contain `"libraries"` followed by a non-shelf segment (`browse`, `collections`, `readlists`, `keep-reading`, `books`, `series`), join remaining segments; otherwise use normalized percent-decoded path + query without scheme/host/port.
   - Add `activeLibraryID: String?` to `NavigationTarget` and propagate it through `crawl`, `crawlNextPages`, and `CrawlState.record` so every recorded `CollectedPublication` accumulates `libraryIDs: Set<String>` (unioning on `merge`).
   - Track `visitedSeriesMemberships`: when a `NavigationTarget` carrying `activeLibraryID != nil` points to a URL already in `visitedURLs`, record `activeLibraryID` against every publication previously collected from that URL (`publicationsByFeedURL`) without re-fetching it.
   - At depth 0 in `buildLibraryIndex`: check for an OPDS 2.0 `Libraries` group (`groups` titled `"libraries"` / `"all libraries"` or linking to `.../libraries`) OR a navigation link titled `"libraries"` / `"all libraries"` / ending in `/libraries`. When found, extract valid library links (excluding self, templated links, shelves, and `Recommended`/`Browse`/`Collections`/`Read lists`). If ≥ 1 library is found:
     - Build `OPDSLibrary` entries preserving server order.
     - Crawl those library targets first (with `activeLibraryID` set) and set aside only non-redundant root links (skipping global `"All Series"` and global `/libraries/browse` since libraries cover them).
     - Inside a library scope (`activeLibraryID != nil`): recognize a `Browse` link (`/libraries/<id>/browse`) as the library's series list (not a shelf), follow `groups["Series"]`, and skip `CatalogList.facetGroupTitles` groups and `CatalogList.isFacetQueryURL` links.
   - In `normalize`, project each series's union of `libraryIDs` into `seriesLibraryIDs` (keyed by final normalized `Series.id`).

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter OPDSClientTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/OPDSClient/OPDSLibraryIndex.swift \
  clients/ios/Packages/TaiyakuKit/Sources/OPDSClient/CatalogList.swift \
  clients/ios/Packages/TaiyakuKit/Sources/OPDSClient/OPDSAdapter.swift \
  clients/ios/Packages/TaiyakuKit/Tests/OPDSClientTests/OPDSClientTests.swift
git commit -m "Discover OPDS server libraries and skip facet groups during crawl"
```

---

### Task 3: Migration `v17`, `CatalogStore` / `TaiyakuClient` Persistence, and `DirectionStore` Local Libraries (`Storage`, `TaiyakuAPI`)

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/DatabaseManager.swift:568-600`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/DirectionStore.swift:500-753`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/AddressedVolumes.swift:580-660`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/CatalogStore.swift:180-1900`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuClient.swift:890-1080`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/StorageTests/StorageTests.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/StorageTests/DirectionStoreTests.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift`

**Interfaces:**
- Consumes: `OPDSLibrary`, `LibrarySortOrder`, `LibraryStatusFilter`, `DirectionTarget.localLibrary` (Task 1).
- Produces:
  - Migration `v17_opds_libraries` (`opds_libraries`, `opds_library_series`, `addedOrder`, `finishedCount` on `series` and `taiyaku_library_series`).
  - `CatalogStore`:
    - `addCrawled(..., libraries: [OPDSLibrary] = [], seriesLibraryIDs: [String: Set<String>] = [:], ...)`
    - `finishCompleteCrawl(..., crawledLibraryIDs: Set<String>? = nil, crawledSeriesIDs: Set<String>? = nil)`
    - `fetchOPDSLibraries(sourceID: String? = nil) throws -> [OPDSLibrary]`
    - `fetchOPDSLibraryRemoteKeys(forSeriesID: String, sourceID: String) throws -> [String]`
    - `fetchSeries(sourceID: String? = nil, taiyakuLibraryID: String? = nil, opdsLibraryID: String? = nil, includeEPUBOnly: Bool = true, fallbackToGlobalAuthor: Bool = true, sortOrder: LibrarySortOrder = .default, statusFilter: LibraryStatusFilter = .all) throws -> [Series]`
    - `fetchContinueReading(limit: Int = 20, sourceID: String? = nil, taiyakuLibraryID: String? = nil, opdsLibraryID: String? = nil, statusFilter: LibraryStatusFilter = .all) throws -> [Volume]`
    - `fetchVolumeSearchMetadata(sourceID: String?, taiyakuLibraryID: String?, opdsLibraryID: String? = nil) throws -> [VolumeSearchMetadata]`
    - `join(_ joins: [VolumeJoin])`: union `opds_library_series` memberships from dropped series onto surviving series when joining duplicates.
  - `DirectionStore`: encodes/decodes `.localLibrary(String)` as `["local_library", remoteKey]`, rejects it in remote scopes, and `Database.deleteDirection(ofOPDSLibrary:sourceID:)` + `Database.deleteAllOPDSLibraryDirections(sourceID:protectedTargets:)`.

- [ ] **Step 1: Write failing tests in `StorageTests.swift`, `DirectionStoreTests.swift`, and `TaiyakuAPITests.swift`**

Add tests asserting:
1. **OPDS library persistence & `#481` partial-crawl safety (Review Focus #3):** `addCrawled` stores `opds_libraries` and `opds_library_series`; a subsequent partial crawl (`isComplete: false`) omitting a library keeps existing libraries and memberships intact; a complete crawl removes a dropped library *only* when it has zero kept volumes, keeping a library that still holds a downloaded/in-progress volume.
2. **Server move & unrecognized server move (Review Focus #2):**
   - Recognized move (same server, new host) migrates `opds_library_series` across `moveSeries(from:to:)` and preserves `.localLibrary("1")` direction choice.
   - Unrecognized move (`recognisedExistingBook == false` on complete crawl) drops pre-move `.localLibrary("1")` even when the new server also exposes `remoteKey == "1"`, *except* a `.localLibrary("2")` still referenced in an orphaned download's `directionContext.libraries`.
3. **Taiyaku `addedOrder` & `finishedCount` (Review Focus #5):**
   - `TaiyakuClient` maps `TaiyakuSeriesCardDTO.added` / `finished` and `TaiyakuWorkCardDTO.id` / `finished` into `Series` & `TaiyakuLibrarySeriesMembership`.
   - `upsertSeriesDetail` does **not** bump `series.updatedAt` on an existing Taiyaku series.
   - `fetchSeries(..., sortOrder: .recentlyUpdated)` on a Taiyaku library orders by `addedOrder DESC` (not sync/open time); `.default` preserves `ls.sortOrder ASC` on `.taiyakuLibrary` and `Title (A–Z)` (`localizedStandardCompare`) on OPDS/Local/All.
   - `fetchSeries(..., statusFilter: .inProgress)` returns: (a) a grid-only Taiyaku series with `volumeCount=5, unreadCount=2, finishedCount=2`, (b) a partially read series with `volumeCount=5, unreadCount=4, finishedCount=1`, (c) a series with local incomplete `reading_progress` (`isCompleted == 0`), (d) a series with hydrated `serverReadState == .inProgress`, and excludes a series with `unreadCount == volumeCount, finishedCount == 0` and no progress.
   - `fetchSeries(..., statusFilter: .downloaded)` includes completed downloads AND `.local` source items.
   - `fetchContinueReading(..., opdsLibraryID: libA.id, statusFilter: .downloaded)` narrows to `libA` and offline items only.
4. **`DirectionStore` `.localLibrary` encoding:** persists/reads `.localLibrary("0000000COMICS")` under `.local(sourceID:)`, throws `.localTargetInRemoteScope` under `.remote(...)`, and `directionTargetsOfDownloadsWithoutVolume` returns both `context.target` and `context.libraries`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter 'StorageTests|DirectionStoreTests|TaiyakuAPITests'`
Expected: FAIL.

- [ ] **Step 3: Implement migration `v17`, store queries, `TaiyakuClient` fields, and `DirectionStore` support**

1. `DatabaseManager.swift`: register `v17_opds_libraries` creating `opds_libraries`, `opds_library_series`, and adding `addedOrder INTEGER` and `finishedCount INTEGER` to `series` and `taiyaku_library_series`.
2. `TaiyakuClient.swift`: populate `addedOrder` and `finishedCount` on `Series` and `TaiyakuLibrarySeriesMembership` from `TaiyakuSeriesCardDTO` and `TaiyakuWorkCardDTO`.
3. `DirectionStore.swift`:
   - Add `.localLibrary(String)` to `encodeTargetKey` (`["local_library", key]`), `decodeTargetKey`, and `DirectionTarget.isRemote` (`false`).
   - Update `directionTargetsOfDownloadsWithoutVolume` to union `context.target` and `context.libraries`.
   - Add `Database.deleteDirection(ofOPDSLibrary:sourceID:)` and `Database.deleteAllOPDSLibraryDirections(sourceID:protectedTargets:)`.
4. `AddressedVolumes.swift`: in `moveSeries(from:to:sourceID:protectedTargets:)`, migrate `opds_library_series` rows (`INSERT OR IGNORE` new `seriesID`, delete old).
5. `CatalogStore.swift`:
   - Persist `addedOrder` and `finishedCount` in `upsertTaiyakuCatalog`, `upsertTaiyakuLibraries`, `upsertSeriesDetail` (keeping existing `series.updatedAt` untouched on `upsertSeriesDetail` conflict update), and `decodeSeries(from:)`.
   - In `addCrawled`: upsert `opds_libraries`, insert/update `opds_library_series` for crawled series (resolving moved/standalone series IDs), and when `serverMoveIsConfirmed == false && !moved.recognisedExistingBook && isComplete`, run `deleteAllOPDSLibraryDirections(sourceID:protectedTargets:)`.
   - In `finishCompleteCrawl`: prune stale `opds_library_series` for crawled series not returned under those libraries, delete `opds_libraries` not in `crawledLibraryIDs` that have zero remaining `opds_library_series` rows, and delete their `.localLibrary` direction rows (respecting `protectedTargets`).
   - In `join(_ joins: [VolumeJoin])`: copy `opds_library_series` rows (`INSERT OR IGNORE`) from the dropped volume's series onto the kept volume's series before deleting empty series.
   - Implement `fetchOPDSLibraries`, `fetchOPDSLibraryRemoteKeys`, `opdsLibraryID` filtering across `fetchSeries`/`fetchContinueReading`/`fetchVolumeSearchMetadata`/`fetchMediaKindsBySeriesID`, `LibraryStatusFilter` SQL predicates (single batched query, no N+1), and deterministic `LibrarySortOrder` sorting (`localizedStandardCompare` for title sorts; `addedOrder DESC` for Taiyaku `recentlyUpdated`; `updatedAt DESC` for OPDS/Local `recentlyUpdated`; for `.all` under `recentlyUpdated`, order OPDS/Local by `updatedAt DESC` and Taiyaku by `addedOrder DESC` without comparing raw IDs against epoch dates).

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter 'StorageTests|DirectionStoreTests|TaiyakuAPITests'`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/Storage/DatabaseManager.swift \
  clients/ios/Packages/TaiyakuKit/Sources/Storage/DirectionStore.swift \
  clients/ios/Packages/TaiyakuKit/Sources/Storage/AddressedVolumes.swift \
  clients/ios/Packages/TaiyakuKit/Sources/Storage/CatalogStore.swift \
  clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuClient.swift \
  clients/ios/Packages/TaiyakuKit/Tests/StorageTests/ \
  clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift
git commit -m "Persist OPDS libraries, Taiyaku recency/finished counts, and sort/filter queries"
```

---

### Task 4: `LibraryScope.opdsLibrary`, Collapsible OPDS Sidebar Sections, Compact Chip Menu, and OPDS-Scoped Search (`AppUI`)

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift` (`LibraryScope`, `opdsLibrariesBySourceID`, `crawlAndStoreCatalog`, sidebar sections, destination fallback, collapse `UserDefaults`)
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibrarySearch.swift:315-390`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibraryView.swift:410-660`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/OPDSLibraryNavigationTests.swift` (Create)
- Test: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/LibrarySearchTests.swift`

**Interfaces:**
- Consumes: `OPDSLibrary`, `CatalogStore.fetchOPDSLibraries`, `CatalogStore.fetchSeries(..., opdsLibraryID:)`, `CatalogStore.fetchVolumeSearchMetadata(..., opdsLibraryID:)` (Tasks 1–3).
- Produces:
  - `LibraryScope.opdsLibrary(sourceID: String, libraryID: String)`
  - `AppEnvironment.opdsLibraries(for sourceID: String) -> [OPDSLibrary]`
  - `AppEnvironment.opdsLibrary(id: String) -> OPDSLibrary?`
  - `AppEnvironment.isOPDSSidebarSectionExpanded(for sourceID: String) -> Bool` and `setOPDSSidebarSectionExpanded(_ expanded: Bool, for sourceID: String)`
  - Pure-Swift `SidebarLayoutModel` / `CompactScopeModel` helpers testable on macOS without UIKit.

- [ ] **Step 1: Write failing tests in `OPDSLibraryNavigationTests.swift` and `LibrarySearchTests.swift`**

Add tests asserting:
1. **Sidebar grouping & 1-library flattening (Review Focus #4):**
   - An OPDS source with 2+ libraries appears as its own collapsible section (`All in <Source>` + each library).
   - An OPDS source with 0 or 1 library stays in `Other Sources` as a single row.
   - Default collapse state is `false` (collapsed) when `libraries.count > 5 && sources.count > 1`, and `true` (expanded) otherwise; explicit toggle persists in `UserDefaults`.
2. **Scope fallback on deleted library vs partial crawl (Review Focus #3):**
   - If active scope is `.opdsLibrary(sourceID, libID)` and a complete crawl removes `libID`, `selectedDestination` falls back to `.library(.source(sourceID:))` (or `.library(.all)` if source deleted).
   - If a partial crawl fails, `opdsLibraries(for:)` and `selectedDestination` stay intact.
3. **Compact scope bar:**
   - Multi-library OPDS source (`libraries.count >= 2`) produces 1 source chip entry carrying its libraries for the chip menu (never dumping every library as a flat chip in the strip); `libraries.count <= 1` produces a plain source chip.
4. **Scoped OPDS search:** `LibrarySearch.Snapshot(scope: .opdsLibrary(sourceID: komga.id, libraryID: comics.id), ...)` returns only matches in `Comics` (excluding `Manga`), and widening to `.all` returns both.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter 'OPDSLibraryNavigationTests|LibrarySearchTests'`
Expected: FAIL.

- [ ] **Step 3: Implement `.opdsLibrary` scope, sidebar sections, compact chip menu, and search wiring**

1. `AppRouter.swift`:
   - Add `case opdsLibrary(sourceID: String, libraryID: String)` to `LibraryScope` and handle it in every `switch` (`activeScope`, refresh targeting, title/scope resolution, destination fallback).
   - Load/cache `opdsLibrariesBySourceID` on `reloadFromStore()`, pass `index.libraries` and `index.seriesLibraryIDs` in `crawlAndStoreCatalog` to `addCrawled`, and pass `crawledLibraryIDs` / `crawledSeriesIDs` to `finishCompleteCrawl`.
   - Persist sidebar expansion state in `UserDefaults` under `"taiyaku.opdsSidebarExpanded.\(sourceID)"` with default `!(libraries.count > 5 && sources.count > 1)`.
   - In `splitViewShell` (and iOS 18 `TabView` sidebar if used): render collapsible `Section(isExpanded: ...)` for OPDS sources with `libraries.count >= 2` containing `"All in \(source.name)"` + each library row; keep `libraries.count <= 1` in `Other Sources`.
2. `LibrarySearch.swift`: handle `.opdsLibrary(let id, let libraryID)` in `LibrarySearch.Snapshot.init`, passing `opdsLibraryID: libraryID` to `fetchSeries` and `fetchVolumeSearchMetadata`.
3. `LibraryView.swift`: handle `.opdsLibrary` in `activeScopeTitle`, refresh notice lookup, and `compactScopeChips` — rendering a native `Menu` chip (`Example Komga` / `Example Komga · Comics ▾`) for OPDS sources with `libraries.count >= 2`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter 'OPDSLibraryNavigationTests|LibrarySearchTests'`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift \
  clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibrarySearch.swift \
  clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibraryView.swift \
  clients/ios/Packages/TaiyakuKit/Tests/AppUITests/OPDSLibraryNavigationTests.swift \
  clients/ios/Packages/TaiyakuKit/Tests/AppUITests/LibrarySearchTests.swift
git commit -m "Add collapsible OPDS sidebar libraries, compact chip menu, and scoped search"
```

---

### Task 5: Universal Sort & Filter Toolbar Menu and `Comics & Manga` Media Label (`AppUI`)

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift` (`librarySortOrder` preference persisted in `UserDefaults`)
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibraryView.swift:1-150, 290-580, 750-950`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/LibrarySortFilterTests.swift` (Create)
- Test: update any existing `AppUITests` assertions that check `"Manga"` media chip title if present.

**Interfaces:**
- Consumes: `LibrarySortOrder`, `LibraryStatusFilter`, `CatalogStore.fetchSeries(..., sortOrder:statusFilter:)`, `CatalogStore.fetchContinueReading(..., statusFilter:)` (Tasks 1 & 3).
- Produces:
  - `AppEnvironment.librarySortOrder: LibrarySortOrder` (persisted in `UserDefaults`, default `.default`).
  - `LibraryMediaFilter.manga.title == "Comics & Manga"` and `.headingTitle == "Comics & Manga"`.
  - Pure-Swift `LibraryBrowseControlsState` helper verifying available sort options per scope (`Default (Server Order)` shown only in `.taiyakuLibrary`, `.default` resolving to `Title (A–Z)` in OPDS/Local/All), menu suspension during active search, and active filter indicator / clear action.

- [ ] **Step 1: Write failing tests in `LibrarySortFilterTests.swift`**

Add tests asserting:
1. `LibraryMediaFilter.manga.title == "Comics & Manga"` and `.headingTitle == "Comics & Manga"`, while `.rawValue == "manga"`.
2. Available sort menu options: `.taiyakuLibrary` offers `[.default, .titleAscending, .titleDescending, .recentlyUpdated, .mostUnread]`; `.opdsLibrary`, `.source`, and `.all` omit redundant `.default` and show `.titleAscending` as checked when stored sort is `.default`.
3. `AppEnvironment.librarySortOrder` persists across re-initialization of `AppEnvironment` with the same `UserDefaults` suite.
4. `buildSnapshot` with `statusFilter: .inProgress` returns grid-only Taiyaku series with web progress (`works=5, unread=2, finished=2`) and partial series (`works=5, unread=4, finished=1`) (Review Focus #5); `statusFilter: .downloaded` includes Local Imports and filters `Continue Reading` to offline items; `statusFilter` hides non-matching items and produces the filtered-empty state with clear action.
5. While `isSearching == true`, the Sort & Filter toolbar control is suspended (`showsSortAndFilterMenu == false`).

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter LibrarySortFilterTests`
Expected: FAIL.

- [ ] **Step 3: Implement Sort & Filter menu, `Comics & Manga` label, and snapshot wiring**

1. `AppRouter.swift`: add persisted `librarySortOrder: LibrarySortOrder` on `AppEnvironment` (stored under `"taiyaku.librarySortOrder"`, defaulting to `.default`).
2. `LibraryView.swift`:
   - Rename `LibraryMediaFilter.manga` `title` and `headingTitle` to `"Comics & Manga"`.
   - Add `@State private var selectedStatusFilter: LibraryStatusFilter = .all`.
   - Thread `environment.librarySortOrder` and `selectedStatusFilter` through `buildSnapshot` into `fetchSeries` and `fetchContinueReading`.
   - Add one trailing native `Menu` (`line.3.horizontal.decrease.circle` / `.fill` when `selectedStatusFilter != .all`) inside the Library toolbar (hidden while searching) with labeled **Sort By** and **Filter** sections, using native iOS toolbar styling (no custom capsule backgrounds).
   - Update `LibraryEmptyState` so active status filter shows `"No matching titles"` + `"Clear Filters"` resetting both `selectedStatusFilter` and `selectedMediaFilter`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter 'LibrarySortFilterTests|AppUITests'`
Expected: PASS (fix any existing unit tests that asserted the old `"Manga"` chip label).

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift \
  clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibraryView.swift \
  clients/ios/Packages/TaiyakuKit/Tests/AppUITests/
git commit -m "Add universal Library sort/filter menu and rename Comics & Manga chip"
```

---

### Task 6: Per-OPDS-Library Reading Direction, Docs, and Full Verification (`AppUI`, `README`)

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/DirectionIdentity.swift:155-225`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/DirectionCoordinator.swift` (support `.localLibrary` choices in local scope & `refreshSavedDownloadDirectionContexts`)
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/DirectionSettingsView.swift:1-315`
- Modify: `clients/ios/README.md`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/DirectionTests.swift` (or `DirectionSettingsTests.swift`)

**Interfaces:**
- Consumes: `DirectionTarget.localLibrary`, `CatalogStore.fetchOPDSLibraryRemoteKeys`, `AppEnvironment.opdsLibraries(for:)` (Tasks 1, 3, 4).
- Produces:
  - `DirectionSettingsSnapshot.OPDSLibraryChoiceItem` and `LocalSourceChoiceItem.libraries: [OPDSLibraryChoiceItem]`.
  - Drill-down `NavigationLink` view in `DirectionSettingsView` when `item.libraries.count >= 2` (showing source default + per-library pickers with `"Use source (<RTL/LTR>)"`), flat picker row when `count <= 1`.

- [ ] **Step 1: Write failing tests for OPDS per-library reading direction**

Add tests asserting:
1. `DirectionIdentity.context(for: series, source: komga)` populates `libraries` with `.localLibrary("0000000COMICS")` AND `.localSource`; `validatedSavedContext` preserves `.localLibrary` targets on saved OPDS downloads.
2. Setting Komga's `Comics` library to `.ltr` and `Manga` library to `.rtl` (with device default `.rtl`) resolves Comics series to `.ltr`, Manga series to `.rtl`, and an unconfigured library's series to Komga's `.localSource` default (or device default if unset).
3. `DirectionSettingsSnapshot.build(environment:)` exposes `libraries` for a 2+-library OPDS source with `useSourceLabel == "Use source (RTL)"` (or `(LTR)`), keeps `libraries` empty for a 1-library OPDS source (Review Focus #4), and `settingsSummary` returns `"Custom"` when any OPDS library override is set.
4. `refreshSavedDownloadDirectionContexts` updates an existing downloaded Komga comic's `directionContext.libraries` once its OPDS library is discovered.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter Direction`
Expected: FAIL.

- [ ] **Step 3: Implement OPDS per-library direction wiring, Settings UI, and README update**

1. `DirectionIdentity.swift`:
   - In `contextFromResolved` for `.opds`: fetch `catalogStore.fetchOPDSLibraryRemoteKeys(forSeriesID: seriesID, sourceID: source.id)` and set `libraries = Set(keys.map(DirectionTarget.localLibrary)).union([.localSource])`.
   - In `validatedSavedContext` for `.opds`: keep `.localLibrary` entries from `saved.libraries` and union `.localSource`.
2. `DirectionCoordinator.swift`: ensure `set(_:for:source:)` and `choice(for:source:)` accept `.localLibrary` under `.local(sourceID:)` with zero network writes.
3. `DirectionSettingsView.swift`:
   - Add `OPDSLibraryChoiceItem` (`library: OPDSLibrary`, `override: ReadingDirection?`, `inherited: ReadingDirection`, `useSourceLabel: "Use source (\(shortLabel(inherited)))"`).
   - Populate `libraries` on `LocalSourceChoiceItem` only when `environment.opdsLibraries(for: source.id).count >= 2`; update `settingsSummary` to check `libraries.contains { $0.override != nil }`.
   - In `DirectionSettingsView` under **On This Device**: when `!item.libraries.isEmpty`, render a `NavigationLink` row showing `item.source.name` and summary (`N library overrides` / effective default) pushing a `Form` with the source default picker and one picker per OPDS library; otherwise render the existing inline `Picker`.
4. `clients/ios/README.md`: document OPDS library discovery (collapsible sidebar sections for ≥ 2 libraries, iPhone chip menu, single-library flattening), universal Sort & Status Filter controls, and per-OPDS-library reading direction defaults.

- [ ] **Step 4: Run full verification suite and hand-mutations**

Run:
1. `swift test --package-path clients/ios/Packages/TaiyakuKit`
2. From `clients/ios/Packages/TaiyakuKit`:
   `xcodebuild test -scheme TaiyakuKit-Package -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -parallel-testing-enabled NO -only-testing:AppUITests/AuthenticatedCoverImageTests -only-testing:ReaderOnScreenTests CODE_SIGNING_ALLOWED=NO`
3. `xcodegen generate --spec clients/ios/project.yml`
4. `xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build`
5. `xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' build`
6. `node scripts/check-comments.mjs`
7. Hand-mutate at least one critical invariant per new test area (skipping Komga `Publisher` facets, unrecognized server move dropping colliding `.localLibrary("1")`, partial-crawl preserving OPDS libraries, Taiyaku `In Progress` server count, 4-level OPDS direction precedence) and confirm each test fails before restoring.

Expected: All unit tests, Simulator tests, Simulator app builds, and comment guard pass cleanly.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/AppUI/DirectionIdentity.swift \
  clients/ios/Packages/TaiyakuKit/Sources/AppUI/DirectionCoordinator.swift \
  clients/ios/Packages/TaiyakuKit/Sources/AppUI/DirectionSettingsView.swift \
  clients/ios/Packages/TaiyakuKit/Tests/ \
  clients/ios/README.md
git commit -m "Add per-OPDS-library reading direction and update iOS README"
```
