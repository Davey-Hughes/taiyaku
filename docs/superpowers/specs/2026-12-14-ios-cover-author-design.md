# iOS Cover Placeholder Author Display

Date: 2026-12-14
Status: Approved

## Intent and Why

PR `#439` (`72da55e33`) updated `taiyaku-serve` to emit `"cover": null` for coverless EPUBs and optional `"author"` across `/api/library/{home,series,series/{id},works/{slug},search}`, and upgraded the web `.cover-missing` fallback to display both title and author. On iOS, `AuthenticatedCoverImage.placeholderView` currently shows only a book icon and `title`, ignoring `"author"` and leaving coverless books without author context across Library, Series Detail, Downloads, and OPDS browse screens.

## Goals, Non-Goals, and Anti-Goals

### Goals
1. Decode optional `author: String?` from `taiyaku-serve` library DTOs (`TaiyakuSeriesCardDTO`, `TaiyakuWorkCardDTO`, `TaiyakuEditionCardDTO`).
2. Persist authors on shared catalog rows and library memberships so offline browsing retains the byline for the editions visible in that library.
3. Extract `primaryAuthor: String?` in `EPUBArchive` matching `taiyaku-read`'s `role="aut"`-first rule, and populate `author` for local EPUB imports and OPDS publications.
4. Render optional `author` cleanly below `title` inside `AuthenticatedCoverImage.placeholderView`, omitting it when `nil`/blank or at compact thumbnail widths (`< 64pt`).

### Non-Goals
- Server/Web custom cover uploads (tracked separately in Track 1).
- Changing SwiftUI grid/list card text captions outside the cover placeholder.
- Changing iOS reading progress, download, or reader behavior.

### Anti-Goals
- Opening EPUB files or issuing network requests during cover placeholder rendering.
- Breaking compatibility with older Taiyaku servers that omit `"author"`.
- Breaking existing on-disk v5 or v6 SQLite databases on app upgrade.

## Approaches Considered

1. **End-to-end author metadata across DTOs, CoreModels, GRDB, EPUBArchive/OPDS, and `AuthenticatedCoverImage` (Selected)**
   - Persists `author` alongside `title` and `coverURL` in SQLite so offline library browsing works identically for Taiyaku server items, OPDS catalogs, and local EPUB imports with zero render-time I/O.
2. **Derive author lazily at render time from API/EPUB files (Rejected)**
   - Would introduce disk or network I/O on grid scroll and diverge from iOS's SQLite-backed catalog architecture.

## Design Summary

- **DTOs (`TaiyakuDTOs.swift`):** Add optional `author: String? = nil` to `TaiyakuSeriesCardDTO`, `TaiyakuEditionCardDTO`, and `TaiyakuWorkCardDTO`.
- **CoreModels (`Models.swift`):** Add `author: String? = nil` to `Series`, `Volume`, and `TaiyakuLibrarySeriesMembership`. `TaiyakuLibraryVolumeMembership` carries an optional author projection that can record a known uncredited volume.
- **Client & Adapters (`TaiyakuClient.swift`, `OPDSAdapter.swift`):**
  - Normalize whitespace-only author strings to `nil`.
  - Resolve volume author in `TaiyakuClient` matching Web (`opens` edition author -> first edition with author -> work author). Scoped unfiled work snapshots carry that byline on each library's volume membership.
  - Populate `Series.author` and `Volume.author` from `OPDSPublication.primaryAuthor` in `OPDSAdapter`: collapse whitespace and take the first nonblank author.
- **Storage (`DatabaseManager.swift`, `CatalogStore.swift`):** `v6_catalog_author` adds nullable `author TEXT` to `series`, `volumes`, and `taiyaku_library_series`. `v7_library_volume_author` adds nullable `author` and a presence flag to `taiyaku_library_volumes`. Existing memberships have an unknown author projection until refreshed. An unknown or absent projection uses the existing fallback, while a known uncredited volume stays uncredited in the scoped volume list, Continue Reading, and standalone tile. Scoped detail refresh preserves an existing global volume author; a newly inserted volume can seed its shared row from its first scope. Global refreshes can replace or clear that shared author. Series headers keep the series author fallback.
  - Hydrating EPUB edition metadata when opening the Taiyaku reader preserves the stored global volume author.
  - Downloading a sparse OPDS publication preserves the stored author on the exact volume ID. A supplied author replaces the volume's byline and its standalone Library tile's byline; a grouped series keeps its saved author.
- **Local EPUB (`EPUBArchive.swift`, `AppRouter.swift`):** Add `primaryAuthor: String?` to `EPUBMetadata` preferring `role="aut"` (EPUB 2 `opf:role`/`role` attribute or EPUB 3 `<meta refines="#id" property="role">aut</meta>`), collapsing whitespace and falling back to the first non-empty `dc:creator`. Creator text and role refinements also accept CDATA. Wire `epub.metadata.primaryAuthor` into local imports in `AppRouter.importLocalArchives`.
- **UI (`AuthenticatedCoverImage.swift`, `LibraryView.swift`, `SeriesDetailView.swift`, `DownloadsView.swift`, `OPDSCatalogBrowserView.swift`):**
  - Add a pure testable `CoverPlaceholderContent` helper (compiled on macOS + iOS) that normalizes `title`/`author` and computes display visibility by container width (hiding author below `64pt`).
  - Add `author: String? = nil` to `AuthenticatedCoverImage`, render a subtle hairline + muted author line below `title` when `CoverPlaceholderContent` includes an author, and wire all call sites.

## What Is Left to the Builder

- Exact SwiftUI font sizes, spacing, and opacity values inside `AuthenticatedCoverImage.placeholderView` matching `TaiyakuTheme`.
- Exact unit test fixtures across `TaiyakuAPITests`, `StorageTests`, `ArchiveReaderTests`, `OPDSClientTests`, and `AppUITests`.
