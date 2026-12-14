# EPUB Covers and Title/Author Text-Cover Fallback Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Serve each reflowable EPUB's built-in raster cover (instead of ZIP image #0) across Web, iOS, and OPDS, and render a readable **title + author** book-jacket placeholder with zero `404` requests when an EPUB has no raster cover (closing `O292`).

**Architecture:** `taiyaku-read` resolves EPUB covers (OPF 3 `cover-image` → OPF 2 `<meta name="cover">` → `<guide type="cover">` → lone `spine[0]` raster image) and primary `dc:creator` author (`role="aut"` first), and sets `reader_signature("epub-reflow")` so Migration 046 populates `scan_entry.{cover_entry, author}` via `Due::Recount` without re-hashing. `taiyaku-library` (`browse.rs`) hides covers for known-coverless EPUBs and attaches `author` to `SeriesCard`/`WorkCard`/`EditionCard` in existing batched queries; `taiyaku-serve` serves covers through container-sniffed `PageSource::cover` with an `.epub` `render_tag` to invalidate only EPUB caches; `web/` upgrades `.cover-missing` into a Paper/Ink book-jacket card.

**Tech Stack:** Rust (`taiyaku-read`, `taiyaku-library`, `taiyaku-serve`, `roxmltree`, `rusqlite`, `axum`), SQLite (Migration 046), TypeScript/React/CSS (`web/`, Vitest, Biome).

**Spec:** [2026-12-14-epub-covers-design.md](file:///home/davey/projects/taiyaku/docs/superpowers/specs/2026-12-14-epub-covers-design.md)

## Global Constraints

- `library_api.rs` must stay strictly SQLite-backed (never open EPUB archives on disk during library listing requests).
- Do not change `page_names_from`, `BookImages::names()`, `SKIPPED_ELEMENTS`, `Walk`, or `Book::blocks` (preserves `/book/images/{index}` numbering, saved reading positions, `EndObservation`, and `O578`'s scope).
- Preserve `browse.rs` O85 SQL statement-count invariants (no extra per-work or per-series SQL statements).
- Preserve `cache_sweep::key` filename grammar `{64-hex}-...v{digits}[-x{8-hex}].jpg` and stateless `If-None-Match` / `?v=` checks (`render_tag` does no disk or DB I/O).
- Honor O295 (`misnamed` fixtures): cover reads dispatch on `Format::sniff`, not file extension.
- Upgrade recount must not clear or recompute `scan_entry.sha256`, and pre-recount rows (`counted_by IS NULL`) must not flash missing-cover boxes before scan completes.
- Preserve existing Web invariants: `aria-hidden="true"` on `.cover-missing`, `.continue .cover-missing > span { overflow-anchor: none; }`, and `.volumes li.without .cover-missing { filter: grayscale(1); }`.
- Follow `AGENTS.md`: comments explain *why*, never history; no AI attribution trailers in commits.

## Review Focus

1. **Misnamed archives (O295):** A comic ZIP named `.epub` serves page 0 without failing on missing `container.xml`, and a reflowable EPUB named `.zip` serves its OPF-declared cover instead of ZIP image #0. (Pinned in Tasks 1 and 4.)
2. **OPF/ZIP path edge cases & SVG covers:** Percent-encoded (`My%20Cover.jpg`), `#fragment`-suffixed (`cover.xhtml#top`), or ASCII case-mismatched (`Images/Cover.JPG` vs `images/cover.jpg`) cover hrefs resolve to the raster entry; `image/svg+xml` or inline-vector-only `<svg>` cover wrappers return `None` without falling back to ZIP image #0. (Pinned in Task 1.)
3. **Pre-recount upgrade window:** Before Migration 046's recount runs (`counted_by IS NULL`, `cover_entry IS NULL`), `browse.rs` still emits cover URLs (avoiding a library-wide missing-cover flash); once recounted (`counted_by IS NOT NULL`), coverless EPUBs emit `"cover": null` and `sha256` stays untouched. (Pinned in Tasks 2 and 3.)
4. **Mixed-cover and all-coverless series:** When volume 1 is coverless and volume 2 has a cover, `cover_edition` selects volume 2 unless `cover_work_id` pins volume 1; when every volume is coverless, `SeriesCard` gets `"cover": null` and volume 1's `author`, and `GET /api/library/series/{id}/cover` returns `404`. (Pinned in Tasks 3 and 4.)
5. **Narrow tiles, long/CJK titles, and missing author in Web UI:** `.cover-missing` renders inside its 2:3 box without overflowing, omits the divider/author when `author` is absent, and keeps scroll-anchoring and dimmed-volume rules intact. (Pinned in Task 5.)

---

### Task 1: `taiyaku-read` — EPUB cover resolution, `dc:creator` author extraction, `member_cover`, and `reader_signature`

**Files:**
- Modify: `crates/taiyaku-read/src/book.rs` (`Book` L137-145, `read_archive` L278-336, `Package` L579-629, plus cover/author helpers)
- Modify: `crates/taiyaku-read/src/pages.rs` (`reader_signature` L38-54, add `member_cover` near `member_page` L665-700)
- Modify: `crates/taiyaku-read/src/lib.rs` (re-export `epub_cover`, `member_cover` at L25-46)
- Test: `crates/taiyaku-read/src/book/tests.rs` and `crates/taiyaku-read/src/pages.rs` (unit tests)

**Interfaces:**
- Consumes: Existing `roxmltree` OPF parsing (`Package::parse`, `resolve`, `percent_decode`), `pages::is_page_name`, `Format::sniff`, `pages::member_page`, `Page`.
- Produces:
  - `Book.author: Option<String>` and `Book.cover_entry: Option<String>`
  - `pub fn epub_cover(path: &Path) -> Result<Option<crate::Page>, String>` (re-exported at crate root)
  - `pub fn member_cover(path: &Path) -> Result<Option<Page>, String>` (re-exported at crate root)
  - `reader_signature("epub-reflow")` returning `Some("epub-reflow:v1".to_string())`

- [ ] **Step 1: Write failing tests for EPUB cover cascade, author extraction, `epub_cover`, `member_cover`, and `reader_signature`**

  Add tests in `crates/taiyaku-read/src/book/tests.rs` (using/extending `Epub<'a>` builder) covering:
  - `epub3_cover_image_wins_over_alphabetical_first_image`: archive has `images/000_logo.png` and `images/z_cover.jpg` with `properties="cover-image"`; asserts `book.cover_entry == Some("OEBPS/images/z_cover.jpg")` and `epub_cover(&path)` returns `z_cover.jpg`'s bytes.
  - `epub2_meta_cover_resolves_image_and_xhtml_wrapper`: tests both `<meta name="cover" content="c1"/>` → raster manifest item (including reversed attribute order `content` before `name`), and `<meta name="cover" content="cover-doc"/>` → XHTML wrapper containing `<svg><image xlink:href="..."/></svg>`; also tests percent-encoded href (`My%20Cover.jpg`) and ASCII case-mismatch (`Images/Cover.JPG` vs ZIP `images/cover.jpg`).
  - `guide_cover_reference_strips_fragment_and_extracts_wrapper_image`: `<guide><reference type="cover" href="xhtml/cover.xhtml#top"/>` resolves the raster image inside `cover.xhtml`.
  - `spine0_lone_image_fallback_ignores_svg_title_desc_and_rejects_mixed_text`:
    - `spine[0]` with no OPF cover metadata, `<svg><title>Cover</title><desc>Art</desc><image href="../img/real.png"/></svg>` and no body text → resolves `real.png`, while `Book::blocks` / `SKIPPED_ELEMENTS` remain unchanged.
    - `spine[0]` with text alongside an image → returns `cover_entry == None` (does not fall back to `000_logo.png`).
  - `inline_svg_cover_and_text_only_epub_return_no_cover`:
    - `<guide type="cover" href="xhtml/cover.html"/>` whose body is inline vector `<svg><path .../></svg>` plus an unrelated `images/logo.jpg` in the ZIP → `cover_entry == None` and `epub_cover(&path) == Ok(None)`.
    - Text-only EPUB with zero images → `cover_entry == None` and `epub_cover(&path) == Ok(None)`.
    - Manifest `properties="cover-image"` pointing to `image/svg+xml` → rejected (`None`).
  - `author_extraction_prefers_first_aut_role_epub2_and_epub3`:
    - EPUB 2 `<dc:creator opf:role="trl">Translator</dc:creator><dc:creator opf:role="aut">Marcel Proust</dc:creator>` → `Some("Marcel Proust")`.
    - EPUB 3 `<dc:creator id="c1">Translator</dc:creator><dc:creator id="c2">Alessandro Manzoni</dc:creator>` with `<meta refines="#c2" property="role">aut</meta>` → `Some("Alessandro Manzoni")`.
    - Multiple `aut` entries → returns first `aut` only (whitespace collapsed, commas preserved verbatim, e.g. `"Nisioisin, Illustrated by Vofan"`).
    - No roles → returns first non-empty `<dc:creator>`; zero creators → `None`.
  - `member_cover_sniffs_misnamed_archives_and_reader_signature`:
    - Comic ZIP named `comic.epub` → `member_cover` returns `Ok(Some(page0))`.
    - Reflowable EPUB named `story.zip` with `000_logo.png` + OPF cover `z_cover.jpg` → `member_cover` returns `Ok(Some(z_cover))`.
    - `reader_signature("epub-reflow") == Some("epub-reflow:v1".to_string())`.

- [ ] **Step 2: Run tests to verify they fail**

  Run: `cargo test -p taiyaku-read epub3_cover_image`
  Expected: FAIL (missing `author` / `cover_entry` fields and `epub_cover` / `member_cover` functions).

- [ ] **Step 3: Implement EPUB cover resolver, author extraction, `epub_cover`, `member_cover`, and `reader_signature`**

  1. In `crates/taiyaku-read/src/book.rs`:
     - Add `pub author: Option<String>` and `pub cover_entry: Option<String>` to `Book`.
     - Extend `Package::parse` to parse:
       - `author: Option<String>` (EPUB 2 `role` attribute by local name + EPUB 3 `<meta refines="#id" property="role">`; prefer first non-empty `aut`, else first non-empty creator; trim & collapse internal whitespace).
       - Manifest metadata needed for cover resolution: `(id, href, media_type, properties)` and `<meta name="cover" content="...">` (case-insensitive `name`, any attribute order) plus `<guide><reference type="cover" href="...">` (case-insensitive `type`).
     - Implement shared `resolve_cover_entry<R: Read + Seek>(pkg: &Package, archive: &mut zip::ZipArchive<R>) -> Option<String>` following the 4-step cascade in the spec:
       - Raster check: reject `image/svg+xml` and `.svg`; accept entries passing `crate::pages::is_page_name` (and existing in the ZIP, trying exact match then ASCII case-insensitive match).
       - Strip `#fragment` before calling `resolve(base, href)`.
       - XHTML wrapper helper (steps 2 & 3): parse XHTML/HTML document and return the first `<img src>` or SVG `<image href|xlink:href>` resolving to an existing raster entry.
       - Dedicated `spine[0]` lone-image helper (step 4): walk `spine[0]` *without* modifying `SKIPPED_ELEMENTS` or `Walk`; ignore `<head>`, `<title>`, `<style>`, `<script>`, and SVG `<title>`/`<desc>`; succeed iff there is zero non-whitespace body text and exactly one raster image.
     - Populate `Book.author` and `Book.cover_entry` inside `read_archive` using `resolve_cover_entry`.
     - Implement `pub fn epub_cover(path: &Path) -> Result<Option<crate::Page>, String>`: open ZIP, parse only `container.xml` + OPF, call `resolve_cover_entry`, and if `Some(entry)` read its bounded bytes into `Page { name: entry, bytes }` (using existing ZIP entry reading helper); if `None`, return `Ok(None)`.
  2. In `crates/taiyaku-read/src/pages.rs`:
     - Update `reader_signature`: add `"epub-reflow" => Some("epub-reflow:v1".to_string())`.
     - Implement `pub fn member_cover(path: &Path) -> Result<Option<Page>, String>`: sniff via `crate::format::sniff(path)`; if `Some(Format::EpubReflow)` return `crate::book::epub_cover(path)`, else delegate to `member_page(path, 0).map(Some)`.
  3. Re-export `epub_cover` and `member_cover` in `crates/taiyaku-read/src/lib.rs`, and update any workspace `Book { .. }` struct literals.

- [ ] **Step 4: Run `taiyaku-read` tests to verify they pass**

  Run: `cargo test -p taiyaku-read`
  Expected: PASS (all existing + new tests green, including unchanged `BookImages::names()` and `Book::blocks` tests).

- [ ] **Step 5: Commit**

  ```bash
  git add crates/taiyaku-read/
  git commit -m "Extract EPUB covers and primary authors in taiyaku-read"
  ```

---

### Task 2: `taiyaku-library` — Migration 046 and scanner persistence of `cover_entry` & `author`

**Files:**
- Create: `crates/taiyaku-library/src/schema/046_epub_cover_author.sql`
- Modify: `crates/taiyaku-library/src/schema.rs` (`SCHEMA_VERSION` L32, `MIGRATIONS` L55-101)
- Modify: `crates/taiyaku-library/src/scan.rs` (`copy_entry` L1679-1697, `carry_reading` L1707-1752, `record` L3867-3955, `resolve` L4008-4031, `Count` L4035-4042, `pages_of` L4061-4097, `Resolved` L4130-4141)
- Modify: `crates/taiyaku-library/src/derive.rs` (`digest` L3033-3040, `drop_held` L5704-5707, and `ENTRY_COLUMNS`/`frozen_entries` L2099-2240 if needed for held-reading symmetry)
- Test: `crates/taiyaku-library/src/scan/tests.rs` (and `schema` migration tests)

**Interfaces:**
- Consumes: Task 1's `Book.cover_entry`, `Book.author`, and `taiyaku_read::reader_signature("epub-reflow")`.
- Produces:
  - `SCHEMA_VERSION = 46` with `scan_entry.{cover_entry, held_cover_entry, author, held_author}` (`TEXT` nullable).
  - Automatic `Due::Recount` of legacy `epub-reflow` rows (`counted_by IS NULL`) populating `cover_entry`, `author`, and `counted_by` while preserving `sha256`.

- [ ] **Step 1: Write failing tests for Migration 046, EPUB scan persistence, recount without re-hashing, and move/held preservation**

  Add tests in `crates/taiyaku-library/src/scan/tests.rs` (and schema migration tests if `schema.rs` has a version test):
  - `epub_scan_stores_cover_entry_author_and_counted_by`: scans an EPUB with an OPF cover + `<dc:creator>` and a text-only EPUB with `<dc:creator>`; asserts `scan_entry.cover_entry`, `scan_entry.author`, and `scan_entry.counted_by == Some("epub-reflow:v1")`.
  - `epub_recount_populates_cover_and_author_without_clearing_sha256`: seeds a scanned EPUB row as pre-v46 (`counted_by = NULL, cover_entry = NULL, author = NULL`, `sha256 = "<digest>"`, matching `size`/`mtime`), runs `scan`, asserts `sha256` is unchanged (not cleared/rehashed), `counted_by == Some("epub-reflow:v1")`, and `cover_entry` + `author` are populated even though `pages` did not change.
  - `epub_move_and_carry_reading_preserve_cover_entry_and_author`: moves/renames an EPUB under the same or another root and verifies `cover_entry` and `author` survive `copy_entry` / `carry_reading`, and `drop_held` clears `held_cover_entry` & `held_author`.

- [ ] **Step 2: Run tests to verify they fail**

  Run: `cargo test -p taiyaku-library epub_scan_stores_cover_entry`
  Expected: FAIL (columns missing in `scan_entry`).

- [ ] **Step 3: Add Migration 046 and wire `cover_entry` & `author` through `scan.rs` and `derive.rs`**

  1. Create `crates/taiyaku-library/src/schema/046_epub_cover_author.sql`:
     ```sql
     ALTER TABLE scan_entry ADD COLUMN cover_entry TEXT;
     ALTER TABLE scan_entry ADD COLUMN held_cover_entry TEXT;
     ALTER TABLE scan_entry ADD COLUMN author TEXT;
     ALTER TABLE scan_entry ADD COLUMN held_author TEXT;
     ```
     (No `UPDATE scan_entry SET mtime = -1` — `reader_signature("epub-reflow")` triggers `Due::Recount` automatically.)
  2. Bump `SCHEMA_VERSION` to `46` and append migration 46 to `MIGRATIONS` in `crates/taiyaku-library/src/schema.rs`.
  3. In `crates/taiyaku-library/src/scan.rs`:
     - Add `cover_entry: Option<String>` and `author: Option<String>` to `Count` and `Resolved`.
     - Populate both in `pages_of` (`Format::EpubReflow` arm from `book.cover_entry` and `book.author`) and `resolve`.
     - Update `record` (`Due::Recount` must write `cover_entry`, `author`, and `counted_by` even when `pages` is unchanged; `Due::Read` update writes `held_cover_entry`/`held_author` alongside `held_title` and updates `cover_entry`/`author`; `Due::Read` insert inserts `cover_entry`/`author`).
     - Update `copy_entry` and `carry_reading` to copy `cover_entry`, `held_cover_entry`, `author`, `held_author`.
  4. In `crates/taiyaku-library/src/derive.rs`:
     - Clear `held_cover_entry = NULL, held_author = NULL` alongside `held_title = NULL, held_layout = NULL` in `digest` (L3033-3040) and `drop_held` (L5704-5707).

- [ ] **Step 4: Run `taiyaku-library` schema & scan tests**

  Run: `cargo test -p taiyaku-library scan:: schema::`
  Expected: PASS (all migration, scan, and derive tests green).

- [ ] **Step 5: Commit**

  ```bash
  git add crates/taiyaku-library/src/schema/046_epub_cover_author.sql crates/taiyaku-library/src/schema.rs crates/taiyaku-library/src/scan.rs crates/taiyaku-library/src/derive.rs
  git commit -m "Store EPUB cover entry and author in scan_entry (migration 046)"
  ```

---

### Task 3: `taiyaku-library` — `browse.rs` coverless filtering, `cover_edition` ordering, and `author` on cards

**Files:**
- Modify: `crates/taiyaku-library/src/browse.rs` (`SeriesCard` L142-179, `EditionCard` L183-200, `WorkCard` L204-245, `cover_edition` L640-654, `page_zero_member` L665-679, `series_cards` L727-811, `editions_by_work` L832-904, `books_among` L920-942, `book_keys` L951-967, `cover_target` L1837-1861, `cover_at` L1866-1877)
- Test: `crates/taiyaku-library/src/browse/tests.rs`

**Interfaces:**
- Consumes: Task 2's `scan_entry.{cover_entry, author, counted_by}`.
- Produces:
  - `SeriesCard.author: Option<String>`
  - `EditionCard.author: Option<String>`
  - `WorkCard.author: Option<String>`
  - `EditionCard.page_zero_sha256` / `CoverTarget.page_zero_sha256` set to `None` when the member's `scan_entry` matches the known-coverless predicate (`se.format = 'epub-reflow' AND se.counted_by IS NOT NULL AND se.cover_entry IS NULL`).
  - `pub fn coverless_book_keys(conn: &Connection, work_id: i64) -> Result<HashSet<String>, String>` (for `opds::work_feed` in Task 4).

- [ ] **Step 1: Write failing tests in `crates/taiyaku-library/src/browse/tests.rs`**

  Add tests covering:
  - `coverless_epub_omits_cover_and_exposes_author`:
    - Recounted coverless EPUB (`counted_by = 'epub-reflow:v1'`, `cover_entry = NULL`, `author = 'Marcel Proust'`) → `EditionCard.page_zero_sha256 == None`, `EditionCard.author == Some("Marcel Proust")`, `WorkCard.author == Some("Marcel Proust")`.
    - Recounted covered EPUB (`cover_entry = 'OEBPS/cover.jpg'`) → `EditionCard.page_zero_sha256.is_some()` and `author == Some(...)`.
    - Pre-recount EPUB (`counted_by = NULL`, `cover_entry = NULL`) → `EditionCard.page_zero_sha256.is_some()` (zero-flash upgrade window).
    - Imported / non-EPUB comic (`root_id = NULL` or `format = 'zip'`) → `page_zero_sha256.is_some()`, `author == None`.
  - `series_cover_prefers_covered_volume_and_all_coverless_keeps_author`:
    - Series with Vol 1 coverless EPUB + Vol 2 covered EPUB → `SeriesCard.cover` picks Vol 2 (unless `cover_work_id` explicitly pins Vol 1).
    - Series where ALL volumes are coverless EPUBs → `SeriesCard.cover` has `page_zero_sha256 == None` (or `SeriesCard.cover` yields no cover URL), `cover_work()` returns no cover URL target (`page_zero_sha256 == None`), and `SeriesCard.author == Some("Marcel Proust")`.
  - `coverless_book_keys_returns_only_recounted_coverless_editions`: verifies `browse::coverless_book_keys` returns keys only for recounted coverless `epub-reflow` editions.
  - Existing O85 tests (`listing_a_series_costs_the_same_number_of_statements_however_many_works_it_holds` at L2996 and `home_costs_the_same_number_of_statements_however_many_works_it_lists` at L5283) must keep passing with zero extra statements.

- [ ] **Step 2: Run tests to verify they fail**

  Run: `cargo test -p taiyaku-library coverless_epub_omits_cover`
  Expected: FAIL (missing `author` fields and `coverless_book_keys`).

- [ ] **Step 3: Implement coverless filtering, `cover_edition` preference, and `author` in `crates/taiyaku-library/src/browse.rs`**

  1. Add `pub author: Option<String>` to `SeriesCard`, `EditionCard`, and `WorkCard`.
  2. Define a single SQL predicate helper for known-coverless EPUBs:
     `se.format = 'epub-reflow' AND se.counted_by IS NOT NULL AND se.cover_entry IS NULL`
  3. Update `editions_by_work`:
     - Replace/expand `books_among` with a single batched query over `MEMBER_SCAN` (zero extra SQL statements) returning per-edition `(book: bool, coverless: bool, author: Option<String>)` ordered by `m.ordinal` (taking the first member's `coverless` and first non-null `author`).
     - When `coverless` is true, clear `EditionCard.page_zero_sha256 = None` and `page_zero_path = None`.
     - Populate `WorkCard.author` from the `opens` edition's `author`, falling back to the first edition with `author.is_some()`, wherever `WorkCard` is constructed (`one_series`, `unfiled`, `work`, `search`, `home`).
  4. Update `cover_edition`, `page_zero_member` (or `cover_at`/`cover_target`), and `series_cards`:
     - In `cover_edition`, after `(w.id IS cs.cover_work_id) DESC`, sort editions whose first visible member is NOT a known-coverless EPUB ahead of known-coverless EPUBs, then `SERIES_ORDER`, non-chapter, `e.key`.
     - In `series_cards` and `cover_target`: select `ce`'s `author` and clear `page_zero_sha256` / `page_zero_path` to `None` when `ce`'s first visible member is a known-coverless EPUB (keeping `ce` selected so `SeriesCard.author` is still populated!).
  5. Add `pub fn coverless_book_keys(conn: &Connection, work_id: i64) -> Result<HashSet<String>, String>` alongside `book_keys` (L951-967) using `MEMBER_SCAN` + the same known-coverless predicate.

- [ ] **Step 4: Run `taiyaku-library` tests (including O85 statement-count tests)**

  Run: `cargo test -p taiyaku-library`
  Expected: PASS (all browse tests and both O85 statement-count invariants green).

- [ ] **Step 5: Commit**

  ```bash
  git add crates/taiyaku-library/
  git commit -m "Filter coverless EPUBs and expose author on browse cards"
  ```

---

### Task 4: `taiyaku-serve` — Sniffed EPUB cover serving, `.epub` `render_tag`, API `author`, and OPDS cover handling

**Files:**
- Modify: `crates/taiyaku-serve/src/source.rs` (`PageSource` L47-69, `LocalLibrary` L161-180)
- Modify: `crates/taiyaku-serve/src/composite.rs` (`CompositeSource` L158+)
- Modify: `crates/taiyaku-serve/src/lib.rs` (`ServeState::cover` near `ServeState::page` L382-393)
- Modify: `crates/taiyaku-serve/src/cover.rs` (`render_tag` / `render_tag_at` L114-131)
- Modify: `crates/taiyaku-serve/src/routes.rs` (`serve_page` L1038-1164, `get_thumb` L1238-1341, `get_copy_thumb` L1349-1431)
- Modify: `crates/taiyaku-serve/src/library_api.rs` (`work_json` L71-98, `series_json` L139-158, `cover` L560-602)
- Modify: `crates/taiyaku-serve/src/opds.rs` (`work_feed` L576-660, `cover` L830-889)
- Modify: `crates/taiyaku-serve/src/test_support.rs` (`GatedSource`, `CountingSource`, `PagesWaitOnTheLibrary` `cover` delegation)
- Test: `crates/taiyaku-serve/src/{cover,routes,library_api,opds}/tests.rs`

**Interfaces:**
- Consumes:
  - Task 1's `taiyaku_read::member_cover(&Path) -> Result<Option<Page>, String>` and `taiyaku_read::reader_signature("epub-reflow")`.
  - Task 3's `SeriesCard.author`, `WorkCard.author`, `EditionCard.author`, `page_zero_sha256: None`, and `browse::coverless_book_keys`.
- Produces:
  - `PageSource::cover(&self, root: &Path, member: &Member) -> Result<Option<ServedPage>, String>` and `ServeState::cover(&self, view: &EditionView) -> Result<Option<ServedPage>, String>`.
  - `cover::render_tag("foo.epub")` returning `Some("x<8hex>")` derived from `reader_signature("epub-reflow")` (matching `.pdf`, parseable by `cache_sweep::key`).
  - Library API JSON includes `"author": "..."` (omitted when `None`) on `SeriesCard`, `WorkCard`, and `EditionCard`, and `"cover": null` on coverless EPUBs.
  - `GET /api/works/{w}/{e}/pages/0/thumb` (both `?w=256|512|768` and tile sizes), `GET /opds/v1.2/works/{w}/{e}/cover`, and `GET /api/library/copies/{sha}/thumb` serve the sniffed EPUB cover or clean `404` when coverless.

- [ ] **Step 1: Write failing tests across `cover`, `routes`, `library_api`, and `opds`**

  Add tests in:
  - `crates/taiyaku-serve/src/cover/tests.rs`:
    - `render_tag_tags_epub_and_passes_cache_sweep`: asserts `render_tag("book.epub")` and `render_tag("BOOK.EPUB")` return `Some("x<8hex>")`, differ from `render_tag("book.pdf")` and `render_tag("comic.cbz")` (`None`), and that a cache filename using that tag parses cleanly in `cache_sweep::key`.
  - `crates/taiyaku-serve/src/routes/tests.rs`:
    - `epub_thumb_serves_opf_cover_not_first_zip_image`: scans an EPUB with `000_logo.png` + OPF cover `z_cover.jpg`; requests `/api/works/.../pages/0/thumb?w=256` AND `/pages/0/thumb` (no `w`, iOS path) AND `/api/library/copies/{sha}/thumb`; asserts all return pixels matching `z_cover.jpg`, not `000_logo.png`.
    - `coverless_epub_thumb_returns_404_cleanly`: requests `/pages/0/thumb?w=256` on a text-only EPUB; asserts `404 Not Found`.
    - `misnamed_comic_epub_and_book_zip_serve_correct_covers`: extends `test_support::misnamed` (or builds an equivalent fixture with a cover in `Story v01.zip`) and asserts `Comic v01.epub` serves page 0 (`200 OK`) and `Story v01.zip` serves its OPF cover (`200 OK`).
  - `crates/taiyaku-serve/src/library_api/tests.rs`:
    - `library_api_emits_author_and_null_cover_for_coverless_epub`: checks `/api/library/home`, `/api/library/series`, `/api/library/series/{id}`, `/api/library/works/{slug}`, `/api/library/search` for `"author"` and `"cover": null` on a coverless EPUB, `"cover": "...?v=...-x..."` on a covered EPUB, and `404` on `GET /api/library/series/{id}/cover` for an all-coverless series.
  - `crates/taiyaku-serve/src/opds/tests.rs`:
    - `opds_work_feed_omits_thumbnail_for_coverless_epub_and_serves_opf_cover`: asserts OPDS XML omits `http://opds-spec.org/image/thumbnail` for a coverless EPUB and serves the OPF cover (not `000_logo.png`) at `/opds/v1.2/works/{w}/{e}/cover` for a covered EPUB.

- [ ] **Step 2: Run tests to verify they fail**

  Run: `cargo test -p taiyaku-serve render_tag_tags_epub`
  Expected: FAIL (`render_tag("book.epub")` is `None`).

- [ ] **Step 3: Implement cover serving, `.epub` `render_tag`, library API `author`, and OPDS handling**

  1. **`source.rs`, `composite.rs`, `lib.rs`, `test_support.rs`**:
     - Add `fn cover(&self, root: &Path, member: &Member) -> Result<Option<ServedPage>, String>` to `PageSource` (with default `self.page(root, member, 0).map(Some)`).
     - Implement `LocalLibrary::cover`: resolve path safely (same containment check as `LocalLibrary::page`), call `taiyaku_read::member_cover(&path)`, map `Ok(Some(page))` to `Ok(Some(ServedPage { bytes, content_type }))` using `content_type(&page.name, &page.bytes)` and `Ok(None)` to `Ok(None)`.
     - Delegate `cover` in `CompositeSource`, `GatedSource`, `CountingSource`, and `PagesWaitOnTheLibrary`.
     - Add `ServeState::cover(&self, view: &EditionView) -> Result<Option<ServedPage>, String>` mirroring `ServeState::page` at page 0 (using `view.locate(view.page_to_full(0))` and `self.source.cover`).
  2. **`cover.rs`**:
     - Extend `render_tag` / `render_tag_at` so `.epub` paths (case-insensitive) return `Some("x<8hex>")` from `taiyaku_read::reader_signature("epub-reflow")` (same 8-hex hash helper as `.pdf`).
  3. **`routes.rs` (and `cover.rs` error propagation)**:
     - Distinguish "no cover" cleanly from unreadable archive errors across `cached_or_generated_page` / `cached_or_generated_thumb` / `cached_or_generated` (e.g., propagate a typed error or `Result<Option<...>, String>` so a missing cover exits `serve_page` / `get_thumb` / `opds::cover` / `get_copy_thumb` as plain `StatusCode::NOT_FOUND` without writing a cache file and without calling `routes::unreadable` / logging a corrupt-archive warning).
     - Update `get_thumb` when `index == 0`:
       - For `cover_edge` (`?w=256|512|768`), pass cover-mode into `serve_page` (or a small helper sharing the `If-None-Match`/`?v=`/resize logic) so cache miss calls `reading.cover(&view)` instead of `reading.page(&view, 0)`.
       - For the tile branch (`index == 0`, no `?w=` or `TILE_LONG_EDGES`), call `reading.cover(&view)` instead of `reading.page(&view, 0)`.
     - Update `get_copy_thumb` to call `reading.source.cover(Path::new("/"), &member)` instead of `page(..., 0)`, mapping `Ok(None)` to `404 Not Found`.
  4. **`opds.rs`**:
     - In `opds::cover`, call `reading.cover(&view)` instead of `reading.page(&view, first)`, returning `404` on `Ok(None)`.
     - In `opds::work_feed`, query `browse::coverless_book_keys` alongside `book_keys` and omit the `<link rel="http://opds-spec.org/image/thumbnail" ...>` when `coverless.contains(key)`.
  5. **`library_api.rs`**:
     - In `work_json` and `series_json`, serialize `"author"` on `SeriesCard`, `WorkCard`, and `EditionCard` when `Some` (omit when `None` so existing non-book snapshots stay clean, or match existing JSON style — check `library_api/tests.rs` snapshots first and update if needed).
     - In `library_api::cover` (`GET /api/library/series/{id}/cover`), return `404 Not Found` when `CoverTarget.page_zero_sha256` is `None`.

- [ ] **Step 4: Run full Rust test suite across workspace**

  Run: `cargo test -p taiyaku-read -p taiyaku-library -p taiyaku-serve`
  Expected: PASS (all unit, integration, O85, and O295 `misnamed` tests green).

- [ ] **Step 5: Commit**

  ```bash
  git add crates/taiyaku-serve/
  git commit -m "Serve sniffed EPUB covers with cache tags and expose author in library API"
  ```

---

### Task 5: `web/` & `docs/status.md` — Book-jacket `.cover-missing` title + author placeholder and closing `O292`

**Files:**
- Modify: `web/src/library.ts` (`EditionCard` L18-61, `WorkCard` L146-171, `SeriesCard` L184-202)
- Modify: `web/src/Cover.tsx` (L38-78)
- Modify: `web/src/SeriesGrid.tsx` (L148-154)
- Modify: `web/src/VolumeTile.tsx` (L40-44)
- Modify: `web/src/Library.tsx` (L128-132)
- Modify: `web/src/styles/library.css` (`.cover-missing` rules at L688-733, L974-977)
- Modify: `docs/status.md` (close `O292` at L1983 and L5547-5551)
- Test: `web/tests/Cover.browser.test.tsx`, `web/tests/SeriesGrid.test.tsx`, `web/tests/styles/library.css.test.ts`

**Interfaces:**
- Consumes: Task 4's optional `"author"` field and `"cover": null` on `SeriesCard`, `WorkCard`, and `EditionCard`.
- Produces:
  - `Cover({ src, title, author, eager }: { src: string | null; title: string; author?: string; eager?: boolean })`
  - Styled `.cover-missing` book-jacket placeholder using Taiyaku's Paper/Ink tokens, deterministic subtle tint (`data-tone="0".."5"`), serif title (`--font-title`), optional author (`--font-ui`, `--muted`), and preserved scroll-anchoring + grayscale invariants.
  - `O292` marked `[x]` closed in `docs/status.md`.

- [ ] **Step 1: Write failing Web tests for `<Cover />` title + author, deterministic tone, missing author, and layout invariants**

  Add tests in:
  - `web/tests/Cover.browser.test.tsx`:
    - Renders `<Cover src={null} title="Finding Time Again" author="Marcel Proust" />` → renders `.cover-missing` with `aria-hidden="true"`, deterministic `data-tone`, `.cover-missing-title` ("Finding Time Again"), `.cover-missing-author` ("Marcel Proust"), and zero `<img>` requests; verifying bounding box stays within the 2:3 container with no horizontal/vertical overflow even for a very long title and a CJK title (`坊っちゃん`).
    - Renders `<Cover src={null} title="Untitled Comic" />` (no `author`) → renders `.cover-missing-title` and omits `.cover-missing-author` (no empty divider).
    - Renders `<Cover src={failingUrl} title="Broken" author="Author Name" />` → on `img` error falls back to the same title + author `.cover-missing` card.
  - `web/tests/SeriesGrid.test.tsx`:
    - Verifies `SeriesGrid` passes `s.author` to `<Cover />` for coverless series tiles and `VolumeTile` passes edition/work `author` for coverless books.
  - `web/tests/styles/library.css.test.ts`:
    - Asserts `.continue .cover-missing > span` (or inner children) keeps `overflow-anchor: none` and `.volumes li.without .cover-missing` keeps `filter: grayscale(1)`.

- [ ] **Step 2: Run targeted Web tests to verify they fail**

  Run: `pnpm --dir web exec vitest run --project jsdom tests/SeriesGrid.test.tsx && pnpm --dir web exec vitest run --project browser tests/Cover.browser.test.tsx`
  Expected: FAIL (`author` prop / `.cover-missing-author` / `data-tone` not present).

- [ ] **Step 3: Implement `author` wiring and `.cover-missing` book-jacket styling**

  1. Add `author?: string;` to `EditionCard`, `WorkCard`, and `SeriesCard` in `web/src/library.ts`.
  2. In `web/src/Cover.tsx`:
     - Add `author?: string` to `Cover` props.
     - Add a pure deterministic `titleTone(title: string): number` hash (`0..5`).
     - Render `.cover-missing` with `data-tone={titleTone(title)}` and `aria-hidden="true"`, containing `<span className="cover-missing-title">{title}</span>` and (when `author` is non-empty) `<span className="cover-missing-author">{author}</span>` (keeping inner elements as `<span>` so existing `.continue .cover-missing > span { overflow-anchor: none; }` applies to all children!).
  3. Pass `author` in:
     - `web/src/SeriesGrid.tsx`: `author={s.author}`
     - `web/src/VolumeTile.tsx`: `author={(shown ?? w.editions[0])?.author ?? w.author}`
     - `web/src/Library.tsx` (`ContinueCard`): `author={w.editions.find((e) => e.key === w.opens)?.author ?? w.author}`
  4. Style `.cover-missing` in `web/src/styles/library.css`:
     - Left binding spine band + inset framing using `--surface`, `--line`, `--line-strong`, `--text`, `--muted`.
     - 6 low-chroma editorial cloth tints for `data-tone="0".."5"` blended gently with `var(--surface)` via `color-mix(in srgb, var(--surface) 88%, ...)` so both Paper and Ink themes stay readable and understated.
     - `.cover-missing-title` in `var(--font-title)` (`Shippori Mincho B1`), `text-wrap: balance`, `-webkit-line-clamp` (4 lines) + `overflow: hidden`.
     - `.cover-missing-author` with a short top hairline (`::before` or `border-top`), `var(--font-ui)`, `var(--muted)`, smaller size, `-webkit-line-clamp: 2`.
     - Verify sizing across `.grid`, `.volumes`, and `.continue`, preserving `overflow-anchor: none` and `filter: grayscale(1)` on `.volumes li.without .cover-missing`.
  5. Update `docs/status.md` (`O292` table row at L1983 and narrative at L5547-5551) to mark `O292` `[x]` Closed with a brief factual summary (no speculative numbers).

- [ ] **Step 4: Run Web checks and full verification**

  Run:
  ```bash
  pnpm --dir web typecheck
  pnpm --dir web lint
  pnpm --dir web test
  pnpm --dir web test:jsdom
  pnpm --dir web exec vitest run --project browser tests/Cover.browser.test.tsx tests/coverLayout.browser.test.tsx tests/SeriesGrid.browser.test.tsx tests/Series.tile.browser.test.tsx
  ```
  Expected: All PASS with zero errors or lint warnings.

- [ ] **Step 5: Commit**

  ```bash
  git add web/ docs/status.md
  git commit -m "Style missing-cover book jacket with title and author (closes O292)"
  ```
