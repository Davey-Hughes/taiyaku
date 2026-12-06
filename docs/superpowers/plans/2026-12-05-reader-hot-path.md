# Reader Hot-Path Speed & Caching Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Cut cold and warm first-open latency for manga (CBZ/CBR/Dir) and ebooks (EPUB) across `taiyaku-read`, `taiyaku-library`, `taiyaku-serve`, and `web/`, while establishing the zero-RTT `?v=` cache and priority decode-queue primitives needed for Tracks #2 and #3.

**Architecture:** Five independently shippable slices split into ten bite-sized tasks: (1) bounded ZIP/Dir index cache + singleflight solid-RAR5 disk cache, (2) async priority `GENERATION_LIMIT` with disconnect cancellation + `fits_within` dimension cache, (3) throttled SQLite session writes + file-backed read pool + unblocked `work.sidecar()`, (4) HTTP gzip/brotli compression + ETag/`no-cache` fixes + `?v=` immutable assets + persistent LRU ebook cache, and (5) parallel frontend manga startup, memoized WASM calls, lazy ebook images/deduped layout, `?v=`/`fetchPriority` wiring, and lazy route code-splitting.

**Tech Stack:** Rust (edition 2024, MSRV 1.91, `axum` 0.8, `tower-http` 0.7, `rusqlite` WAL, `zip`, `compress-tools`/`libarchive`, `zstd`, `tokio`, `cargo-nextest`) and TypeScript/React (`vite`, `vitest`, `biome`, `pnpm`, `taiyaku-wasm`).

**Spec:** [docs/superpowers/specs/2026-12-04-reader-hot-path-design.md](../specs/2026-12-04-reader-hot-path-design.md)

## Global Constraints

- Rust workspace: `rust-version = "1.91"`, `edition = "2024"`, `unsafe_code = "forbid"`, `missing_debug_implementations = "warn"`, `deny.toml` advisories clean (`all-features = true`, `unsound = "all"`).
- Both `--all-features` (with `rar-libarchive`) and default-features (no-RAR) builds and tests must compile and pass with zero clippy warnings.
- SQLite `:memory:` tests (`Library::open_in_memory()`, `path: None`) must continue to pass transparently via fallback to `self.conn()`.
- Security & caching invariants: never emit `public` on gated content; never emit `immutable` unless `?v=` matches the exact served bytes + format version (`routes.rs:386-396`); keep `GET /api/works/{work}` body and `sidecar_etag` verbatim `taiyaku_core::Sidecar` (preserving `PATCH /alignments` `If-Match`); keep cookie session validation live against SQLite on every request (instant logout/revocation); never emit `Vary: X-Taiyaku-Priority`.
- Bounded caches: all new disk caches (`rar/`, `books/`) must be swept by `cache_sweep.rs` under `--cache-max` (default 10 GiB); all in-memory caches must use bounded LRU eviction (no full-cache wipes).
- Chrome decoded-bitmap invariant (`docs/notes.md:8010-8070`): keep `prefetch.defaults` at `ahead: 1, behind: 1, maxConcurrent: 3` and keep in-reader `prefetchQueue` on plain `new Image()` with identical URLs to `<PageView>`.
- Frontend gates: `pnpm typecheck`, `pnpm lint`, `pnpm build`, and `pnpm test:coverage` thresholds (`statements: 96, branches: 92, functions: 97, lines: 97`), preserving `@fontsource` imports in `web/src/styles/tokens.css`, `<Activity mode="hidden">`, `.reader-route` black ground, and `onDrawn()` timing.

## Review Focus

1. **In-place archive overwrite & nested directory edit:** Replacing a CBZ at the same path or adding/modifying a file inside a nested subdirectory of a Dir work must invalidate cached archive/directory indices and never serve stale or out-of-bounds pages → pinned in **Task 1**.
2. **Concurrent cold solid-RAR5 open & post-sweep re-unpack:** Two concurrent requests to a cold solid RAR5 must unpack once via singleflight, failed unpacks must leave no readable file, and deleting `<cache_root>/rar/<sha256>/...` during a sweep must transparently re-unpack on the next request → pinned in **Task 2**.
3. **Disconnected waiter on saturated `GENERATION_LIMIT`:** Dropping an HTTP request while queued behind active decodes must release its waiter without consuming a permit, and an `Active` request arriving behind queued `Background` tiles must run first → pinned in **Task 3**.
4. **Stale `?v=` after server upgrade & `PUT /book/pins` invalidation:** Presenting a mismatched `?v=` must return `200` with new bytes and `private, no-cache` (never `immutable`), and `PUT /book/pins` must immediately produce a new `ETag` and fresh `/book` payload → pinned in **Tasks 6 & 7**.
5. **Lazy reader chunk load + failed `/notes` on open:** Opening `/read/:work` with lazy chunks must keep `.reader-route` mounted while loading, preserve hidden `<Activity>` + `onDrawn()`, and render page 1 even if `GET /notes` rejects or hangs → pinned in **Tasks 8 & 10**.

---

## File Structure

| File | Responsibility |
|------|----------------|
| `crates/taiyaku-read/src/index_cache.rs` (new) | Bounded LRU cache for ZIP sorted page indices and Dir sorted page paths with `(mtime, len)` / subdir-mtime validation |
| `crates/taiyaku-read/src/pages.rs`, `book.rs`, `rar.rs`, `rar/libarchive.rs`, `lib.rs` | Buffered EPUB `BufReader`, index-cache integration, solid-RAR detection & single-pass page unpacker |
| `crates/taiyaku-serve/src/lru.rs` (new) | Safe, zero-dependency, `Debug` bounded `LruCache<K, V>` shared by dimension and book caches |
| `crates/taiyaku-serve/src/rar_cache.rs` (new) | Singleflight solid-RAR5 unpack into `<cache_root>/rar/<sha256>/` + O(1) disk reads |
| `crates/taiyaku-serve/src/cache_sweep.rs`, `lib.rs` | Register `rar/` and `books/` sibling cache dirs under `--cache-max` LRU sweep |
| `crates/taiyaku-serve/src/limit.rs`, `cover.rs` | Async 3-tier `PrioritySemaphore` with waiter cancellation + bounded `(sha256, offset) -> (w, h)` `fits_within` cache + `tile_version` |
| `crates/taiyaku-library/src/lib.rs`, `account.rs` | Bounded file-backed SQLite read pool (`Library::read`) + 15-minute throttled session sliding (`session_owner_checked` / `slide_session`) |
| `crates/taiyaku-serve/src/auth.rs`, `session.rs`, `view.rs`, `routes.rs`, `library_api.rs`, `opds.rs`, `Cargo.toml` | Read-pool routing, throttled `Set-Cookie`, non-blocking `work.sidecar()` (O122), `CompressionLayer`, `asset_versions` on `/api/me`, `get_sidecar` single-serialize + `no-cache`, `?v=` on pages/tiles |
| `crates/taiyaku-serve/src/book.rs` | LRU + `<cache_root>/books/` disk persistence (O298), `ETag` + `no-cache`, serialized JSON LRU, `image_version` + `?v=` on `get_book_image` |
| `web/src/resolver.ts`, `startup.ts`, `App.tsx`, `api.ts`, `PageView.tsx`, `Filmstrip.tsx`, `decode.ts` | Parallel manga startup, non-blocking notes, memoized WASM calls, `?v=` URLs, `fetchPriority` |
| `web/src/book.ts`, `BookReader.tsx`, `BookRuns.tsx` | `image_version` `?v=` wiring, `loading="lazy" decoding="async"` (O332), deduped initial/toggle layout |
| `web/src/routeChunks.ts` (new), `Routes.tsx`, `Library.tsx`, `Series.tsx`, `SeriesGrid.tsx` | `React.lazy` + `<Suspense>` route splitting preserving `<Activity>`/`.reader-route` + pointer/focus chunk preloading |

---

## Slice 1: Backend Archive Index & Solid-RAR5 Fast Path

### Task 1: Buffered EPUB Open & Bounded ZIP/Dir Archive Index Cache

**Files:**
- Create: `crates/taiyaku-read/src/index_cache.rs`
- Create: `crates/taiyaku-read/src/index_cache/tests.rs`
- Modify: `crates/taiyaku-read/src/lib.rs`
- Modify: `crates/taiyaku-read/src/pages.rs:236-270, 325-348, 580-657`
- Modify: `crates/taiyaku-read/src/book.rs:201-206`

**Interfaces:**
- Consumes: `crate::pages::{ARCHIVE_BUFFER, page_names_from, directory_page_paths}`
- Produces:
  - `crate::index_cache::zip_page_entries(path: &Path, zip: &mut zip::ZipArchive<BufReader<File>>) -> Result<Arc<[(String, usize)]>, String>` (maps natural-sorted page index → `(entry_name, zip_entry_index)`)
  - `crate::index_cache::dir_page_paths(root: &Path) -> Result<Arc<[PathBuf]>, String>`

- [ ] **Step 1: Write failing unit tests in `crates/taiyaku-read/src/index_cache/tests.rs`**

```rust
#[test]
fn zip_index_cache_hits_and_invalidates_on_file_change() {
    // 1. Build a 3-page CBZ in TempDir; call zip_page_entries twice -> second call is a cache hit (stats.hits == 1).
    // 2. Overwrite the CBZ at the same path with a 2-page CBZ (different length/mtime) -> next call misses and returns 2 entries.
}

#[test]
fn dir_index_cache_invalidates_when_nested_subdirectory_changes() {
    // 1. Create root/sub/01.jpg; call dir_page_paths -> 1 path, second call hits cache.
    // 2. Add root/sub/02.jpg (updates root/sub mtime without changing root mtime) -> next call misses and returns 2 paths.
}

#[test]
fn index_cache_evicts_least_recently_used_at_capacity() {
    // Construct ArchiveIndexCache::with_capacity(2), insert A, B, touch A, insert C -> B evicted, A and C remain.
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `cargo nextest run -p taiyaku-read index_cache`
Expected: FAIL (module `index_cache` does not exist).

- [ ] **Step 3: Implement `crates/taiyaku-read/src/index_cache.rs` and wire into `pages.rs` and `book.rs`**

- In `crates/taiyaku-read/src/index_cache.rs`: implement `#[derive(Debug)] pub(crate) struct ArchiveIndexCache` backed by a bounded LRU (default cap `128`) behind a `Mutex` in `static INDEX_CACHE: OnceLock<Mutex<ArchiveIndexCache>>`:
  - ZIP entry stores `(FileStamp { len: u64, modified: Option<SystemTime> }, Arc<[(String, usize)]>)` mapping natural-sorted page position → `(entry_name, zip_entry_index)`. On cache hit where `File::metadata()` matches `FileStamp`, `member_page` skips `page_names_from` and opens `zip.by_index(entry_idx)` directly; `archive_page` looks up `entry_idx` by name.
  - Dir entry stores `(Vec<(PathBuf, Option<SystemTime>)>, Arc<[PathBuf]>)` recording every visited directory's `mtime` (root + nested subdirs). On lookup, re-`stat` each recorded directory; if all mtimes match, return cached `Arc<[PathBuf]>`, else re-walk via `directory_page_paths`.
- In `crates/taiyaku-read/src/pages.rs`: wire `member_page` (`L580-607`) and `archive_page` (`L623-634`) for `Archive::Zip` and `Dir` to use `index_cache` (opening `File` once via `BufReader::with_capacity(ARCHIVE_BUFFER, file)`).
- In `crates/taiyaku-read/src/book.rs:201-206`: wrap `File::open(path)` in `BufReader::with_capacity(crate::pages::ARCHIVE_BUFFER, file)` before `zip::ZipArchive::new`.

- [ ] **Step 4: Run tests and clippy to verify they pass**

Run: `cargo nextest run -p taiyaku-read --all-features && cargo nextest run -p taiyaku-read`
Expected: PASS (all existing `pages`, `book`, and new `index_cache` tests pass).

- [ ] **Step 5: Commit**

```bash
git add crates/taiyaku-read/src/index_cache.rs crates/taiyaku-read/src/index_cache/tests.rs crates/taiyaku-read/src/lib.rs crates/taiyaku-read/src/pages.rs crates/taiyaku-read/src/book.rs
git commit -m "perf(read): cache ZIP/Dir page indices and buffer EPUB reads"
```

---

### Task 2: Singleflight Solid-RAR5 Disk Cache & `cache_sweep` `rar/` + `books/` Registration

> *2026-12-05, as shipped: the owner withdrew the solid-RAR5 cache after it was built, so O380 stays open on its ruling of 2026-11-20. The revert removed `rar_cache`, the solid check in `ServeState::page`, `is_solid_rar`, `unpack_rar_pages` and the `rar/` sweep, and kept the `books/` sweep Task 7 needs. See `docs/notes.md`, "The reader hot path: O42, O122, O298 and O332 (2026-12-05)".*

**Files:**
- Modify: `crates/taiyaku-read/src/rar.rs`, `crates/taiyaku-read/src/rar/libarchive.rs`, `crates/taiyaku-read/src/pages.rs`, `crates/taiyaku-read/src/lib.rs`
- Create: `crates/taiyaku-serve/src/rar_cache.rs`
- Create: `crates/taiyaku-serve/src/rar_cache/tests.rs`
- Modify: `crates/taiyaku-serve/src/lib.rs:290-395`
- Modify: `crates/taiyaku-serve/src/cache_sweep.rs:70-175`
- Modify: `crates/taiyaku-serve/src/cache_sweep/tests.rs`

**Interfaces:**
- Produces (`taiyaku-read`):
  - `pub fn is_solid_rar(path: &Path) -> Result<bool, String>` (returns `Ok(false)` when `#[cfg(not(rar))]` or non-RAR)
  - `pub fn unpack_rar_pages(path: &Path, on_page: &mut dyn FnMut(u32, Page) -> Result<(), String>) -> Result<u32, String>` (single sequential libarchive pass yielding pages in natural-sorted page-index order; returns unsupported error when `#[cfg(not(rar))]`)
- Produces (`taiyaku-serve`):
  - `ServeState::rar_cache_dir(&self) -> PathBuf` (`self.cache_dir.with_file_name("rar")`)
  - `ServeState::book_cache_dir(&self) -> PathBuf` (`self.cache_dir.with_file_name("books")`)
  - `rar_cache::solid_page(dir: &Path, sha256: &str, path: &Path, within: u32) -> Result<Option<ServedPage>, String>` (returns `Ok(None)` for non-solid/non-RAR so caller uses normal `source.page()`)

- [ ] **Step 1: Write failing tests in `crates/taiyaku-serve/src/rar_cache/tests.rs` and `crates/taiyaku-serve/src/cache_sweep/tests.rs`**

```rust
// rar_cache/tests.rs
#[test]
fn solid_rar_unpacks_once_under_concurrent_reads_and_reunpacks_after_eviction() {
    // 1. Spawn 4 threads calling rar_cache::solid_page_with(...) on pages 0..4 of a solid RAR (counting unpack invocations via AtomicUsize).
    // 2. Assert unpack ran exactly once and all 4 pages match expected bytes & media type.
    // 3. Delete cached page file (simulating cache_sweep eviction); call solid_page_with for page 0 -> re-unpacks cleanly and returns valid bytes.
}

#[test]
fn failed_unpack_leaves_no_partial_readable_files() {
    // Inject failing unpack callback after writing staging temp; assert final `{sha256}-p0.bin` does not exist and next call retries cleanly.
}

// cache_sweep/tests.rs
#[test]
fn sweep_includes_rar_and_books_dirs_under_cache_max() {
    // Populate covers/, thumbs/, rar/{sha}-p0.jpg, books/{sha}-read-v1.zst with staggered mtimes;
    // run sweep(state, cap, now) -> oldest entries across all 4 dirs are evicted until total <= cap.
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `cargo nextest run -p taiyaku-serve --all-features rar_cache cache_sweep`
Expected: FAIL (`rar_cache` module missing; `sweep` does not inspect `rar/` or `books/`).

- [ ] **Step 3: Implement solid-RAR single-pass unpacker, `rar_cache.rs`, and `cache_sweep.rs` registration**

- In `crates/taiyaku-read/src/rar/libarchive.rs` & `rar.rs` & `pages.rs`:
  - Expose `is_solid_rar(path)` by checking `format::detect` == `Rar` and `headers::walk` returning `walk.solid == true`.
  - Expose `unpack_rar_pages(path, on_page)`: run `headers::walk` + natural-sorted page index map once, then iterate libarchive sequentially once (`visit`), mapping each matched image entry to its natural-sorted `u32` page offset, validating CRC/BLAKE2 + media type, and invoking `on_page(offset, Page { bytes, media_type })`.
- In `crates/taiyaku-serve/src/rar_cache.rs`:
  - Store flat files in `<cache_root>/rar/{sha256}-p{offset}.{ext}` (using standard media-type ext: `jpg`, `png`, `webp`, `gif`, `jxl`, `avif`, `bmp` — flat naming matches `cache_sweep.rs`'s directory scanner without recursive subdir deletion!).
  - Fast path: probe `<cache_root>/rar/{sha256}-p{offset}.*` (or index file `{sha256}-rar-v1.idx` listing media types per offset, written atomically *last* as the commit marker so partial unpacks are never trusted!). On hit, touch mtime per `USE_REFRESH_AFTER` and read bytes directly.
  - Miss path: singleflight per `sha256` (`OnceLock<Mutex<HashMap<String, Arc<Mutex<()>>>>>` — re-checking commit marker inside the per-archive lock so evicted entries re-unpack cleanly, unlike `OnceLock` which cannot retry after eviction!).
- In `crates/taiyaku-serve/src/lib.rs`: add `rar_cache_dir()` and `book_cache_dir()` on `ServeState`; in `ServeState::page` (`L380-391`), for local members check `rar_cache::solid_page(&self.rar_cache_dir(), &member.sha256, &path, within)` before falling back to `self.source.page(...)` (leaving `LocalLibrary` unit struct untouched).
- In `crates/taiyaku-serve/src/cache_sweep.rs`: include `state.rar_cache_dir()` and `state.book_cache_dir()` in `dirs`, and extend `parse()`/`key()` to recognize `{sha64}-p{offset}.{ext}`, `{sha64}-rar-v{n}.idx`, `{sha64}-read-v{n}.zst`, and `{sha64}-{sha64}-{pins_sha64}-align-v{n}.zst` (where `pins_sha64` is a 64-char lowercase hex SHA-256).

- [ ] **Step 4: Run tests (with and without `rar-libarchive`)**

Run: `cargo nextest run -p taiyaku-read --all-features && cargo nextest run -p taiyaku-read && cargo nextest run -p taiyaku-serve --all-features rar_cache cache_sweep && cargo nextest run -p taiyaku-serve rar_cache cache_sweep`
Expected: PASS on both feature sets.

- [ ] **Step 5: Commit**

```bash
git add crates/taiyaku-read/src/rar.rs crates/taiyaku-read/src/rar/libarchive.rs crates/taiyaku-read/src/pages.rs crates/taiyaku-read/src/lib.rs crates/taiyaku-serve/src/rar_cache.rs crates/taiyaku-serve/src/rar_cache/tests.rs crates/taiyaku-serve/src/lib.rs crates/taiyaku-serve/src/cache_sweep.rs crates/taiyaku-serve/src/cache_sweep/tests.rs
git commit -m "perf(serve): singleflight solid RAR5 disk cache and sweep registration (closes O380)"
```

---

## Slice 2: Decode Queue Priority, Cancellation & `fits_within` Cache

### Task 3: Async Priority Decode Queue & Waiter Cancellation

> *2026-12-05, as shipped: an Active or Prefetch `?w=` page is fetched and its header read with no permit, and waits for one only when it needs a resize, because closed O111 rules that a page which already fits does not wait behind a cold filmstrip. Step 3's permit before the fetch holds for a Background cover alone.*

**Files:**
- Modify: `crates/taiyaku-serve/src/limit.rs`
- Modify: `crates/taiyaku-serve/src/limit/tests.rs`
- Modify: `crates/taiyaku-serve/src/cover.rs:375-425, 495-515, 620-765`
- Modify: `crates/taiyaku-serve/src/routes.rs:923-1079, 1153-1228`
- Modify: `crates/taiyaku-serve/src/opds.rs:723-870`
- Modify: `crates/taiyaku-serve/src/routes/tests.rs`

**Interfaces:**
- Produces (`limit.rs`):
  - `#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)] pub(crate) enum Priority { Active = 0, Prefetch = 1, Background = 2 }`
  - `pub(crate) struct PrioritySemaphore` with `pub(crate) fn new(permits: usize) -> Self` and `pub(crate) async fn acquire(&self, priority: Priority) -> PriorityPermit<'_>` (plus `try_acquire(&self) -> Option<PriorityPermit<'_>>`)
  - `pub(crate) fn request_priority(headers: &axum::http::HeaderMap, default: Priority) -> Priority` (returns `Priority::Prefetch` if `X-Taiyaku-Priority: low` or RFC 9218 `Priority` header has `u=5..=7`, else `default`)
- Produces (`cover.rs`):
  - `pub(crate) static GENERATION_LIMIT: OnceLock<PrioritySemaphore>` (or `LazyLock<PrioritySemaphore>` initialized with `MAX_CONCURRENT_GENERATIONS = 2`)
  - `cached_or_generated_page` / `cached_or_generated_thumb` / `cached_or_generated` / `cached_or_generated_jxl_jpeg` accept an already-acquired `PriorityPermit<'_>` (or have an async wrapper `acquire_generation(priority)` called *before* `spawn_blocking` and *before* fetching raw page bytes when disk cache misses!).

- [ ] **Step 1: Write failing tests in `crates/taiyaku-serve/src/limit/tests.rs` and `crates/taiyaku-serve/src/routes/tests.rs`**

```rust
// limit/tests.rs
#[tokio::test]
async fn active_preempts_prefetch_and_background_waiters() {
    // Hold all 1 permit; queue Background, then Prefetch, then Active; release permit sequentially -> order observed is [Active, Prefetch, Background].
}

#[tokio::test]
async fn dropped_waiter_cancels_without_consuming_permit() {
    // Hold 1 permit; start acquire(Background) future and drop it while pending; queue Active; release permit -> Active acquires immediately and permit returns cleanly on drop.
}

// routes/tests.rs
#[tokio::test]
async fn priority_header_does_not_add_vary_header() {
    // GET /api/works/{work}/{ed}/pages/0 with `X-Taiyaku-Priority: low` -> 200 and `Vary` header (if present) does NOT contain `X-Taiyaku-Priority`.
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `cargo nextest run -p taiyaku-serve limit routes::tests::priority_header`
Expected: FAIL (`PrioritySemaphore` / `Priority` not defined).

- [ ] **Step 3: Implement `PrioritySemaphore`, async acquisition before raw-byte fetch, and header parsing**

- In `crates/taiyaku-serve/src/limit.rs`: implement `PrioritySemaphore` using `Mutex<State>` (`available: usize`, `waiters: [VecDeque<Arc<Waiter>>; 3]`) + `tokio::sync::Notify` (or `oneshot::Sender<()>` per waiter). When a waiter future is dropped before waking, remove/mark it cancelled; on `PriorityPermit::drop`, pop the first non-cancelled waiter starting from `Priority::Active` (0) → `Prefetch` (1) → `Background` (2); if the popped waiter's channel receiver was dropped, loop to the next waiter instead of leaking a permit!
- Implement `request_priority(headers, default)`: if `default == Priority::Active` and `headers` has `X-Taiyaku-Priority` equal (ASCII case-insensitive) to `"low"` OR `Priority` header contains `u=5`/`u=6`/`u=7`, return `Priority::Prefetch`; otherwise return `default`. Never add `X-Taiyaku-Priority` to `Vary`.

  > *2026-12-05, as shipped: `request_priority` reads `X-Taiyaku-Priority` alone and not the RFC 9218 `Priority` header, which a browser sets by its own reckoning on pages on screen too.*

- In `crates/taiyaku-serve/src/cover.rs` & `routes.rs` & `opds.rs`:
  - Check disk cache first (non-blocking or quick stat/read); ONLY on disk-cache miss, await `GENERATION_LIMIT.acquire(priority).await` on the async task **before** moving the `PriorityPermit` into `spawn_blocking` and fetching raw page bytes for resize/decode!
  - Callers pass `request_priority(&headers, Priority::Active)` for `get_page` and `opds::stream_page`, and `Priority::Background` for `get_thumb` (both tiles and covers) and `opds::cover`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `cargo nextest run -p taiyaku-serve --all-features limit cover routes opds`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add crates/taiyaku-serve/src/limit.rs crates/taiyaku-serve/src/limit/tests.rs crates/taiyaku-serve/src/cover.rs crates/taiyaku-serve/src/routes.rs crates/taiyaku-serve/src/opds.rs crates/taiyaku-serve/src/routes/tests.rs
git commit -m "perf(serve): prioritize active pages on decode limit and cancel dropped waiters"
```

---

### Task 4: Safe `LruCache` & Bounded `fits_within` Dimension Cache

**Files:**
- Create: `crates/taiyaku-serve/src/lru.rs`
- Create: `crates/taiyaku-serve/src/lru/tests.rs`
- Modify: `crates/taiyaku-serve/src/lib.rs` (declare `pub(crate) mod lru;`)
- Modify: `crates/taiyaku-serve/src/cover.rs:270-425`
- Modify: `crates/taiyaku-serve/src/cover/tests.rs`
- Modify: `crates/taiyaku-serve/src/routes.rs:976-1079`

**Interfaces:**
- Produces (`lru.rs`):
  - `#[derive(Debug)] pub(crate) struct LruCache<K, V>` with `new(cap: usize) -> Self`, `get(&mut self, key: &K) -> Option<&V>`, `insert(&mut self, key: K, val: V)`, `remove(&mut self, key: &K) -> Option<V>`, `len(&self) -> usize` (implemented cleanly with `HashMap<K, (V, u64)>` + monotonic counter or `VecDeque` index — zero `unsafe`, `unsafe_code = "forbid"`).
- Produces (`cover.rs`):
  - `pub(crate) fn cached_dimensions(sha256: &str, offset: u32) -> Option<(u32, u32)>`
  - `pub(crate) fn remember_dimensions(sha256: &str, offset: u32, dims: (u32, u32))`
  - `pub(crate) fn within_long_edge(width: u32, height: u32, long_edge: u32) -> bool` (already exists at `L297`, make `pub(crate)`)

- [ ] **Step 1: Write failing tests in `crates/taiyaku-serve/src/lru/tests.rs` and `crates/taiyaku-serve/src/cover/tests.rs`**

```rust
// lru/tests.rs
#[test]
fn lru_evicts_least_recently_used_and_updates_on_get() {
    // cap = 2: insert("a", 1), insert("b", 2), get("a") -> Some(&1), insert("c", 3) -> get("b") is None, get("a") == Some(&1), get("c") == Some(&3).
}

// cover/tests.rs
#[tokio::test]
async fn cached_fits_within_bypasses_generation_limit_when_saturated() {
    // 1. Seed remember_dimensions(sha, 0, (800, 1200)).
    // 2. Hold all permits on GENERATION_LIMIT.
    // 3. Call serve-path helper for long_edge = 1536 -> completes immediately (no timeout) returning original bytes without acquiring a permit.
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `cargo nextest run -p taiyaku-serve lru cover::tests::cached_fits_within`
Expected: FAIL (`lru` module and `cached_dimensions` not defined).

- [ ] **Step 3: Implement `lru.rs` and wire `DIMENSIONS_CACHE` (`cap = 4096`) into `cover.rs` and `routes.rs`**

- Implement `LruCache<K, V>` in `crates/taiyaku-serve/src/lru.rs` (zero `unsafe`, `#[derive(Debug)]`, O(1) lookup + O(1) or O(cap) eviction; for cap ≤ 4096 a `HashMap<K, (V, u64)>` + `VecDeque<(K, u64)>` lazy-compacted queue gives amortized O(1) `get` and `insert` with ~60 lines of 100% safe Rust!).
- In `crates/taiyaku-serve/src/cover.rs`: add `static DIMENSIONS_CACHE: LazyLock<Mutex<LruCache<(String, u32), (u32, u32)>>>` (cap `4096`). Record `(width, height)` inside `fits_within` (and `thumbnail_at` / `page_resized_by`) whenever image dimensions are read.
- In `crates/taiyaku-serve/src/routes.rs` (`serve_page`): when `long_edge` is `Some(edge)` and `cached_dimensions(&sha256, offset)` returns `Some((w, h))` with `within_long_edge(w, h, edge)`, skip disk-cache resize check and `GENERATION_LIMIT.acquire` completely — fetch original page bytes directly from `state.page` (Slice 1 fast path) and serve!

- [ ] **Step 4: Run tests to verify they pass**

Run: `cargo nextest run -p taiyaku-serve --all-features lru cover routes`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add crates/taiyaku-serve/src/lru.rs crates/taiyaku-serve/src/lru/tests.rs crates/taiyaku-serve/src/lib.rs crates/taiyaku-serve/src/cover.rs crates/taiyaku-serve/src/cover/tests.rs crates/taiyaku-serve/src/routes.rs
git commit -m "perf(serve): add bounded LruCache and fits_within dimension cache"
```

---

## Slice 3: SQLite Read Concurrency, Throttled Session Writes & `work.sidecar()`

### Task 5: File-Backed SQLite Read Pool (O42), Throttled Session Sliding & Non-Blocking `work.sidecar()` (O122)

**Files:**
- Modify: `crates/taiyaku-library/src/lib.rs:429-455, 510-540, 690-855`
- Modify: `crates/taiyaku-library/src/account.rs:425-515`
- Modify: `crates/taiyaku-library/src/account/tests.rs`
- Modify: `crates/taiyaku-library/src/tests.rs`
- Modify: `crates/taiyaku-serve/src/auth.rs:466-525, 670-695`
- Modify: `crates/taiyaku-serve/src/session.rs:475-497`
- Modify: `crates/taiyaku-serve/src/view.rs:340-360, 465-525`
- Modify: `crates/taiyaku-serve/src/routes.rs`, `library_api.rs`, `book.rs`, `opds.rs` (switch read-only `library.conn()` calls to `library.read()`)
- Modify: `crates/taiyaku-serve/src/auth/tests.rs`

**Interfaces:**
- Produces (`taiyaku-library`):
  - `pub struct ReadGuard<'a>` (derefs to `&Connection`; returns pooled connection to `Library`'s read pool on `Drop`, or holds `MutexGuard<'a, Connection>` for `:memory:`)
  - `Library::read(&self) -> Result<ReadGuard<'_>, String>` (bounded pool of up to `6` connections opened with `OpenFlags::SQLITE_OPEN_READ_ONLY | SQLITE_OPEN_NO_MUTEX`, configured with `busy_timeout`, `query_only = ON`, `register_walk_reaches`)
  - `pub const SESSION_SLIDE_AFTER_SECS: i64 = 15 * 60;`
  - `#[derive(Debug)] pub struct SessionCheck { pub account: Account, pub needs_slide: bool }`
  - `pub fn session_owner_checked(conn: &Connection, token: &str) -> Result<Option<SessionCheck>, String>` (pure read — zero writes!)
  - `pub fn slide_session(conn: &Connection, token: &str) -> Result<(), String>` (best-effort `without_waiting` `UPDATE session`)
  - `pub fn sweep_expired_session(conn: &Connection, token: &str) -> Result<(), String>` (best-effort `without_waiting` `DELETE` when `session_owner_checked` returns `None`)
- Produces (`taiyaku-serve/src/view.rs`):
  - `Work::sidecar_async(&self) -> Arc<Sidecar>` (checks `try_read()` first for zero-overhead fast path, falling back to `spawn_blocking` only when a writer currently holds the lock — closes **O122**!)

- [ ] **Step 1: Write failing tests in `taiyaku-library` and `taiyaku-serve`**

```rust
// crates/taiyaku-library/src/account/tests.rs
#[test]
fn session_owner_checked_sets_needs_slide_only_past_throttle_window() {
    // 1. Freshly created session -> session_owner_checked returns Some(SessionCheck { needs_slide: false, .. }).
    // 2. Backdate s.last_seen by 16 minutes -> session_owner_checked returns Some(SessionCheck { needs_slide: true, .. }).
    // 3. Call slide_session -> subsequent session_owner_checked returns needs_slide: false.
    // 4. Call close_session -> subsequent session_owner_checked immediately returns None.
}

// crates/taiyaku-library/src/tests.rs
#[test]
fn file_backed_library_allows_concurrent_readers_while_writer_held() {
    // Open file-backed Library in TempDir; hold lib.conn() (writer lock);
    // assert lib.read() succeeds immediately on another thread and returns valid query results.
}

// crates/taiyaku-serve/src/auth/tests.rs
#[tokio::test]
async fn cookie_auth_skips_set_cookie_within_slide_window_and_emits_when_due() {
    // 1. Login -> fresh session. First GET /api/me with cookie -> 200, NO Set-Cookie header.
    // 2. Backdate session.last_seen by 16 minutes -> next GET /api/me -> 200, INCLUDES refreshed Set-Cookie header.
    // 3. Logout -> next GET /api/me -> 401 immediately.
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `cargo nextest run -p taiyaku-library session_owner_checked concurrent_readers && cargo nextest run -p taiyaku-serve cookie_auth_skips_set_cookie`
Expected: FAIL (new APIs do not exist; `guard` always appends `Set-Cookie`).

- [ ] **Step 3: Implement read pool, throttled session slide, read-pool routing, and `sidecar_async`**

- In `crates/taiyaku-library/src/lib.rs`: add `readers: Mutex<Vec<Connection>>` to `Library` (`MAX_READERS = 6`). `Library::read(&self)` checks `self.path`: if `None` (`:memory:`), return `ReadGuard::Shared(self.conn())`; if `Some(path)`, pop a pooled connection or open a read-only `Connection` (`SQLITE_OPEN_READ_ONLY | SQLITE_OPEN_NO_MUTEX`) configured with `busy_timeout = 5000`, `PRAGMA query_only = ON`, `foreign_keys = ON`, `browse::register_walk_reaches`, and `TransactionBehavior::Deferred` (do NOT set `TransactionBehavior::Immediate` on read-only connections), returning `ReadGuard::Pooled { conn, pool }`.
- In `crates/taiyaku-library/src/account.rs`: implement `session_owner_checked` (selecting `s.last_seen < datetime('now', '-900 seconds') AS needs_slide` alongside account fields), `slide_session`, and `sweep_expired_session`. Keep `session_owner` calling them so existing library callers stay compatible.
- In `crates/taiyaku-serve/src/session.rs` & `auth.rs`:
  - `session::from_cookie` runs `account::session_owner_checked` + `account::access_for` on `library.read()?`; only acquires `library.conn()` to call `slide_session` if `needs_slide` is true (or `sweep_expired_session` if expired).
  - Carry `slid: bool` in `By::Cookie { slid: bool }` (or `Resolved::Yes`), and in `auth::guard` (`L516-522`) emit `Set-Cookie` **only** when `slid == true`.
- Switch read-only queries in `view.rs` (`access_for`), `routes.rs` (`get_progress`, `get_notes`, `get_truth`), `library_api.rs` (`browse::*`), and `book.rs` (`pins_of`, `books_of`, `with_character_data`) from `library.conn()` to `library.read()`.
- In `crates/taiyaku-serve/src/works.rs` & `view.rs` & `opds.rs` & `book.rs`: add `pub(crate) async fn sidecar_async(self: &Arc<Self>) -> Arc<Sidecar>` using `try_read()` fast path → `spawn_blocking` fallback on contention, and call it from `view::of_work`, `view::of_edition`, `opds::works_feed`, and `book::put_pin`.

- [ ] **Step 4: Run tests across `taiyaku-library` and `taiyaku-serve`**

Run: `cargo nextest run -p taiyaku-library && cargo nextest run -p taiyaku-serve --all-features auth session routes library_api book`
Expected: PASS (all existing `:memory:` and file-backed tests pass, plus new concurrency and throttle tests).

- [ ] **Step 5: Commit**

```bash
git add crates/taiyaku-library/src/lib.rs crates/taiyaku-library/src/account.rs crates/taiyaku-library/src/account/tests.rs crates/taiyaku-library/src/tests.rs crates/taiyaku-serve/src/auth.rs crates/taiyaku-serve/src/auth/tests.rs crates/taiyaku-serve/src/session.rs crates/taiyaku-serve/src/works.rs crates/taiyaku-serve/src/view.rs crates/taiyaku-serve/src/routes.rs crates/taiyaku-serve/src/library_api.rs crates/taiyaku-serve/src/book.rs crates/taiyaku-serve/src/opds.rs
git commit -m "perf(library,serve): add SQLite read pool, throttle session slides, avoid async sidecar lock (closes O42, O122)"
```

---

## Slice 4: HTTP Compression, Cache Headers, `?v=` Immutable Assets & Persistent Ebook Cache

### Task 6: HTTP Compression, Sidecar/Tile ETag Fixes, `/api/me` `asset_versions`, and `?v=` Immutable Pages/Tiles/Book Images

**Files:**
- Modify: `crates/taiyaku-serve/Cargo.toml:79` (`tower-http` features: `["fs", "compression-gzip", "compression-br"]`)
- Modify: `crates/taiyaku-serve/src/cover.rs:187-205`
- Modify: `crates/taiyaku-serve/src/session.rs:1313-1329`
- Modify: `crates/taiyaku-serve/src/routes.rs:841-880, 919-1079, 1153-1228, 3546-3682`
- Modify: `crates/taiyaku-serve/src/book.rs:136-215`
- Modify: `crates/taiyaku-serve/src/routes/tests.rs`, `session/tests.rs`, `book/tests.rs`

**Interfaces:**
- Produces (`cover.rs`):
  - `pub(crate) fn page_version_suffix() -> String` (`"{PAGE_FORMAT_VERSION}-j{JXL_JPEG_VERSION}"`)
  - `pub(crate) fn tile_version_suffix() -> String` (`"{FORMAT_VERSION}-j{JXL_JPEG_VERSION}"`)
  - `pub(crate) fn tile_version(sha256: &str, offset: u32) -> String` (`"{sha256}-{offset}-{FORMAT_VERSION}-j{JXL_JPEG_VERSION}"`)
  - `pub(crate) fn book_image_version(sha256: &str) -> String` (`"{sha256}-b1"`)
- Produces (`GET /api/me`, `session.rs`):
  - Additive field `"asset_versions": { "page": cover::page_version_suffix(), "tile": cover::tile_version_suffix(), "jxl": cover::JXL_JPEG_VERSION.to_string() }`
- Produces (`routes.rs`, `book.rs`):
  - `GET /api/works/{work}`: `Cache-Control: private, no-cache`, verbatim `sidecar.to_json()` serialized **once**, verbatim `sidecar_etag`
  - `GET /api/works/{work}/{ed}/pages/{index}[?w=...&v=...]`: `COVER_CACHE_CONTROL` (`private, max-age=31536000, immutable`) on `200`/`304` iff `v == cover::cover_version(&sha256, offset)`, else `PAGE_CACHE_CONTROL`
  - `GET /api/works/{work}/{ed}/pages/{index}/thumb[?w=...&v=...]`: always emits `ETag` (`page_etag` / tile tag); `COVER_CACHE_CONTROL` iff `v` matches `cover_version` (cover branch) or `tile_version` (tile branch), else `PAGE_CACHE_CONTROL`
  - `GET /api/works/{work}/{ed}/book/images/{index}[?v=...]`: `COVER_CACHE_CONTROL` iff `v == book_image_version(&sha256)`, else `PAGE_CACHE_CONTROL`

- [ ] **Step 1: Write failing tests in `routes/tests.rs`, `session/tests.rs`, and `book/tests.rs`**

```rust
// routes/tests.rs
#[tokio::test]
async fn json_responses_compress_with_gzip_and_images_do_not() {
    // GET /api/works/{work} with `Accept-Encoding: gzip` -> `Content-Encoding: gzip`, decompresses to valid Sidecar JSON.
    // GET /api/works/{work}/{ed}/pages/0 with `Accept-Encoding: gzip` -> no `Content-Encoding` header.
}

#[tokio::test]
async fn sidecar_uses_private_no_cache_and_revalidates_with_304() {
    // GET /api/works/{work} -> 200, Cache-Control == "private, no-cache", ETag present.
    // Second GET with If-None-Match -> 304 Not Modified, Cache-Control == "private, no-cache", empty body.
}

#[tokio::test]
async fn page_and_tile_v_param_upgrades_to_immutable_and_falls_back_on_mismatch() {
    // 1. GET /pages/0?v=<matching> -> 200, Cache-Control == COVER_CACHE_CONTROL.
    // 2. GET /pages/0?v=stale -> 200, Cache-Control == PAGE_CACHE_CONTROL (never immutable!).
    // 3. GET /pages/0/thumb?w=160 -> 200, ETag present, Cache-Control == PAGE_CACHE_CONTROL.
    // 4. GET /pages/0/thumb?w=160&v=<matching tile_version> -> 200, Cache-Control == COVER_CACHE_CONTROL.
}

// session/tests.rs
#[tokio::test]
async fn whoami_includes_asset_versions() {
    // GET /api/me -> JSON has `asset_versions.page`, `asset_versions.tile`, `asset_versions.jxl`.
}

// book/tests.rs
#[tokio::test]
async fn book_image_v_param_upgrades_to_immutable_and_falls_back_on_mismatch() {
    // Matching ?v= -> COVER_CACHE_CONTROL; mismatched ?v= -> PAGE_CACHE_CONTROL.
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `cargo nextest run -p taiyaku-serve --all-features json_responses_compress sidecar_uses_private_no_cache page_and_tile_v_param whoami_includes_asset_versions book_image_v_param`
Expected: FAIL.

- [ ] **Step 3: Implement compression layer, version helpers, `/api/me` field, and route cache/ETag updates**

- In `crates/taiyaku-serve/Cargo.toml:79`: set `tower-http = { version = "0.7", features = ["fs", "compression-gzip", "compression-br"] }`.
- In `crates/taiyaku-serve/src/routes.rs` (`build_router_serving`): attach `tower_http::compression::CompressionLayer::new().compress_when(...)` using `DefaultPredicate::new().and(NotForContentType::IMAGES).and(...)` (compressing JSON, CSS, JS, HTML, XML, SVG while skipping `image/jpeg`, `image/png`, `image/webp`, `image/gif`, `image/jxl`, `image/avif`, `font/woff2`, `application/zip`, `application/epub+zip`, `application/octet-stream`).
- In `get_sidecar` (`routes.rs:841-880`): compute `let json = sidecar.to_json()?;` once, compute `etag = sidecar_etag_from_json(&json)` (same SHA-256 hash as `sidecar_etag`!), set `Cache-Control: private, no-cache` on both `200` and `304`.
- In `get_page` (`routes.rs:919-961`): add `v: Option<String>` to `PageQuery` and pass it to `serve_page`.
- In `get_thumb` (`routes.rs:1153-1228`): add `ETag` (`page_etag(&sha256, offset, Some(edge), Variant::JxlAsJpeg)` or tile ETag) + `If-None-Match` `304` handling on the filmstrip tile branch, and upgrade `Cache-Control` to `COVER_CACHE_CONTROL` when `query.v.as_deref() == Some(cover::tile_version(&sha256, offset).as_str())`.
- In `book::get_book_image` (`book.rs:136-215`): accept `Query<BookImageQuery>` (`v: Option<String>`) and set `COVER_CACHE_CONTROL` iff `v == Some(cover::book_image_version(&sha256))`, else `PAGE_CACHE_CONTROL`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `cargo nextest run -p taiyaku-serve --all-features routes session book`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add crates/taiyaku-serve/Cargo.toml Cargo.lock crates/taiyaku-serve/src/cover.rs crates/taiyaku-serve/src/session.rs crates/taiyaku-serve/src/routes.rs crates/taiyaku-serve/src/book.rs crates/taiyaku-serve/src/routes/tests.rs crates/taiyaku-serve/src/session/tests.rs crates/taiyaku-serve/src/book/tests.rs
git commit -m "perf(serve): add HTTP compression, fix sidecar/tile ETags, and extend ?v= immutable caching"
```

---

### Task 7: Persistent LRU Ebook Cache, Cached Serialized `/book` JSON, `ETag` + `no-cache`, and `image_version` (O298)

> *2026-12-05, as shipped: O298 is narrowed, not closed, and the commit does not say "closes O298": a pin still moves the book's tag, so the reader is sent the whole book again. One `BOOK_CACHE_VERSION` names read books, alignments and book images (O781).*

**Files:**
- Modify: `crates/taiyaku-serve/Cargo.toml` (add `zstd = "0.14"` — already in `Cargo.lock`)
- Modify: `crates/taiyaku-read/src/book.rs` (ensure `Book`, `Block`, `Mark`, `Figure`, etc. derive `serde::Serialize, serde::Deserialize`)
- Modify: `crates/taiyaku-serve/src/book.rs:78-125, 263-425, 530-690, 880-985`
- Modify: `crates/taiyaku-serve/src/book/tests.rs`

**Interfaces:**
- Consumes: `crate::lru::LruCache`, `ServeState::book_cache_dir()`, `cover::book_image_version(sha256)`
- Produces (`GET /api/works/{work}/book`):
  - Per-edition additive JSON field `"image_version": cover::book_image_version(&sha256)`
  - Strong `ETag` derived from `(BOOK_RESPONSE_VERSION, visible edition (key, sha256, label, language, has_characters), pins, character_data_stamp)` + `Cache-Control: private, no-cache` + `304 Not Modified` on `If-None-Match`
  - Bounded in-memory LRU caches: `READ_CACHE` (cap 32, LRU instead of clear-all), `ALIGN_CACHE` (cap 32, LRU instead of clear-all), `RESPONSE_CACHE` (`LruCache<String, bytes::Bytes>`, cap 16, keyed by `ETag`)
  - Disk persistence under `<cache_root>/books/`: `{sha256}-read-v{BOOK_CACHE_VERSION}.zst` and `{a_sha}-{b_sha}-{pins_sha64}-align-v{BOOK_CACHE_VERSION}.zst` (where `pins_sha64` is the 64-char lowercase hex SHA-256 of canonical pins; atomic write, `USE_REFRESH_AFTER` mtime touch, corrupt/mismatched-version files silently ignored and regenerated)

- [ ] **Step 1: Write failing tests in `crates/taiyaku-serve/src/book/tests.rs`**

```rust
#[tokio::test]
async fn book_endpoint_returns_etag_no_cache_image_version_and_304() {
    // 1. GET /api/works/{work}/book -> 200, Cache-Control == "private, no-cache", ETag present, each edition has non-empty `image_version`.
    // 2. Second GET with If-None-Match -> 304 Not Modified, empty body.
}

#[tokio::test]
async fn put_pin_changes_book_etag_and_invalidates_serialized_response_cache() {
    // 1. GET /book -> etag1.
    // 2. PUT /api/works/{work}/book/pins -> 200.
    // 3. GET /book with If-None-Match: etag1 -> 200 with etag2 != etag1 and updated alignments.
}

#[test]
fn book_read_and_align_persist_to_disk_and_survive_memory_clear() {
    // 1. Run read_cached & aligned_cached into a TempDir `books/` dir -> creates .zst files.
    // 2. Clear in-memory LRU caches (simulating server restart).
    // 3. Call read_cached / aligned_cached again (with a counter or unreadable EPUB path check) -> hydrates from disk cache and matches original ReadBook / Found.
}

#[test]
fn book_lru_evicts_oldest_without_wiping_other_entries() {
    // Fill bounded ReadBook LRU past cap -> oldest evicted, most recent entries still hit.
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `cargo nextest run -p taiyaku-serve --all-features book::tests::book_endpoint_returns_etag book::tests::put_pin_changes_book_etag book::tests::book_read_and_align_persist book::tests::book_lru_evicts`
Expected: FAIL.

- [ ] **Step 3: Implement LRU + disk-persisted `ReadBook`/`Found`, `ETag` + `no-cache`, `image_version`, and serialized response cache**

- Derive `Serialize, Deserialize` on `taiyaku_read::book` types (check `taiyaku-read/Cargo.toml` — `serde` is already a dependency) and on `ReadBook` (recomputing transient index maps or serializing them) and `Found` / `BlockLink`.
- In `crates/taiyaku-serve/src/book.rs`:
  - Replace the two `HashMap` wipe-at-`KEPT` caches with `crate::lru::LruCache<Key, Arc<OnceLock<...>>>` (preserving singleflight `OnceLock` coalescing from O334/O680!).
  - Inside the singleflight initializer, attempt disk read + zstd decompress + deserialize from `<cache_root>/books/{key}.zst` first (touching mtime on hit); on miss or corrupt file, run `read_afresh` / `align_afresh` and atomically persist zstd-compressed bytes via `taiyaku_read::atomic::write`.
  - In `get_book`: compute the `ETag` from metadata + pins + character stamp *before* reading/serializing; if `If-None-Match` matches, return `304 Not Modified` with `Cache-Control: private, no-cache` immediately! Otherwise check `RESPONSE_CACHE` (`LruCache<String, Bytes>`, cap 16); on hit return cached `Bytes` directly; on miss build JSON (including per-edition `"image_version"`), serialize once to `Bytes`, store in `RESPONSE_CACHE`, and respond with `Cache-Control: private, no-cache` + `ETag`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `cargo nextest run -p taiyaku-read --all-features && cargo nextest run -p taiyaku-serve --all-features book cache_sweep`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add crates/taiyaku-read/src/book.rs crates/taiyaku-serve/Cargo.toml Cargo.lock crates/taiyaku-serve/src/book.rs crates/taiyaku-serve/src/book/tests.rs
git commit -m "perf(serve): persist LRU ebook read/align caches and add ETag + serialized cache (closes O298)"
```

---

## Slice 5: Frontend Reader Hot-Path & Bundle Split

### Task 8: Parallel Manga Startup, Non-Blocking Notes & Memoized WASM Calls

**Files:**
- Modify: `web/src/resolver.ts:125-155`
- Modify: `web/src/startup.ts:30-155`
- Modify: `web/src/App.tsx:280-296, 685-705, 880-940, 1990-2065`
- Modify: `web/tests/startup.test.ts`

**Interfaces:**
- Produces (`resolver.ts`): `export { ensureWasmInit }`
- Produces (`startup.ts`):
  - `StartupPorts`: adds optional `warmWasm?: () => Promise<unknown>` (preserving Rule 1: `startup.ts` never value-imports `resolver.ts`)
  - `Opened`: keeps `session`, `etag`, `membersByEdition: Record<string, { sha256: string; pages: number }[]>` (for Task 9 `?v=`!), and replaces blocking `notes`/`notesEtag`/`notesError` with `notesReady: Promise<{ notes: NotesDoc; notesEtag: string | undefined; notesError?: unknown }>`
  - `openWork(ports, slug)`: launches `ports.sidecar(slug)`, `ports.warmWasm?.()`, `ports.progress(slug)`, and `ports.notes(slug)` **concurrently**, awaits `sidecar` + `warmWasm` → `ports.resolve(raw)` + `progress`, and resolves `Opened` immediately without awaiting `notes`!

- [ ] **Step 1: Update & add failing tests in `web/tests/startup.test.ts`**

```ts
it('launches sidecar, warmWasm, progress, and notes concurrently and opens before notes settles', async () => {
  // Give notes a deferred promise that stays pending.
  // Call openWork(ports, 'kaguya') -> resolves with session & etag BEFORE notes resolves;
  // assert all four ports were invoked before sidecar resolved.
  // Then resolve notes -> opened.notesReady resolves with the notes document and etag.
});

it('still opens when notes rejects, surfacing notesError on notesReady', async () => {
  // Reject notes port -> openWork still resolves session; opened.notesReady resolves with empty notes + notesError.
});
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `cd /home/davey/projects/taiyaku/web && pnpm test tests/startup.test.ts`
Expected: FAIL (current `openWork` is serial and blocks on `notes`).

- [ ] **Step 3: Implement parallel `openWork`, non-blocking notes hydration, and memoized WASM lookups**

- In `web/src/resolver.ts`: export `ensureWasmInit`.
- In `web/src/startup.ts`: start all 4 promises up front (`const sidecarP = ports.sidecar(slug); const wasmP = ports.warmWasm?.(); const progressP = ports.progress(slug); const notesP = ports.notes(slug);`), attach `.catch` on `progressP` / `notesP` so a `sidecar`/`resolve` failure never produces an unhandled rejection, parse `members` per edition from the sidecar JSON for Task 9, await `[sidecar, wasm] → resolve(json)` and `progress`, and return `notesReady`.
- In `web/src/App.tsx`:
  - Add `warmWasm: ensureWasmInit` to `STARTUP_PORTS`.
  - In the startup effect (`L884-935`), set `session` and `etag` as soon as `openWork` resolves; attach `opened.notesReady.then(...)` guarded by the effect's `cancelled` flag to populate `notesDoc`/`notesEtag`/`notesHistory`.
  - Memoize `allSlots(resolver, shown.edition)`, `resolver.credits(shown.edition)`, and `groups(...)` (using the same ref-cache pattern as `alignedBreaksRef` at `L692`, or `useMemo` placed above `if (!session) return null` at `L1696`) so pointer moves, chrome toggles, and 30s clock ticks don't cross the WASM boundary on every render.

- [ ] **Step 4: Run tests, typecheck, and lint**

Run: `cd /home/davey/projects/taiyaku/web && pnpm test && pnpm test:jsdom && pnpm typecheck && pnpm lint`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add web/src/resolver.ts web/src/startup.ts web/src/App.tsx web/tests/startup.test.ts
git commit -m "perf(web): parallelize manga startup, unblock notes, and memoize WASM calls"
```

---

### Task 9: Wire `?v=` Immutable URLs, `fetchPriority`, Lazy Ebook Images (O332) & Ebook Layout Dedup

> *2026-12-05, as shipped: the paged book loads its images as it opens, as before; only the scrolled layouts are lazy (`bookImageLoading.ts`), because lazy figures placed the reader again as they paged back from a book opened part way. O332 is narrowed, not closed. Step 3's `setTop` and `setPages` guards were dropped, saving no render; the two-pages toggle is batched, held by `bookLayoutPasses.browser.test.tsx`.*

**Files:**
- Modify: `web/src/api.ts:142-162, 305-345`
- Modify: `web/src/App.tsx:1455-1505, 2220-2240, 2795-2870`
- Modify: `web/src/PageView.tsx:45-55, 250-265`
- Modify: `web/src/Filmstrip.tsx:1330-1352`
- Modify: `web/src/book.ts:103-150`
- Modify: `web/src/BookReader.tsx:1290-1390, 1480-1500, 3249-3283`
- Modify: `web/src/BookRuns.tsx:20-101`
- Modify: `web/tests/api.test.ts`, `web/tests/BookRuns.test.tsx` (and add/update `BookReader` test)

**Interfaces:**
- Consumes: `Me.asset_versions` (Task 6), `Edition.image_version` (Task 7), `Opened.membersByEdition` (Task 8)
- Produces:
  - `assetVersionForPage(members, pageIndex, suffix): string | undefined` (locates `(member.sha256, offset)` from cumulative `members[].pages` and returns `${sha256}-${offset}-${suffix}`)
  - `pageUrl(work, edition, index, longEdge?, version?)` & `thumbUrl(work, edition, index, longEdge?, version?)` appending `v=<version>` when provided
  - `bookImageUrl(work, edition, image, version?)` appending `?v=<version>` when provided

- [ ] **Step 1: Write failing tests in `web/tests/api.test.ts` and `web/tests/BookRuns.test.tsx`**

```ts
// api.test.ts
it('appends ?v= or &v= to pageUrl and thumbUrl when version is supplied', () => {
  expect(pageUrl('w', 'e', 0, undefined, 'abc-0-2-j1')).toBe('/api/works/w/e/pages/0?v=abc-0-2-j1');
  expect(pageUrl('w', 'e', 0, 1024, 'abc-0-2-j1')).toBe('/api/works/w/e/pages/0?w=1024&v=abc-0-2-j1');
  expect(thumbUrl('w', 'e', 2, 160, 'abc-2-1-j1')).toBe('/api/works/w/e/pages/2/thumb?w=160&v=abc-2-1-j1');
});

it('computes member sha256 and within-member offset across multi-member editions', () => {
  expect(assetVersionForPage([{ sha256: 'aaa', pages: 10 }, { sha256: 'bbb', pages: 5 }], 12, '2-j1')).toBe('bbb-2-2-j1');
});

// BookRuns.test.tsx
it('renders inline book images with loading="lazy", decoding="async", and ?v= when image_version is present', () => {
  // Render Runs with an inline image and imageVersion='sha-b1' -> img has loading="lazy", decoding="async", src ending with ?v=sha-b1.
});
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `cd /home/davey/projects/taiyaku/web && pnpm test tests/api.test.ts && pnpm test:jsdom tests/BookRuns.test.tsx`
Expected: FAIL.

- [ ] **Step 3: Wire `?v=`, `fetchPriority`, lazy ebook images, and dedupe `BookReader` layout commits**

- In `web/src/api.ts`: extend `Me` with `asset_versions?: { page: string; tile: string; jxl: string }`; add `assetVersionForPage` and optional `version` parameter on `pageUrl` and `thumbUrl`.
- In `web/src/App.tsx` & `Filmstrip.tsx`: pass `?v=` computed from `membersByEdition[ed]` + `gate?.who.asset_versions?.page` (for `pageUrl`) / `.tile` (for `thumbUrl`).
- In `web/src/App.tsx:1491-1493` (`prefetchQueue`): create `const img = new Image(); img.fetchPriority = 'low';` before `decodeTo(img, url)`.
- In `web/src/PageView.tsx`: set `img.fetchPriority = 'high'` in `newImage` (`L48`) and `fetchPriority={buffered ? 'high' : undefined}` on the visible `<img>` (`L254-260`).
- In `web/src/book.ts`, `BookReader.tsx`, `BookRuns.tsx`:
  - Add `image_version?: string` to `Edition` and `version?: string` to `bookImageUrl`.
  - Add `loading="lazy" decoding="async"` and thread `edition.image_version` onto `<Figures>` (`BookReader.tsx:3260`) and inline images (`BookRuns.tsx:75-79`).
  - In `BookReader.tsx:1341-1342`: guard `setTop` (`setTop((prev) => (prev === place.block ? prev : place.block))`) and `setPages` (shallow-equal check on `pages` tuple/fields) so initial open skips redundant synchronous re-renders when state is unchanged; in layout-toggle handlers (matching `resizeText` at `L1378-1388`), batch `setPlace` alongside the toggle state update so the second `useLayoutEffect` at `L1480-1496` doesn't force a second commit!

- [ ] **Step 4: Run tests, typecheck, and lint**

Run: `cd /home/davey/projects/taiyaku/web && pnpm test && pnpm test:jsdom && pnpm typecheck && pnpm lint`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add web/src/api.ts web/src/App.tsx web/src/PageView.tsx web/src/Filmstrip.tsx web/src/book.ts web/src/BookReader.tsx web/src/BookRuns.tsx web/tests/api.test.ts web/tests/BookRuns.test.tsx
git commit -m "perf(web): wire ?v= immutable URLs, fetchPriority, lazy book images, and dedupe layout (closes O332)"
```

---

### Task 10: Route Code-Splitting, Hover Chunk Preload & Track #1 Verification Gate

> *2026-12-05, as shipped: `web/src/ChunkFailed.tsx` was added, a screen for a reader or page whose chunk fails to load, as it does for a tab left open across a deploy. `Search` stays in the main bundle. Step 5's measurement checklist has not run.*

**Files:**
- Create: `web/src/routeChunks.ts`
- Modify: `web/src/Routes.tsx:27-78, 166-285`
- Modify: `web/src/Library.tsx:735-755`
- Modify: `web/src/Series.tsx:170-185, 560-580`
- Modify: `web/src/SeriesGrid.tsx:75-88`
- Create/Modify: `web/tests/Routes.lazy.test.tsx` (jsdom test)

**Interfaces:**
- Produces (`routeChunks.ts`):
  - Lazy components: `LazyApp`, `LazyBookReader`, `LazyConfig`, `LazyProposals`, `LazyAbout`, `LazyAccount`, `LazyLicence`, `LazySearch`
  - `export function preloadReaderForPath(path: string): void` (calls `loadApp()` for `/read/...`, `loadBookReader()` for `/book/...`; idempotent JS dynamic `import()` only — zero API data fetch!)

- [ ] **Step 1: Write failing test in `web/tests/Routes.lazy.test.tsx`**

```tsx
it('keeps .reader-route ground mounted while lazy reader chunk suspends and fires onDrawn once resolved', async () => {
  // Mount AppRoutes at /read/kaguya with a deferred lazy App chunk ->
  // assert `.reader-route` exists immediately while suspended,
  // resolve chunk -> App mounts and onDrawn fires.
});

it('preloadReaderForPath triggers manga vs book chunk import idempotently', () => {
  // Assert /read/foo invokes manga loader, /book/bar invokes book loader, /library invokes neither.
});
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd /home/davey/projects/taiyaku/web && pnpm test:jsdom tests/Routes.lazy.test.tsx`
Expected: FAIL (`routeChunks` does not exist).

- [ ] **Step 3: Implement `routeChunks.ts`, lazy `Routes.tsx` with `<Suspense>`, and pointer/focus chunk preloading**

- In `web/src/routeChunks.ts`: define memoized loader functions `loadApp = () => import('./App')`, `loadBookReader = () => import('./BookReader')`, etc., wrap each in `React.lazy`, and export `preloadReaderForPath(path)`.
- In `web/src/Routes.tsx`:
  - Keep `Library`, `Series`, and `Shell` statically imported so library initial paint has zero extra chunk RTT.
  - Switch `App`, `BookReader`, and secondary screens (`Config`, `Proposals`, `About`, `Account`, `Licence`, `Search`) to `routeChunks` lazy components wrapped in `<Suspense fallback={null}>`.
  - In `Reader` (`L54-68`), keep `<div className="reader-route">` **outside** `<Suspense fallback={null}>` so the black reader ground holds during chunk load, and keep `<Activity key={page.id} mode={page.hidden ? 'hidden' : 'visible'}>` + `ReaderDrawn` callback intact.
- In `web/src/Library.tsx` (`ContinueCard`), `web/src/Series.tsx` (table + grid links), and `web/src/SeriesGrid.tsx` (unfiled links): add `onPointerEnter={() => preloadReaderForPath(to)}` and `onFocus={() => preloadReaderForPath(to)}`.

- [ ] **Step 4: Run full frontend & backend gates + production bundle check**

Run:
```bash
cd /home/davey/projects/taiyaku/web && pnpm typecheck && pnpm lint && pnpm test:coverage && pnpm build
```
and
```bash
cd /home/davey/projects/taiyaku && cargo fmt --all -- --check && cargo clippy --workspace --all-targets --all-features -- -D warnings && cargo clippy --workspace --all-targets -- -D warnings && cargo nextest run --workspace --all-features && cargo nextest run --workspace
```
Expected: ALL PASS; `web/dist/assets/` shows separate chunks for `App` (with `taiyaku-wasm` glue), `BookReader`, and `Config` instead of one monolithic `main-*.js`.

- [ ] **Step 5: Commit & record Track #1 before/after measurements**

```bash
git add web/src/routeChunks.ts web/src/Routes.tsx web/src/Library.tsx web/src/Series.tsx web/src/SeriesGrid.tsx web/tests/Routes.lazy.test.tsx
git commit -m "perf(web): code-split reader and admin routes with hover chunk preload"
```

After all 10 tasks pass, run the spec's measurement checklist (cold server start, warm server / cold browser, warm browser re-open, and manga page-turn median/p90 across CBZ, solid CBR, Dir, and multi-edition EPUB) to verify gains and decide whether Track #2 needs Approach C (chapter-chunked/virtualized ebook layout + Service Worker) before starting Track #3.
