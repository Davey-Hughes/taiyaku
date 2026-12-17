# Custom Cover Uploads via WebUI Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let administrators upload, replace, and clear custom covers for editions, works, and series via the WebUI, stored as content-addressed files beside `library.db` and served uniformly across Web, iOS, and OPDS.

**Architecture:** Add nullable `custom_cover_sha256 TEXT` columns on `series`, `work`, and `edition` (`047_custom_covers.sql`) with a content-addressed on-disk store at `<db-dir>/custom-covers/<sha256>` (outside `--cache`, ref-counted GC on replace/clear). Resolve the cascade (`edition -> work -> built-in`; `series -> cover_work -> built-in`) strictly in SQLite inside `browse.rs` (zero extra SQL statements, O85), serve/mutate via target-scoped `GET|PUT|DELETE /api/library/{series/{id},works/{slug},works/{slug}/{edition}}/cover` routes through `cover.rs`'s `256/512/768` EXIF-normalized JPEG cache (with opt-in `avif-dav1d` feature for AVIF), and wire admin-only controls into `VolumePanel.tsx` and `Series.tsx`.

**Tech Stack:** Rust (`taiyaku-library`, `taiyaku-serve`, `taiyaku-cli`, SQLite/rusqlite, Axum 0.8, `image` 0.25.9 + `jxl-oxide` + `avif-native`/`libdav1d`), React/TypeScript/Vitest (`web/`), Docker/Forgejo CI.

**Spec:** `docs/superpowers/specs/2026-12-14-custom-covers-design.md`

## Global Constraints

- **SQLite-only browse & O85:** `browse.rs` must never open files on disk and must not increase SQL statement counts across `series_cards`, `editions_by_work`, `one_series`, or `cover_work`.
- **Cache sweep & filmstrip invariants:** `<db-dir>/custom-covers/` must never be swept by `cache_sweep.rs`; `cache_sweep::held` must include custom cover digests so resized thumbnails in `covers/` stay held; `/api/works/{work}/{edition}/pages/0/thumb` must remain the archive's real page 0 for the reader filmstrip.
- **Auth & access grants:** `PUT`/`DELETE` cover routes are admin-only (`403` for non-admin, hidden in UI for non-admins); `GET` cover routes enforce exact grant visibility (`404` when hidden, never `403`); all new routes must be registered in `routes.rs`'s exhaustive auth/grant route table.
- **Upload bounds & codecs:** Max upload body **16 MiB** (`16 * 1024 * 1024`, `413` above); sniff format from bytes (JPEG, PNG, WebP, GIF, AVIF, JXL; reject SVG/HTML/PDF/unknown with `415`; reject empty/corrupt/over-`MAX_DECODE_ALLOC` with `400`); AVIF decoding lives behind opt-in `avif-dav1d` (`image/avif-native`) so plain `cargo build` / `default-features` CI needs no `libdav1d`.
- **No AI attribution:** Never add AI credit lines or coauthor trailers to commits, comments, or docs. Keep comments concise and repo-idiomatic (`node scripts/check-comments.mjs` must pass).

## Review Focus

- **Shared custom cover digest across two targets (e.g. same image uploaded to both a series and a work):** Clearing or replacing one target must NOT delete `<db-dir>/custom-covers/<sha256>` while the other target still references it; clearing the last target must delete the file (tested in Task 1).
- **Rescan, work merge (`fold::absorb`), and edition move (`fold::move_edition`) with custom covers:** `replace_editions` must preserve `edition.custom_cover_sha256`; `fold::absorb` and `fold::move_edition` must carry custom covers when target is `NULL` and let the surviving target win on conflict without ever returning `Outcome::Refused` (tested in Task 1).
- **Restricted-grant caller probing another library's custom cover URL (`GET /api/library/{series/{id},works/{slug},works/{slug}/{edition}}/cover`):** Must return `404` (never `200` or `403`) even when the custom cover exists on disk and `?v=` matches (tested in Task 4).
- **Spoofed `Content-Type: image/jpeg` carrying SVG, HTML, or truncated/corrupt bytes, plus `> 16 MiB` body and AVIF with/without `avif-dav1d`:** Sniffing must ignore `Content-Type`, reject SVG/HTML with `415`, reject empty/corrupt with `400`, reject `> 16 MiB` with `413`, decode AVIF under `--features avif-dav1d`, and return `415` naming AVIF when built without `avif-dav1d` (tested in Tasks 3 & 4).
- **Coverless EPUB given a work or edition custom cover, then reset:** Series cover selection, Web `cover` URL, and OPDS `<link rel="http://opds-spec.org/image/thumbnail">` must all appear immediately on upload and cleanly revert to coverless (`null` / omitted OPDS link / `404` on series cover) on `DELETE` (tested in Tasks 2, 4, 5 & 6).

---

### Task 1: Schema Migration `047_custom_covers.sql`, On-Disk Store, and Rescan/`fold` Preservation

**Files:**
- Create: `crates/taiyaku-library/src/schema/047_custom_covers.sql`
- Modify: `crates/taiyaku-library/src/schema.rs`
- Create: `crates/taiyaku-library/src/custom_cover.rs`
- Create: `crates/taiyaku-library/src/custom_cover/tests.rs`
- Modify: `crates/taiyaku-library/src/lib.rs`
- Modify: `crates/taiyaku-library/src/import.rs`
- Modify: `crates/taiyaku-library/src/fold.rs`
- Test: `crates/taiyaku-library/src/schema/tests.rs`, `crates/taiyaku-library/src/import/tests.rs`, `crates/taiyaku-library/src/fold/tests.rs`

**Interfaces:**
- Consumes: `rusqlite::Connection`, `sha2::Sha256`, existing `backup::directory_for` convention (`<db-parent>/custom-covers`), `HeldEdition` in `import.rs`, `fold::absorb` and `fold::move_edition` in `fold.rs`.
- Produces:
  - `SCHEMA_VERSION = 47`, `series.custom_cover_sha256`, `work.custom_cover_sha256`, `edition.custom_cover_sha256` (nullable `TEXT`).
  - `pub mod custom_cover` in `taiyaku_library` exporting:
    - `pub fn directory_for(db: &Path) -> PathBuf`
    - `pub fn is_valid_sha256(s: &str) -> bool`
    - `pub fn path_for(dir: &Path, sha256: &str) -> Result<PathBuf, String>`
    - `pub fn write_bytes(dir: &Path, bytes: &[u8]) -> Result<String, String>` (returns lowercase 64-hex sha256; atomic temp+sync+rename; deduplicates if already present)
    - `pub fn read_bytes(dir: &Path, sha256: &str) -> Result<Option<Vec<u8>>, String>`
    - `pub fn is_referenced(conn: &Connection, sha256: &str) -> Result<bool, String>`
    - `pub fn gc_if_unreferenced(conn: &Connection, dir: &Path, sha256: &str) -> Result<bool, String>`
    - `pub fn set_series_cover(conn: &Connection, series_id: i64, sha256: Option<&str>) -> Result<Option<Option<String>>, String>` (outer `None` = target missing; inner `Option<String>` = previous digest)
    - `pub fn set_work_cover(conn: &Connection, slug: &str, sha256: Option<&str>) -> Result<Option<Option<String>>, String>`
    - `pub fn set_edition_cover(conn: &Connection, slug: &str, edition_key: &str, sha256: Option<&str>) -> Result<Option<Option<String>>, String>`
  - `HeldEdition.custom_cover_sha256` preserved across `import::replace_editions`.
  - `fold::absorb` and `fold::move_edition` carrying custom covers when target is `NULL` (target wins on conflict, never returning `Outcome::Refused`), recording superseded digests in `Moved.superseded_custom_covers: Vec<String>` (or returning them cleanly for optional GC).

- [ ] **Step 1: Write the failing tests**
  - In `schema/tests.rs`: assert migration `46 -> 47` adds nullable `custom_cover_sha256` to `series`, `work`, and `edition` without losing existing rows.
  - In `custom_cover/tests.rs`: test `directory_for`, `path_for` rejecting traversal/non-hex strings, `write_bytes` atomic write & dedup, `read_bytes`, `set_*_cover` returning previous digest or `None` when missing, and `gc_if_unreferenced` keeping a shared file until the last reference across `series`/`work`/`edition` is cleared.
  - In `import/tests.rs`: test `replace_editions` under `Scope::Scan` preserves `edition.custom_cover_sha256`.
  - In `fold/tests.rs`: test `fold::absorb` and `fold::move_edition` carry `work.custom_cover_sha256` and mapped `edition.custom_cover_sha256` when target is `NULL`, and keep target's digest (returning `Outcome::Absorbed`, never `Outcome::Refused`, and recording the superseded digest) when both sides have different custom covers.

- [ ] **Step 2: Run tests to verify they fail**
  - Run: `cargo test -p taiyaku-library custom_cover`
  - Expected: FAIL (compile error: module/columns missing).

- [ ] **Step 3: Implement migration `047`, `custom_cover.rs`, `import.rs`, and `fold.rs` changes**
  - Create `047_custom_covers.sql`, bump `SCHEMA_VERSION` to `47` and append to `MIGRATIONS` in `schema.rs`.
  - Implement `custom_cover.rs` and export `pub mod custom_cover;` in `crates/taiyaku-library/src/lib.rs`.
  - Carry `custom_cover_sha256` in `HeldEdition` (`held_edition_meta` + reinsert in `replace_editions`).
  - Carry `work.custom_cover_sha256` and mapped `edition.custom_cover_sha256` in `fold::absorb` and `fold::move_edition` (target wins on conflict, never refusing).

- [ ] **Step 4: Run `taiyaku-library` tests to verify they pass**
  - Run: `cargo test -p taiyaku-library`
  - Expected: PASS with 0 failures and 0 warnings.

- [ ] **Step 5: Commit**
  - `git add crates/taiyaku-library/ && git commit -m "Add custom cover schema, disk store, and fold/rescan preservation"`

---

### Task 2: Browse Cover Cascade, Lookups, and OPDS Coverless Exemption (`taiyaku-library/src/browse.rs`)

**Files:**
- Modify: `crates/taiyaku-library/src/browse.rs`
- Test: `crates/taiyaku-library/src/browse/tests.rs`

**Interfaces:**
- Consumes: `series.custom_cover_sha256`, `work.custom_cover_sha256`, `edition.custom_cover_sha256` from Task 1.
- Produces:
  - `SeriesCard.custom_cover_sha256: Option<String>`
  - `WorkCard.custom_cover_sha256: Option<String>`
  - `EditionCard.custom_cover_sha256: Option<String>`
  - `CoverTarget.work_custom_cover_sha256: Option<String>` and `CoverTarget.edition_custom_cover_sha256: Option<String>`
  - `pub fn series_custom_cover(conn: &Connection, access: &Access, id: i64) -> Result<Option<Option<String>>, String>` (outer `None` = series missing or hidden by `access`; inner `Option<String>` = `series.custom_cover_sha256`)
  - `pub fn work_custom_cover(conn: &Connection, access: &Access, slug: &str) -> Result<Option<Option<String>>, String>` (outer `None` = work missing or hidden by `access`; inner `Option<String>` = `work.custom_cover_sha256`)
  - `pub fn edition_custom_cover(conn: &Connection, access: &Access, slug: &str, edition: &str) -> Result<Option<Option<String>>, String>` (outer `None` = work/edition missing or hidden by `access`; inner `Option<String>` = `COALESCE(e.custom_cover_sha256, w.custom_cover_sha256)`)
  - Updated `cover_edition` ordering (custom-covered editions rank alongside built-in covered editions ahead of coverless editions) and updated `coverless_book_keys` (excludes editions where `e.custom_cover_sha256 IS NOT NULL OR w.custom_cover_sha256 IS NOT NULL`).

- [ ] **Step 1: Write the failing tests**
  - In `browse/tests.rs`, add tests covering:
    1. `SeriesCard`, `WorkCard`, `EditionCard`, and `CoverTarget` populate `custom_cover_sha256` without increasing SQL statement counts (verify O85 statement-count tests remain green).
    2. `cover_edition` prefers a custom-covered coverless EPUB over a coverless EPUB without a custom cover, while still honoring explicit `series.cover_work_id`.
    3. `coverless_book_keys` excludes a coverless EPUB once either `work.custom_cover_sha256` or `edition.custom_cover_sha256` is set, and re-includes it when cleared.
    4. `series_custom_cover`, `work_custom_cover`, and `edition_custom_cover` enforce `Access` grants (returning `Ok(None)` for hidden targets) and resolve `edition -> work` cascade on `edition_custom_cover`.

- [ ] **Step 2: Run tests to verify they fail**
  - Run: `cargo test -p taiyaku-library browse::tests`
  - Expected: FAIL (fields/functions missing).

- [ ] **Step 3: Implement browse struct fields, SQL columns, `cover_edition`, `coverless_book_keys`, and lookup functions**
  - Select `s.custom_cover_sha256`, `w.custom_cover_sha256`, `e.custom_cover_sha256` directly in the existing `series_cards`, `editions_by_work`, `unfiled`, `one_series`, `search`, `home`, and `cover_target` queries with zero extra statements.
  - Update `cover_edition` and `coverless_book_keys` conditions to include `e.custom_cover_sha256 IS NOT NULL OR w.custom_cover_sha256 IS NOT NULL`.
  - Implement `series_custom_cover`, `work_custom_cover`, and `edition_custom_cover` using `browse.rs`'s existing `root_clause` grant filtering.

- [ ] **Step 4: Run `taiyaku-library` tests to verify they pass**
  - Run: `cargo test -p taiyaku-library`
  - Expected: PASS (including all O85 query-count assertions).

- [ ] **Step 5: Commit**
  - `git add crates/taiyaku-library/src/browse.rs crates/taiyaku-library/src/browse/tests.rs && git commit -m "Expose custom cover digests in browse queries and OPDS coverless check"`

---

### Task 3: `avif-dav1d` Feature, Upload Validation/Resize in `cover.rs`, and `cache_sweep::held`

**Files:**
- Modify: `crates/taiyaku-serve/Cargo.toml`
- Modify: `crates/taiyaku-cli/Cargo.toml`
- Modify: `Cargo.lock`
- Modify: `Dockerfile`
- Modify: `.forgejo/workflows/ci.yml`
- Modify: `.forgejo/workflows/mutants.yml`
- Modify: `scripts/check-all.sh`
- Modify: `crates/taiyaku-serve/src/cover.rs`
- Modify: `crates/taiyaku-serve/src/cache_sweep.rs`
- Test: `crates/taiyaku-serve/src/cover/tests.rs`, `crates/taiyaku-serve/src/cache_sweep/tests.rs`

**Interfaces:**
- Consumes: `jxl::register()`, `taiyaku_read::{MAX_DECODE_ALLOC, exif_orientation}`, `series`/`work`/`edition` `custom_cover_sha256` columns from Task 1.
- Produces:
  - Cargo feature `avif-dav1d` on `taiyaku-serve` (`image/avif-native`) and `taiyaku-cli` (`taiyaku-serve/avif-dav1d`), off by default.
  - `pub(crate) const MAX_CUSTOM_COVER_BYTES: usize = 16 * 1024 * 1024;`
  - `pub(crate) enum CustomCoverReject { Empty, UnsupportedMediaType(String), InvalidImage(String) }`
  - `pub(crate) fn validate_custom_cover(bytes: &[u8]) -> Result<(), CustomCoverReject>` (calls `jxl::register()`, sniffs magic bytes for JPEG/PNG/WebP/GIF/AVIF/JXL, rejects SVG/HTML/PDF/unknown with `UnsupportedMediaType`, rejects AVIF with descriptive `UnsupportedMediaType` when `not(feature = "avif-dav1d")`, decodes under `MAX_DECODE_ALLOC` to reject corrupt/bomb images with `InvalidImage`).
  - `cache_sweep::held` unioning `member.sha256` with non-null `custom_cover_sha256` from `series`, `work`, and `edition`.

- [ ] **Step 1: Write the failing tests**
  - In `cover/tests.rs`:
    1. `validate_custom_cover` accepts valid JPEG, PNG, WebP, GIF, and JXL bytes, and under `#[cfg(feature = "avif-dav1d")]` accepts valid AVIF bytes (generated with `image`'s AVIF encoder!) while under `#[cfg(not(feature = "avif-dav1d"))]` returns `CustomCoverReject::UnsupportedMediaType` mentioning AVIF.
    2. `validate_custom_cover` rejects empty input (`Empty`), `<svg ...>` / HTML / plain text (`UnsupportedMediaType`), and truncated/corrupt JPEG/PNG (`InvalidImage`).
    3. `cached_or_generated_at` produces valid resized EXIF-oriented JPEGs at `256/512/768` from PNG, WebP, JXL, and (under `avif-dav1d`) AVIF custom cover bytes.
  - In `cache_sweep/tests.rs`:
    - Test `cache_sweep` treats cached `covers/<sha256>...jpg` files whose `sha256` is held only in `series.custom_cover_sha256`, `work.custom_cover_sha256`, or `edition.custom_cover_sha256` as held (not evicted ahead of unreferenced entries).

- [ ] **Step 2: Run tests to verify they fail**
  - Run: `cargo test -p taiyaku-serve --features avif-dav1d cover::tests`
  - Expected: FAIL (`avif-dav1d` feature and `validate_custom_cover` missing).

- [ ] **Step 3: Wire `avif-dav1d` across Cargo/Docker/CI/check-all, implement `validate_custom_cover`, and update `cache_sweep::held`**
  - Add `avif-dav1d` feature to `crates/taiyaku-serve/Cargo.toml` and `crates/taiyaku-cli/Cargo.toml`.
  - Update `Dockerfile` (`libdav1d-dev` in `server`, `libdav1d7` in `runtime`, `--features rar-libarchive,pdf-hayro,avif-dav1d`), `.forgejo/workflows/ci.yml` (`libdav1d-dev` in `lint` and `test`, plus a `dav1d` absence check in `default-features`), `.forgejo/workflows/mutants.yml` (`libdav1d-dev`), and `scripts/check-all.sh` (`pkg-config --exists dav1d` + default-features guard).
  - Implement `validate_custom_cover` in `cover.rs` (note: AVIF ISO BMFF magic has `ftyp` at offset 4 with brand `avif`/`avis`/`mif1` containing `avif`; JXL uses `JXL_CODESTREAM`/`JXL_CONTAINER`; JPEG/PNG/WebP/GIF via `image::guess_format`).
  - Update `cache_sweep::held` SQL to `UNION` non-null `custom_cover_sha256` from `series`, `work`, and `edition`.

- [ ] **Step 4: Run tests with BOTH `--features avif-dav1d` AND default features**
  - Run: `cargo test -p taiyaku-serve --features avif-dav1d cover::tests cache_sweep::tests && cargo test -p taiyaku-serve cover::tests cache_sweep::tests`
  - Expected: PASS in both feature configurations.

- [ ] **Step 5: Commit**
  - `git add Cargo.lock crates/taiyaku-serve/ crates/taiyaku-cli/ Dockerfile .forgejo/ scripts/check-all.sh && git commit -m "Add custom cover validation, avif-dav1d feature, and cache_sweep retention"`

---

### Task 4: Custom Cover HTTP Routes, `library_api` Cascade URLs, and OPDS Serving (`taiyaku-serve`)

**Files:**
- Create: `crates/taiyaku-serve/src/custom_covers.rs`
- Create: `crates/taiyaku-serve/src/custom_covers/tests.rs`
- Modify: `crates/taiyaku-serve/src/lib.rs`
- Modify: `crates/taiyaku-serve/src/library_api.rs`
- Modify: `crates/taiyaku-serve/src/opds.rs`
- Modify: `crates/taiyaku-serve/src/routes.rs`
- Test: `crates/taiyaku-serve/src/library_api/tests.rs`, `crates/taiyaku-serve/src/opds/tests.rs`, `crates/taiyaku-serve/src/routes/tests.rs` (or `routes.rs` tests)

**Interfaces:**
- Consumes: `taiyaku_library::custom_cover` (Task 1), `taiyaku_library::browse` custom cover fields & lookup functions (Task 2), `cover::validate_custom_cover` and `cover::MAX_CUSTOM_COVER_BYTES` (Task 3).
- Produces:
  - `ServeState.custom_covers_dir: Option<PathBuf>` (computed from `library.path().map(custom_cover::directory_for)` on file-backed libraries; overridable in tests).
  - Routes registered in `routes.rs` and its exhaustive auth/grant route table:
    - `GET | PUT | DELETE /api/library/series/{id}/cover`
    - `GET | PUT | DELETE /api/library/works/{slug}/cover`
    - `GET | PUT | DELETE /api/library/works/{slug}/{edition}/cover`
  - `PUT` routes wrapped with `DefaultBodyLimit::max(cover::MAX_CUSTOM_COVER_BYTES)` (16 MiB), admin-only (`403` non-admin), returning `200 OK` `{ "cover": "<url>", "custom_cover": true }`.
  - `DELETE` routes admin-only (`403` non-admin), idempotent, returning `200 OK` `{ "cover": <fallback url or null>, "custom_cover": false }`.
  - `GET` routes grant-filtered (`404` when hidden/missing), supporting `?w=256|512|768` (default `512`), `?v=<cover_version>` -> `Cache-Control: private, max-age=31536000, immutable`, `ETag` + `If-None-Match` -> `304 Not Modified`, serving EXIF-oriented JPEG via `cover::cached_or_generated_at`.
  - `library_api.rs` emitting cascade URLs:
    - Edition cover: edition custom (`/api/library/works/{slug}/{edition}/cover?v=...`) -> work custom (`/api/library/works/{slug}/cover?v=...`) -> built-in `/api/works/{slug}/{edition}/pages/0/thumb?v=...` -> `null`.
    - Series cover: series custom (`/api/library/series/{id}/cover?v=...`) -> chosen cover work's effective cover -> `null`.
    - Admin-only `"custom_cover": bool` on `GET /api/library/series/{id}` (`series.custom_cover`) and `GET /api/library/works/{slug}` (`work.custom_cover` and `editions[*].custom_cover`).
  - `opds.rs` (`/opds/v1.2/works/{work}/{edition}/cover`) serving `edition.custom_cover_sha256.or(work.custom_cover_sha256)` ahead of built-in archive cover.

- [ ] **Step 1: Write the failing tests**
  - In `custom_covers/tests.rs`:
    1. Upload (`PUT`) + fetch (`GET` with `?w=256`, `?w=512`, `?w=768`, `?v=` immutable header, `If-None-Match` -> `304`) + replace + `DELETE` (reverting to fallback / `null` and GC'ing old file) across series, work, and edition targets.
    2. Auth & grant tests: non-admin `PUT`/`DELETE` -> `403`; restricted-grant `GET` on hidden series/work/edition -> `404`; missing target -> `404`; `:memory:` library without `custom_covers_dir` -> `409`.
    3. Validation tests: empty body -> `400`, SVG with `Content-Type: image/jpeg` -> `415`, corrupt JPEG -> `400`, `> 16 MiB` -> `413`, valid PNG/WebP/JXL/(AVIF under `avif-dav1d`) -> `200` and resized JPEG served.
    4. Reader filmstrip isolation: uploading a custom cover on a work/edition does NOT change `/api/works/{work}/{edition}/pages/0/thumb`.
  - In `library_api/tests.rs`:
    - Verify cascade order (edition -> work -> built-in; series -> cover work -> built-in), admin-only `custom_cover` booleans on `GET /api/library/series/{id}` and `GET /api/library/works/{slug}` (absent for non-admins and on `/api/library/series` list).
  - In `opds/tests.rs`:
    - Verify coverless EPUB gains OPDS thumbnail link after work or edition custom cover upload, `/opds/v1.2/works/{work}/{edition}/cover` serves the custom cover JPEG, and loses the thumbnail link again after `DELETE`.

- [ ] **Step 2: Run tests to verify they fail**
  - Run: `cargo test -p taiyaku-serve --features avif-dav1d custom_covers`
  - Expected: FAIL (module/routes missing).

- [ ] **Step 3: Implement `custom_covers.rs`, `ServeState.custom_covers_dir`, `routes.rs` wiring + route table, `library_api.rs`, and `opds.rs`**
  - Keep `custom_covers.rs` focused: thin Axum handlers delegating disk/DB ops to `taiyaku_library::custom_cover` + `browse` and image validation/resizing to `cover`.
  - Ensure `GET /api/library/series/{id}/cover` serves `series.custom_cover_sha256` directly (supporting `?w=`/`?v=`/`ETag`/`304`), and falls back cleanly to redirecting (`307`) to the chosen cover work/edition's effective cover URL (custom or built-in) or `404` when coverless.
  - Register all routes in `routes.rs`'s auth/grant classification table so `routes.rs`'s route-coverage invariant tests pass.

- [ ] **Step 4: Run `taiyaku-serve` tests (both `--all-features` and default features)**
  - Run: `cargo test -p taiyaku-serve --all-features && cargo test -p taiyaku-serve`
  - Expected: PASS with 0 failures.

- [ ] **Step 5: Commit**
  - `git add crates/taiyaku-serve/ && git commit -m "Add custom cover upload, delete, serve routes, and OPDS integration"`

---

### Task 5: WebUI Custom Cover API Client & Volume `i` Panel Controls (`web/src/`)

**Files:**
- Create: `web/src/customCovers.ts`
- Create: `web/src/customCovers.test.ts`
- Modify: `web/src/library.ts`
- Modify: `web/src/VolumePanel.tsx`
- Modify: `web/src/styles/library.css`
- Test: `web/src/VolumePanel.test.tsx` (or existing VolumePanel test file — inspect exact name in `web/src/`)

**Interfaces:**
- Consumes: `PUT`/`DELETE` cover routes and `custom_cover?: boolean` fields from Task 4; existing `invalidateLibraryViews()`, `useGate()`, `messageOf()`.
- Produces:
  - `web/src/customCovers.ts`:
    - `export const MAX_CUSTOM_COVER_BYTES = 16 * 1024 * 1024`
    - `export const CUSTOM_COVER_ACCEPT = 'image/jpeg,image/png,image/webp,image/gif,image/avif,image/jxl,.jxl'`
    - `export interface CustomCoverResult { cover: string | null; custom_cover: boolean }`
    - `uploadSeriesCover`, `deleteSeriesCover`, `uploadWorkCover`, `deleteWorkCover`, `uploadEditionCover`, `deleteEditionCover`
  - `SeriesCard.custom_cover?: boolean`, `WorkCard.custom_cover?: boolean`, `EditionCard.custom_cover?: boolean` in `web/src/library.ts`.
  - Admin-only **Cover** section inside `VolumePanel.tsx`.

- [ ] **Step 1: Write the failing tests**
  - In `web/src/customCovers.test.ts`:
    - Test `uploadWorkCover`, `uploadEditionCover`, `uploadSeriesCover` send raw `File` via `PUT` with `Content-Type` header and reject `> 16 MiB` client-side before calling `fetch`.
    - Test `deleteWorkCover`, `deleteEditionCover`, `deleteSeriesCover` send `DELETE` and parse JSON errors cleanly.
  - In `VolumePanel`'s test file:
    - Non-admin user sees NO cover upload/reset controls.
    - Admin on single-edition work sees no target dropdown, uploads directly via `PUT /api/library/works/{slug}/cover`, triggers `invalidateLibraryViews()`, and sees `"Reset to built-in"` only when `work.custom_cover === true`.
    - Admin on multi-edition work sees target `<select>` (`Whole work (all editions)` + each edition), can upload/reset for either whole work or a chosen edition, sees inheritance note when an edition inherits a work custom cover, and sees inline `role="alert"` on oversized/failed upload.

- [ ] **Step 2: Run Web tests to verify they fail**
  - Run: `pnpm --dir web test -- customCovers VolumePanel`
  - Expected: FAIL (`customCovers` module / Cover controls missing).

- [ ] **Step 3: Implement `customCovers.ts`, `library.ts` types, `VolumePanel.tsx` Cover section, and CSS in `library.css`**
  - Keep controls strictly behind `useGate()?.who.admin === true` (absent for non-admins).
  - Use Paper/Ink CSS tokens (`--surface`, `--line`, `--text`, `--muted`, `--accent`).
  - Reset `<input type="file">` value after each attempt so re-uploading the same filename triggers `onChange`.

- [ ] **Step 4: Run Web tests to verify they pass**
  - Run: `pnpm --dir web test -- customCovers VolumePanel`
  - Expected: PASS.

- [ ] **Step 5: Commit**
  - `git add web/src/ && git commit -m "Add WebUI custom cover upload and reset controls in VolumePanel"`

---

### Task 6: WebUI Series Page Header Cover Popover (`web/src/Series.tsx`)

**Files:**
- Modify: `web/src/Series.tsx`
- Modify: `web/src/styles/library.css`
- Test: `web/src/Series.test.tsx` (or existing Series test file — inspect exact name in `web/src/`)

**Interfaces:**
- Consumes: `uploadSeriesCover`, `deleteSeriesCover`, `CUSTOM_COVER_ACCEPT`, `MAX_CUSTOM_COVER_BYTES` from Task 5; `loaded.series.custom_cover` from Task 4; existing `<Cover />`, `useGate()`, `invalidateLibraryViews()`, `popover.ts`/`backdropClose.ts`.
- Produces:
  - Admin-only `"Cover"` button + popover in `Series.tsx` `.page-head` beside `<ViewMenu />`, showing current series cover preview, `"Upload cover"` / `"Replace cover"`, and `"Reset to volume cover"` (when `loaded.series.custom_cover === true`).

- [ ] **Step 1: Write the failing tests**
  - In `Series`'s test file:
    - Non-admin user sees NO `"Cover"` button in `.page-head`.
    - Admin clicks `"Cover"` to open popover (and Escape / outside click closes it), sees current cover preview, uploads a file (`PUT /api/library/series/{id}/cover`) which calls `invalidateLibraryViews()`, sees `"Reset to volume cover"` when `series.custom_cover === true` (`DELETE /api/library/series/{id}/cover`), and sees `role="alert"` on failure or `> 16 MiB` file.

- [ ] **Step 2: Run Series tests to verify they fail**
  - Run: `pnpm --dir web test -- Series`
  - Expected: FAIL (`Cover` button / popover missing).

- [ ] **Step 3: Implement Series header cover popover in `Series.tsx` and styles in `library.css`**
  - Keep it lightweight and consistent with `<ViewMenu />` popover styling and keyboard/focus dismissal.

- [ ] **Step 4: Run Web tests to verify they pass**
  - Run: `pnpm --dir web test -- Series`
  - Expected: PASS.

- [ ] **Step 5: Commit**
  - `git add web/src/Series.tsx web/src/styles/library.css web/src/Series.test.tsx && git commit -m "Add admin series cover upload popover in Series page header"`

---

### Task 7: Backup Documentation & Full Workspace Verification

**Files:**
- Modify: `docs/guide/backups.md`

**Interfaces:**
- Consumes: `<db-dir>/custom-covers/` path convention from Task 1 and all code from Tasks 1–6.
- Produces: Updated backup guide + verified green Rust/Web/lint/comment gates.

- [ ] **Step 1: Update `docs/guide/backups.md`**
  - Add a concise section noting that uploaded custom covers live in `<db parent>/custom-covers/` beside `library.db` (outside `--cache`), are not included in the single-file SQLite backup created by `taiyaku library backup`, and should be copied alongside `library.db` for full restores (or left out if only database state is needed).

- [ ] **Step 2: Run full verification suite**
  - Run:
    1. `cargo fmt --all -- --check`
    2. `cargo clippy --workspace --all-targets --all-features -- -D warnings`
    3. `cargo test --workspace --all-features`
    4. `cargo test --workspace` (default features — verifying zero `libdav1d` dependency and AVIF `415` refusal)
    5. `pnpm --dir web test`
    6. `pnpm --dir web build`
    7. `node scripts/check-comments.mjs --base origin/main`
  - Expected: All 7 commands exit `0` with 0 failures and 0 warnings.

- [ ] **Step 3: Commit**
  - `git add docs/guide/backups.md && git commit -m "Document custom-covers directory alongside library backups"`
