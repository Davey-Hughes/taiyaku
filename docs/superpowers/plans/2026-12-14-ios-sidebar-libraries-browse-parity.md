# iOS Sidebar Libraries, Web Browse Parity, Fast Refresh, and Cross-Client Contracts Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add persisted Taiyaku per-library sidebar navigation, web browse terminology/standalone-book/grid-alignment parity, fast scoped/parallel catalog refresh with on-demand series hydration, and 5 cross-client JSON parity contracts across iOS, Web, and Rust.

**Architecture:** Persist `taiyaku_libraries`, `taiyaku_library_series`, and `taiyaku_library_volumes` in SQLite (`v5` migration) while keeping canonical `volumes`, `editions`, `downloads`, and `reading_progress` keyed once per `(sourceID, volumeID)`. Fetch Taiyaku grids fast (`status` + global + per-library grids in parallel with zero eager `/api/library/series/{id}` calls), hydrate series volumes on demand in `SeriesDetailView`, and unify regular-width navigation on `NavigationSplitView` (with bottom-pinned utility footer via `.safeAreaInset(edge: .bottom)`) across iOS 17/18/26+ while keeping the 4-tab `TabView` with a library-aware chip bar on compact width.

**Tech Stack:** Swift 6.0 (strict concurrency, SwiftUI, Observation, GRDB.swift, Swift Testing), TypeScript/React/Vitest (`web/`), Rust (`taiyaku-core`, `taiyaku-library`, `taiyaku-serve`), XcodeGen / `xcodebuild`.

**Spec:** `docs/superpowers/specs/2026-12-14-ios-sidebar-libraries-browse-parity-design.md`

## Global Constraints

- Deployment target: iOS 17.0+, Swift 6.0 strict concurrency (`Sendable`, `@MainActor` isolation on UI/observable state).
- Never create synthetic `Source` rows per Taiyaku library; canonical `volumes`, `editions`, `downloads`, and `reading_progress` remain keyed once per `(sourceID, volumeID)`.
- Regular horizontal size class uses `NavigationSplitView` across iOS 17, 18, and 26+ (not `.tabViewStyle(.sidebarAdaptable)`) so `Downloads`, `Sources`, and `Settings` pin to the bottom via `.safeAreaInset(edge: .bottom, spacing: 0)`. Compact width preserves the 4-tab `TabView`.
- Keep `AppEnvironment.selectedTab: AppTab` synchronized with `selectedDestination` and `selectedLibraryScope`.
- Bounded concurrency cap of `6` for both per-library Taiyaku grid fetches and OPDS child-feed crawls.
- `.reloadIgnoringLocalCacheData` on every network request in both `TaiyakuClient` and `OPDSAdapter`.
- Foreground auto-refresh cooldown is `60` seconds with silent error suppression on background auto-refresh; manual refresh still surfaces errors via `lastErrorMessage`.
- Terminology strings must match `docs/contracts/browse-terminology.json`: `"1 volume"` / `"N volumes"` (suppress when `<= 0`), `"Book"` / `"N editions"`, `"Vol. N"` / `"Vol. N–M"`, `"Libraries"`; grid header uses `"1 book"` / `"N books"`, `"N series"`, `"1 item"` / `"N items"`.
- Hide `All / Manga / Books` media filter chips whenever any item in the active scope has an empty media-kind set in `mediaKindsBySeriesID`, resetting `selectedMediaFilter = .all`.
- Fixed 2-line reserved title slot (`lineLimit(2, reservesSpace: true)` + `.frame(maxWidth: .infinity, alignment: .topLeading)`) on `SeriesGridTile`, `SeriesDetailView` volume grid, and `ContinueReadingCard`.
- All 5 cross-client contracts under `docs/contracts/*.json` must be verified by Swift (`swift test`), Web (Vitest `--project node`), and Rust (`cargo test` for contracts 3 and 5).
- Note on `reader-palette.json`: `web/src/styles/tokens.css` updated Ink tokens for APCA |Lc| 60 contrast (`--bg: #15130f`, `--text: #ece4d4`, `--muted: #c1b6a2`, `--line: #3e3932`, `--accent: #ff9d88`), while iOS `TaiyakuPalette.swift` still held earlier values (`#a69b87`, `#35312a`, `#e8715a`). Task 6 updates `TaiyakuPalette.swift` to match `tokens.css` so both clients verify the same canonical Ink RGB values.

## Review Focus

1. **Shared-directory partial volume detail hydration (Task 3):** Calling `upsertSeriesDetail(..., taiyakuLibraryID: libA)` on a series shared by `libA` and `libB` must not delete volumes belonging to `libB`, and `fetchVolumes(seriesID:taiyakuLibraryID: libB)` must still return `libB`'s volumes.
2. **Legacy / restricted server 404 or empty library list (Task 4):** When `/api/library/status` returns `404` or `{"libraries":[],"restricted":false}`, `fetchCatalogSnapshot` must still succeed from `/api/library/series` with `libraries == []` and keep the source browsable via `.source(sourceID)`.
3. **Hand-edited edition labels preserved on reader open (Task 7):** When `/api/library/*` provided a hand-edited edition label (`"Collector's Japanese"`), `prepareTaiyakuReader` fetching `/api/works/{slug}` (whose sidecar on disk has `"Raw"`) must keep `"Collector's Japanese"`, while still populating an empty or raw-key (`edition.label == edition.key`) label.
4. **Offline foreground auto-refresh silence & retryability (Task 7):** When `refreshOnForegroundIfNeeded()` encounters a network error, it must leave `lastErrorMessage == nil` (no modal alert on launch) and must not set `lastAutoRefreshDate` (so returning online refreshes immediately), whereas manual `refreshAllSources()` / `refreshCurrentScope()` still reports errors.
5. **Local archive `.book` -> `.series` promotion & unread count safety (Task 7):** Importing one local archive creates `itemKind == .book` with `standaloneVolumeID == volume.id`; importing a second archive with the same title promotes that `Series` to `itemKind == .series`, `standaloneVolumeID == nil`, `volumeCount == 2`; `recalculateUnreadCounts` must keep `volumeCount == 1` on `.book` items and never zero out unhydrated `.series`.

---

## File Structure & Lane Map

- **Lane 1 (Foundation — Serial Prerequisite):**
  - `clients/ios/Packages/TaiyakuKit/Sources/CoreModels/Models.swift` (Task 1)
  - `clients/ios/Packages/TaiyakuKit/Tests/CoreModelsTests/CoreModelsTests.swift` (Task 1)
  - `clients/ios/Packages/TaiyakuKit/Sources/Storage/DatabaseManager.swift` (Task 2)
  - `clients/ios/Packages/TaiyakuKit/Sources/Storage/CatalogStore.swift` (Task 3)
  - `clients/ios/Packages/TaiyakuKit/Tests/StorageTests/StorageTests.swift` (Tasks 2–3)
- **Lane 2 (Networking — Parallel with Lane 4 after Lane 1):**
  - `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuDTOs.swift` (Task 4)
  - `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuClient.swift` (Task 4)
  - `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift` (Task 4)
  - `clients/ios/Packages/TaiyakuKit/Sources/OPDSClient/OPDSAdapter.swift` (Task 5)
  - `clients/ios/Packages/TaiyakuKit/Tests/OPDSClientTests/OPDSClientTests.swift` (Task 5)
- **Lane 4 (Cross-Client Contracts — Parallel with Lanes 2 & 3):**
  - `docs/contracts/browse-terminology.json`, `reader-palette.json`, `cover-geometry.json`, `connect-payload.json`, `progress-protocol.json` (Task 6)
  - `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuDesign/TaiyakuPalette.swift` & `Tests/TaiyakuDesignTests/TaiyakuDesignTests.swift` (Task 6)
  - `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift` (Task 6 — contracts 4 & 5)
  - `web/src/browseTerminology.ts`, `web/src/SeriesGrid.tsx`, `web/tests/contracts.test.ts` (Task 6)
  - `crates/taiyaku-serve/src/cover/tests.rs`, `crates/taiyaku-core/src/slot/tests.rs`, `crates/taiyaku-library/src/end_observation.rs` (Task 6)
- **Lane 3 (App State & UI — After Lanes 1–2):**
  - `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift` (Tasks 7–8)
  - `clients/ios/App/AppDependencies.swift` (Task 7)
  - `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AuthenticatedCoverImage.swift` (Task 8)
  - `clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibraryView.swift` (Task 8)
  - `clients/ios/Packages/TaiyakuKit/Sources/AppUI/SeriesDetailView.swift` (Task 8)
  - `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppUITests.swift` (Tasks 7–8)

---

### Task 1: Core Models (`CatalogItemKind`, `Series` Metadata, `TaiyakuLibrary*`)

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/CoreModels/Models.swift:61-90`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/CoreModelsTests/CoreModelsTests.swift`

**Interfaces:**
- Consumes: existing `Series`, `Source`, `Volume`, `Edition` in `CoreModels`.
- Produces:
  - `public enum CatalogItemKind: String, Sendable, Hashable, Codable, CaseIterable { case series; case book }`
  - `Series` additions with defaults: `public var itemKind: CatalogItemKind = .series`, `public var editionCount: Int = 1`, `public var standaloneVolumeID: String? = nil`
  - `public struct TaiyakuLibrary: Identifiable, Sendable, Hashable, Codable` (`id`, `sourceID`, `remoteID`, `name`, `scanned`, `sortOrder`)
  - `public struct TaiyakuLibrarySeriesMembership: Sendable, Hashable, Codable` (`libraryID`, `seriesID`, `sourceID`, `coverURL`, `volumeCount`, `editionCount`, `unreadCount`, `sortOrder`)
  - `public struct TaiyakuLibraryVolumeMembership: Sendable, Hashable, Codable` (`libraryID`, `volumeID`, `sourceID`)

- [ ] **Step 1: Write failing tests in `CoreModelsTests.swift`**

```swift
@Test func testSeriesDefaultsAndStandaloneBookFields() throws {
    let defaultSeries = Series(id: "s1", sourceID: "src", title: "Yotsuba")
    #expect(defaultSeries.itemKind == .series)
    #expect(defaultSeries.editionCount == 1)
    #expect(defaultSeries.standaloneVolumeID == nil)

    let book = Series(
        id: "src:unfiled:kokoro",
        sourceID: "src",
        title: "Kokoro",
        volumeCount: 1,
        unreadCount: 1,
        itemKind: .book,
        editionCount: 2,
        standaloneVolumeID: "src:work:kokoro"
    )
    let encoded = try JSONEncoder().encode(book)
    let decoded = try JSONDecoder().decode(Series.self, from: encoded)
    #expect(decoded == book)
    #expect(decoded.itemKind == .book)
    #expect(decoded.editionCount == 2)
    #expect(decoded.standaloneVolumeID == "src:work:kokoro")
}

@Test func testTaiyakuLibraryAndMembershipCodableRoundTrip() throws {
    let lib = TaiyakuLibrary(
        id: "src:library:4",
        sourceID: "src",
        remoteID: 4,
        name: "Manga",
        scanned: true,
        sortOrder: 0
    )
    let sm = TaiyakuLibrarySeriesMembership(
        libraryID: lib.id,
        seriesID: "src:series:7",
        sourceID: "src",
        coverURL: URL(string: "https://example.com/cover.jpg"),
        volumeCount: 3,
        editionCount: 5,
        unreadCount: 2,
        sortOrder: 1
    )
    let vm = TaiyakuLibraryVolumeMembership(
        libraryID: lib.id,
        volumeID: "src:work:yotsuba-1",
        sourceID: "src"
    )
    #expect(try JSONDecoder().decode(TaiyakuLibrary.self, from: JSONEncoder().encode(lib)) == lib)
    #expect(try JSONDecoder().decode(TaiyakuLibrarySeriesMembership.self, from: JSONEncoder().encode(sm)) == sm)
    #expect(try JSONDecoder().decode(TaiyakuLibraryVolumeMembership.self, from: JSONEncoder().encode(vm)) == vm)
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter CoreModelsTests`
Expected: FAIL to compile (`cannot find 'TaiyakuLibrary' in scope`, extra arguments to `Series.init`).

- [ ] **Step 3: Implement `CatalogItemKind`, `Series` properties, and `TaiyakuLibrary*` types in `Models.swift`**

Add `CatalogItemKind` before `Series`, extend `Series` with defaulted parameters (`itemKind: CatalogItemKind = .series`, `editionCount: Int = 1`, `standaloneVolumeID: String? = nil`) preserving existing call sites, and add `TaiyakuLibrary`, `TaiyakuLibrarySeriesMembership`, and `TaiyakuLibraryVolumeMembership` with explicit `public init`s.

- [ ] **Step 4: Run test to verify it passes**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter CoreModelsTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/CoreModels/Models.swift \
        clients/ios/Packages/TaiyakuKit/Tests/CoreModelsTests/CoreModelsTests.swift
git commit -m "feat(ios): add CatalogItemKind and Taiyaku library core models"
```

---

### Task 2: SQLite `v5_taiyaku_libraries_and_item_metadata` Migration & Backfill

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/DatabaseManager.swift:145-157`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/StorageTests/StorageTests.swift`

**Interfaces:**
- Consumes: `DatabaseManager.onDisk(url:)`, `DatabaseManager.inMemory()`, `v1_initial`..`v4_reading_progress_book_locator`.
- Produces: SQLite schema `v5_taiyaku_libraries_and_item_metadata`:
  - `series` columns: `itemKind TEXT NOT NULL DEFAULT 'series'`, `editionCount INTEGER NOT NULL DEFAULT 1`, `standaloneVolumeID TEXT`
  - Backfill for existing `:unfiled:`, `:standalone:`, and single-volume `local` rows
  - Tables: `taiyaku_libraries`, `taiyaku_library_series`, `taiyaku_library_volumes` with cascade FKs and indexes per Spec §6.2.

- [ ] **Step 1: Write failing migration + backfill test in `StorageTests.swift`**

Write `testV5MigrationBackfillsStandaloneBooksAndCreatesLibraryTables()` that creates a pre-v5 on-disk SQLite file (using raw SQLite3 or GRDB with `v1`–`v4` schema and `grdb_migrations` entries `v1_initial`..`v4_reading_progress_book_locator`) containing:
- a Taiyaku series `src:series:7` (`volumeCount = 2`),
- a Taiyaku unfiled item `src:unfiled:kokoro` with 1 volume `src:work:kokoro` and 2 editions,
- an OPDS standalone item `opds:standalone:pub1` with 1 volume `opds:vol:pub1` and 1 edition,
- a Local single-volume item `local:series:solo` with 1 volume `local:vol:solo` and 1 edition,
- a Local multi-volume item `local:series:multi` with 2 volumes.

Then open via `DatabaseManager.onDisk(url:)`, and assert:
- `src:series:7` has `itemKind == "series"`, `standaloneVolumeID == nil`, `editionCount == 1`
- `src:unfiled:kokoro` has `itemKind == "book"`, `standaloneVolumeID == "src:work:kokoro"`, `editionCount == 2`
- `opds:standalone:pub1` has `itemKind == "book"`, `standaloneVolumeID == "opds:vol:pub1"`, `editionCount == 1`
- `local:series:solo` has `itemKind == "book"`, `standaloneVolumeID == "local:vol:solo"`, `editionCount == 1`
- `local:series:multi` stays `itemKind == "series"`, `standaloneVolumeID == nil`
- Tables `taiyaku_libraries`, `taiyaku_library_series`, `taiyaku_library_volumes` exist and cascade-delete on `DELETE FROM sources`.

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter testV5MigrationBackfillsStandaloneBooksAndCreatesLibraryTables`
Expected: FAIL (`no such column: itemKind` or `no such table: taiyaku_libraries`).

- [ ] **Step 3: Implement `v5_taiyaku_libraries_and_item_metadata` in `DatabaseManager.swift`**

Register migration `"v5_taiyaku_libraries_and_item_metadata"`:
1. Check `try db.columns(in: "series")` before adding `itemKind` (`.text`, `.notNull()`, `.defaults(to: "series")`), `editionCount` (`.integer`, `.notNull()`, `.defaults(to: 1)`), and `standaloneVolumeID` (`.text`) for idempotency.
2. Backfill existing standalone rows (`id LIKE '%:unfiled:%'`, `id LIKE '%:standalone:%'`, or `sourceID IN (SELECT id FROM sources WHERE kind = 'local') AND volumeCount = 1 AND (SELECT COUNT(*) FROM volumes v WHERE v.seriesID = series.id) = 1`) with `itemKind = 'book'`, `standaloneVolumeID = (SELECT v.id FROM volumes v WHERE v.seriesID = series.id ORDER BY v.id ASC LIMIT 1)`, and `editionCount = MAX(1, (SELECT COUNT(*) FROM editions e INNER JOIN volumes v ON v.id = e.volumeID WHERE v.seriesID = series.id))`.
3. Create `taiyaku_libraries`, `taiyaku_library_series`, and `taiyaku_library_volumes` with exact columns, primary keys, `ON DELETE CASCADE` foreign keys, and indexes from Spec §6.2.

- [ ] **Step 4: Run test to verify it passes**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter StorageTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/Storage/DatabaseManager.swift \
        clients/ios/Packages/TaiyakuKit/Tests/StorageTests/StorageTests.swift
git commit -m "feat(ios): add v5 SQLite migration for Taiyaku libraries and book metadata"
```

---

### Task 3: `CatalogStore` Scoped Queries, Partial Volume Pruning & On-Demand Detail Upsert

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/CatalogStore.swift:89-645`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/StorageTests/StorageTests.swift`

**Interfaces:**
- Consumes: `CatalogItemKind`, `Series`, `TaiyakuLibrary`, `TaiyakuLibrarySeriesMembership`, `TaiyakuLibraryVolumeMembership` (Task 1), `v5` schema (Task 2).
- Produces on `CatalogStore`:
  - `upsertCatalog(sourceID: String, series: [Series], volumes: [Volume], editions: [Edition] = [], pruneMissing: Bool = true, pruneVolumesOnlyForSeriesIDs: Set<String>? = nil) throws`
  - `upsertTaiyakuLibraries(sourceID: String, libraries: [TaiyakuLibrary], seriesMemberships: [TaiyakuLibrarySeriesMembership], volumeMemberships: [TaiyakuLibraryVolumeMembership], pruneVolumeMembershipsForSeriesIDs: Set<String>? = nil) throws`
  - `upsertSeriesDetail(sourceID: String, series: Series, volumes: [Volume], editions: [Edition] = [], taiyakuLibraryID: String? = nil) throws`
  - `fetchTaiyakuLibraries(sourceID: String? = nil) throws -> [TaiyakuLibrary]`
  - `fetchSeries(sourceID: String? = nil, taiyakuLibraryID: String? = nil, includeEPUBOnly: Bool = false) throws -> [Series]`
  - `fetchVolumes(seriesID: String, taiyakuLibraryID: String? = nil, includeEPUB: Bool = false) throws -> [Volume]`
  - `fetchVolume(id: String, includeEPUB: Bool = true) throws -> Volume?`
  - `fetchContinueReading(limit: Int = 20, sourceID: String? = nil, taiyakuLibraryID: String? = nil, includeEPUB: Bool = false) throws -> [Volume]`

- [ ] **Step 1: Write failing tests in `StorageTests.swift`**

Add 4 tests covering Spec §6.2 + Review Focus #1:
1. `testTaiyakuLibrariesAndSharedDirectoryPerLibraryProjection`: persist 2 libraries (`libManga`, `libBooks`) with one shared series having different `volumeCount`/`editionCount`/`unreadCount`/`coverURL` in each library; verify `fetchTaiyakuLibraries`, `fetchSeries(taiyakuLibraryID:)` projects per-library counts/cover and respects `sortOrder`, `fetchContinueReading(taiyakuLibraryID:)` scopes properly, and `fetchVolume(id:)` hydrates editions & progress.
2. `testGridOnlyRefreshPreservesUntouchedSeriesVolumesAndPrunesRemoved`: seed 2 series (`s1`, `s2`) + 1 unfiled book (`b1`) with volumes/editions/downloads/progress; call `upsertCatalog(..., pruneMissing: true, pruneVolumesOnlyForSeriesIDs: Set([b1.id]))` with renamed `s1` (empty volumes), updated `b1`, and `s2` omitted; assert `s1`'s renamed title persisted while its cached volumes/editions/downloads/progress stayed intact, `s2` was deleted, and `b1`'s stale edition was pruned.
3. `testUpsertSeriesDetailScopedLibraryPreservesSiblingLibraryVolumes` (Review Focus #1): seed shared series `s1` in `libA` and `libB` with volumes `vA` (in `libA`) and `vB` (in `libB`); call `upsertSeriesDetail(..., volumes: [vAUpdated], taiyakuLibraryID: libA.id)`; verify `vB` is NOT deleted from `volumes`, `fetchVolumes(seriesID: s1.id, taiyakuLibraryID: libA.id)` returns `[vAUpdated]`, and `fetchVolumes(seriesID: s1.id, taiyakuLibraryID: libB.id)` still returns `[vB]`.
4. `testRecalculateSeriesCountsPreservesBookVolumeCountAndUnhydratedSeries`: verify `recalculateUnreadCount` keeps `volumeCount == 1` on `.book` (updating only `unreadCount` 0 or 1) and does not overwrite `volumeCount` on an unhydrated `.series` with 0 cached volumes.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter StorageTests`
Expected: FAIL to compile (missing parameters/methods).

- [ ] **Step 3: Implement `CatalogStore.swift` updates**

1. Persist and decode `itemKind`, `editionCount`, `standaloneVolumeID` in `upsertCatalog`, `fetchSeries`, and `decodeSeries`.
2. Implement `pruneVolumesOnlyForSeriesIDs` in `upsertCatalog`: always prune stale `series` for `sourceID` (cascade deletes their volumes/editions), and when `pruneVolumesOnlyForSeriesIDs != nil`, restrict stale `volumes` and `editions` pruning to `v.seriesID IN (...)` for that set (skipping volume/edition pruning altogether if the set is empty).
3. Implement `upsertTaiyakuLibraries`: upsert `taiyaku_libraries` via `ON CONFLICT(id) DO UPDATE`, delete stale library rows for `sourceID` not in `libraries`, replace `taiyaku_library_series` for `sourceID`, upsert `taiyaku_library_volumes`, and prune volume memberships only for `pruneVolumeMembershipsForSeriesIDs` (or all when `nil`) plus any orphaned `volumeID`s.
4. Implement `upsertSeriesDetail`: global path (`taiyakuLibraryID == nil`) upserts `series` + `volumes` + `editions` and prunes stale volumes/editions for `series.id`; scoped path (`taiyakuLibraryID != nil`) updates `series.title` (and `coverURL` only when currently NULL), updates `(taiyakuLibraryID, series.id)` in `taiyaku_library_series`, upserts `volumes` + `editions` without pruning sibling-library volumes, and replaces `taiyaku_library_volumes` rows for `(taiyakuLibraryID, series.id)`.
5. Implement `fetchTaiyakuLibraries`, scoped `fetchSeries(sourceID:taiyakuLibraryID:includeEPUBOnly:)`, scoped `fetchVolumes(seriesID:taiyakuLibraryID:includeEPUB:)`, `fetchVolume(id:includeEPUB:)`, scoped `fetchContinueReading(limit:sourceID:taiyakuLibraryID:includeEPUB:)`, and `.book`-aware `recalculateSeriesCounts`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter StorageTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/Storage/CatalogStore.swift \
        clients/ios/Packages/TaiyakuKit/Tests/StorageTests/StorageTests.swift
git commit -m "feat(ios): add per-library CatalogStore queries and partial-prune sync"
```

---

### Task 4: Fast Grid-Only `TaiyakuClient` & Library DTOs

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuDTOs.swift:1-60`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuClient.swift:70-685`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift`

**Interfaces:**
- Consumes: `CatalogItemKind`, `Series`, `Volume`, `Edition`, `TaiyakuLibrary`, `TaiyakuLibrarySeriesMembership`, `TaiyakuLibraryVolumeMembership` (Task 1).
- Produces:
  - `TaiyakuLibraryEntryDTO` (`id: Int`, `name: String`, `scanned: Bool`)
  - `TaiyakuLibraryStatusDTO` (`libraries: [TaiyakuLibraryEntryDTO]`, `restricted: Bool`)
  - `TaiyakuCatalogSnapshot` (`libraries`, `series`, `volumes`, `editions`, `librarySeries`, `libraryVolumes`, `prunableVolumeSeriesIDs: Set<String>`)
  - `TaiyakuClient.authorizedRequest(for:method:)` sets `cachePolicy = .reloadIgnoringLocalCacheData`
  - `TaiyakuClient.fetchLibraryStatus() async throws -> TaiyakuLibraryStatusDTO?`
  - `TaiyakuClient.fetchLibraryGrid(libraryID: Int? = nil) async throws -> TaiyakuLibraryGridDTO?`
  - `TaiyakuClient.fetchSeriesDetail(id: Int, libraryID: Int? = nil) async throws -> TaiyakuSeriesDetailDTO?`
  - `TaiyakuClient.fetchCatalogSnapshot(sourceID: String) async throws -> TaiyakuCatalogSnapshot`
  - `TaiyakuClient.fetchSeriesVolumes(sourceID: String, remoteSeriesID: Int, libraryRemoteID: Int? = nil) async throws -> (series: Series, volumes: [Volume], editions: [Edition])?`
  - `TaiyakuClient.remoteSeriesID(fromSeriesID: String, sourceID: String? = nil) -> Int?`
  - `TaiyakuClient.fetchCatalog(sourceID: String)` delegates directly to `fetchCatalogSnapshot(sourceID:)`.

- [ ] **Step 1: Write failing tests & update existing `fetchCatalog` tests in `TaiyakuAPITests.swift`**

1. Add `testFetchCatalogSnapshotFetchesStatusAndPerLibraryGridsWithoutSeriesDetailFanOut`:
   - Mock `/api/library/status` returning 2 libraries (`id: 1` Manga, `id: 2` Books), `/api/library/series`, `/api/library/series?library=1`, and `/api/library/series?library=2`; fail loudly (`Issue.record`) if any `/api/library/series/{id}` path is requested.
   - Verify `request.cachePolicy == .reloadIgnoringLocalCacheData` on every captured request.
   - Assert `snapshot.libraries` has both libraries in order, `snapshot.series` contains `.series` cards with `editionCount == max(1, card.editions)` and unfiled works with `itemKind == .book`, `editionCount == max(1, editions.count)`, `standaloneVolumeID == volume.id`, `snapshot.librarySeries` preserves server order (`sortOrder`), `snapshot.libraryVolumes` records unfiled work memberships, and `snapshot.prunableVolumeSeriesIDs` contains only unfiled book `seriesID`s.
2. Add `testFetchCatalogSnapshotDegradesOn404AndEmptyStatus` (Review Focus #2):
   - Test both `/api/library/status` returning `404` and returning `{"libraries":[],"restricted":false}`; verify `snapshot.libraries.isEmpty` while `snapshot.series` still decodes `/api/library/series` cleanly, and legacy `/api/works` fallback marks `series == nil` works as `itemKind == .book` + `standaloneVolumeID`.
3. Add `testFetchSeriesVolumesWithAndWithoutLibraryFilter`:
   - Verify `TaiyakuClient.remoteSeriesID(fromSeriesID: "src:series:7", sourceID: "src") == 7` and `nil` for `"src:unfiled:foo"`.
   - Verify `fetchSeriesVolumes(sourceID: "src", remoteSeriesID: 7, libraryRemoteID: 2)` hits `/api/library/series/7?library=2` and maps `detail.series` + `detail.works` (including filed EPUBs) into `(Series, [Volume], [Edition])`.
4. Update `testLibrarySeriesCatalogFetch` and `testLibrarySeriesBoundedConcurrencyOverManySeries` to reflect fast grid-only `fetchCatalog` (zero `/api/library/series/{id}` calls; bounded concurrency <= 6 tested across 12 per-library `?library=N` grid requests).

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter TaiyakuAPITests`
Expected: FAIL to compile (`cannot find 'TaiyakuCatalogSnapshot'`, missing client methods).

- [ ] **Step 3: Implement DTOs in `TaiyakuDTOs.swift` and fast snapshot/hydration in `TaiyakuClient.swift`**

- Add `TaiyakuLibraryEntryDTO`, `TaiyakuLibraryStatusDTO`, and `TaiyakuCatalogSnapshot` in `TaiyakuDTOs.swift` (importing `CoreModels` in `TaiyakuDTOs.swift` or defining `TaiyakuCatalogSnapshot` in `TaiyakuClient.swift` if `TaiyakuDTOs.swift` stays Foundation-only — keep `TaiyakuDTOs.swift` Foundation-only and define `TaiyakuCatalogSnapshot` in `TaiyakuClient.swift`).
- Set `request.cachePolicy = .reloadIgnoringLocalCacheData` in `authorizedRequest(for:method:)`.
- Implement `fetchLibraryStatus()`, `fetchLibraryGrid(libraryID:)`, `fetchSeriesDetail(id:libraryID:)`, `fetchCatalogSnapshot(sourceID:)` (concurrent `status` + global grid, then bounded-6 concurrent per-library grids; no `/api/library/series/{id}` calls), `fetchSeriesVolumes(sourceID:remoteSeriesID:libraryRemoteID:)`, and `remoteSeriesID(fromSeriesID:sourceID:)`.
- Have `fetchCatalog(sourceID:)` delegate to `fetchCatalogSnapshot(sourceID:)` and update legacy `/api/works` fallback to set `itemKind = .book`, `editionCount = max(1, summary.editions.count)`, and `standaloneVolumeID` when `summary.series == nil`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter TaiyakuAPITests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuDTOs.swift \
        clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuClient.swift \
        clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift
git commit -m "feat(ios): add fast library-aware TaiyakuClient snapshot and on-demand hydration"
```

---

### Task 5: Bounded-Concurrency `OPDSAdapter`, No-Cache Policy & Standalone `.book` Normalization

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/OPDSClient/OPDSAdapter.swift:80-625`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/OPDSClientTests/OPDSClientTests.swift`

**Interfaces:**
- Consumes: `Series(itemKind:editionCount:standaloneVolumeID:)` (Task 1).
- Produces:
  - `OPDSAdapter.detectAndFetchFeed` and `fetchPublicationManifest` set `cachePolicy = .reloadIgnoringLocalCacheData`.
  - `OPDSAdapter.buildLibraryIndex` crawls child feeds with bounded concurrency `6`, deterministic child-index publication ordering, `maxFeeds` / `maxDepth` / deduplication / `401` propagation preserved.
  - Standalone OPDS publications (`\(sourceID):standalone:\(pub.id)`) normalized with `itemKind = .book`, `editionCount = 1`, `standaloneVolumeID = volume.id`.

- [ ] **Step 1: Write failing tests in `OPDSClientTests.swift`**

Add 2 tests:
1. `testParallelChildFeedCrawlDeterministicBoundedAndNoCache`:
   - Root feed linking 12 child series feeds (with slight sleep in mock URLProtocol); assert peak concurrent requests `<= 6` and `> 1`, every request uses `cachePolicy == .reloadIgnoringLocalCacheData`, output series order matches the deterministic child-link order across repeated runs, and `maxFeeds` + `401` propagation still hold.
2. `testStandaloneOPDSPublicationNormalizedAsBook`:
   - Feed containing a publication with no `belongsTo`/series context alongside a series publication; assert standalone `Series` has `itemKind == .book`, `editionCount == 1`, `standaloneVolumeID == volume.id`, while series entry has `itemKind == .series` and `standaloneVolumeID == nil`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter OPDSClientTests`
Expected: FAIL (sequential peak concurrency == 1, cachePolicy != `.reloadIgnoringLocalCacheData`, standalone `itemKind == .series`).

- [ ] **Step 3: Implement `OPDSAdapter.swift` updates**

- Set `request.cachePolicy = .reloadIgnoringLocalCacheData` in `detectAndFetchFeed` and `fetchPublicationManifest`.
- Refactor child-feed traversal in `crawlFeed`: keep per-feed `nextURL` pagination sequential; when `children.count > 1` (or for all `children`), fetch each child feed's first page (and paginate its own `nextURL` pages or collect child pages via a bounded-6 `withThrowingTaskGroup`) while reserving `visitedURLs` and `fetchedFeedCount < maxFeeds` on the coordinator before spawning each task, then merge child results back into `state` in original child index order (`0..<children.count`), propagating `OPDSError.unauthorized` and cancellation immediately.
- In `normalize`: when creating a standalone `Series` (`standaloneKey`), pass `itemKind: .book`, `editionCount: 1`, `standaloneVolumeID: volumeID`; if a second publication ever merges into the same key (`volumeCount > 1`), clear `standaloneVolumeID = nil` and promote `itemKind = .series`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter OPDSClientTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/OPDSClient/OPDSAdapter.swift \
        clients/ios/Packages/TaiyakuKit/Tests/OPDSClientTests/OPDSClientTests.swift
git commit -m "feat(ios): parallelize OPDS child crawl, bypass URL cache, classify standalone books"
```

---

### Task 6: Cross-Client Parity Contracts (`docs/contracts/*.json`) & Multi-Platform Contract Tests

**Files:**
- Create: `docs/contracts/browse-terminology.json`
- Create: `docs/contracts/reader-palette.json`
- Create: `docs/contracts/cover-geometry.json`
- Create: `docs/contracts/connect-payload.json`
- Create: `docs/contracts/progress-protocol.json`
- Create: `web/src/browseTerminology.ts`
- Modify: `web/src/SeriesGrid.tsx:15-24`
- Create: `web/tests/contracts.test.ts`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuDesign/TaiyakuPalette.swift:41-73`
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuDesignTests/TaiyakuDesignTests.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift`
- Modify: `crates/taiyaku-serve/src/cover/tests.rs`
- Modify: `crates/taiyaku-core/src/slot/tests.rs`
- Modify: `crates/taiyaku-library/src/end_observation.rs`

**Interfaces:**
- Produces:
  - 5 JSON contract files under `docs/contracts/`:
    1. `browse-terminology.json`: `sidebarHeading: "Libraries"`, `seriesVolumeCounts` (`1 -> "1 volume"`, `42 -> "42 volumes"`), `bookEditionCounts` (`1 -> "Book"`, `2 -> "2 editions"`, `3 -> "3 editions"`), `volumeNumbers` (`0 -> "Vol. 0"`, `3 -> "Vol. 3"`, `1.5 -> "Vol. 1.5"`, `1..3 -> "Vol. 1–3"`).
    2. `reader-palette.json`: canonical Ink RGB tuples matching `web/src/styles/tokens.css`: `ink: [21, 19, 15]` (`#15130f`), `text: [236, 228, 212]` (`#ece4d4`), `muted: [193, 182, 162]` (`#c1b6a2`), `line: [62, 57, 50]` (`#3e3932`), `readerAccent: [255, 157, 136]` (`#ff9d88`).
    3. `cover-geometry.json`: `aspectRatio: { numerator: 2, denominator: 3 }`, `longEdges: [256, 512, 768]`.
    4. `connect-payload.json`: valid round-trip vectors (`origin`, `key`, `expectedURI`, `expectedNormalizedURL`) + invalid vectors (`raw`).
    5. `progress-protocol.json`: spread-slot expansion vectors (`landscape`, `direction`, `expectedSlots`) for `"rtl"` & `"ltr"`, and `epubRevisions` (`sha256`, `pages`, `expected`).
  - `TaiyakuTheme` in `TaiyakuDesign/TaiyakuPalette.swift` exposes platform-independent `coverAspectRatio: CGFloat = 2.0 / 3.0` and `coverLongEdges: [Int] = [256, 512, 768]` (outside `#if canImport(UIKit)`) with UIKit-only `surfaceSecondary`/`surfaceGrouped` in an `#if canImport(UIKit)` extension.
  - `web/src/browseTerminology.ts` exports `volumeCount(works: number)`, `editionCount(count: number)`, `SIDEBAR_HEADING = 'Libraries'`; `SeriesGrid.tsx` uses them.

- [ ] **Step 1: Create the 5 JSON contract files under `docs/contracts/`**

Write each JSON file cleanly formatted with exact canonical vectors matching Web (`SeriesGrid.tsx`, `readerTitle.ts`, `Sidebar.tsx`, `tokens.css`, `library.ts`, `library.css`, `qr.ts`) and Rust (`cover::COVER_LONG_EDGES`, `slot::expand`, `EndObservation::epub_revision`).

- [ ] **Step 2: Write failing contract tests across Swift, Web, and Rust**

1. **Swift `TaiyakuDesignTests.swift`:** Load `docs/contracts/reader-palette.json` and `docs/contracts/cover-geometry.json` via `#filePath` (failing if file missing); assert `TaiyakuPalette.{inkRGB,textRGB,mutedRGB,lineRGB,readerAccentRGB}` match every RGB triple and `TaiyakuTheme.coverAspectRatio == CGFloat(numerator) / CGFloat(denominator)` + `TaiyakuTheme.coverLongEdges == longEdges`.
2. **Swift `TaiyakuAPITests.swift`:** Load `docs/contracts/connect-payload.json` and `docs/contracts/progress-protocol.json` via `#filePath`; assert `TaiyakuConnectPayload.parse` on every valid/invalid vector, `TaiyakuSidecarEdition.expandedSlots(reading:)` on every `"rtl"`/`"ltr"` vector, and `TaiyakuSidecarEdition.epubRevision` on every EPUB revision vector.
3. **Web `web/tests/contracts.test.ts`** (runs in `--project node` on macOS and Linux):
   - Contract 1: assert `volumeCount`, `editionCount` from `../src/browseTerminology`, `volumeWords` from `../src/readerTitle`, and verify `../src/Sidebar.tsx?raw` renders `sidebarHeading` (`Libraries`).
   - Contract 2: parse `--bg`, `--text`, `--muted`, `--line`, `--accent` Ink hex values from `../src/styles/tokens.css?raw` and assert exact RGB match against `docs/contracts/reader-palette.json`.
   - Contract 3: assert `coverSources('/c', ...)` in `../src/library.ts` emits every `w=` in `cover-geometry.json` `longEdges`, and `../src/styles/library.css?raw` contains `aspect-ratio: 2 / 3`.
   - Contract 4: assert `connectUri(v.origin, v.key) === v.expectedURI` from `../src/qr.ts` for every valid vector in `connect-payload.json`.
4. **Rust:**
   - `crates/taiyaku-serve/src/cover/tests.rs`: `include_str!("../../../../docs/contracts/cover-geometry.json")` asserting `COVER_LONG_EDGES` matches `longEdges`.
   - `crates/taiyaku-core/src/slot/tests.rs`: `include_str!("../../../../docs/contracts/progress-protocol.json")` asserting `expand(&landscape, dir)` matches every spread vector.
   - `crates/taiyaku-library/src/end_observation.rs` (`#[cfg(test)] mod tests`): `include_str!("../../../docs/contracts/progress-protocol.json")` asserting `EndObservation::epub_revision` matches every EPUB revision vector.

- [ ] **Step 3: Run tests to verify expected failures**

Run:
- `swift test --package-path clients/ios/Packages/TaiyakuKit --filter TaiyakuDesignTests` -> FAIL (`TaiyakuPalette` drift + missing `TaiyakuTheme.coverLongEdges` on macOS).
- `pnpm --dir web exec vitest run --project node tests/contracts.test.ts` -> FAIL (missing `web/src/browseTerminology.ts`).

- [ ] **Step 4: Implement `TaiyakuPalette.swift` alignment and `web/src/browseTerminology.ts`**

1. Update `TaiyakuPalette.swift`:
   - `mutedRGB = TaiyakuRGB(red: 193, green: 182, blue: 162)` (`#c1b6a2`)
   - `lineRGB = TaiyakuRGB(red: 62, green: 57, blue: 50)` (`#3e3932`)
   - `readerAccentRGB = TaiyakuRGB(red: 255, green: 157, blue: 136)` (`#ff9d88`)
   - Move `TaiyakuTheme` outside `#if canImport(UIKit)` with `coverAspectRatio: CGFloat = 2.0 / 3.0`, `coverLongEdges: [Int] = [256, 512, 768]`, `cardCornerRadius`, `heroCornerRadius`, `accent`, `coverBorder`; put `surfaceSecondary` and `surfaceGrouped` in `extension TaiyakuTheme` inside `#if canImport(UIKit)`.
2. Create `web/src/browseTerminology.ts` exporting `volumeCount`, `editionCount`, `SIDEBAR_HEADING`, and update `web/src/SeriesGrid.tsx` to call them. (Keep `Sidebar.tsx` unchanged since it already renders `Libraries`.)

- [ ] **Step 5: Verify all Swift, Web, and Rust contract tests pass**

Run:
- `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "TaiyakuDesignTests|TaiyakuAPITests"`
- `pnpm --dir web exec vitest run --project node tests/contracts.test.ts tests/index.css.test.ts tests/qr.test.ts tests/readerTitle.test.ts tests/library.test.ts`
- `pnpm --dir web run lint && pnpm --dir web run typecheck`
- `cargo test -p taiyaku-core -p taiyaku-library -p taiyaku-serve`
Expected: ALL PASS.

- [ ] **Step 6: Commit**

```bash
git add docs/contracts/ \
        web/src/browseTerminology.ts web/src/SeriesGrid.tsx web/tests/contracts.test.ts \
        clients/ios/Packages/TaiyakuKit/Sources/TaiyakuDesign/TaiyakuPalette.swift \
        clients/ios/Packages/TaiyakuKit/Tests/TaiyakuDesignTests/TaiyakuDesignTests.swift \
        clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift \
        crates/taiyaku-serve/src/cover/tests.rs \
        crates/taiyaku-core/src/slot/tests.rs \
        crates/taiyaku-library/src/end_observation.rs
git commit -m "feat: add 5 cross-client parity contracts verified across iOS, web, and Rust"
```

---

### Task 7: `AppEnvironment` Navigation Scope, Scoped/Parallel Refresh, Auto-Refresh, On-Demand Hydration & Local/OPDS `.book` Lifecycle

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift:308-336, 470-498, 838-853, 1056-1295, 1445-1496, 1984-2050, 2194-2274, 2675-2705`
- Modify: `clients/ios/App/AppDependencies.swift:93-104`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppUITests.swift`

**Interfaces:**
- Consumes: `CatalogStore` per-library & detail methods (Task 3), `TaiyakuClient.fetchCatalogSnapshot` & `fetchSeriesVolumes` & `remoteSeriesID` (Task 4), `OPDSAdapter` (Task 5).
- Produces:
  - `public enum LibraryScope: Sendable, Hashable { case all; case taiyakuLibrary(sourceID: String, libraryID: String); case source(sourceID: String) }`
  - `public enum SidebarDestination: Sendable, Hashable { case library(LibraryScope); case downloads; case sources; case settings }`
  - `AppEnvironment`:
    - `public var selectedDestination: SidebarDestination`
    - `public var selectedLibraryScope: LibraryScope`
    - `public var selectedTab: AppTab` (synchronized with `selectedDestination` & `selectedLibraryScope`)
    - `public private(set) var taiyakuLibraries: [TaiyakuLibrary]`
    - `public var autoRefreshCooldown: TimeInterval = 60`
    - `public private(set) var lastAutoRefreshDate: Date?`
    - `public func taiyakuLibraries(for sourceID: String) -> [TaiyakuLibrary]`
    - `public func taiyakuLibrary(id: String) -> TaiyakuLibrary?`
    - `public func scopedSeries(for scope: LibraryScope) -> [Series]`
    - `public func scopedContinueReading(for scope: LibraryScope) -> [Volume]`
    - `public func refresh(scope: LibraryScope) async` and `public func refreshCurrentScope() async`
    - `public func refreshOnForegroundIfNeeded(now: Date = Date()) async`
    - `public func refreshSeriesDetail(series: Series, taiyakuLibraryID: String? = nil) async`
    - `public func openStandaloneBook(series: Series, editionKey: String? = nil)`
    - Updated `refreshAllSources()` (parallel across remote sources with incremental `reloadFromStore()` as each source finishes), `refreshSourceInternal(_:)` (persists `fetchCatalogSnapshot` + `upsertTaiyakuLibraries`, clears `workDetailCache` prefix `"\(source.id):work:"`), `testConnection` (fast snapshot), `importLocalArchives` & `enqueueOPDSPublicationDownload` (`.book` classification & `.book` -> `.series` promotion), `prepareTaiyakuReader` (preserves hand-edited edition labels).
  - `AppDependencies.handleSceneDidBecomeActive()` calls `await self?.environment?.refreshOnForegroundIfNeeded()` after `syncPendingProgress()`.

- [ ] **Step 1: Write failing tests in `AppUITests.swift`**

Add unit tests covering Spec §6.3–6.5 + Review Focus #3, #4, #5:
1. `testNavigationDestinationScopeAndSelectedTabSynchronization`: switching `selectedDestination` <-> `selectedLibraryScope` <-> `selectedTab` stays in sync; deleting a source or removing a library from SQLite resets stale `selectedLibraryScope` to `.all` inside `reloadFromStore()`.
2. `testScopedRefreshOnlyHitsTargetSourceAndClearsWorkDetailCache`: configure a Taiyaku source + an OPDS source; refresh `.taiyakuLibrary(sourceID:, libraryID:)` and assert OPDS server received 0 requests, `workDetailCache` entries for that source were cleared, and renamed titles from `/api/library/series` propagate immediately.
3. `testRefreshAllSourcesRunsInParallelAndReloadsIncrementally`: configure fast Taiyaku source + delayed OPDS source; verify both requests overlap concurrently and `dataVersion` increments as soon as Taiyaku finishes before OPDS completes.
4. `testForegroundAutoRefreshCooldownAndSilentFailure` (Review Focus #4): first `refreshOnForegroundIfNeeded(now: t0)` refreshes; calling again at `t0 + 30` is a no-op; calling at `t0 + 61` refreshes again; when the server fails during `refreshOnForegroundIfNeeded`, `lastErrorMessage` remains `nil` and `lastAutoRefreshDate` is not updated.
5. `testRefreshSeriesDetailHydratesVolumesAndOpenStandaloneBookLaunchesReader`: seed grid-only Taiyaku catalog, call `refreshSeriesDetail(series:taiyakuLibraryID:)` and assert volumes hydrate into SQLite; call `openStandaloneBook(series:)` on an unfiled `.book` and assert `activeReaderSession?.volume.id == book.standaloneVolumeID`.
6. `testPrepareTaiyakuReaderPreservesHandEditedEditionLabel` (Review Focus #3): seed edition with hand-edited label `"Collector's Japanese"` and another with raw key `"en"`; mock `/api/works/{slug}` with sidecar labels `"Raw"` and `"English"`; assert `"Collector's Japanese"` is preserved while `"en"` is upgraded to `"English"`.
7. `testLocalImportBookClassificationAndPromotionToSeries` (Review Focus #5): import 1 CBZ/EPUB and assert `Series.itemKind == .book`, `standaloneVolumeID == volume.id`, `volumeCount == 1`; import a second file with the same title and assert `Series.itemKind == .series`, `standaloneVolumeID == nil`, `volumeCount == 2`.
8. Update `testTaiyakuTestConnectionReportsComicAndEPUBCounts` to assert fast snapshot behavior (0 `/api/library/series/{id}` calls) and updated summary string (e.g. `"Connected • 2 libraries • 3 series"` / `"Connected • 3 series • 1 book"`).

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter AppUITests`
Expected: FAIL to compile (missing `LibraryScope`, `SidebarDestination`, new `AppEnvironment` methods).

- [ ] **Step 3: Implement `AppEnvironment` updates in `AppRouter.swift` and foreground hook in `AppDependencies.swift`**

1. Define `LibraryScope` and `SidebarDestination` beside `AppTab`; wire synchronized `selectedDestination`, `selectedLibraryScope`, and `selectedTab` on `AppEnvironment` (preserving `selectedLibraryScope` when navigating to `.downloads`/`.sources`/`.settings` and back to `.library`).
2. Update `reloadFromStore()` to load `taiyakuLibraries = try catalogStore.fetchTaiyakuLibraries()` and fall back `selectedLibraryScope` / `selectedDestination` to `.all` if referencing a removed source or library.
3. Add `scopedSeries(for:)` and `scopedContinueReading(for:)` delegating to `catalogStore.fetchSeries(...)` / `catalogStore.fetchContinueReading(...)`.
4. Update `refreshSourceInternal(_:)` for `.taiyaku` to clear `workDetailCache` entries with prefix `"\(source.id):work:"`, fetch `client.fetchCatalogSnapshot(sourceID: source.id)`, call `catalogStore.upsertCatalog(..., pruneMissing: true, pruneVolumesOnlyForSeriesIDs: snapshot.prunableVolumeSeriesIDs)`, and call `catalogStore.upsertTaiyakuLibraries(...)`.
5. Implement `refresh(scope:)`, `refreshCurrentScope()`, parallel `runRefreshAllSources(reportErrors:)` with incremental `reloadFromStore()` as each source completes, and `refreshOnForegroundIfNeeded(now:)`.
6. Implement `refreshSeriesDetail(series:taiyakuLibraryID:)` and `openStandaloneBook(series:editionKey:)`.
7. Update `testConnection` for `.taiyaku` to call `fetchCatalogSnapshot(sourceID: "connection-test")` (fast, zero `/api/library/series/{id}` calls).
8. Update `prepareTaiyakuReader` line 2681: only assign `copy.label = sidecarEdition.label` when `edition.label.isEmpty || edition.label == edition.key`.
9. Update `importLocalArchives` and `enqueueOPDSPublicationDownload` to set `itemKind = .book` + `standaloneVolumeID = volumeID` for single-volume items and promote to `.series` + `standaloneVolumeID = nil` when `volumeCount > 1`.
10. Update `AppDependencies.handleSceneDidBecomeActive()` to call `await self?.environment?.refreshOnForegroundIfNeeded()` after `syncPendingProgress()`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter AppUITests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift \
        clients/ios/App/AppDependencies.swift \
        clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppUITests.swift
git commit -m "feat(ios): add scoped library state, fast parallel refresh, and book lifecycle"
```

---

### Task 8: `BrowseLabelFormatter`, Contract 1 Swift Verification, Unhydrated Media-Chip Guard, Split Sidebar & Browse UI Parity

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AuthenticatedCoverImage.swift:109-125`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibraryView.swift:68-83, 224-746`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/SeriesDetailView.swift:28-145, 210-320, 644-678`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift:3070-3265`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppUITests.swift`

**Interfaces:**
- Consumes: `LibraryScope`, `SidebarDestination`, `AppEnvironment` scope/refresh/book methods (Task 7), `docs/contracts/browse-terminology.json` (Task 6).
- Produces:
  - `TaiyakuFormatters.volumeNumberText(_ number: Double, end: Double? = nil) -> String` (`public`)
  - `public enum BrowseLabelFormatter: Sendable`:
    - `public static let sidebarHeading = "Libraries"`
    - `public static func tileSubtitle(for series: Series) -> String?`
    - `public static func gridCountSummary(for items: [Series]) -> String`
    - `public static func seriesDetailVolumeCountText(loadedCount: Int, fallbackCount: Int, isLoading: Bool) -> String?`
  - `LibraryMediaClassifier.shouldShowMediaFilterChips(for series: [Series], mediaKindsBySeriesID: [String: Set<MediaKind>]) -> Bool` (returns `false` if any item in `series` has an empty set in `mediaKindsBySeriesID`, else `hasBothMediaKinds`)
  - `RootNavigationView`: `horizontalSizeClass == .regular` -> `NavigationSplitView` (across iOS 17/18/26+) with sidebar libraries section(s) + `.safeAreaInset(edge: .bottom, spacing: 0)` pinned `Downloads` (with count pill) / `Sources` / `Settings` footer; `horizontalSizeClass == .compact` -> native 4-tab `TabView`.
  - `LibraryView`: reads `environment.selectedLibraryScope`, shows compact library-aware chip bar only on compact width (with duplicate-name disambiguation `"\(lib.name) (\(source.name))"`), hides media chips via `shouldShowMediaFilterChips`, renders `.book` tiles as direct-reader `Button`s with long-press context menu + offline badge, renders `.series` tiles as `NavigationLink(value: item)` pushing `SeriesDetailView(series: item, taiyakuLibraryID: activeTaiyakuLibraryID)`, uses `lineLimit(2, reservesSpace: true)` + `.frame(maxWidth: .infinity, alignment: .topLeading)` on `SeriesGridTile` and `ContinueReadingCard`, and calls `environment.refreshCurrentScope()` on pull-to-refresh & toolbar button.
  - `SeriesDetailView`: accepts `taiyakuLibraryID: String? = nil`, resolves `liveSeries` from `environment` / `CatalogStore`, triggers on-demand `environment.refreshSeriesDetail(series: liveSeries, taiyakuLibraryID: taiyakuLibraryID)` on `.task(id:)` and `.refreshable`, uses `BrowseLabelFormatter.seriesDetailVolumeCountText` (no `"0 volumes"` flash), and uses `lineLimit(2, reservesSpace: true)` on `volumeGridItem`.

- [ ] **Step 1: Write failing tests in `AppUITests.swift`**

Add tests covering Contract 1 + `BrowseLabelFormatter` + unhydrated media-chip guard:
1. `testBrowseTerminologyMatchesCrossClientContract`: load `docs/contracts/browse-terminology.json` via `#filePath`; assert `BrowseLabelFormatter.sidebarHeading == contract.sidebarHeading`, every `seriesVolumeCounts` entry matches `BrowseLabelFormatter.tileSubtitle(for:)`, every `bookEditionCounts` entry matches `BrowseLabelFormatter.tileSubtitle(for:)`, and every `volumeNumbers` entry (including `0`, `1.5`, and range `1..3`) matches `TaiyakuFormatters.volumeNumberText(_:end:)`.
2. `testBrowseLabelFormatterEdgeCases`:
   - `tileSubtitle` returns `nil` when `.series` has `volumeCount <= 0` (never `"0 vol"` or `"0 vols"`).
   - `gridCountSummary`: `[] -> ""`, 1 book -> `"1 book"`, 3 books -> `"3 books"`, 2 series -> `"2 series"`, mixed 1 series + 1 book -> `"2 items"`.
   - `seriesDetailVolumeCountText`: loading with `loadedCount: 0, fallbackCount: 5` -> `"5 volumes"`; loaded with `loadedCount: 1, fallbackCount: 5` -> `"1 volume"`; `loadedCount: 0, fallbackCount: 0` -> `nil`.
3. `testMediaFilterChipsHiddenWhenAnyScopedSeriesIsUnhydrated`:
   - Scope with 1 hydrated comic series + 1 hydrated EPUB book -> `shouldShowMediaFilterChips == true`.
   - Scope adding 1 unhydrated series (`mediaKindsBySeriesID[id] == []`) -> `shouldShowMediaFilterChips == false`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "testBrowseTerminologyMatchesCrossClientContract|testBrowseLabelFormatterEdgeCases|testMediaFilterChipsHiddenWhenAnyScopedSeriesIsUnhydrated"`
Expected: FAIL to compile (`cannot find 'BrowseLabelFormatter'`, missing `shouldShowMediaFilterChips`).

- [ ] **Step 3: Implement `AuthenticatedCoverImage.swift`, `LibraryView.swift`, `SeriesDetailView.swift`, and `AppRouter.swift` (`RootNavigationView`)**

1. `AuthenticatedCoverImage.swift`: make `TaiyakuFormatters` `public` and extend `volumeNumberText(_ number: Double, end: Double? = nil) -> String` (format whole numbers as `Int` and fractional as concise decimal, e.g. `1.5`, appending `"–\(formattedEnd)"` when `end != nil`).
2. `LibraryView.swift`:
   - Add `BrowseLabelFormatter` and `LibraryMediaClassifier.shouldShowMediaFilterChips` outside `#if canImport(UIKit)`.
   - Replace local `@State private var selectedSourceID` with `environment.selectedLibraryScope` (and compute `scopedSeries` / `scopedContinueReading` via `environment`).
   - Show the library-aware scope chip bar only when `horizontalSizeClass == .compact` (disambiguating duplicate Taiyaku library names across multiple servers as `"\(library.name) (\(source.name))"`).
   - Set `.navigationTitle` to active scope name on regular width (`"Libraries"` for `.all`, `library.name` for `.taiyakuLibrary`, `source.name` for `.source`).
   - Gate `mediaFilterBar` on `shouldShowMediaFilterChips`; show `BrowseLabelFormatter.gridCountSummary(for: filteredSeries)` in header.
   - Render `.book` grid tiles as `Button` launching `environment.openStandaloneBook(series: item)` with `.contextMenu` (Read/Continue, Choose Edition via `.coordinatedChildSheet` `EditionPickerSheet`, Download honoring `MultiEditionDownloadPolicy`, Remove Download, Mark Read/Unread) and green offline indicator badge.
   - Render `SeriesGridTile` and `ContinueReadingCard` with `.lineLimit(2, reservesSpace: true)` and `.frame(maxWidth: .infinity, alignment: .topLeading)`; show `sourceName` only when `scope == .all` and `environment.sources.count > 1`.
   - Wire toolbar refresh button and `.refreshable` to `environment.refreshCurrentScope()`.
3. `SeriesDetailView.swift`:
   - Add `private let taiyakuLibraryID: String?` (default `nil` in `init(series:taiyakuLibraryID:)`).
   - Resolve `liveSeries` from `environment` / `CatalogStore` so renamed titles and updated counts reflect live.
   - Add `@State private var isHydratingRemote = false`; on `.task(id: series.id)` and `.refreshable`, call `environment.refreshSeriesDetail(series: liveSeries, taiyakuLibraryID: taiyakuLibraryID)` when source is `.taiyaku`.
   - Load volumes via `catalogStore.fetchVolumes(seriesID: series.id, taiyakuLibraryID: taiyakuLibraryID, includeEPUB: true)`.
   - Use `BrowseLabelFormatter.seriesDetailVolumeCountText(loadedCount: volumes.count, fallbackCount: liveSeries.volumeCount, isLoading: isHydratingRemote)` in header (eliminating `"0 volumes"` flash).
   - Apply `.lineLimit(2, reservesSpace: true)` + `.frame(maxWidth: .infinity, alignment: .topLeading)` to `volumeGridItem`.
4. `AppRouter.swift` (`RootNavigationView`):
   - Remove the `if #available(iOS 18.0, *) { adaptiveTabShell }` branch; use `if horizontalSizeClass == .regular { splitViewShell } else { tabViewShell }` for all iOS versions.
   - Build `splitViewShell`:
     - Top scrollable `List(selection:)` with `.listStyle(.sidebar)`:
       - Single Taiyaku source with libraries and no other sources -> single `Section(BrowseLabelFormatter.sidebarHeading)` containing `"All Libraries"` (`.library(.all)`) + each `TaiyakuLibrary`.
       - Multiple sources -> `Section(BrowseLabelFormatter.sidebarHeading)` with `"All Libraries"`, one `Section(source.name)` per Taiyaku source having libraries, and `"Other Sources"` section (only when non-empty) for OPDS, Local, and 0-library Taiyaku sources.
       - No sources -> `Section(BrowseLabelFormatter.sidebarHeading)` with `"All Libraries"`.
     - Bottom pinned `.safeAreaInset(edge: .bottom, spacing: 0)` footer with top `Divider()`, `.bar` background, and 3 full-width selectable buttons (`Downloads` with active count pill, `Sources`, `Settings`, min height 44pt, rounded selection highlight tinted with `TaiyakuTheme.accent`).
     - Detail column: `NavigationStack` keyed by `.id(environment.selectedDestination)` routing `.library(_)` -> `LibraryView()`, `.downloads` -> `DownloadsView()`, `.sources` -> `SourcesView()`, `.settings` -> `SettingsView()`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit`
Expected: ALL SwiftPM test suites PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/AppUI/AuthenticatedCoverImage.swift \
        clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibraryView.swift \
        clients/ios/Packages/TaiyakuKit/Sources/AppUI/SeriesDetailView.swift \
        clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift \
        clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppUITests.swift
git commit -m "feat(ios): add split sidebar libraries, web browse parity, and aligned cover grids"
```

---

### Task 9: Full Multi-Platform Verification, iOS Simulator Build & Branch Review

**Files:**
- Verify only (no planned code edits unless review/build finds an issue).

- [ ] **Step 1: Run full SwiftPM test suite**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit`
Expected: 0 failures across all targets (`CoreModelsTests`, `StorageTests`, `TaiyakuAPITests`, `OPDSClientTests`, `TaiyakuDesignTests`, `AppUITests`, `ArchiveReaderTests`, `DownloadEngineTests`, `ReaderEngineTests`).

- [ ] **Step 2: Run Web tests, lint, and typecheck**

Run:
```bash
pnpm --dir web exec vitest run --project node tests/contracts.test.ts tests/index.css.test.ts tests/qr.test.ts tests/readerTitle.test.ts tests/library.test.ts
pnpm --dir web exec vitest run --project jsdom tests/Sidebar.test.tsx
pnpm --dir web run lint
pnpm --dir web run typecheck
```
Expected: ALL PASS with 0 errors.

- [ ] **Step 3: Run targeted Rust tests**

Run: `cargo test -p taiyaku-core -p taiyaku-library -p taiyaku-serve`
Expected: ALL PASS with 0 failures.

- [ ] **Step 4: Regenerate Xcode project and build iOS app for Simulator**

Run:
```bash
xcodegen generate --spec clients/ios/project.yml
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku \
  -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' build
```
Expected: `** BUILD SUCCEEDED **` with zero Swift 6 concurrency or UIKit compilation errors. (Verify `git status` stays clean if `xcodegen` regenerates ignored/tracked files.)

- [ ] **Step 5: Run full branch diff review before opening PR**

Inspect `git diff main...HEAD` via a fresh review subagent, address any findings, report review results to user, then open PR (title <= 65 chars on `forge.daveynet.xyz`).
