# Track #1 Design: Reader Hot-Path Speed & Caching

**Date:** 2026-12-04
**Status:** Ready for approval (builder check completed and resolved)
**Roadmap Context:** Track #1 of 3 for fast/instant manga and ebook loading:
1. **Track #1 (this doc):** Core hot-path code improvements & caching across backend and frontend.
2. **Track #2 (follow-up):** Streaming / progressive initial page load — keeping Approach C (chapter-chunked/virtualized ebook layout + Service Worker) in reserve if Track #1 measurements still leave cold ebooks slower than acceptable.
3. **Track #3 (follow-up):** Zero-impact lazy post-load pre-loading (Continue row → next book/manga in series → debounced hover), built on the `?v=` immutable cache and priority decode queue established here.

---

## Intent & Why

Opening any work—manga (CBZ, CBR, directory) or ebook (EPUB)—currently feels slower than acceptable on first open. Codebase profiling and inspection show that latency is compounded at every layer:
- **Frontend manga open** runs a 4-step serial waterfall (`sidecar` → WASM fetch/init + 2nd JSON parse → `progress` → `notes`) before requesting page 1, and re-walks the WASM resolver for every slot on every render.
- **Frontend ebook open** eagerly fetches every illustration in the book without `loading="lazy"` (O332) and performs redundant synchronous full-book layout/render passes in `useLayoutEffect`.
- **Backend page serving** re-opens, parses, and natural-sorts the entire archive/directory on every page request (and decodes solid RAR5 from entry 0 twice per page, O380), acquires a single global SQLite `Mutex<Connection>` and writes an `UPDATE session` transaction on every cookie request (O42), and funnels active reading pages and background thumbnails through an unprioritized 2-permit decode queue (`GENERATION_LIMIT`).
- **Backend caching & transport** send multi-MB JSON uncompressed, send `private, no-store` on `sidecar` and `book` (defeating ETag reuse), omit `?v=` immutable caching on pages/tiles/book images despite `serve_page` already supporting it for covers, and drop parsed/aligned ebook state on server restart (O298) or when exceeding 32 entries (full-cache wipe).

Eliminating these hot-path bottlenecks directly cuts cold and warm first-open time for every reader format and establishes the zero-RTT caching and request-priority primitives Tracks #2 and #3 depend on.

---

## Goals, Non-Goals, and Anti-Goals

### Goals
- Measurably slash **cold first-open** and **warm re-open** latency for manga (CBZ, CBR, Dir) and ebooks (single- and multi-edition EPUB).
- Eliminate redundant per-page archive parsing/sorting and per-request SQLite write contention.
- Ensure active visible reading pages always preempt background thumbnails, covers, and future preloads on the decode/resize queue.
- Make warm/pre-loaded manga pages, filmstrip tiles, and ebook images 0-RTT browser cache hits using the codebase's existing `?v=` `immutable` invariant.
- Persist parsed/aligned ebook state across server restarts under the existing `--cache-max` disk budget.
- Keep Track #1 clean and shippable as independent slices with clear before/after measurements.

### Non-Goals
- **Ebook chapter streaming / virtualized pagination / Service Worker** (Approach C / Track #2): intentionally deferred until Track #1 is measured, to avoid coupling high-risk CSS multi-column and cross-edition DP alignment rewrites with straightforward hot-path wins.
- **Lazy library/hover pre-loading & "next in series"** (Track #3): deferred until Track #1's cache and priority primitives are in place.
- **Adding TLS or `h2c` to `taiyaku-serve`**: TLS terminates at the reverse proxy (`lib.rs:151`), and browsers do not use HTTP/2 over cleartext TCP (`h2c`), so `h2` in `taiyaku-serve` adds complexity without browser benefit.
- **Removing or rewriting `@fontsource` imports in `styles/tokens.css`**: `web/tests/styles/tokens.css.test.ts` asserts those imports, browsers only download needed unicode-range subsets, `/assets/*` is already `immutable`, and HTTP compression shrinks the CSS declarations dramatically.

### Anti-Goals (Failure Modes to Avoid)
- **Stale-book or access-control regressions:** Never emit `public` on user-gated content; never emit `immutable` unless `?v=` matches the exact served bytes and format version (`routes.rs:386-396`); never delay cookie session logout/revocation (sessions must still be verified against SQLite on every authenticated request).
- **Unbounded disk or RAM growth:** Every new disk cache subdirectory must be swept by `cache_sweep.rs` under `--cache-max` (default 10 GiB); every new in-memory cache must have an explicit cap and LRU eviction (no full-cache wipes).
- **Regressing Chrome's decoded-bitmap cache:** Per `docs/notes.md:8010-8070`, do not widen decoded `new Image().decode()` manga prefetch windows (`ahead: 1, behind: 1` stays intact).
- **Slowing initial library load:** Route splitting and startup changes must not regress library first paint or break `<Activity>` hidden-page preservation.

---

## Codebase Constraints

- **Rust workspace (`Cargo.toml`):** MSRV `1.91`, `unsafe_code = "forbid"`, `deny.toml` checks advisories (`all-features = true`, `unsound = "all"`).
- **SQLite tests (`taiyaku-library`):** Tests use `Library::open_in_memory()` (`path: None`), so any read-connection pool must fall back to `self.conn()` when `path.is_none()`, and every new connection must run `Library::configure` (registering `walk_reaches`) and use `BEGIN DEFERRED` / read-only transactions for reads.
- **Sidecar contract (`2026-07-30-reader-design.md:252`, `routes.rs:439, 868, 2226`):** `GET /api/works/{work}` returns verbatim `taiyaku_core::Sidecar` JSON and its `ETag` (`sidecar_etag`) is validated by `PATCH /api/works/{work}/alignments` via `If-Match`. Do not diverge `GET /api/works/{work}` or `sidecar_etag` from pure `Sidecar`.
- **JXL `Vary: Accept` (`routes.rs:960`):** `get_page` negotiates JXL via `Accept` and emits `Vary: Accept`. Browser caches key on `(URL, Accept)`, so `fetch()` (which sends `Accept: */*`) does not share cache entries with `<img src>` (which sends an image `Accept` header).
- **Sidecar & book freshness (`routes.rs:410-413`):** `PATCH /alignments` mutates sidecars and `PUT /book/pins` mutates books, so `get_sidecar` and `get_book` must stay `private, no-cache` + `ETag` (always revalidated, never `immutable`).
- **CSP (`routes.rs:3499`):** `font-src 'self' data:`; all Vite bundle outputs must remain compatible with existing security headers.
- **Hidden page lifecycle (`Routes.tsx:269-282`, `keptPage.ts`):** Reader routes sit alongside a hidden `<Activity mode="hidden">` library/series page; lazy-loading reader routes must keep the `.reader-route` black ground and `ReaderDrawn` callback timing intact.

---

## Approaches Considered

1. **Approach A — Lean Quick Wins (no new server caches or disk persistence):**
   Parallelize frontend manga startup, memoize WASM calls, lazy-load ebook images, fix `BookReader` double layout, add HTTP JSON compression, fix `no-store` → `no-cache` + ETag, buffer EPUB `File`, and throttle SQLite session writes.
   - *Tradeoff:* Lowest risk and smallest diff, but leaves the biggest cold-open server costs untouched: per-page archive re-open/sort, solid RAR5 re-decode (O380), post-restart EPUB parse/align (O298), `GENERATION_LIMIT` starvation, and `304` RTTs on cached pages.
2. **Approach B — Full Hot-Path + Caching Foundation *(Picked)*:**
   Everything in A, plus archive index & solid-RAR5 caching, priority + cancellation on `GENERATION_LIMIT`, `?v=` `immutable` URLs across pages/tiles/book images, persistent LRU ebook disk cache + pre-serialized responses, SQLite read pool, and route code-splitting.
   - *Tradeoff:* Larger project best shipped as 5 clean sequential slices, adding content-hashed/mtime-keyed caches under the existing cache root & sweeper. Keeps the `/book` JSON schema intact so Track #2 stays decoupled.
   - *Why picked:* Attacks every measurable first-open bottleneck for both manga and ebooks now, fits existing `?v=` and cache-sweeper invariants cleanly, and builds the exact caching and priority primitives Track #3 needs.
3. **Approach C — Pull Ebook Streaming & Service Worker into Track #1 *(Kept in mind as Track #2 follow-up)*:**
   Everything in B, plus chapter-chunked `/book` streaming, virtualized ebook pagination, and a browser Service Worker cache upfront.
   - *Tradeoff:* Highest ceiling for huge cold multi-edition ebooks, but couples high-risk layout/pagination/alignment redesign with straightforward hot-path wins. Explicitly retained as the follow-up path if Track #1 measurements aren't fast enough on ebooks.

---

## Design

Track #1 is structured as **5 cohesive, independently shippable slices**. Each slice is testable on its own and moves first-open latency downward without requiring the others to land in one PR.

### Slice 1: Backend Archive Index & Solid-RAR5 Fast Path (`taiyaku-read`, `taiyaku-serve`)

**Problem today:** Every `LocalLibrary::page` re-opens the file, parses the ZIP central directory (or recursively walks a directory, or runs two full libarchive passes on RAR), and natural-sorts all page names (`taiyaku-read/src/pages.rs:426-442, 580-607`, `rar/libarchive.rs:71-96`). `read_book` also opens EPUB ZIPs with an unbuffered `File` (`taiyaku-read/src/book.rs:204`).

**Design:**
1. **Bounded in-memory archive index cache** (in `taiyaku-read` or `taiyaku-serve`'s `LocalLibrary`, keyed by canonical path + file `(mtime, len)` — or `(sha256, path)` where already known from the sidecar):
   - **ZIP/CBZ:** Cache the natural-sorted page list mapping `page_index -> archive_entry_index` (or entry name) alongside a bounded pool/LRU of open `ZipArchive` index metadata (or re-open `File` + seek directly by cached entry offset/index without re-parsing the central directory and without re-sorting every entry).
   - **Directory:** Cache the natural-sorted `Vec<PathBuf>` keyed by root + subdirectory mtimes (re-validated by stat'ing the cached directory set, or invalidated on rescan/mtime mismatch so nested changes are never stale).
   - **EPUB (`taiyaku-read/src/book.rs:204`):** Wrap `File` in `BufReader::with_capacity(64 * 1024, file)` before passing to `ZipArchive::new`.
2. **Solid RAR5 disk-cache unpack (resolves O380):**
   - Detect solid RAR (or cache any RAR archive whose per-page read requires sequential replay from entry 0).
   - On first page read of a solid RAR member, use a per-`sha256` singleflight gate (matching `book.rs`'s `OnceLock` pattern) to stream-unpack its image pages in a **single sequential libarchive pass** into `<cache_root>/rar/<sha256>/<offset>.<ext>` (staged atomically via temp file + rename so partial unpacks are never served, and touching mtime on hit per `USE_REFRESH_AFTER`).
   - Subsequent page reads for that RAR member serve directly from `<cache_root>/rar/<sha256>/<offset>` in O(1) disk read, avoiding both libarchive passes and full solid-block re-decoding.
   - Register `rar/` in `cache_sweep.rs` so unpacked RAR pages share the `--cache-max` LRU disk cap (evicted cleanly by mtime and transparently re-unpacked if needed).

   > *2026-12-05: built, then withdrawn by the owner the same day; O380 stays open on its ruling of 2026-11-20 (`docs/notes.md`, "The reader hot path: O42, O122, O298 and O332 (2026-12-05)").*

### Slice 2: Decode Queue Priority, Cancellation & `fits_within` Cache (`taiyaku-serve`)

**Problem today:** `GENERATION_LIMIT` (`cover.rs:499-509`, `limit.rs:19-66`) is an unprioritized 2-permit semaphore shared by active reading pages (`?w=`), covers, filmstrip tiles, and JXL transcodes. Queued requests hold raw page bytes in RAM (`cover.rs:405-412`), disconnected clients still run full decodes, and `?w=` hits that already `fits_within` are uncached.

**Design:**
1. **Priority permit queue (3 tiers):** Replace the FIFO `Mutex+Condvar` queue in `limit.rs` with an async-aware priority permit pool preserving the existing 2-permit decode concurrency cap (or configurable cap):
   - **Priority 0 (`Active`):** Active reader page fetches (`get_page`, `get_book_image`, `opds::stream_page`), including in-reader `new Image()` prefetch (capped at 3 concurrent by `prefetchQueue`).
   - **Priority 1 (`Prefetch`):** Requests explicitly tagged low-priority via an `X-Taiyaku-Priority: low` header (or RFC 9218 `Priority` header with `u >= 5` if forwarded by a reverse proxy). Reserved primarily for Track #3's out-of-reader pre-warming; the server must **not** add `Vary: X-Taiyaku-Priority`.

     > *2026-12-05, as built: the server reads `X-Taiyaku-Priority` alone. A browser sets the RFC 9218 `Priority` header by its own reckoning, on pages on screen too, so reading it could put a visible page in the `Prefetch` lane.*

   - **Priority 2 (`Background`):** Filmstrip tiles (`get_thumb` non-cover), library covers, OPDS covers.
   *(Design call: keep in-reader `prefetchQueue` on plain `new Image()` with `img.fetchPriority = 'low'` rather than switching it to `fetch()` or adding `?prefetch=1`. Adding a query param splits browser HTTP and decoded-bitmap caches; using `fetch()` breaks `Vary: Accept` cache sharing with `<img src>` for JXL negotiation; and Blob/ObjectURL caching risks the Chrome bitmap-eviction regression in `docs/notes.md:8061`. Putting filmstrip tiles and covers in Tier 2 eliminates the real decode-queue starvation without risking cache splits.)*
2. **Waiter cancellation on client disconnect:** Acquire the permit on the async side *before* spawning the blocking decode (or pass a cancellation token checked before acquiring/decoding). If the client drops the HTTP request while queued, drop its waiter immediately without consuming a permit or decoding the image.
3. **Avoid holding raw bytes while queued:** For cold `?w=` misses, check `fits_within` cache first; if a resize is needed, acquire the decode permit before reading/holding the full raw page buffer in memory (or release raw bytes if a page must wait).

   > *2026-12-05, as built: an Active or Prefetch page is fetched before any permit and waits for one only to resize it, per closed O111; a Background cover takes its permit before its fetch.*
4. **`fits_within` / dimension cache:** Maintain a small bounded in-memory LRU mapping `(sha256, offset) -> (width, height)` populated whenever an image header is sniffed or decoded. When `get_page?w=<edge>` arrives and `(width, height)` is known to fit within `<edge>`, skip the `GENERATION_LIMIT` queue and header-sniffing step and serve the original page bytes directly from Slice 1's fast path.

### Slice 3: SQLite Read Concurrency & Throttled Session Writes (`taiyaku-library`, `taiyaku-serve`)

**Problem today:** Every cookie-authenticated HTTP request spawns a blocking task, locks the single SQLite `Mutex<Connection>` (`O42`), executes `SELECT` + `UPDATE session` write (`account.rs:472-511`), and appends `Set-Cookie` (`auth.rs:513-523`). Restricted users do a second SQLite trip per request (`view.rs:488-500`).

**Design:**
1. **Throttle session expiry sliding:**
   - Extend `session_owner`'s `SELECT` to return `s.last_seen` (or `s.last_seen < datetime('now', '-15 minutes')`).
   - Only run the best-effort `UPDATE session SET last_seen = ..., expires = ...` AND only emit the refreshed `Set-Cookie` header when the session has not been refreshed within the throttle window (default call: **15 minutes**, vs. the 30-day session lifetime).
   - Every authenticated request still validates the token against SQLite, so logout, account deletion, and permission changes take effect immediately.
2. **File-backed SQLite read pool (resolves O42):**
   - In `taiyaku-library::Library`, add a bounded pool of read connections (e.g. 4–8 connections) opened on demand for file-backed DBs (`path.is_some()`), configured with `Library::configure` (including `walk_reaches` and `busy_timeout`), and operating in `DEFERRED` / `query_only = ON` mode alongside the existing WAL journal mode.
   - For `:memory:` DBs (`path.is_none()`), fall back transparently to `self.conn()`, keeping all existing in-memory tests working unchanged.
   - Route read-only library/auth/browse/progress-get/notes-get/access-check queries through the read pool; keep mutations (progress save, notes write, session slide/login/logout, scans) on the serialized writer connection.
3. **Avoid async-worker blocking on sidecar locks (O122):** Ensure `work.sidecar()` / work-lock reads in hot routes do not block Tokio async worker threads.

### Slice 4: HTTP Compression, Caching Headers, `?v=` Immutable URLs & Persistent Ebook Cache (`taiyaku-serve`)

**Problem today:** Multi-MB `get_book` and `get_sidecar` JSON goes uncompressed; `per_reader_by_default` forces `no-store` on `get_sidecar` (blocking its existing ETag) and `get_book` (which has no ETag); `get_sidecar` serializes JSON twice; `get_thumb` tiles have no ETag; pages/tiles/book images don't use `?v=` `immutable`; and `book.rs` keeps parsed/aligned books in memory only (O298), wipes the whole cache at 32 entries, and rebuilds `serde_json::Value` from scratch on every hit.

**Design:**
1. **HTTP Response Compression:**
   - Enable `tower-http` `compression-gzip` and `compression-br` (or `zstd`) in `taiyaku-serve` as an outer middleware layer on compressible MIME types (`application/json`, `text/*`, `application/javascript`, `image/svg+xml`, OPDS XML). Skip already-compressed binary payloads (`image/jpeg`, `image/png`, `image/webp`, `image/jxl`, CBZ/CBR/EPUB downloads, `woff2`).
2. **Fix `get_sidecar`, `get_book`, and `get_thumb` validators & cache headers:**
   - `get_sidecar`: Serialize `to_json()` **once** (not twice), emit `Cache-Control: private, no-cache` + `ETag` so browsers store the body and get `304 Not Modified` on revisit while still seeing `PATCH /alignments` immediately.
   - `get_book`: Compute a strong `ETag` from `(visible edition sha256s + book format version + pins hash + character-data stamp + language/edition order)` and emit `Cache-Control: private, no-cache` + `ETag` (seeing `PUT /book/pins` immediately).
   - `get_thumb` (filmstrip tiles): Always emit a strong `ETag` (`page_etag` / tile tag) and `PAGE_CACHE_CONTROL` (or `COVER_CACHE_CONTROL` when `?v=` matches, below).
3. **Extend `?v=` `immutable` caching to pages, tiles, and book images:**
   - Follow the exact invariant already in `routes.rs:386-396, 1012-1016`: when a request carries `?v=<token>` matching the server's expected version token for those exact bytes + rendering format version, respond with `COVER_CACHE_CONTROL` (`private, max-age=31536000, immutable`) on both `200` and `304`; any missing or mismatched `?v=` falls back safely to `PAGE_CACHE_CONTROL` (`private, no-cache`).
   - **How the frontend learns `v` without duplicating server format constants or breaking `taiyaku.json` *(Design call)*:**
     - **Manga pages & filmstrip tiles:** Keep `GET /api/works/{work}` body and `sidecar_etag` **100% verbatim `taiyaku_core::Sidecar`** (preserving `PATCH /alignments` `If-Match` untouched). Deliver the tiny server format-version stamps (`assetVersions: { page, tile, jxl }`) on `GET /api/me` (already fetched once per tab in `Gate.tsx`). The frontend computes per-page and per-tile `?v=` tokens from `(member.sha256, offset)`—already present in `Sidecar.editions.<key>.members[]`—combined with `assetVersions`, matching `cover::cover_version` / tile version formatting. If a long-lived tab ever presents a stale `v` after a server upgrade, `serve_page` / `get_thumb` detects the mismatch and safely answers with the new bytes and `PAGE_CACHE_CONTROL` (`private, no-cache`) until the next reload refreshes `/api/me`.
     - **Ebook images:** `GET /api/works/{work}/book` has no verbatim-sidecar / `If-Match` contract, so add an additive per-edition `imageVersion` (incorporating edition `sha256` and book-image format version, also folded into `get_book`'s new `ETag`). Because `get_sidecar` and `get_book` revalidate (`private, no-cache`), replaced files or bumped format versions immediately produce new `?v=` URLs while unchanged assets hit browser disk cache at **0 RTT**.
     - For `get_page` with JXL content negotiation (`Vary: Accept`), `v` remains safe because `Vary: Accept` scopes browser cache entries by client `Accept` header (and `v` includes `JXL_JPEG_VERSION`).
4. **Persistent LRU Ebook Cache & Cached Serialization (resolves O298):**
   - Replace the two `KEPT = 32` full-wipe `HashMap`s in `book.rs` with bounded LRU caches (keep singleflight `OnceLock`/coalescing for cold concurrent opens).
   - Persist parsed `ReadBook` (keyed by `(sha256, BOOK_PARSE_VERSION)`) and aligned `Found` (keyed by `(a_sha, b_sha, pins_hash, BOOK_ALIGN_VERSION)`) as compressed files under `<cache_root>/books/`, staged atomically and swept by `cache_sweep.rs` under `--cache-max`.
   - Cache the serialized JSON bytes (or pre-compressed response payload) for `get_book` keyed by its `ETag` in a small bounded in-memory LRU (e.g. 8–16 entries) so warm hits and concurrent opens skip reconstructing `serde_json::Value` from scratch.

   > *2026-12-05, as built: this resolves O298's restart half only; a pin still sends the whole book again, so O298 is narrowed. One version, `BOOK_CACHE_VERSION`, names read books, alignments and book images alike, which O781 records.*

### Slice 5: Frontend Reader Startup, Memoization, Ebook Layout & Bundle Split (`web/src/`)

**Problem today:** Manga startup runs 4 steps serially (`startup.ts:109-145`) and calls WASM `slotAt`/`credits`/`groups` on every render (`App.tsx:1993-2060`); ebook reader eagerly fetches every image (O332) and runs double synchronous layout/renders (`BookReader.tsx:1290-1368, 1480-1496`); and all routes + WASM glue live in one upfront JS bundle.

**Design:**
1. **Parallelize manga startup (`startup.ts`, `App.tsx`):**
   - On entering `/read/:work`, fire in parallel:
     1. `GET /api/works/:slug` (sidecar)
     2. `ensureWasmInit()` (fetches/compiles `taiyaku_wasm_bg.wasm` once per tab in parallel with network I/O)
     3. `progressSavedWithin(2000)` → `GET /api/works/:slug/progress`
     4. `GET /api/works/:slug/notes` — **non-blocking** (mirroring `BookReader`'s `useBookNotes` pattern: render the first page as soon as sidecar + WASM + progress settle, and hydrate notes when they arrive; failure remains tolerated).
   - Wait on `sidecar` + `ensureWasmInit()` to construct `WasmSidecar.fromJson(json)` and combine with `progress` to compute the initial page and mount `<PageView>` immediately.
   - Update `web/tests/startup.test.ts` to assert concurrent launch and non-blocking notes behavior.
2. **Memoize per-render WASM calls (`App.tsx:1993-2060`):**
   - Wrap `allSlots(resolver, shown.edition)`, `resolver.credits()`, and `groups(...)` in `useMemo` keyed on `(resolver, edition, mode/layout inputs)` so pointer moves, chrome toggles, and clock ticks stop crossing the WASM boundary hundreds of times per render.
3. **Ebook open wins (`BookReader.tsx`, `BookRuns.tsx`):**
   - Add `loading="lazy"` and `decoding="async"` to all book `<Figures>` and inline `BookRuns` `<img>` elements (resolves **O332**).

     > *2026-12-05, as built: lazy in the scrolled layouts only; the paged book stays eager, so O332 is narrowed, not resolved.*
   - Collapse the synchronous double-layout/render sequence in `BookReader.tsx:1290-1368` and `:1480-1496`: compute initial `top` and `pages` without triggering redundant relayout commits on first open, and batch layout-toggle updates (matching `resizeText` at `:1378-1388`).
4. **Wire `?v=` & browser `fetchPriority` (`api.ts`, `book.ts`, `modules/prefetch.ts`):**
   - Append the computed `?v=` token (from `Sidecar` member `sha256` + `/api/me`'s `assetVersions` for manga pages/tiles, and `imageVersion` for book images) to page, tile, and book image URLs when present.
   - Set `img.fetchPriority = 'low'` on `prefetchQueue` (`decodeTo` for prefetch) and `img.fetchPriority = 'high'` on active visible `<PageView>` images, keeping URLs identical so browser HTTP and decoded-bitmap caches stay 100% shared.
5. **Route code-splitting (`Routes.tsx`, `vite.config.ts`):**
   - Split `App` (manga reader + `taiyaku-wasm` glue), `BookReader`, and admin/settings views (`Config`, `Users`, `Proposals`, etc.) via `React.lazy` + `<Suspense>`.
   - Preserve `<Activity mode="hidden">` for the background library/series page, keep `.reader-route`'s black fallback surface during chunk load, and keep `ReaderDrawn` callback timing intact.
   - Kick off non-blocking dynamic import prefetch of the target reader chunk on pointer-enter/focus of work cards (tiny JS-only module preload, zero server data fetch) so clicking a manga or ebook from the library doesn't pay a chunk-download RTT.

   > *2026-12-05, as built: `ChunkFailed.tsx` was added for a chunk that fails to load, and `Search` stays in the main bundle.*

---

## Measurement & Decision Gate (Before Track #2 / Approach C)

To verify Track #1's impact and decide whether Approach C (ebook chapter streaming / virtualization + Service Worker) is still needed, measure before and after on representative corpus items (CBZ, solid CBR, directory work, and a large multi-edition EPUB):
- **Cold server start → first visible page/text** (time from navigation click / route load to `onDrawn()`).
- **Warm server, cold browser → first visible page/text** (first open in fresh browser cache).
- **Warm browser re-open → first visible page/text** (verifying 0-RTT `?v=` hits and `304` metadata).
- **Page turn latency (median & p90)** on manga (verifying Chrome bitmap cache doesn't regress from `docs/notes.md`'s 4 ms median).

---

## What's Left to the Builder

- Exact LRU data structure/crate choice (either a small audited crate passing `deny.toml` + `unsafe_code = "forbid"` or a minimal internal LRU) and default entry caps (e.g., archive index cache ~64–128 entries, `fits_within` cache ~4096 entries, serialized book response cache ~8–16 entries).
- Exact SQLite read-pool size (recommended 4–8 connections) and implementation (simple `Mutex<Vec<Connection>>` checkout guard vs. small pool crate).
- Exact on-disk format for `<cache_root>/books/` (e.g., compressed JSON or `serde` binary format with an explicit `BOOK_CACHE_FORMAT_VERSION` header) and how `rar/` + `books/` entries are parsed/validated by `cache_sweep.rs`.
- Exact RFC 9218 `Priority` header parsing (if enabled opportunistically alongside `X-Taiyaku-Priority: low` for Slice 2's Tier 1 queue).
- Exact Vite chunk boundaries and `<Suspense>` fallback component structure, provided `<Activity>` and `ReaderDrawn` invariants hold.
- Exact slice/PR ordering during `writing-plans` (Slices 1–5 are independent except Slice 5's `?v=` wiring depends on Slice 4's server version tokens, and Slice 5's priority hint depends on Slice 2).
