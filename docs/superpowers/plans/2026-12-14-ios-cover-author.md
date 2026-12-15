# iOS Cover Placeholder Author Display Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Decode, persist, extract, and display optional `author` below `title` in `AuthenticatedCoverImage`'s cover placeholder across Taiyaku, OPDS, and local EPUB library views.

**Architecture:** Thread author metadata through `CoreModels` (`Series`, `Volume`, and library memberships), GRDB migrations `v6_catalog_author` and `v7_library_volume_author`, `TaiyakuDTOs`/`TaiyakuClient`, `EPUBArchive` (`primaryAuthor` with `aut`-first selection), `OPDSAdapter`, and `AppRouter` local imports. Extract a platform-independent `CoverPlaceholderContent` helper in `AuthenticatedCoverImage.swift` so placeholder title/author normalization and compact-width suppression are unit-tested under macOS SwiftPM while `AuthenticatedCoverImage` renders the author line on UIKit/iOS.

**Tech Stack:** Swift 6.0, SwiftPM (`TaiyakuKit`), Swift Testing (`import Testing`), GRDB 7, ZIPFoundation, SwiftUI / UIKit (`xcodebuild`).

**Spec:** `docs/superpowers/specs/2026-12-14-ios-cover-author-design.md`

## Global Constraints

- Platforms: `.iOS(.v17)` and `.macOS(.v14)` (`swift-tools-version: 6.0` in `clients/ios/Packages/TaiyakuKit/Package.swift`); SwiftPM tests must pass on macOS where `canImport(UIKit)` is `false`, and iOS Simulator build must pass via `xcodebuild`.
- Backward compatibility: all new `author` parameters default to `nil`; older Taiyaku servers omitting `"author"` must decode cleanly; existing v5 and v6 on-disk SQLite databases must migrate cleanly to v7 without data loss.
- Zero render-time I/O: cover placeholders must never touch disk or network.
- Separate iOS PR: touch only `clients/ios/` and `docs/superpowers/` (no Rust or Web files).

## Review Focus

- Older server payloads omitting `"author"` or sending `"author": null` or whitespace-only strings (`"   "`) -> decode cleanly and normalize to `nil` (tested in Task 1 & Task 3).
- `v6_catalog_author` adds `author` to `series`, `volumes`, and `taiyaku_library_series`. `v7_library_volume_author` adds an author and projection flag to `taiyaku_library_volumes`. Opening or reopening an existing database preserves legacy author fallback; once refreshed, an explicitly uncredited volume stays uncredited in its library.
- Scoped series headers retain `COALESCE(ls.author, s.author)`; scoped volume lists, Continue Reading, and standalone tiles prefer the volume membership's author when known. Scoped detail writes leave a saved global volume author intact; global writes remain authoritative.
- Multi-creator EPUB 2 (`opf:role="aut"` / `role="aut"`) and EPUB 3 (`<meta refines="#id" property="role">aut</meta>`) where an illustrator or translator appears before the author, including CDATA in creator names and role refinements -> `EPUBMetadata.primaryAuthor` selects the `aut` creator with collapsed whitespace, falling back to first non-empty creator when no `aut` role exists (tested in Task 4).
- Compact thumbnail widths (`< 64pt`, e.g., Downloads 34pt/40pt, OPDS 32pt/52pt, Series list 54pt) vs card widths (`>= 64pt`) -> `CoverPlaceholderContent.make(title:author:width:)` hides `author` on compact widths and trims/suppresses empty author strings so no dangling divider or cramped text renders (tested in Task 5).

---

### Task 1: CoreModels `author` Property and Normalization

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/CoreModels/Models.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/CoreModelsTests/CoreModelsTests.swift`

**Interfaces:**
- Consumes: existing `Series`, `Volume`, `TaiyakuLibrarySeriesMembership` structs in `CoreModels`.
- Produces:
  - `Series.author: String?` (init default `nil`)
  - `Volume.author: String?` (init default `nil`)
  - `TaiyakuLibrarySeriesMembership.author: String?` (init default `nil`)

- [ ] **Step 1: Write the failing test**

In `clients/ios/Packages/TaiyakuKit/Tests/CoreModelsTests/CoreModelsTests.swift`, add `testCatalogModelsRoundTripOptionalAuthor` verifying:
- `Series`, `Volume`, and `TaiyakuLibrarySeriesMembership` default `author` to `nil` when omitted.
- When `author: "Marcel Proust"` is provided, `JSONEncoder` / `JSONDecoder` round-trip preserves `author`.

- [ ] **Step 2: Run test to verify it fails**

Run: `cd clients/ios/Packages/TaiyakuKit && swift test --filter CoreModelsTests`
Expected: FAIL (compile error: extra argument `author` / missing member `author`).

- [ ] **Step 3: Add `public var author: String?` to `Series`, `Volume`, and `TaiyakuLibrarySeriesMembership` in `Models.swift`**

Add `public var author: String?` with `author: String? = nil` in each struct's `init`, keeping backward-compatible parameter defaults so all existing call sites continue compiling unchanged.

- [ ] **Step 4: Run test to verify it passes**

Run: `cd clients/ios/Packages/TaiyakuKit && swift test --filter CoreModelsTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/CoreModels/Models.swift clients/ios/Packages/TaiyakuKit/Tests/CoreModelsTests/CoreModelsTests.swift
git commit -m "Add optional author field to CoreModels catalog structs"
```

---

### Task 2: Catalog Author Migrations and Persistence

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/DatabaseManager.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/CatalogStore.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/StorageTests/StorageTests.swift`

**Interfaces:**
- Consumes: `Series.author`, `Volume.author`, `TaiyakuLibrarySeriesMembership.author` from Task 1.
- Produces:
  - GRDB migrations `"v6_catalog_author"` adding nullable `author TEXT` to `series`, `volumes`, and `taiyaku_library_series`, and `"v7_library_volume_author"` storing scoped author projections on `taiyaku_library_volumes`.
  - `CatalogStore` persisting and hydrating `author` across `upsertCatalog`, `upsertTaiyakuLibraries`, `upsertSeriesDetail`, `fetchSeries`, `fetchVolumes`, `fetchVolume`, and `fetchContinueReading`.

- [ ] **Step 1: Write the failing tests**

In `clients/ios/Packages/TaiyakuKit/Tests/StorageTests/StorageTests.swift`, add:
1. `testCatalogStorePersistsAuthorAcrossSeriesVolumesContinueReadingAndLibraries`:
   - Upserts `Series(author: "Marcel Proust")`, `Volume(author: "Marcel Proust")`, and `TaiyakuLibrarySeriesMembership(author: "Library Author")` plus a library without an override (`author: nil`) and verifies `fetchSeries` (global and library-scoped with `COALESCE(ls.author, s.author)`), `fetchVolumes`, `fetchVolume`, `fetchContinueReading`, and `upsertSeriesDetail(taiyakuLibraryID:)` preserving existing `series.author` when incoming detail has `author: nil`.
2. `testCatalogAuthorMigrationPreservesExistingRows`:
   - Opens v5 and v6 fixtures via `DatabaseManager.onDisk(url:)`. Checks that a legacy membership falls back to the shared author, then records an uncredited membership and reopens the database to verify both values survived.

- [ ] **Step 2: Run test to verify it fails**

Run: `cd clients/ios/Packages/TaiyakuKit && swift test --filter StorageTests`
Expected: FAIL (`author` comes back `nil` because columns/SQL are not yet wired).

- [ ] **Step 3: Implement author migrations in `DatabaseManager.swift` and SQL read/write in `CatalogStore.swift`**

- In `DatabaseManager.swift`: register `"v6_catalog_author"` checking existing columns via `db.columns(in:)` before altering `series`, `volumes`, and `taiyaku_library_series` to add nullable `author` (`.text`).
- Register `"v7_library_volume_author"` separately for databases already on v6. Add `author` and `hasAuthorProjection` (default false) to `taiyaku_library_volumes`.
- In `CatalogStore.swift`:
  - Include `author` in `upsertSeriesRow`, `upsertVolumes`, `upsertTaiyakuLibraries` (`taiyaku_library_series`), and `upsertSeriesDetail` (for library-scoped branch: `series.author = COALESCE(series.author, excluded.author)` and `taiyaku_library_series.author = COALESCE(excluded.author, taiyaku_library_series.author)`).
  - Include `author` (`COALESCE(ls.author, s.author)` for scoped series, `s.author` globally) in `fetchSeries` and `decodeSeries`. A scoped standalone tile uses the volume projection when known.
  - Include `author` in `fetchVolumes`, `fetchVolume`, `fetchContinueReading`, and `hydrateVolumes`. Scoped volume and Continue Reading queries use the volume membership's author, including `nil`, when its projection is known.

- [ ] **Step 4: Run test to verify it passes**

Run: `cd clients/ios/Packages/TaiyakuKit && swift test --filter StorageTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/Storage/DatabaseManager.swift clients/ios/Packages/TaiyakuKit/Sources/Storage/CatalogStore.swift clients/ios/Packages/TaiyakuKit/Tests/StorageTests/StorageTests.swift
git commit -m "Persist catalog author in GRDB migration v6 and CatalogStore"
```

---

### Task 3: `TaiyakuAPI` DTO Decoding and `TaiyakuClient` Author Mapping

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuDTOs.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuClient.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift`

**Interfaces:**
- Consumes: `Series.author`, `Volume.author`, `TaiyakuLibrarySeriesMembership.author` from Task 1.
- Produces:
  - `TaiyakuSeriesCardDTO.author: String?` (default `nil`)
  - `TaiyakuEditionCardDTO.author: String?` (default `nil`)
  - `TaiyakuWorkCardDTO.author: String?` (default `nil`)
  - `TaiyakuClient.fetchCatalogSnapshot` and `fetchSeriesVolumes` populating normalized `author`.

- [ ] **Step 1: Write the failing tests**

In `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift`, add:
1. `testLibraryCatalogDecodesAuthorAcrossSeriesWorkAndEditionCards`:
   - Decodes `/api/library/series` with `"author": "Marcel Proust"` on a series card, an unfiled work with `opens: "en"` where `"en"` edition has `"author": "Ed Author"` and work has `"author": "Work Author"`, an unfiled work with whitespace-only `"author": "  "` (normalizes to `nil`), and a series without `"author"` key (decodes as `nil`).
   - Verifies `snapshot.series`, `snapshot.volumes`, and `snapshot.librarySeries` carry the expected resolved authors (including `opens` edition author taking precedence over fallback edition/work author, matching Web).
2. `testFetchSeriesVolumesPropagatesSeriesAndVolumeAuthor`:
   - Decodes `/api/library/series/{id}` containing series `"author"` and work/edition `"author"` (including a work where `opens` edition omits `"author"` and falls back to work `"author"`), verifying `series.author` and `volumes[*].author`.

- [ ] **Step 2: Run test to verify it fails**

Run: `cd clients/ios/Packages/TaiyakuKit && swift test --filter TaiyakuAPITests`
Expected: FAIL (`author` not decoded / `nil`).

- [ ] **Step 3: Implement DTO fields and `TaiyakuClient` mapping**

- In `TaiyakuDTOs.swift`: add `public let author: String?` (default `nil` in `init`) to `TaiyakuSeriesCardDTO`, `TaiyakuEditionCardDTO`, and `TaiyakuWorkCardDTO` (adding `case author` to `TaiyakuWorkCardDTO.CodingKeys`).
- In `TaiyakuClient.swift`:
  - Add private helper `normalizedAuthor(_ raw: String?) -> String?` trimming whitespace and returning `nil` when empty.
  - Add private helper `preferredAuthor(for workCard: TaiyakuWorkCardDTO) -> String?` resolving `opens` edition's `author` -> first edition's non-empty `author` -> `workCard.author`.
  - Pass `author` when constructing `Series`, `TaiyakuLibrarySeriesMembership`, and `Volume` in `buildCatalogSnapshot`, `fetchSeriesVolumes`, and `buildVolume`.

- [ ] **Step 4: Run test to verify it passes**

Run: `cd clients/ios/Packages/TaiyakuKit && swift test --filter TaiyakuAPITests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuDTOs.swift clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuClient.swift clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift
git commit -m "Decode and map optional author in TaiyakuAPI DTOs and client"
```

---

### Task 4: `EPUBArchive` `aut`-First Primary Author and `OPDSAdapter` Author Wiring

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ArchiveReader/EPUBArchive.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/OPDSClient/OPDSAdapter.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/ArchiveReaderTests/EPUBArchiveTests.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/OPDSClientTests/OPDSClientTests.swift`

**Interfaces:**
- Consumes: `Series.author`, `Volume.author` from Task 1.
- Produces:
  - `EPUBMetadata.primaryAuthor: String?` (computed/stored `aut`-first author, whitespace-collapsed; `init` default `nil` falls back to `authors.first` when not explicitly specified or stores resolved value cleanly).
  - `OPDSAdapter.buildLibraryIndex` populating `Series.author` and `Volume.author`.

- [ ] **Step 1: Write the failing tests**

1. In `clients/ios/Packages/TaiyakuKit/Tests/ArchiveReaderTests/EPUBArchiveTests.swift`, add:
   - `testPrimaryAuthorPrefersEPUB2AutRoleOverEarlierIllustrator`: OPF with `<dc:creator opf:role="ill">Illustrator Name</dc:creator>` followed by `<dc:creator opf:role="aut">  Marcel\n  Proust  </dc:creator>` -> `metadata.primaryAuthor == "Marcel Proust"` and `metadata.authors` still contains both.
   - `testPrimaryAuthorPrefersEPUB3RefinesAutRole`: OPF with `<dc:creator id="c1">Translator Name</dc:creator>`, `<dc:creator id="c2">Author Name</dc:creator>`, `<meta refines="#c1" property="role">trl</meta>`, `<meta refines="#c2" property="role">AUT</meta>` -> `metadata.primaryAuthor == "Author Name"`.
   - `testPrimaryAuthorFallsBackToFirstCreatorOrNil`: EPUB with plain `<dc:creator>` returns first non-empty creator; EPUB with no `<dc:creator>` returns `nil`.
2. In `clients/ios/Packages/TaiyakuKit/Tests/OPDSClientTests/OPDSClientTests.swift`, add `testOPDSNormalizationPropagatesAuthorToSeriesAndVolumes` verifying `Series.author` and `Volume.author` receive the first nonblank normalized author from `OPDSPublication.authors` (and `nil` when none).

- [ ] **Step 2: Run tests to verify they fail**

Run: `cd clients/ios/Packages/TaiyakuKit && swift test --filter "EPUBArchiveTests|OPDSClientTests"`
Expected: FAIL (`primaryAuthor` missing on `EPUBMetadata`; `Series.author`/`Volume.author` nil in OPDS).

- [ ] **Step 3: Implement `EPUBMetadata.primaryAuthor` and `OPDSAdapter` author propagation**

- In `EPUBArchive.swift`:
  - Add `public let primaryAuthor: String?` to `EPUBMetadata` (in `init`, default `primaryAuthor: String? = nil` uses `primaryAuthor ?? authors.first`).
  - In `OPFPackageParser`: track creator entries `(name: String, id: String?, roleAttr: String?)` with `collapseWhitespace`, track `<meta refines="#id" property="role">` text values (matching case-insensitive `"role"` property and `"aut"` value, stripping leading `#`), and resolve `primaryAuthor` matching `taiyaku-read`'s `parse_author` (first creator with attribute whose local name is `"role"` == `"aut"` case-insensitively, or whose `id` is in `autIDs`; otherwise first non-empty creator).
- In `OPDSAdapter.swift`:
  - Use `pub.primaryAuthor` (first nonblank author after collapsing whitespace).
  - Pass `author` to `ensureSeries` (preserving first non-nil author on multi-volume series) and `Volume(...)`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `cd clients/ios/Packages/TaiyakuKit && swift test --filter "EPUBArchiveTests|OPDSClientTests"`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ArchiveReader/EPUBArchive.swift clients/ios/Packages/TaiyakuKit/Sources/OPDSClient/OPDSAdapter.swift clients/ios/Packages/TaiyakuKit/Tests/ArchiveReaderTests/EPUBArchiveTests.swift clients/ios/Packages/TaiyakuKit/Tests/OPDSClientTests/OPDSClientTests.swift
git commit -m "Extract aut-first primaryAuthor in EPUBArchive and wire OPDS author"
```

---

### Task 5: `AuthenticatedCoverImage` Placeholder Author Display and AppUI Wiring

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AuthenticatedCoverImage.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibraryView.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/SeriesDetailView.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/DownloadsView.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/OPDSCatalogBrowserView.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppUITests.swift`

**Interfaces:**
- Consumes: `Series.author`, `Volume.author` (Task 1), `CatalogStore` (Task 2), `EPUBMetadata.primaryAuthor` (Task 4).
- Produces:
  - `CoverPlaceholderContent` (`public struct`, available on macOS & iOS):
    - `public let title: String?`
    - `public let author: String?`
    - `public let showsDivider: Bool`
    - `public static let minimumAuthorWidth: CGFloat = 64`
    - `public static func make(title: String, author: String?, width: CGFloat? = nil) -> CoverPlaceholderContent`
  - `AuthenticatedCoverImage.init(url:authHeader:title:author:cornerRadius:cache:)` (with `author: String? = nil`).
  - Local EPUB import in `AppRouter.importLocalArchives` persisting `epub.metadata.primaryAuthor` to `Series` and `Volume`.

- [ ] **Step 1: Write the failing tests**

In `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppUITests.swift`, add:
1. `testCoverPlaceholderContentWithAndWithoutAuthor`:
   - `CoverPlaceholderContent.make(title: "Finding Time Again", author: "Marcel Proust", width: 120)` -> `title == "Finding Time Again"`, `author == "Marcel Proust"`, `showsDivider == true`.
   - `CoverPlaceholderContent.make(title: "Finding Time Again", author: nil, width: 120)` and `author: "   \n "` -> `author == nil`, `showsDivider == false`.
   - `CoverPlaceholderContent.make(title: "Finding Time Again", author: "Marcel Proust", width: 40)` (compact thumbnail `< 64pt`) -> `author == nil`, `showsDivider == false`.
   - `CoverPlaceholderContent.make(title: "   ", author: "Marcel Proust", width: 120)` -> `title == nil`, `author == "Marcel Proust"`, `showsDivider == false`.
2. `testLocalEPUBImportPersistsPrimaryAuthorOnSeriesAndVolume`:
   - Imports a coverless local EPUB with `<dc:creator opf:role="ill">Artist</dc:creator>` and `<dc:creator opf:role="aut">Natsume Soseki</dc:creator>` via `AppEnvironment.importLocalEPUBFiles`, verifying persisted `Series.author == "Natsume Soseki"` and `Volume.author == "Natsume Soseki"`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `cd clients/ios/Packages/TaiyakuKit && swift test --filter AppUITests`
Expected: FAIL (`CoverPlaceholderContent` undefined; local EPUB import leaves `author == nil`).

- [ ] **Step 3: Implement `CoverPlaceholderContent`, `AuthenticatedCoverImage`, `AppRouter`, and View call sites**

- In `AuthenticatedCoverImage.swift`:
  - Define `CoverPlaceholderContent` outside `#if canImport(UIKit)` so it compiles and tests on macOS & iOS.
  - Add `private let author: String?` and `author: String? = nil` parameter to `AuthenticatedCoverImage.init`.
  - In `body`, render `placeholderView(width: proxy.size.width)` only when there is no displayed image. A cache hit counts as a displayed image.
  - Inside `placeholderView(width:)`: compute `let content = CoverPlaceholderContent.make(title: title, author: author, width: width)`. Render book icon, `content.title` (up to 3 lines), optional subtle hairline divider when `content.showsDivider`, and `content.author` (`.caption2`, `.secondary.opacity(0.85)`, centered, `lineLimit(2)`) cleanly omitted when `nil`.
- In `AppRouter.swift`:
  - Add `let author: String?` to `ImportedArchiveResult`, populated from `epub.metadata.primaryAuthor` (nil for CBZ), and store `existingSeries?.author ?? imported.author` on `Series` and `imported.author` on `Volume`.
  - On an OPDS download, keep the exact indexed volume's author when the browsed publication has no author; apply an explicit author when supplied.
- Wire `author:` at all `AuthenticatedCoverImage` call sites:
  - `LibraryView.swift`: `ContinueReadingCard` (`author: volume.author`), `SeriesGridTile` (`author: series.author`).
  - `SeriesDetailView.swift`: `headerSection` uses the series author or the first authored volume for display. `volumeGridItem` and `volumeListRow` use only `volume.author`; an authorless volume shows its title only.
  - `DownloadsView.swift`: `activeDownloadRow` and `completedDownloadRow` use only the corresponding volume's author; an authorless volume shows its title only.
  - `OPDSCatalogBrowserView.swift`: `publicationRow` (`author: publication.primaryAuthor`).

- [ ] **Step 4: Run full SwiftPM test suite and iOS Simulator build**

Run:
```bash
cd clients/ios/Packages/TaiyakuKit && swift test
```
And verify iOS UIKit compilation with `xcodebuild` targeting an available iOS Simulator destination.
Expected: All SwiftPM tests PASS with 0 failures, and iOS build succeeds with 0 errors.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/AppUI/ clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppUITests.swift
git commit -m "Render optional author in AuthenticatedCoverImage placeholder"
```
