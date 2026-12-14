# EPUB Covers and Title/Author Text-Cover Fallback

Date: 2026-12-14
Status: Approved
Closes: O292

## Intent and Why

Today, Taiyaku picks a reflowable EPUB's library cover by taking the first image entry in the ZIP sorted by natural filename ("page 0"). Across the live library (`/mnt/nasshare/nfs/media 1/Books`, 629 EPUBs):

- **628 of 629 (99.8%)** have a real built-in raster cover image.
- **214 of 629 (34.0%)** currently show the wrong image—typically tiny publisher logos (Penguin colophons, Illinois Arts Council), drop-cap letters, divider borders, or interior maps that sort alphabetically before `cover.jpg`. The same issue hits non-book reflowable EPUBs (e.g., *Spy x Family - Family Portrait* serves `aft1.png` instead of `cover.png`).
- **1 of 629** (*Finding Time Again*, Proust) has only an inline vector `<svg>` cover and currently falls back to a 53×80 Penguin logo; text-only EPUBs with zero images trigger logged `404` requests before falling back to a plain box (`O292`).

The goal is for every EPUB with a built-in cover to display its real cover across Web, iOS, and OPDS, and for books that genuinely have no raster cover to display a readable, intentional **title + author** text cover with zero failed image requests—while leaving a clean seam for custom covers uploaded via the WebUI in a later PR.

## Goals, Non-Goals, and Anti-Goals

### Goals
1. Resolve each EPUB's real built-in raster cover using standard OPF metadata and a safe `spine[0]` lone-image fallback.
2. Never blindly serve ZIP image #0 for an EPUB. When an EPUB has no raster cover, return `"cover": null` from the library API so clients render the text cover without issuing a `404` request.
3. Extract each EPUB's primary author (`dc:creator`) during scan and expose it on library cards so coverless tiles render both **title and author**.
4. Upgrade the web `.cover-missing` placeholder into a readable book-jacket text cover that works in both Paper (light) and Ink (dark) themes and degrades gracefully when `author` is absent.
5. Invalidate previously cached wrong EPUB covers (disk cache + browser/iOS immutable `?v=` caches) without busting comic or PDF cover caches.
6. Leave a clean cover-resolution seam so custom WebUI cover overrides can slot in later without changing client cover components.

### Non-Goals
- **Custom WebUI cover uploads and override storage:** Deferred to a future PR (user decision).
- **Server-side SVG rasterization:** Inline-SVG-only covers (1 of 629 books: Proust *Finding Time Again*) are treated as having no raster cover and use the title + author text cover instead (our call, accepted by user).
- **Native iOS UI changes:** Existing iOS builds already decode `cover: String?` (skipping fetch and rendering `AuthenticatedCoverImage.placeholderView` when `nil`) and ignore unknown JSON keys like `"author"`. Adding `author` to iOS's placeholder belongs in a separate iOS PR, matching repository cadence (our call).
- **Populating `person`/`credit` tables or `librarydoc` credits:** Out of scope; EPUB author mirrors `scan_entry.title` rather than touching hand-edited credit tables (our call).
- **In-reader EPUB cover detection (`O578`) and EPUB language (`O297`):** Unrelated open items, out of scope.

### Anti-Goals
- Opening EPUB archives on disk during `/api/library/*` requests (`library_api.rs` must stay strictly SQLite-backed).
- Changing `page_names_from` or `BookImages::names()` ordering (would shift in-reader `/book/images/{index}` numbering and affect comic ZIPs).
- Increasing SQL statement counts in `browse.rs` (preserve O85).
- Causing a transient "all EPUBs missing covers" flash between Migration 046 and the first post-migration scan completing.
- Re-hashing all EPUB files on upgrade (`sha256` must remain intact during recount).

## Approaches Considered

1. **Scan-time `scan_entry` columns + existing cover routes + CSS book-jacket fallback (Selected)**
   - Extract `cover_entry` and `author` in `taiyaku-read` during scan, store on `scan_entry` (Migration 046) via `Due::Recount` (`reader_signature("epub-reflow")`), emit `"cover": null` + `"author"` from `browse.rs`, serve the resolved EPUB cover on existing cover endpoints (`/pages/0/thumb`, OPDS `/cover`, copy thumbs) with an EPUB `render_tag`, and style `.cover-missing` in CSS.
   - *Why chosen:* Smallest diff, keeps `library_api` disk-free, fixes Web/iOS/OPDS together, reuses `render_tag` and `cache_sweep`, and keeps `cover` as an opaque URL for future custom overrides.

2. **Dedicated `/api/works/{work}/{edition}/cover` endpoint + cover-override table upfront**
   - Decouples covers from `/pages/0/thumb` immediately with a new route and override table.
   - *Rejected:* Adds route, `cache_sweep`, and Web/iOS URL churn now for upload storage we aren't building yet; `library_api` already emits opaque `cover` URLs so a custom-cover route can be introduced when uploads are built.

3. **Server-rendered JPEG text covers instead of client-side `.cover-missing`**
   - Generates a cached title + author JPEG on the server for coverless books.
   - *Rejected:* Requires bundling CJK + Latin fonts and text shaping in Rust, cannot adapt to Paper/Ink theme switching on the web, and adds image generation for ~0.2% of books.

## Detailed Design

### 1. `taiyaku-read`: EPUB Cover Resolution, Author Extraction, and `reader_signature`

#### Cover Resolution Cascade (`Option<String>`)
Add an EPUB cover resolver in `crates/taiyaku-read/src/book.rs` that operates on the already-parsed OPF `Package`, the ZIP entry list, and (only if needed) the first spine document. It returns `Option<String>` — the exact normalized ZIP entry name of a **raster image** present in the archive (rejecting `image/svg+xml` and non-image entries).

Resolution order (stop at the first hit that resolves to an existing raster image in the ZIP; if an exact path misses, try an ASCII case-insensitive path match against the ZIP's entry list to handle OPF/archive casing mismatches such as `Images/` vs `images/`):

1. **EPUB 3 manifest property:** First `<item>` in `<manifest>` whose whitespace-separated `properties` attribute contains `"cover-image"` and whose resolved `href` is a supported raster image (by media type or extension).
2. **EPUB 2 metadata:** `<meta name="cover" content="...">` in `<metadata>` (matching attribute names `name` and `content` regardless of order, `name` compared case-insensitively). Look up `content` as a manifest item `id` first; if no id matches, check if `content` matches a manifest `href` directly.
   - If the target manifest item is a raster image, return its resolved ZIP entry.
   - If the target manifest item is XHTML/HTML (`application/xhtml+xml` or `text/html`), extract a cover raster image from that wrapper document (below).
3. **OPF guide:** First `<reference>` in `<guide>` whose `type` attribute is `"cover"` (case-insensitive). Strip any `#fragment` from `href` and resolve relative to the OPF path.
   - If it points to a raster image, return it.
   - If it points to XHTML/HTML, extract a cover raster image from that wrapper document.
4. **First spine document lone-image fallback:** Inspect `spine[0]` (the first XHTML/HTML spine document) using a dedicated cover-only XML/HTML check (do **not** modify `Walk`, `SKIPPED_ELEMENTS`, or `Book::blocks`—preserving existing block counts, saved positions, and `O578`'s scope). If the document has **no visible body text** (ignoring `<head>`, `<title>`, `<style>`, `<script>`, and SVG `<title>`/`<desc>`) and exactly one raster image (`<img src>` or SVG `<image href|xlink:href>`), return that image's resolved ZIP entry.
   - *Our call:* Keep step 4 strictly "lone image with no body text" rather than accepting mixed text+image first pages (e.g., Google Books scans like *Art of War* where page 1 has text alongside the image). This prevents grabbing drop caps, publisher colophons, or chapter ornaments on coverless books.
   - If none of steps 1–4 produces a raster image, return `None`. **Never fall back to `page_names_from[0]`.**

**XHTML wrapper image extraction (steps 2 & 3):** Parse the target XHTML/HTML document with `book.rs`'s XML/HTML image walker and take the first `<img src>` or SVG `<image href|xlink:href>` that resolves to an existing raster image in the ZIP. If the wrapper contains only an inline vector `<svg>` with no raster `<image>` (e.g., Proust *Finding Time Again*), return `None` from that step.

#### Author Extraction (`Option<String>`)
In `Package::parse` (`crates/taiyaku-read/src/book.rs`):
- Collect all `<dc:creator>` elements in `<metadata>` (local name `"creator"`).
- Determine each creator's optional role from:
  - EPUB 2: `role` attribute on `<dc:creator>` (e.g., `opf:role="aut"`, matched by local name `"role"`).
  - EPUB 3: `<meta refines="#<id>" property="role">...</meta>` matching `<dc:creator id="<id>">`.
- **Selection rule (our call):** Trim and collapse whitespace on each creator's text, ignoring empty strings. Pick the **first** non-empty creator whose role (case-insensitive, trimmed) is `"aut"`; if no creator has role `"aut"`, pick the **first** non-empty `<dc:creator>`.
  - *Why first instead of joining all:* Real-library audit showed 47 classics tag translators/introducers as `aut` alongside the author and some light novels duplicate co-authors; picking the first `aut` produces clean single-author cover lines (`Marcel Proust`, `Alessandro Manzoni`, `Miguel De Cervantes Saavedra`, `Ryohgo Narita`). Do not invert `"Last, First"` strings (most commas in the library are multi-author or `"Nisioisin, Illustrated by Vofan"`).

#### Public `taiyaku-read` API & `reader_signature`
- Extend `Book` (`crates/taiyaku-read/src/book.rs`) with:
  - `pub author: Option<String>`
  - `pub cover_entry: Option<String>`
  Both are computed during `read_book()` at zero extra archive-open cost.
- Add a fast cover-only helper for serving on cache miss:
  - `pub fn epub_cover(path: &Path) -> Result<Option<Page>, ReadError>` (returning the same page bytes/MIME type as `member_page`, or `Ok(None)` when the EPUB has no raster cover), plus a container-sniffing cover helper (e.g., `member_cover(path: &Path) -> Result<Option<Page>, ReadError>`) that checks `Format::sniff(path)`: `Format::EpubReflow` dispatches to `epub_cover(path)`, while all other containers (including comic ZIPs misnamed `.epub`, per O295) delegate to `member_page(path, 0)`.
  - `epub_cover` opens the ZIP, parses only `container.xml` + OPF (+ at most one wrapper or `spine[0]` XHTML doc via the dedicated cover-only check), and reads ONLY the resolved cover entry bytes without parsing the full book's text.
  - Shares the exact same cover-resolution logic as `read_book()` so scan and serve never disagree.
- Update `taiyaku_read::pages::reader_signature("epub-reflow")` (`crates/taiyaku-read/src/pages.rs`) from `None` to `Some("epub-reflow:v1")`.
- Leave `page_names_from` and `BookImages::names()` completely untouched.

### 2. `taiyaku-library`: Migration 046, Scan, and Browse

#### Schema Migration (`crates/taiyaku-library/src/schema/046_epub_cover_author.sql`, `SCHEMA_VERSION = 46`)
Add four nullable `TEXT` columns to `scan_entry`, matching the existing `024_entry_title.sql` / `027_held_reading.sql` / `045_scan_layout.sql` pattern:
- `cover_entry TEXT`
- `held_cover_entry TEXT`
- `author TEXT`
- `held_author TEXT`

Do **not** set `mtime = -1`. Because `reader_signature("epub-reflow")` changes from `None` to `Some("epub-reflow:v1")`, `scan::held_for` automatically classifies existing `epub-reflow` rows (`counted_by IS NULL`) as `Due::Recount`, which re-runs `pages_of()` and populates `cover_entry`, `author`, and `counted_by` **without clearing or recomputing `sha256`**.

#### Scanner (`crates/taiyaku-library/src/scan.rs`) and Derive (`derive.rs`)
- In `scan::pages_of` for `Format::EpubReflow`, capture `cover_entry: book.cover_entry` and `author: book.author` alongside `pages` and `title`.
- Wire `cover_entry` / `held_cover_entry` and `author` / `held_author` through `Count`, `Resolved`, `copy_entry`, `carry_reading`, `record` (`Due::Recount`, `Due::Read` update & insert), and `derive::drop_held` so moves, recounts, and held-reading transitions preserve both columns.
- Ensure `Due::Recount` updates `cover_entry`, `author`, and `counted_by` even when `pages` (block count) is unchanged.

#### Browse (`crates/taiyaku-library/src/browse.rs`)
- **Known-coverless EPUB predicate:**
  An edition's first member is known to have no cover iff its `scan_entry` row satisfies:
  `se.format = 'epub-reflow' AND se.counted_by IS NOT NULL AND se.cover_entry IS NULL`
  - *Why check `counted_by IS NOT NULL` (our call):* Between Migration 046 running and the first post-migration scan finishing, existing EPUB rows have `counted_by IS NULL` and `cover_entry IS NULL`. Treating only recounted rows as known-coverless avoids flashing missing-cover boxes across all 629 EPUBs on upgrade; meanwhile `taiyaku-serve` already resolves the real cover live on disk.
  - Non-EPUBs and imported works (`m.root_id IS NULL` → `se.format IS NULL`) are unaffected.
- **`EditionCard` & `WorkCard`:**
  - Expand `books_among` in `editions_by_work()` (which already runs one batched query over `MEMBER_SCAN` per call) to fetch `(book, coverless, author)` per edition with **zero extra SQL statements** (preserving O85).
  - When `coverless` is true, set `EditionCard.page_zero_sha256 = None` and `page_zero_path = None` (so `library_api.rs` emits `"cover": null`).
  - Add `pub author: Option<String>` to `EditionCard` and `WorkCard` (`WorkCard.author` = the `opens` edition's author, falling back to the first edition with `author.is_some()`).
- **`SeriesCard` and `cover_edition()`:**
  - Add `pub author: Option<String>` to `SeriesCard`.
  - Update `cover_edition()` ordering so that after explicit `cover_work_id`, editions that **have a cover** (not known-coverless EPUBs) sort ahead of known-coverless EPUBs before `SERIES_ORDER`.
    - Result: a series where Vol 1 is coverless and Vol 2 has a cover displays Vol 2's cover; a series where Vol 1 has a cover and Vol 7 (Proust *Finding Time Again*) is coverless keeps Vol 1's cover; a series where **all** volumes are coverless still selects Vol 1 as `ce` so `SeriesCard` gets `"cover": null` **and** Vol 1's `author`.
  - Populate `SeriesCard.author` from the chosen cover edition (`ce`) via `MEMBER_SCAN`, and set `CoverTarget.page_zero_sha256 = None` when `ce`'s first member is a known-coverless EPUB.
  - Update `GET /api/library/series/{id}/cover` (`library_api::cover`) to return `404` when `CoverTarget.page_zero_sha256` is `None`, rather than redirecting to a failing thumb URL.

### 3. `taiyaku-serve`: Serving EPUB Covers, Cache Invalidation, and API JSON

#### Cover Serving (`source.rs`, `routes.rs`, `opds.rs`)
- Add a cover-read entry point alongside `page`: e.g., `PageSource::cover(root, member)` / `ServeState::cover(&view)` (our call on naming).
  - Delegates to `taiyaku_read::member_cover(&path)`, which dispatches by **sniffed container format** (`Format::sniff`, honoring O295's misnamed-archive tests like `Comic v01.epub` and `Story v01.zip`):
    - `Format::EpubReflow` calls `taiyaku_read::epub_cover(&path)`. If it returns `Ok(None)`, map to `404 Not Found` cleanly (do not log as an unreadable/corrupt archive error).
    - All other formats (ZIP/CBZ including comic ZIPs named `.epub`, RAR/CBR, PDF, directory) delegate to `member_page(&path, 0)` as today.
- Route all four cover callers through this cover path:
  1. `GET /api/works/{work}/{edition}/pages/0/thumb` (`routes::get_thumb` when `index == 0`, both the `?w=256|512|768` cover branch via `serve_page` and the default/`TILE_LONG_EDGES` tile branch used by iOS).
  2. `GET /opds/v1.2/works/{work}/{edition}/cover` (`opds::cover`). Also omit the `<link rel="http://opds-spec.org/image/thumbnail">` in `opds::work_feed` when the edition has no cover (`page_zero_sha256.is_none()`).
  3. `GET /api/library/copies/{sha256}/thumb` (`routes::get_copy_thumb`, which serves page 0 of a member or spare file).
  4. `GET /api/library/series/{id}/cover` (redirects to #1 when `page_zero_sha256.is_some()`, else `404`).
- Leave `GET .../pages/{index}` and `get_thumb` for `index > 0` unchanged.

#### Cache Invalidation (`crates/taiyaku-serve/src/cover.rs`)
- Extend `cover::render_tag(path)` (currently only `.pdf` → `x<8hex>` of `reader_signature("pdf")`) so `.epub` paths (case-insensitive) return `Some("x<8hex>")` derived from `reader_signature("epub-reflow")`.
  - *Our call (matching `.pdf` in `cover.rs:111-113`):* Keep `render_tag` extension-based so `If-None-Match` / `304` and `?v=` generation remain stateless (zero disk or DB I/O). A misnamed comic `.epub` gets the tag consistently on both URL and ETag, and an EPUB misnamed `.zip` carries the same accepted residual as a misnamed PDF.
- Because `cover_version`, `tile_version`, `page_etag`, disk cache filenames in `thumbs/` and `covers/`, and `cache_sweep::key` already incorporate `render_tag`, this single addition:
  - Busts stale on-disk EPUB thumbnails and covers.
  - Changes `?v=` and `ETag` for EPUB covers, busting browser and iOS immutable caches.
  - Keeps `cache_sweep` eviction working with zero parser changes.
  - Leaves comic and PDF caches untouched and keeps `If-None-Match` / `304` checks free of disk or DB I/O.

#### Library API JSON (`crates/taiyaku-serve/src/library_api.rs`)
- Add optional `"author"` field (omitted when `None`, or `null` — builder may match existing optional-field convention in `library_api.rs`) to `SeriesCard`, `WorkCard`, and `EditionCard` JSON responses across `/api/library/{home,series,series/{id},works/{slug},search}`.
- Existing `"cover": null` behavior already handles `page_zero_sha256 == None`.

### 4. Web UI: Book-Jacket `.cover-missing` Text Cover (`web/src/`)

#### Data Wiring
- Add `author?: string` to `SeriesCard`, `WorkCard`, and `EditionCard` in `web/src/library.ts`.
- Add `author?: string` prop to `<Cover />` in `web/src/Cover.tsx`.
- Pass `author` at all three call sites:
  - `web/src/SeriesGrid.tsx`: `author={s.author}`
  - `web/src/VolumeTile.tsx`: `author={(shown ?? w.editions[0])?.author ?? w.author}`
  - `web/src/Library.tsx` (`ContinueCard`): `author={w.editions.find((e) => e.key === w.opens)?.author ?? w.author}`

#### Visual Design (Text Sketch & CSS Constraints)
When `src === null` (or image load fails), `<Cover />` renders a 2:3 editorial book-jacket card inside `.cover-missing`:

```text
┌─┬────────────────────┐
│ │                    │
│ │  Finding Time      │   <- --font-title (Shippori Mincho B1),
│ │  Again             │      balanced wrap, clamped (3-4 lines)
│ │                    │
│ │       ────         │   <- subtle hairline rule (--line-strong)
│ │   Marcel Proust    │   <- --font-ui, --muted, clamped (2 lines);
│ │                    │      omitted cleanly when author is absent
└─┴────────────────────┘
 ^ subtle left spine band + muted deterministic tint per title
```

Requirements for `web/src/styles/library.css`:
- Built exclusively on Taiyaku's Paper/Ink theme tokens (`--surface`, `--line`, `--line-strong`, `--text`, `--muted`, `--font-title`, `--font-ui`) so both `Paper` (light) and `Ink` (dark) themes stay legible and cohesive.
- Subtle deterministic cloth tint per title (our call: small pure hash of `title` picking from 5–6 low-chroma editorial accents blended lightly with `--surface` via `color-mix()` — or a neutral fallback class — so adjacent coverless books look distinct without clashing with real covers).
- Responsive typography that stays readable from small cover-slider widths up to large tiles and inside the horizontal Continue row, using `text-wrap: balance` and `-webkit-line-clamp` so long titles never overflow.
- Preserve existing invariants:
  - `aria-hidden="true"` on `.cover-missing` (the card caption already announces the title to assistive tech).
  - `.continue .cover-missing > span { overflow-anchor: none; }` (or equivalent on inner children) for scroll-anchoring stability.
  - `.volumes li.without .cover-missing { filter: grayscale(1); }` for dimmed volumes on Series pages.

### 5. Seam for Future Custom WebUI Covers

- Clients (`Cover.tsx` and iOS `TaiyakuClient`) already treat `cover: string | null` as an opaque server-provided URL (Web only appends `&w=256|512|768`).
- When custom covers are built later, a custom-cover override table can be checked in `browse.rs` ahead of `page_zero_member` and emit a custom cover URL (with its own content-hash `?v=`) without modifying EPUB cover resolution or client cover rendering.

### 6. What Is Left to the Builder

- Exact Rust struct/method names (e.g. `epub_cover` return type, `EditionMeta` helper struct in `browse.rs`, `PageSource::cover` signature).
- Exact palette values and CSS sizing/clamping breakpoints for the `.cover-missing` book jacket within Paper/Ink tokens.
- Exact test fixture construction (synthetic minimal EPUBs covering EPUB 3 `cover-image`, EPUB 2 `<meta name="cover">` image & XHTML wrapper, `<guide type="cover">`, `spine[0]` lone image, case-mismatch href, inline-SVG-only cover, zero-image text EPUB, multi-role `dc:creator` extraction, recount migration without re-hashing, cache-tag invalidation, and Web `.cover-missing` title+author rendering).
- Closing `O292` and updating `docs/status.md` upon completion.
