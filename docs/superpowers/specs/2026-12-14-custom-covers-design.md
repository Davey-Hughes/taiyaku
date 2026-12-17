# Custom Cover Uploads via WebUI

Date: 2026-12-14
Status: Approved

## Intent and Why

PR `#439` (`72da55e33`) resolved real built-in EPUB covers and added a title + author text-cover fallback for coverless books (like Proust's inline-SVG-only *Finding Time Again*). Some books genuinely ship with no raster cover, or with low-quality/wrong publisher art, and some multi-volume series benefit from dedicated key art separate from Volume 1.

The goal is to let administrators upload, replace, and clear custom cover images directly from the WebUI at three levels—**edition**, **work**, and **series**—so custom covers appear uniformly across Web, iOS, and OPDS without altering archive files on disk, without breaking the manga reader's page-0 filmstrip, and without losing user uploads during cache sweeps.

## Goals, Non-Goals, and Anti-Goals

### Goals
1. Allow administrators to upload, replace, and clear custom covers on any **edition**, **work**, or **series** via the WebUI.
2. Cascade cover resolution cleanly:
   - **Edition / Work tile:** edition custom cover -> work custom cover -> built-in archive/EPUB/PDF cover -> coverless (`null`).
   - **Series tile & `/api/library/series/{id}/cover`:** series custom cover -> chosen cover work's effective cover (edition custom -> work custom -> built-in, honoring `series.cover_work_id`) -> coverless (`null` / `404`).
3. Store validated original upload bytes in a content-addressed directory on disk beside `library.db` (`<db-dir>/custom-covers/<sha256>`), outside `--cache`, so `cache_sweep.rs` never evicts user uploads.
4. Serve custom covers through `cover.rs`'s existing `256/512/768` EXIF-normalized JPEG resize cache with immutable `?v=<sha256>` URLs, preserving exact per-grant access control.
5. Automatically serve custom covers across Web (`/api/library/*`), iOS (opaque `cover` URLs), and OPDS (`/opds/v1.2/works/{work}/{edition}/cover`, including thumbnail links for previously coverless EPUBs that now have a custom cover).
6. Keep `/api/works/{work}/{edition}/pages/0/thumb` strictly serving the archive's real page 0 so custom covers never replace page 0 inside the manga reader filmstrip.
7. Document `<db-dir>/custom-covers/` alongside `library.db` in `docs/guide/backups.md`.

### Non-Goals
- Choosing an existing interior page of a volume as its cover, or adding a `series.cover_work_id` volume-picker UI.
- Allowing non-admin users to upload or reset custom covers.
- Bundling `<db-dir>/custom-covers/` into the single-file SQLite backup archive (user chose on-disk files beside `library.db` over SQLite BLOBs to keep `library.db` lean).
- iOS native upload UI (iOS displays custom covers automatically via opaque `cover` URLs; upload/reset is WebUI-only).
- Writing custom covers into `<stem>.library.json` hand documents or stamping them into CBZ/EPUB archives.

### Anti-Goals
- Opening files on disk during `/api/library/{home,series,series/{id},works/{slug},search}` JSON queries (`browse.rs` stays strictly SQLite-backed).
- Increasing SQL statement counts in `browse.rs` (preserve O85).
- Adding unnecessary HTTP/upload crates (e.g., no `axum` `multipart` feature — uploads take raw image bytes). AVIF decoding uses an opt-in `avif-dav1d` feature (`image/avif-native` / `libdav1d`) mirroring `rar-libarchive` so default builds stay free of system C libraries while Docker and `--all-features` CI enable AVIF.
- Exposing cross-library cover hashes to restricted accounts (a restricted caller must receive `404` for any series/work/edition hidden by their grant).
- Allowing `cache_sweep.rs` (`--cache-max`) to delete source custom cover files.

## Approaches Considered

1. **Target-scoped cover routes + `custom_cover_sha256` columns on `series`/`work`/`edition` (Selected)**
   - Add nullable `custom_cover_sha256 TEXT` on `series`, `work`, and `edition` (`047_custom_covers.sql`), store content-addressed source bytes in `<db-dir>/custom-covers/<sha256>`, and expose `GET | PUT | DELETE` on `/api/library/series/{id}/cover`, `/api/library/works/{slug}/cover`, and `/api/library/works/{slug}/{edition}/cover`.
   - *Why chosen:* Zero extra SQL joins/statements in `browse.rs` (preserves O85), natural SQLite deletion semantics when rows are removed, exact per-grant access enforcement on `GET` (`404` when hidden), and zero collision with the reader's `/pages/0/thumb` filmstrip.

2. **Separate `custom_cover(kind, target_id, sha256)` table + content-addressed `GET /api/library/covers/{sha256}` (Rejected)**
   - *Why rejected:* Adds joins to `browse.rs`, loses foreign-key cascade cleanup for polymorphic `target_id`, and forces `GET /api/library/covers/{sha256}` to join across all three tables to enforce grant visibility.

3. **Overloading `/api/works/{work}/{edition}/pages/0/thumb` (Rejected)**
   - *Why rejected:* Cannot represent series-level covers and would hijack actual page 0 in the manga reader's filmstrip (`?w=160`).

## Detailed Design

### 1. Schema & Storage (`crates/taiyaku-library/`)

#### Migration `047_custom_covers.sql` (`SCHEMA_VERSION = 47`)
Add three nullable `TEXT` columns (storing lowercase 64-char hex SHA-256 digests):
```sql
ALTER TABLE series ADD COLUMN custom_cover_sha256 TEXT;
ALTER TABLE work ADD COLUMN custom_cover_sha256 TEXT;
ALTER TABLE edition ADD COLUMN custom_cover_sha256 TEXT;
```
*(Note: `MIGRATIONS` is positional; renumber on rebase if another migration lands on `main` first.)*

#### On-Disk Custom Cover Store (`crates/taiyaku-library/src/custom_cover.rs` or module)
- **Directory:** Derived beside `library.db` just like `backup::directory_for(db)`:
  - For file-backed libraries: `<db-parent>/custom-covers/` (e.g. `/data/custom-covers/`).
  - For `:memory:` libraries (tests): `ServeState` accepts an optional explicit `custom_covers_dir: Option<PathBuf>` (or returns `409 Conflict` when neither a file-backed DB nor an override dir exists, mirroring `backup_api::no_file_to_back_up`).
- **File layout:** `<custom-covers-dir>/<sha256>` (flat content-addressed raw original bytes; validated 64 lowercase hex chars so path traversal is impossible).
- **Write path (atomic & deduplicated):**
  1. Compute SHA-256 of the validated raw upload bytes.
  2. Create `<custom-covers-dir>` if absent; if `<sha256>` already exists, skip writing.
  3. Otherwise write to a unique sibling temp file (`<sha256>.<pid>-<nonce>.tmp`), `sync_all`, and atomically rename to `<sha256>`.
  4. Update the target's `custom_cover_sha256` column in SQLite (capturing the previous digest, if any).
  5. If a previous digest differed from the new one, run GC on the old digest.
- **Delete / Reset path & Garbage Collection:**
  - Clearing sets `custom_cover_sha256 = NULL` on the target row and captures the previous digest.
  - **Ref-counted GC:** Check `EXISTS (SELECT 1 FROM series WHERE custom_cover_sha256 = ?1) OR EXISTS (SELECT 1 FROM work WHERE custom_cover_sha256 = ?1) OR EXISTS (SELECT 1 FROM edition WHERE custom_cover_sha256 = ?1)` inside the same transaction (or after updating while holding the library mutex) before removing `<custom-covers-dir>/<old_sha256>` (ignoring `NotFound`).
  - Orphaned files from `derive`/`scan` deleting a `series`, `work`, or `edition` row are also harmlessly swept when any unreferenced check runs (builder may optionally sweep unreferenced files on startup or after `derive` row deletion if clean, or rely on immediate ref-count GC on replace/clear; immediate ref-count GC on replace/clear is required).
- **Cache sweep safety:** `cache_sweep.rs` sweeps only `covers/`, `thumbs/`, and `books/` under `--cache`. `<db-dir>/custom-covers/` is never in `cache_sweep`'s directory list. Additionally, `cache_sweep::held` must union non-null `custom_cover_sha256` from `series`, `work`, and `edition` so resized thumbnails cached under `covers/<sha256>...jpg` are treated as held rather than evicted first as unreferenced.
- **Rescan, merge, and edition-move preservation (`import.rs`, `fold.rs`):**
  - `import::replace_editions` (`HeldEdition`) must preserve `edition.custom_cover_sha256` across rescans when editions are rewritten.
  - In `fold::absorb` (work merge) and `fold::move_edition` (moving an edition to another work): carry `work.custom_cover_sha256` and mapped `edition.custom_cover_sha256` onto the surviving target when the target's column is `NULL`; when both sides already have a custom cover, the **surviving target wins** (never returning `Outcome::Refused` or blocking `derive`). Any superseded digest that becomes unreferenced is eligible for GC (returning or recording replaced digests for post-commit file cleanup).

### 2. Browse Resolution (`crates/taiyaku-library/src/browse.rs`)

Strictly SQLite-backed, preserving O85 (zero additional SQL statements):
- **`EditionCard`:** Add `custom_cover_sha256: Option<String>` (edition's own override) and `effective_custom_cover_sha256: Option<String>` (or carry `work.custom_cover_sha256` on `WorkCard` and compute `edition.custom_cover_sha256.or(work.custom_cover_sha256)` in `library_api.rs` — **our call:** carry `custom_cover_sha256: Option<String>` on `SeriesCard`, `WorkCard`, and `EditionCard` directly so both effective cover resolution and admin `custom_cover: bool` flags come from the exact same structs!).
- **Edition cover cascade:**
  1. `edition.custom_cover_sha256` -> `/api/library/works/{slug}/{edition}/cover?v={version}`
  2. `work.custom_cover_sha256` -> `/api/library/works/{slug}/cover?v={version}`
  3. Built-in `page_zero_sha256` -> existing `/api/works/{slug}/{edition}/pages/0/thumb?v={version}`
  4. `null` (coverless jacket)
- **Series cover cascade (`SeriesCard` & `browse::cover_work`):**
  1. `series.custom_cover_sha256` -> `/api/library/series/{id}/cover?v={version}`
  2. Otherwise, pick `cover_edition` (ranking `series.cover_work_id` first, then editions that have **any** effective cover—`e.custom_cover_sha256 IS NOT NULL OR w.custom_cover_sha256 IS NOT NULL OR built-in cover`—ahead of coverless editions, then lowest volume order):
     - If chosen edition has `e.custom_cover_sha256` -> `/api/library/works/{slug}/{edition}/cover?v={version}`
     - Else if chosen work has `w.custom_cover_sha256` -> `/api/library/works/{slug}/cover?v={version}`
     - Else if built-in `page_zero_sha256` -> existing `/api/works/{slug}/{edition}/pages/0/thumb?v={version}`
     - Else `null`
- **OPDS `coverless_book_keys` (`browse::coverless_book_keys`):** An edition is coverless only when it has no built-in cover **AND** `e.custom_cover_sha256 IS NULL` **AND** `w.custom_cover_sha256 IS NULL`. Thus uploading a custom cover to a coverless EPUB (at work or edition level) immediately restores its `<link rel="http://opds-spec.org/image/thumbnail">` in OPDS feeds.
- **Query visibility on `GET /api/library/series/{id}` and `GET /api/library/works/{slug}`:**
  - When `session::administers(&extensions)` is `true`:
    - `GET /api/library/series/{id}` includes `"custom_cover": bool` on `series`.
    - `GET /api/library/works/{slug}` includes `"custom_cover": bool` on the work and `"custom_cover": bool` on each edition.
  - Non-admin callers and list endpoints (`/home`, `/series`, `/search`) omit `"custom_cover"`.

### 3. HTTP API & Cover Serving (`crates/taiyaku-serve/`)

#### Routes (all registered in `routes.rs`'s auth/grant invariant table)
1. **`GET /api/library/series/{id}/cover`** (existing route, extended; grant-filtered `Filters`, `404` if series missing or hidden by grant):
   - Accepts optional `?w=256|512|768` and `?v=...`.
   - Resolution:
     - If `series.custom_cover_sha256` is set -> serve that custom cover directly via `cover.rs` (supports `?w=256|512|768`, `ETag`, `If-None-Match` -> `304`, and `Cache-Control: private, max-age=31536000, immutable` when `?v=` matches `cover::cover_version(&sha256, 0, None)`!).
     - Otherwise, check `cover_target` for the series:
       - If the chosen work/edition has an effective custom cover -> redirect (`307`) to `/api/library/works/{slug}/{edition}/cover` (or `/works/{slug}/cover`) with `?v=` and `?w=` preserved, or serve directly. *(Builder may serve directly or keep the existing `307` redirect pattern for non-series-override covers; serving directly for `series.custom_cover_sha256` avoids an extra redirect on every series grid tile!)*
       - Otherwise existing behavior (`307` to `/api/works/{slug}/{edition}/pages/0/thumb?v=...` or `404` when coverless).
2. **`GET /api/library/works/{slug}/cover`** (new route; grant-filtered `Filters`, `404` if work missing/hidden or has no work custom cover):
   - Serves `work.custom_cover_sha256` through `cover.rs`'s `256/512/768` resize + EXIF-normalized JPEG cache (`Cache-Control: immutable` when `?v=` matches, `ETag` + `304`).
3. **`GET /api/library/works/{slug}/{edition}/cover`** (new route; grant-filtered `Refuses`/`Filters`, `404` if work/edition missing/hidden or neither edition nor work has a custom cover):
   - Serves `edition.custom_cover_sha256.or(work.custom_cover_sha256)` through `cover.rs`'s `256/512/768` resize + EXIF-normalized JPEG cache.
4. **`PUT /api/library/series/{id}/cover`**, **`PUT /api/library/works/{slug}/cover`**, **`PUT /api/library/works/{slug}/{edition}/cover`** (admin-only: `403` for non-admin, `404` if target missing):
   - Accepts raw image bytes in the request body (explicit `DefaultBodyLimit::max(16 * 1024 * 1024)` — **16 MiB**, returning `413 Payload Too Large` above that).
   - Rejects empty body (`400 Bad Request`).
   - Validates image format and decodability on upload before saving:
     - Allowed formats: **JPEG, PNG, WebP, GIF, AVIF, JXL** (sniffed from bytes — never trusting `Content-Type` alone; reject SVG, HTML, PDF, or non-image bytes with `415 Unsupported Media Type`).
     - Decodes through `cover.rs`'s memory-bounded decoder (`MAX_DECODE_ALLOC`, with `jxl::register()` handling JPEG XL via `image::ImageReader` and `image`'s `avif-native` feature / `libdav1d` handling AVIF) to reject corrupt or decompression-bomb images (`400 Bad Request` on corrupt/over-limit decode).
     - **Build & packaging for AVIF:** Add opt-in feature `avif-dav1d = ["image/avif-native"]` in `crates/taiyaku-serve/Cargo.toml` (re-exported as `avif-dav1d = ["taiyaku-serve/avif-dav1d"]` in `crates/taiyaku-cli/Cargo.toml`, keeping `default-features` free of system C libraries; builds without `avif-dav1d` reject AVIF uploads with `415 Unsupported Media Type` naming the missing feature). Enable `--features rar-libarchive,pdf-hayro,avif-dav1d` in `Dockerfile`, install `libdav1d-dev` in `Dockerfile`'s `server` stage and `libdav1d7` in `Dockerfile`'s `runtime` stage, install `libdav1d-dev` alongside `libarchive-dev` in `.forgejo/workflows/ci.yml` (`lint` and `test`) and `.forgejo/workflows/mutants.yml`, and check `pkg-config --exists dav1d` in `scripts/check-all.sh`.
   - Stores raw bytes atomically in `<db-dir>/custom-covers/<sha256>`, updates SQLite, GCs replaced digest if unreferenced.
   - Returns `200 OK` JSON `{ "cover": "<new cover URL with ?v=>", "custom_cover": true }`.
5. **`DELETE /api/library/series/{id}/cover`**, **`DELETE /api/library/works/{slug}/cover`**, **`DELETE /api/library/works/{slug}/{edition}/cover`** (admin-only: `403` for non-admin, `404` if target missing):
   - Idempotent: clears `custom_cover_sha256 = NULL` on the target row (even if already `NULL`), GCs old digest if unreferenced.
   - Returns `200 OK` JSON `{ "cover": <fallback cover URL or null>, "custom_cover": false }`.
6. **OPDS (`/opds/v1.2/works/{work}/{edition}/cover` in `crates/taiyaku-serve/src/opds.rs`):**
   - Before reading the archive's built-in cover, check `edition.custom_cover_sha256.or(work.custom_cover_sha256)` in SQLite. If present, serve that custom cover via `cover::cached_or_generated` (at `LONG_EDGE = 512`, JPEG, using the custom cover's `sha256`, `offset = 0`, `render_tag = None`). Otherwise fall back to existing `reading.cover(&view)`.

#### Resize, EXIF, and Caching Details (`crates/taiyaku-serve/src/cover.rs`)
- Custom covers reuse `cover.rs`'s existing `COVER_LONG_EDGES` (`[256, 512, 768]`), `LONG_EDGE` (`512` default when `w` is omitted), EXIF orientation normalization (`exif_orientation`), JPEG encoding, and disk cache under `state.cache_dir` (`covers/`).
- Because custom covers are keyed by their own content `sha256` (`offset = 0`, `render_tag = None`), replacing a cover produces a new `sha256` -> new `?v=` version -> instant cache bust across browser, iOS, and OPDS with zero manual cache invalidation.
- **Note on JXL & AVIF uploads:** Because `jxl::register()` hooks JPEG XL into `image::ImageReader` and `image`'s `avif-native` feature decodes AVIF natively inside `decode_limited`, every supported upload format flows uniformly through `cover.rs`'s resize + EXIF orientation + JPEG encoder, producing a clean `whole_jpeg` cached cover at `256`/`512`/`768`.

### 4. WebUI (`web/src/`)

#### API Client (`web/src/library.ts` or `web/src/covers.ts`)
- Extend `SeriesDetail` (`series.custom_cover?: boolean`), `WorkCard` (`custom_cover?: boolean`), and `EditionCard` (`custom_cover?: boolean`).
- Add upload/reset helpers:
  - `uploadSeriesCover(id: number, file: File): Promise<{ cover: string | null; custom_cover: boolean }>`
  - `deleteSeriesCover(id: number): Promise<{ cover: string | null; custom_cover: boolean }>`
  - `uploadWorkCover(slug: string, file: File): Promise<{ cover: string | null; custom_cover: boolean }>`
  - `deleteWorkCover(slug: string): Promise<{ cover: string | null; custom_cover: boolean }>`
  - `uploadEditionCover(slug: string, edition: string, file: File): Promise<{ cover: string | null; custom_cover: boolean }>`
  - `deleteEditionCover(slug: string, edition: string): Promise<{ cover: string | null; custom_cover: boolean }>`
- After any successful upload or delete, call `invalidateLibraryViews()` (matching `VolumePanel.tsx`'s `saveWork`) so the active screen refreshes immediately and cached home/grid/series/search views pick up the new cover URL.

#### Admin Gate
- Controls render **only** when `useGate()?.who.admin === true` (matching `VolumePanel.tsx` / `MetadataEditor.tsx` — absent rather than disabled for non-admins).

#### Volume `i` Panel (`web/src/VolumePanel.tsx`)
- Add a **Cover** section inside the admin portion of `VolumePanel` (works for both series volumes and unfiled books!):
  - **Target selector:** When `work.editions.length > 1`, show a `<select>` with `"Whole work (all editions)"` plus each edition (`edition.label` / `edition.key`); when the work has 1 edition, omit the dropdown and target the work directly (keeping single-edition books minimal).
  - **Upload control:** File picker (`accept="image/jpeg,image/png,image/webp,image/gif,image/avif,image/jxl,.jxl"`) triggered by an `"Upload cover"` / `"Replace cover"` button; client-side guard for `> 16 MiB` with a clear inline alert before uploading.
  - **Reset control:** `"Reset to built-in"` button shown only when the selected target currently has `custom_cover === true` (with clear subtle note if an edition is currently inheriting a work custom cover).
  - **Busy & error states:** Disable buttons while uploading/resetting (`"Uploading…"` / `"Resetting…"`), show server error message in `role="alert"` on failure.

#### Series Page Header (`web/src/Series.tsx`)
- For admins (`useGate()?.who.admin === true`), add a compact `"Cover"` button in `.page-head` next to `<ViewMenu />` that toggles a popover (using existing popover/dismissal conventions in `web/src/popover.ts` / `backdropClose.ts`):
  - Shows a small `<Cover />` preview of the current series cover, an `"Upload cover"` / `"Replace cover"` button (file input), and `"Reset to volume cover"` when `loaded.series.custom_cover === true`.
  - Uploading or resetting invalidates library views and updates the preview immediately.

### 5. Documentation (`docs/guide/backups.md`)
- Add a short note explaining that uploaded custom covers live in `<db-dir>/custom-covers/` beside `library.db` (outside `--cache`), are not bundled inside the SQLite backup file created by `taiyaku library backup`, and should be copied alongside `library.db` if operators want custom covers preserved across full restores.

### 6. What Is Left to the Builder
- Exact Rust module/function names for the on-disk store (`custom_cover.rs` in `taiyaku-library` and `custom_covers.rs` handler module in `taiyaku-serve`) and exact CSS class names/styling for the `VolumePanel` cover section and `Series` header popover (using Paper/Ink theme tokens).
- Exact HTTP `ETag` helper reuse between `routes.rs` and the new custom-cover GET handlers.
- Exact test fixture construction across Rust (`taiyaku-library`, `taiyaku-serve` unit + route + auth-matrix + OPDS tests) and Web (jsdom/Vitest component & API tests for `VolumePanel`, `Series`, and `covers.ts`).
