# iOS OPDS Libraries, Sorting, and Filtering Design

Date: 2026-12-20
Scope: Native iOS app (`clients/ios/`, `TaiyakuKit`) — `OPDSClient`, `CoreModels`, `Storage`, `AppUI`, and `clients/ios/README.md`.

## 1. Intent and Why

Today, every OPDS source on iOS (such as Komga or Stump) flattens the entire server into a single sidebar row (`Other Sources`) and displays all series in a hardcoded `updatedAt DESC` grid with no sort control. A Komga server with separate **Comics**, **Manga**, **Graphic Novels**, **Light Novels**, and **Literature** libraries gets dumped into one mixed, arbitrarily ordered grid—and Western comics share both the `"Manga"` media chip label and a single source-wide reading direction default with Japanese manga.

The owner does **not** want a raw OPDS folder/file-tree browser as the primary experience. OPDS sources should feel as close to Taiyaku's own Library UI as OPDS metadata honestly supports: cover grids, first-class per-library navigation in the sidebar and compact picker, per-library reading direction defaults, and real sorting and filtering across Library views.

## 2. Goals, Non-Goals, and Anti-Goals

### Goals
1. **First-class OPDS libraries:** Discover and persist libraries exposed by multi-library OPDS servers—verified live against multi-library Komga OPDS 2.0 and Stump OPDS 1.2 & 2.0 servers, and supporting Kavita OPDS 1.2 and Taiyaku OPDS 1.2 by the same pattern—while keeping single-library OPDS servers (Calibre-Web, COPS, Standard Ebooks, or a Komga/Stump server with only 1 library) as a clean single source row in the UI.
2. **Taiyaku-like navigation without sidebar bloat:** Show each OPDS source with ≥ 2 libraries as a collapsible sidebar section (with an "All in `<Source>`" entry plus each library) and a clean compact library picker on iPhone, with Continue Reading and Library Search scoped to the active OPDS library.
3. **Universal Library Sort & Status Filters:** Add a toolbar Sort & Filter menu (`Default` on Taiyaku libraries, `Title A–Z`, `Title Z–A`, `Recently Added / Updated`, `Most Unread`) plus quick status filters (`All`, `Unread`, `In Progress`, `Downloaded`) across all Library scopes (OPDS, Taiyaku, Local, and All Libraries).
4. **Honest media labels & per-OPDS-library reading direction:** Stop labelling Western comics as `"Manga"` in mixed-media filter chips, and allow each OPDS library (e.g., Komga `Comics` vs `Manga`) to hold its own LTR/RTL default under **Settings → Reading Direction**.
5. **Faster, cleaner Komga crawls:** Prefer the `Libraries` hub when present and skip facet groups such as Komga's `Publisher` (`?publisher=...`) links so refreshes do not waste requests crawling 100+ publisher facets or duplicating global + per-library series feeds.

### Non-Goals
- Crawling OPDS **Collections**, **Read Lists**, **Smart Filters**, or **Publishers/Tags/Genres** into the main Library sidebar or filter UI (deferred; e.g., large Komga servers can have 100+ Read Lists).
- Removing `OPDSCatalogBrowserView` from **Sources** (it stays available as a fallback raw catalog browser for ad-hoc OPDS browsing).
- Syncing OPDS library arrangement or sort preferences to a Taiyaku server (remains device-local; does not touch `/api/me/library-arrangement` from `O932`).
- Reading per-book `readingProgression` by fetching individual Divina publication manifests during catalog crawl (live Komga OPDS 2.0 omits `readingProgression` from series feeds; fetching manifests per book would multiply crawl requests by 10–20×).

### Anti-Goals
- **Raw file-tree / feed-drilling UX** as the default way to browse an OPDS source.
- **Sidebar clutter** where multi-library OPDS servers force Taiyaku libraries or sidebar controls off-screen with no way to collapse them.
- **Breaking `#481` OPDS crawl safety** (two-complete-crawl deletion guard, partial-crawl preservation, server-move recognition, and download/progress preservation).
- **Regressing single-library OPDS catalogs** (Calibre-Web, COPS, Standard Ebooks) by inventing fake libraries out of author/tag/shelf links.

## 3. Constraints and Existing Foundations

### Verified Live & Documented OPDS Server Layouts
Inspected live against Komga and Stump OPDS servers on 2026-12-20 and cross-checked with `CatalogList.swift` and server docs:

| Server | How Libraries Are Exposed | Inside Each Library | Notes |
| --- | --- | --- | --- |
| **Komga OPDS 2.0** (live) | Root `/opds/v2/catalog` has `groups["Libraries"].navigation` listing `/opds/v2/libraries/<id>` | `Recommended` (self), `Browse` (`/opds/v2/libraries/<id>/browse`), optional `Collections`/`Read lists`. `Browse` has `groups["Series"]` (paginated `?page=N`) and `groups["Publisher"]` (`?publisher=...` facets) | Skip `Publisher` facet group and `?publisher=` query links; skip `Collections`, `Read lists`, `Keep Reading`, `Latest*` |
| **Stump OPDS 2.0** (live) | Root `/opds/v2.0/catalog` has `groups["Libraries"].navigation` listing `/opds/v2.0/libraries/<uuid>` | `navigation["All Series"]` → `/opds/v2.0/libraries/<uuid>/series` (paginated), plus `Library Books - All/Latest` and `Library Series` preview groups | Follow `All Series` inside each library |
| **Stump OPDS 1.2** (live) | Root `/opds/v1.2/catalog` has entry `All libraries` (`id="allLibraries"`, `/opds/v1.2/libraries`) → child entries `/opds/v1.2/libraries/<uuid>` | Direct paginated series entries plus `All books` (`/libraries/<uuid>/books`) | Skip `All books` under library; crawl series entries |
| **Kavita OPDS 1.2** (documented) | Root `/api/Opds/{key}` has `Libraries` (`/api/Opds/{key}/libraries`) → child entries `/api/Opds/{key}/libraries/{id}` | Paginated series entries | Matches Stump 1.2 shape |
| **Taiyaku OPDS 1.2** (in-repo) | Root `/opds/v1.2` has `Libraries` (`/opds/v1.2/libraries`) → child entries | Series / works | Matches Stump 1.2 shape |
| **Calibre-Web / COPS / Standard Ebooks** | No `Libraries` hub | Flat catalog + taxonomy facets | `OPDSLibraryIndex.libraries` stays empty; single source row |

### Technical Constraints
- Deployment target iOS 17.0; `swift test --package-path clients/ios/Packages/TaiyakuKit` must remain runnable on macOS (`#if canImport(UIKit)` gating).
- UI must follow `TaiyakuDesign` / iOS 26 Liquid Glass conventions (`clients/ios/README.md`: no glass-on-glass nesting, native `Menu` / toolbar items, `TaiyakuGlassGroup` for floating chrome).
- Latest SQLite migration is `v16_taiyaku_book_cache`; new schema work lands in `v17_opds_libraries`.
- Compatibility with `O932` (Library groups PR 3): OPDS collapsible source sections live purely on-device and do not interfere with Taiyaku's server-managed `library_arrangement`.

## 4. Approaches Considered

1. **Approach 1 (Selected): First-class OPDS Libraries (collapsible sidebar sections) + Universal Sort & Filters + Per-Library Reading Direction.**
   - *Trade-offs:* Matches Taiyaku's Library UI natively, eliminates file-tree browsing, separates Comics from Manga cleanly via the server's own libraries, lets each OPDS library hold its own LTR/RTL default, and speeds up Komga crawls by skipping publisher facets. Requires SQLite migration `v17_opds_libraries`, updating `OPDSAdapter` to prefer `Libraries` hubs when present, and extending `LibraryScope` and `DirectionTarget`.
2. **Approach 2: Keep OPDS as one sidebar row and add an in-view horizontal library chip bar + Sort/Filters.**
   - *Trade-offs:* Smaller sidebar diff, but awkward on iPad when scrolling across a dozen+ Komga libraries every time you switch and inconsistent with how Taiyaku libraries live in the sidebar. Rejected in favor of Approach 1 with collapsible sections.
3. **Approach 3: Approach 1 plus OPDS Collections and Read Lists.**
   - *Trade-offs:* Crawling large Read List collections on Komga would add hundreds of extra requests per refresh and extra schema complexity for marginal daily benefit. Deferred as a possible future PR.

## 5. Detailed Design

### 5.1 OPDS Library Discovery & Crawl (`OPDSClient`)

#### New Model (`CoreModels`)
Add `OPDSLibrary`:
- `id: String` — `"\(sourceID):opds-lib:\(remoteKey)"`
- `sourceID: String`
- `remoteKey: String` — stable server-relative identifier derived from the library link's path (normalized path tail after `/libraries/`, e.g. `"0000000COMICS"` on Komga or `"11111111-..."` on Stump; falling back to percent-decoded path + query without scheme/host/port when not under `/libraries/`). Using a host-independent `remoteKey` ensures library IDs and reading-direction overrides survive server address/host moves (`#481`).
- `name: String` — trimmed link title (fallback to `remoteKey` if blank).
- `sortOrder: Int` — 0-based order advertised by the server's Libraries feed/group.

Extend `OPDSLibraryIndex` with:
- `libraries: [OPDSLibrary]`
- `seriesLibraryIDs: [String: Set<String>]` — maps each normalized `Series.id` to the set of `OPDSLibrary.id` values under which it was reached.

#### Library Hub Detection & Crawl Priority (`OPDSAdapter`)
1. **Detecting a Libraries hub at the root (depth 0):**
   - **OPDS 2.0 inline group:** A root `OPDSGroup` whose normalized title is `"libraries"` / `"all libraries"` (or whose self link path ends in `/libraries`) AND whose `navigation` contains one or more crawlable library links whose href is distinct from the hub itself and not a shelf/action (`recommended`, `browse`, `collections`, `readlists`, `keep-reading`, `latest`). *(Matches live Komga OPDS 2.0 and Stump OPDS 2.0.)*
   - **Navigation link hub:** A root `OPDSLink` whose title is `"libraries"` / `"all libraries"` or whose path ends in `/libraries` (and not `/libraries/browse`, `/libraries/collections`, etc.). *(Matches live Stump OPDS 1.2, Kavita, and Taiyaku OPDS 1.2.)* When followed, its child navigation links (excluding self/shelves/actions like `Recommended`, `Browse`, `Collections`, `Read lists`) are the server's libraries.
   - **Guard against false positives:** Ignore links that lead to a publication directly, templated links, or links classified as `.selection` / `.shelf`. If a Libraries hub yields 0 valid library entries, fall back to the existing root crawl logic untouched.
2. **Crawling through Libraries first:**
   - When a Libraries hub is found, **prefer crawling each discovered library FIRST** (over a global `"All Series"` or `"Browse"` hub at the root), passing that library's `OPDSLibrary.id` as `activeLibraryID` down the recursive crawl.
   - Inside each library:
     - **Komga pattern:** `/opds/v2/libraries/<id>` lists `Recommended` (self), `Browse` (`/opds/v2/libraries/<id>/browse`), and optional `Collections`/`Read lists`. Recognize `Browse` inside a library scope as the library's series list (not a shelf to skip!), follow `groups["Series"]` and its `next` pages, and **skip** `groups["Publisher"]` (and any navigation link whose query contains facet parameters such as `publisher=`, `author=`, `genre=`, `tag=`, `language=`, `rating=`, `format=`).
     - **Stump 2.0 pattern:** `/opds/v2.0/libraries/<uuid>` has `navigation["All Series"]` (`/libraries/<uuid>/series`) → follow it and paginate; skip `Library Books - All/Latest` and preview `Library Series` groups.
     - **Stump 1.2 / Kavita pattern:** `/libraries/<id>` directly lists paginated series entries; skip `All books` (`/libraries/<id>/books`).
   - **Global fallback (`setAsideOtherLists`):** Keep the root's global `"All Series"` / `"All Books"` link set aside (with `activeLibraryID = nil`) ONLY if needed to catch uncategorized standalone books not in any library? **Our call:** On servers where `Libraries` covers all series (Komga, Stump, Kavita), every series already lives in a library, and every visited series URL is in `state.visitedURLs` — however, re-fetching dozens of pages of Komga's global `/opds/v2/libraries/browse` just to check for duplicates would waste many requests per refresh! Therefore, when a root `Libraries` hub is successfully discovered and yields ≥ 1 library, treat global `"All Series"` / global `"Browse"` (`/libraries/browse`) as redundant with the libraries (just as `"All Series"` today treats shelves as redundant), while still keeping uncategorized non-shelf links if any exist.
   - **Shared series across libraries:** If the same series URL appears under two libraries, `CrawlState` must record the second library's `activeLibraryID` in `seriesLibraryIDs` even when the series URL is already in `visitedURLs` (so no duplicate network fetch occurs, yet both library memberships are captured).
3. **Facet-skipping improvement (`CatalogList` / `OPDSAdapter`):**
   - Treat OPDS 2.0 `OPDSGroup` titled `"Publisher"`, `"Publishers"`, `"Author"`, `"Authors"`, `"Genre"`, `"Genres"`, `"Tag"`, `"Tags"`, `"Language"`, `"Languages"` as `.selection` (never crawled as series).
   - Treat links whose query string filters by facet keys (`publisher`, `author`, `genre`, `tag`, `language`, `rating`, `format`) when the base path is already visited as `.selection`.
   - This eliminates dozens to hundreds of redundant Komga `?publisher=` facet fetches on every refresh.

### 5.2 Storage Schema & Crawl Persistence (`Storage`)

#### Migration `v17_opds_libraries` (`DatabaseManager.swift`)
```sql
CREATE TABLE opds_libraries (
    id TEXT PRIMARY KEY NOT NULL,
    sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
    remoteKey TEXT NOT NULL,
    name TEXT NOT NULL,
    sortOrder INTEGER NOT NULL DEFAULT 0
);
CREATE UNIQUE INDEX idx_opds_libraries_source_remote ON opds_libraries(sourceID, remoteKey);
CREATE INDEX idx_opds_libraries_sourceID ON opds_libraries(sourceID);

CREATE TABLE opds_library_series (
    libraryID TEXT NOT NULL REFERENCES opds_libraries(id) ON DELETE CASCADE,
    seriesID TEXT NOT NULL REFERENCES series(id) ON DELETE CASCADE,
    sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
    PRIMARY KEY (libraryID, seriesID)
);
CREATE INDEX idx_opds_library_series_seriesID ON opds_library_series(seriesID);
CREATE INDEX idx_opds_library_series_sourceID ON opds_library_series(sourceID);

-- Taiyaku server recency proxy (`SeriesCard.added` / `WorkCard.id`) and server-side finished count
-- so `Recently Added / Updated` and `In Progress` work accurately on Taiyaku without hydrating volumes.
ALTER TABLE series ADD COLUMN addedOrder INTEGER;
ALTER TABLE series ADD COLUMN finishedCount INTEGER;
ALTER TABLE taiyaku_library_series ADD COLUMN addedOrder INTEGER;
ALTER TABLE taiyaku_library_series ADD COLUMN finishedCount INTEGER;
```
- Populate `addedOrder` (`TaiyakuSeriesCardDTO.added` for series, `TaiyakuWorkCardDTO.id` for standalone works) and `finishedCount` (`TaiyakuSeriesCardDTO.finished` for series, `work.finished.map { $0 ? 1 : 0 }` for standalone works) during Taiyaku library sync and detail refresh (`TaiyakuClient` / `CatalogStore`), keeping `finishedCount` `NULL` for older Taiyaku servers that omit `finished` and for OPDS/Local rows.
- When `upsertSeriesDetail` refreshes an existing Taiyaku series, do **not** bump `series.updatedAt` to a newer wall-clock `syncTimestamp` (keep `addedOrder` as Taiyaku's authoritative recency key).

#### Persistence & `#481` Safety Rules (`CatalogStore.swift`)
- `addCrawled(...)` accepts `libraries: [OPDSLibrary] = []` and `seriesLibraryIDs: [String: Set<String>] = [:]`.
- **Upserting libraries:** Upsert discovered `opds_libraries` rows (`ON CONFLICT(id) DO UPDATE SET name = excluded.name, sortOrder = excluded.sortOrder`). On a **partial crawl**, never delete existing `opds_libraries` or `opds_library_series` rows—only add/update what was seen.
- **Pruning on complete crawl (`finishCompleteCrawl`):** After `finishCompleteCrawl` removes gone volumes/empty series:
  - Replace/prune `opds_library_series` memberships only for series that were actually crawled in that complete crawl (preserving memberships of kept downloaded/in-progress series whose library still exists).
  - Delete `opds_libraries` rows that were not returned by the complete crawl **only if** they have zero remaining rows in `opds_library_series`. (If a user still holds a downloaded/in-progress volume in a removed library, that library stays visible until the download is deleted and marked unread, matching `#481`.)
- **Series ID moves & duplicate joins:**
  - Inside `db.moveSeries(from: oldID, to: newID, ...)`, migrate `opds_library_series` rows from `oldID` to `newID` (`INSERT OR IGNORE` + delete old) so server moves never strip a series from its OPDS library.
  - When `join(duplicates:)` merges two volumes/series, union their `opds_library_series` memberships onto the surviving series.
- **Query APIs:**
  - `fetchOPDSLibraries(sourceID: String? = nil) throws -> [OPDSLibrary]` ordered by `sortOrder ASC, name COLLATE NOCASE ASC, id ASC`.
  - `fetchOPDSLibraryIDs(forSeriesID: String, sourceID: String) throws -> [String]` (returns `remoteKey`s for reading-direction resolution).
  - Extend `fetchSeries`, `fetchContinueReading`, `fetchVolumeSearchMetadata`, and `fetchMediaKindsBySeriesID` to accept `opdsLibraryID: String? = nil` (joining `INNER JOIN opds_library_series ols ON ols.seriesID = s.id AND ols.libraryID = ?` when set).
  - Extend `fetchSeries` (or provide a pure-Swift / SQL helper) to support `LibrarySortOrder` and `LibraryStatusFilter` consistently across all scopes.

### 5.3 Navigation, Sidebar, Compact Chips, and Search (`AppUI`)

#### Scope Model (`AppRouter.swift`)
Extend `LibraryScope`:
```swift
public enum LibraryScope: Sendable, Hashable {
    case all
    case taiyakuLibrary(sourceID: String, libraryID: String)
    case opdsLibrary(sourceID: String, libraryID: String)
    case source(sourceID: String)
}
```
When an OPDS library is deleted (on source deletion or complete crawl), `AppEnvironment` falls back `selectedDestination` from `.library(.opdsLibrary(sourceID, libraryID))` to `.library(.source(sourceID))` (if the source still exists) or `.library(.all)`—mirroring existing `.taiyakuLibrary` fallback behavior.

#### iPad / Regular Sidebar (`AppRouter.swift`)
- Each Taiyaku source with libraries keeps its section as today.
- Each **OPDS source with 2 or more discovered libraries** (`libraries.count >= 2`) gets its own **collapsible section** (`Section` with `isExpanded` binding / `DisclosureGroup`-style header matching SwiftUI `.listStyle(.sidebar)` native collapsible sections):
  - First row inside the section: **`All in <Source>`** (with the source's icon) → `.library(.source(sourceID: source.id))` so users can still view the entire OPDS server at once.
  - Followed by each `OPDSLibrary` row (`Label(library.name, systemImage: "tray.full")`) → `.library(.opdsLibrary(sourceID: source.id, libraryID: library.id))`.
  - **Default expanded state (our call):** Persisted per `sourceID` in `UserDefaults`. Default to **collapsed** when the OPDS source has more than 5 libraries and at least one other source exists (so a large multi-library OPDS server doesn't flood the sidebar on first upgrade), and **expanded** otherwise (e.g. if Komga is the only source, or has ≤ 5 libraries). Tapping the section disclosure toggles and saves the state.
- **Single-library OPDS flattening (our call):** If an OPDS server has **0 or 1** discovered library (Calibre-Web, COPS, Standard Ebooks, not yet refreshed, or a Komga/Stump server configured with only 1 library), keep it as a single row under **`Other Sources`** (avoiding a redundant `All in <Source>` + 1-library section). When `count == 1`, the single `OPDSLibrary` row and its `opds_library_series` memberships are still persisted in SQLite so adding a second library later seamlessly expands the sidebar without losing memberships or direction preferences.

#### iPhone / Compact Scope Bar (`LibraryView.swift`)
- Keep the horizontal scope chip strip clean and scannable—do **not** dump every OPDS library chip inline into the top strip!
- **Our call for compact OPDS libraries:**
  - When an OPDS source has `libraries.count >= 2`, it appears in the top horizontal scope strip as **one source chip** (e.g. `Example Komga`, or `Example Komga · Comics ▾` highlighted when one of its libraries is active).
  - A **native `Menu` on that OPDS source chip** (listing `All in <Source>` + all discovered libraries in server order with a checkmark on the active one) keeps the iPhone UI single-row, zero-clutter, and 1–2 taps away even for servers with many libraries. *(When `libraries.count <= 1`, the chip stays a plain button selecting `.source(sourceID:)`.)*
  - *Changed 2026-12-25: this holds beside other sources. The only source has a plain chip for each library (the library groups design of 2026-12-18, "iOS").*

#### Library Search (`LibrarySearch.swift`)
- Handle `.opdsLibrary(sourceID: id, libraryID: libraryID)` in `LibrarySearch.Snapshot`:
  - `targets` is empty (no Taiyaku remote search).
  - Queries `catalog.fetchSeries(sourceID: id, opdsLibraryID: libraryID, ...)` and `catalog.fetchVolumeSearchMetadata(sourceID: id, opdsLibraryID: libraryID)`.
  - Searching inside `Example Komga → Comics` searches only Comics, with the existing `"All Libraries"` chip to widen and `"Comics"` chip to narrow back.

### 5.4 Universal Sort & Filter Controls (`LibraryView.swift`)

Applies consistently across **every** Library scope (`.all`, `.taiyakuLibrary`, `.opdsLibrary`, `.source`):

#### Sort Order (`CoreModels.LibrarySortOrder`)
```swift
public enum LibrarySortOrder: String, CaseIterable, Sendable, Hashable, Identifiable {
    case `default`           // Taiyaku libraries: server order (`ls.sortOrder`, series then standalone books); OPDS / Local / All: Title (A–Z)
    case titleAscending      // "Title (A–Z)" — case-insensitive natural sort across all items
    case titleDescending     // "Title (Z–A)"
    case recentlyUpdated     // "Recently Added / Updated"
    case mostUnread          // "Most Unread" (`unreadCount DESC`, title ASC)
}
```
- **Default behavior (decided by owner, 1A):**
  - The initial sort preference is `.default`:
    - On **Taiyaku libraries** (`.taiyakuLibrary`), `.default` preserves the server's `taiyaku_library_series.sortOrder ASC` ordering (series alphabetically, then unfiled books alphabetically), matching existing Taiyaku library parity.
    - On **OPDS sources, OPDS libraries, Local Imports, and All Libraries**, `.default` sorts by **Title (A–Z)** (`localizedStandardCompare`, stable tie-break on `id`) instead of the old hardcoded `updatedAt DESC`.
  - Explicitly picking **Title (A–Z)** interleaves series and standalone books alphabetically in any scope (including Taiyaku libraries).
  - In the Sort menu, show **`Default (Server Order)`** only when the active scope is a Taiyaku library (or show `Default` when in Taiyaku and highlight `Title (A–Z)` when in OPDS/Local/All so there are no duplicate identical choices in OPDS!).
- **`Recently Added / Updated` semantics (decided by owner, 1A):**
  - On **Taiyaku scopes** (`.taiyakuLibrary` or `.source` for a Taiyaku source): sort by `addedOrder DESC` (highest `SeriesCard.added` / `WorkCard.id` first, falling back to `title ASC`), matching the web app's `Recently added` order rather than wall-clock sync/open time.
  - On **OPDS / Local scopes**: sort by `updatedAt DESC, title ASC` using real feed `<updated>` / import timestamps.
  - On **All Libraries** (`.all`, mixing Taiyaku `addedOrder` and OPDS/Local `updatedAt`): sort items with real timestamps (OPDS/Local) by `updatedAt DESC` and Taiyaku items by `addedOrder DESC` (our call: group or sort within each source's native recency without letting a wall-clock `syncTimestamp` float every Taiyaku item above OPDS—specifically, for `.all` under `recentlyUpdated`, order by `updatedAt DESC` only for non-Taiyaku items and `addedOrder DESC` for Taiyaku items, e.g. Taiyaku items ordered by `addedOrder DESC` alongside OPDS/Local ordered by `updatedAt DESC`—builder chooses the clean deterministic tie-breaker and avoids comparing raw `work.id` against Unix epoch timestamps).
- **Persistence (our call):** Saved globally in `UserDefaults` as a single library browse sort preference.
- **Search interaction (our call):** While a search query is active, suspend the entire **Sort & Filter** toolbar menu (matching how `selectedMediaFilter` already suspends during search so `LibrarySearch` relevance ranking stays clean and unmodified).

#### Status Filter (`CoreModels.LibraryStatusFilter`)
```swift
public enum LibraryStatusFilter: String, CaseIterable, Sendable, Hashable, Identifiable {
    case all                 // "All" — DEFAULT
    case unread              // "Unread" (`series.unreadCount > 0`)
    case inProgress          // "In Progress" (mid-volume OR partial series progress, local or server-synced)
    case downloaded          // "Downloaded" (available offline: completed download OR Local Import)
}
```
- **`In Progress` predicate (decided by owner, 2A):** A series matches `.inProgress` if **any** of the following holds:
  1. At least one volume in the series has an incomplete local `reading_progress` row (`isCompleted == 0`, matching `fetchContinueReading` so every Continue Reading item is also visible under `In Progress`).
  2. At least one hydrated volume in the series has `serverReadState == .inProgress`.
  3. Server counts on the series (or active `taiyaku_library_series` projection) report either a mid-volume started book (`finishedCount != nil && (volumeCount - unreadCount - finishedCount!) > 0`) **or** partial series progress (`finishedCount != nil && finishedCount! > 0 && unreadCount > 0`, e.g., Vol. 1 finished and Vol. 2 unread).
  4. When `finishedCount == nil` (OPDS, Local, or older Taiyaku servers): partial series progress (`unreadCount > 0 && unreadCount < volumeCount`) in addition to (1) and (2).
- **`Downloaded` predicate (our call):** A series matches `.downloaded` if at least one volume in the series has a completed download in `downloads` **or** the series belongs to a `.local` source (Local Imports are always available offline on device).
- **`Continue Reading` interaction (our call):** Filter the `Continue Reading` shelf consistently with the active status filter (matching how `selectedMediaFilter` already filters `Continue Reading`):
  - `.all` / `.inProgress` / `.unread`: keep eligible in-progress volumes visible (an in-progress volume is not yet finished).
  - `.downloaded`: show only Continue Reading volumes that are available offline (completed download or Local Import).
- **Persistence (our call):** Session-only `@State` in `LibraryView` (persists across scope switches during the session, resets to `.all` on relaunch, shows a filled/tinted toolbar button indicator when active, and offers a `"Clear Filters"` button in the empty state).
- **Toolbar UI:** One compact trailing native `Menu` button (`line.3.horizontal.decrease.circle`, filled/tinted when a non-default status filter is active) containing two labeled sections: **Sort By** and **Filter**, keeping the iPhone navigation bar uncrowded beside Refresh and Select.

#### Media Filter Chip Label (`LibraryMediaFilter`)
- Keep the existing horizontal chips shown only when the active scope contains **both** `.comic` and `.epub` items.
- Rename `.manga`'s display title and heading title from `"Manga"` to **`"Comics & Manga"`** (preserving `rawValue = "manga"` for any existing code/serialization compatibility) so Western comics in Komga or `All Libraries` are not mislabelled as `"Manga"`.

### 5.5 Per-OPDS-Library Reading Direction (`CoreModels`, `Storage`, `AppUI`)

#### Target & Resolution (`DirectionChoice.swift`, `DirectionIdentity.swift`, `DirectionCoordinator.swift`)
- Extend `DirectionTarget` with `case localLibrary(String)` (where the associated `String` is `OPDSLibrary.remoteKey`; `isItemTarget == false`).
- Encode/decode `.localLibrary(remoteKey)` in `DirectionStore` under the OPDS source's local scope (never queued for Taiyaku server sync).
- **Resolution order for an OPDS comic** (updating `DirectionContext` so an OPDS source can distinguish library-level choices from the source-level fallback):
  1. Explicit series/title pin (`.localSeries` / `.localTitle`)
  2. Agreement across configured OPDS libraries holding the series (`.localLibrary(...)`) — if all configured libraries for that series agree, use that direction; if two libraries disagree (rare), skip to the next level.
  3. Explicit OPDS source default (`.localSource`) — preserved for backwards compatibility and for single-library OPDS sources or series outside any library.
  4. Device global default (`.global`, defaults to RTL).
- Update `DirectionIdentity`:
  - `contextFromResolved` for `.opds` populates `libraries` with the series's `Set<DirectionTarget>` of `.localLibrary(remoteKey)` from `CatalogStore.fetchOPDSLibraryIDs(forSeriesID:sourceID:)`, alongside `.localSource` as the source fallback.
  - `validatedSavedContext` for `.opds` retains `.localLibrary` targets on saved `DownloadRecord.directionContext` so offline downloaded OPDS comics keep their library's LTR/RTL direction!
  - `refreshSavedDownloadDirectionContexts` updates saved download contexts after each OPDS crawl so newly discovered OPDS libraries propagate to existing downloads.
- **Settings → Reading Direction (`DirectionSettingsView.swift`):**
  - Under **On This Device**, when an OPDS source has **2 or more** discovered libraries (`libraries.count >= 2`), show a disclosure/drill-down row (e.g. `Example Komga` · `2 library overrides`) that expands/pushes to show the source default (`Use global (RTL)`) and each OPDS library picker (`Comics`, `Manga`, `Graphic Novels`, ..., each showing `Use source (RTL)` when unset).
  - When an OPDS source has **0 or 1** discovered library, show the single source row as today (no redundant drill-down for 1 library; if a 1-library OPDS server later adds a 2nd library, its existing `.localSource` default continues to serve as the parent fallback for both libraries).
- **Cleanup rules (our call, matching `#481`):**
  - Deleting an OPDS source deletes all its `.localLibrary` choices (already scoped by `sourceID`).
  - Moving an OPDS source to an **unrecognized server** (complete crawl recognizing 0 pre-move books, `#481`) drops **all** pre-move `.localLibrary` choices for that source—even when `remoteKey` collides (e.g., Kavita/Taiyaku sequential `/libraries/1`, `/libraries/2`)—except any `.localLibrary` targets still referenced by orphaned downloads in `downloads.directionContext.libraries` (extending `DirectionStore.directionTargetsOfDownloadsWithoutVolume`). Moving the **same** server to a new hostname/port keeps `.localLibrary` choices because `remoteKey` is host-independent.
  - When a complete crawl on the same server removes a library that no longer has any kept series (and no orphaned download references it), delete its `.localLibrary` choice.

## 6. Decisions Made vs. Left to the Builder

### Decided by the User
- Avoid a raw file-tree/feed-drilling UI for OPDS; make OPDS sources feel like Taiyaku's Library view.
- Use **Approach 1**: first-class OPDS libraries (collapsible sidebar sections), universal Library Sort & Filters, and per-OPDS-library reading direction.
- Skip OPDS Collections/Read Lists in this PR.
- **Sort on Taiyaku (1A):** Keep `Default` (server order) for Taiyaku libraries while defaulting OPDS / Local / All Libraries to `Title (A–Z)`, and persist Taiyaku's `added` recency proxy (`addedOrder`) in migration `v17` so `Recently Added / Updated` works on Taiyaku too.
- **`In Progress` filter (2A):** Persist Taiyaku's `finishedCount` in migration `v17` and count both mid-volume progress (local or synced from web) and partial series progress (e.g., Vol. 1 finished, Vol. 2 unread) as `In Progress`.

### Calls Proposed Here (Confirm or Override)
1. **Toolbar layout:** Combine **Sort By** and **Filter** (`All / Unread / In Progress / Downloaded`) in one native trailing `Menu` button, and suspend the menu during active search so search relevance ranking stays unmodified.
2. **Downloaded filter & Continue Reading:** Count Local Imports (`SourceKind.local`) as offline/available under `Downloaded`, and filter the `Continue Reading` shelf consistently with the active status filter.
3. **Media chip rename:** Rename `.manga` display label to `"Comics & Manga"` when both comics and books exist in scope.
4. **Sidebar & single-library OPDS flattening:** Only expand an OPDS source into a collapsible sidebar section, compact library menu chip, and Reading Direction drill-down when it has **2 or more** libraries (`count >= 2`); when `count == 1`, still persist the 1 library row in SQLite while keeping a single flat row in the UI. Collapse sections with > 5 libraries by default when another source is present; remember toggle state per `sourceID`.
5. **Unrecognized OPDS server move (`#481` parity):** When a complete crawl after a server change recognizes 0 pre-move books, drop **all** pre-move `.localLibrary` direction choices (even on colliding integer IDs like `/libraries/1`), except targets referenced by orphaned downloads.
6. **Komga crawl deduplication:** When a root `Libraries` hub yields ≥ 1 library, skip crawling the redundant root global `Browse` / `All Series` feed and skip `Publisher` / facet groups.

### Left to the Builder
- Exact SQL index tuning and query batching for `In Progress` and `Downloaded` status filters (avoiding N+1 queries on large series grids).
- Exact SwiftUI implementation of collapsible sidebar sections across iOS 17 `NavigationSplitView` and iOS 18+ `TabView(.sidebarAdaptable)` (verified on iPhone & iPad simulators).
- Exact `DirectionContext` / `DirectionChoice` helper API shape for the 4-level OPDS precedence (`item → library agreement → source → global`) without breaking existing Taiyaku 3-level tests.
- Full test fixtures in `OPDSClientTests`, `StorageTests`, `AppUITests`, and `DirectionTests` covering Komga OPDS 2.0, Stump OPDS 1.2 & 2.0, Kavita OPDS 1.2, and single-library Calibre-Web/COPS catalogs, plus updating `clients/ios/README.md`.

## 7. Verification Plan
1. `swift test --package-path clients/ios/Packages/TaiyakuKit` (all unit + loopback + contract tests green on macOS).
2. Simulator tests (`AppUITests/AuthenticatedCoverImageTests`, `ReaderOnScreenTests`) and XcodeGen + iPhone 17 Pro & iPad Pro 13-inch (M5) Simulator builds.
3. Live verification against multi-library Komga OPDS 2.0 (skipping publisher facets) and Stump OPDS 1.2 & 2.0 servers to verify library discovery, speed, sorting, filtering, and per-library Comics (LTR) vs Manga (RTL) reading direction.
4. Hand-mutation verification of key invariants (skipping publisher facets, preserving memberships across partial crawl & server move, sort order stability, OPDS library direction precedence) before merge.
