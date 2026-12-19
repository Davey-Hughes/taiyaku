# iOS Side-by-Side Editions Design (Manga & EPUB)

**Date:** 2026-12-18
**Status:** Approved
**Location:** `clients/ios/` (`TaiyakuKit`)

---

## 1. Intent and Why

Taiyaku's web reader lets a reader view two editions of the same manga or book side-by-side (and read books in interlinear layout) while keeping them aligned via the server's sidecar and book-alignment data. The iOS app currently displays only one edition at a time in both [MangaReaderView.swift](../../../clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaReaderView.swift) and [BookReaderView.swift](../../../clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderView.swift), and EPUB edition switching jumps by rough percentage because iOS renders raw local `.epub` files without block or sentence alignment.

This design brings multi-edition reading to iOS — primarily for iPad (and wide landscape screens) — visually modeled on iOS's existing two-page view, with UX parity to web so someone using both web and iOS encounters no surprises.

Because long-term correctness matters more than a quick shim, the EPUB track moves Taiyaku server EPUBs onto the server's canonical `/api/works/{work}/book` block-and-sentence coordinate system across all three modes (`One edition`, `Compare editions`, and `Interlinear`). That eliminates position drift between modes and between web and iOS, gives `One edition` exact aligned edition switching, and avoids maintaining two diverging Taiyaku EPUB renderers.

---

## 2. Goals, Non-Goals, and Anti-Goals

### Goals

1. **Manga `Compare editions` (Track 1):**
   - Show two comic editions side-by-side in the same spine-seam layout as `Double Spread`, respecting RTL/LTR reading direction.
   - Keep the companion edition locked to the active edition via L0 sidecar alignment, showing an explicit gap placeholder (`"<label> has no page here."`) when the companion has no counterpart page.
   - Default companion to the next edition in list order, while allowing quick active↔companion swap and companion selection on 3+ edition works.
   - Work offline for downloaded Taiyaku editions by persisting sidecar alignments locally.
2. **EPUB `/book`-first engine with `One edition`, `Compare editions`, and `Interlinear` (Track 2):**
   - Render Taiyaku server EPUBs from `GET /api/works/{work}/book` in all three view modes (`One edition`, `Compare editions`, and `Interlinear` with `Hide translation`).
   - Lock `Compare editions` row-by-row so translated paragraphs never drift, in both `Scroll` and `Paged` modes, with double-tap sentence highlighting across columns.
   - Use exact 0-based server block indices for progress sync, checked position saves, mode toggling, and aligned edition switching.
   - Preserve existing single-edition iOS capabilities on Taiyaku EPUBs: `Aa` themes/fonts/margins/line spacing/alignment/transitions (`docs/contracts/book-appearance.json`), vertical Japanese and furigana (`docs/contracts/book-japanese.json`), TOC, in-book search, footnotes/internal links, figures, checked position saves, and end-of-volume handoff.
   - Cache `/book` JSON (with `ETag` / `If-None-Match` revalidation) and book images locally so downloaded Taiyaku EPUBs work offline in all three modes.
   - Keep `EPUBArchive` untouched for OPDS catalogs, local imported `.epub` files, and offline fallback when a downloaded Taiyaku EPUB has not yet cached `/book`.

### Non-Goals

- **3+ columns side-by-side** (deferred; strictly 2 editions for now).
- **Alignment editing / correction UI** (`PATCH` comic alignments, `PUT /api/works/{work}/book/pins`), **annotations/highlights**, **dictionary lookup**, and **read-aloud TTS** (future tracks enabled cleanly by Track 2's `/book` foundation).
- **Independent per-pane scrolling or independent per-pane zoom** in Compare mode.
- **Compare or Interlinear for OPDS / local single-edition imports** (only Taiyaku works with ≥ 2 editions of matching media kind offer them).
- **Server-side API changes** — `GET /api/works/{slug}`, `GET /api/works/{work}/book`, and `GET /api/works/{work}/{edition}/book/images/{index}` already exist with `ETag`, `image_version`, and `progress_revision` support.

### Anti-Goals

- **No silent wrong pages in Manga Compare:** When an alignment path exists and a slot is unpaired, never substitute a proportional guess — show the gap placeholder.
- **No drifting columns in EPUB Compare:** Never sync two unaligned `EPUBArchive` WebViews by percentage.
- **No companion progress writes:** Only the active edition owns reading progress, checked-save `knew` state, and completion marks (matching web).
- **No regressions to OPDS, local EPUBs, or single-edition manga/EPUB reading.**

---

## 3. Constraints and Existing Foundations

- **Platform & packages:** SwiftPM package `TaiyakuKit` under `clients/ios/Packages/TaiyakuKit/` (`CoreModels`, `TaiyakuAPI`, `Storage`, `ArchiveReader`, `ReaderEngine`, `AppUI`, `TaiyakuDesign`). Pure-Swift logic must stay unit-testable via `swift test` on macOS without a Simulator.
- **Shared contracts:** Must conform to existing contracts in `docs/contracts/`:
  - `book-appearance.json` (themes, fonts, typography ranges)
  - `book-japanese.json` (furigana and vertical Japanese rules)
  - `position-saves.json` & `progress-protocol.json` (checked position saves, `knew`, `end` observations, conflict offers)
  - `reading-direction.json` (comic direction hierarchy; EPUBs ignore comic reading direction)
- **Wide-screen threshold:** iOS already uses `BookThemeCSSGenerator.twoColumnMinWidth = 760.0` pt (covers iPad portrait/landscape and large iPhone landscape).
- **Security boundary for EPUB WebViews:** Scripts inside EPUBs never run and no network requests originate from WebView content. Track 2 generates all HTML locally from escaped `/book` JSON text and semantic `Mark`s, serving cached/authenticated images through a dedicated `WKURLSchemeHandler` (same isolation model as `EPUBURLSchemeHandler`).
- **Terminology:** Use "directory", never "folder", in UI text, docs, and new code.

---

## 4. Approaches Considered and Decisions

### Track 1 (Manga Compare)

| Approach | Summary | Verdict |
|---|---|---|
| **1. Extend `PageSlot` + `MangaPageCell` in-place** | Add a compare slot (`activePage`, `companionPage?`, `companionLabel`) inside `MangaReaderViewController`, backed by a second `PageProvider` and persisted sidecar alignments. | **Selected.** Reuses `Double Spread` spine-seam geometry, RTL/LTR ordering, unified pinch-zoom, filmstrip, and end-of-volume banner with zero scroll-sync fighting. |
| **2. Two coordinated `MangaReaderViewController`s** | Host two side-by-side collection views synced by a parent coordinator. | **Rejected.** Doubles paging/scroll state, fights over animated sync, and breaks seamless spine meeting and shared pinch-zoom. |

### Track 2 (EPUB Compare + Interlinear)

| Approach | Summary | Verdict |
|---|---|---|
| **A. Dual-engine** | Keep `EPUBArchive` for `One edition`; use `/api/works/{work}/book` only for `Compare` and `Interlinear`. | **Rejected.** Keeps lossy `slot ↔ bookProgress` percentage drift on every mode toggle and web↔iOS sync, leaves `One edition` edition switching unaligned, and forces maintaining two Taiyaku book renderers. |
| **B. `/book`-first for Taiyaku EPUBs** | Render Taiyaku server EPUBs from `/api/works/{work}/book` across all three modes (`One edition`, `Compare`, `Interlinear`), keeping `EPUBArchive` for OPDS, local imports, and uncached offline fallback. | **Selected.** One canonical block coordinate space across server, web, and iOS; zero drift on mode toggles or cross-device sync; exact aligned edition switching even in `One edition`; one Taiyaku book renderer ready for future notes/lookup/pins. Trades arbitrary publisher CSS on Taiyaku EPUBs for normalized semantic blocks+marks (matching web) and requires preserving TOC, search, vertical Japanese, and offline `/book` caching in Track 2. |
| **C. Two local `EPUBArchive` WebViews** | Sync two raw local EPUB WebViews by scroll percentage. | **Ruled out.** Raw EPUBs carry no paragraph or sentence alignment — columns drift continuously and Interlinear is impossible. |

### Delivery Split and Order

Because the two reader engines are independent, this design splits into two sequential implementation plans:
1. **Plan 1 — Manga Compare (`Compare editions`)**
2. **Plan 2 — EPUB `/book`-first Engine (`One edition`, `Compare editions`, `Interlinear`)**

---

## 5. Track 1: Manga `Compare editions`

### 5.1 Entry, Availability, and Viewport Fallback

- Add `.compare` (`"compare"`) to `PageLayoutMode` (`single`, `doubleSpread`, `vertical`, `compare`) in `CoreModels/ReaderPreferences.swift`.
- `MangaReaderView`'s layout menu shows `Compare editions` only when the volume has at least two comic editions (`mediaKind == .comic`).
- **Fallback without clobbering preference:** If the stored `layoutMode` is `.compare` and either (a) the opened volume has fewer than two comic editions, or (b) the reader viewport is compact-width portrait (narrower than `twoColumnMinWidth` / compact horizontal size class on iPhone portrait), the effective layout falls back to `.single` while preserving the saved `.compare` preference (matching web and the 2026-09-30 wide-screen decision). Rotating an iPhone to landscape (or resizing an iPad split-view pane wide enough) re-engages side-by-side automatically.
- Hide the `Double Spread` regroup breakpoints control (`regroupMenu`) when effective layout is `.compare`.

### 5.2 Visual Layout, Ordering, and Interaction

- Visually matches `Double Spread` (`MangaPageCell`): two halves meeting at the center seam on the dark canvas, sharing one unified `UIScrollView` pinch-to-zoom and double-tap zoom container.
- **Side placement (matching `web/src/Compared.tsx`):**
  - **RTL:** Companion on the left, Active on the right.
  - **LTR:** Active on the left, Companion on the right.
- **Page stepping:** Effective stepping is one active-edition page per slot (`0..<activePageCount`, matching web where `compare` uses `single` grouping). Turning forward/back advances the active edition by one page and updates the companion half to the aligned counterpart.
- **Double-wide scans:** If either edition's page for a slot is a landscape spread scan, it scales aspect-fit inside its half of the seam cell (matching web).
- **Edition labels:** When HUD chrome is visible, show a subtle label identifying each side's edition (aligned with RTL/LTR side order) so the reader always knows which side is which after a swap; hide the labels when chrome hides.
- **Filmstrip and page counter:** Reflect the active edition (`single` slots, `activePage + 1 / activeTotalPages`).

### 5.3 Companion Edition Selection and Swapping

- **Default companion:** Next comic edition in `editions` order after the active edition (wrapping around), matching web's `compareCompanion`.
- **Per-volume persistence:** Persist the last chosen companion edition key per `(sourceID, volumeID)` (shared convention with Track 2) so 3+ edition works remember the pair on reopen; if that edition is missing or equals the active edition, fall back to the next edition in list order.
- **HUD controls in `.compare` mode:**
  - The edition pill menu lets the reader:
    1. **Swap sides / editions** (active ↔ companion) in one action — flips which edition sits on the active side and transfers progress ownership to the newly active edition (resolving to the companion's displayed page if aligned, or nearest slot if on a gap).
    2. **Change active edition** (picking the current companion acts as a swap).
    3. **Change companion edition** (when 3+ comic editions exist).

### 5.4 Alignment Resolution and Gap Handling

- Extend `EditionMapper` with a dedicated compare-resolution result:
  ```swift
  public enum EditionPageCorrespondence: Sendable, Equatable {
      case aligned(pageIndex: Int)
      case gap
      case unaligned
  }
  ```
- Resolution rules given `(fromEdition, pageIndex, toEdition, detail)`:
  1. Expand slots for `fromEdition` and `toEdition` using `detail.work.reading` (respecting `spreads`).
  2. Resolve direct edge, inverted edge, or two-leg composition through `detail.hub` using `detail.alignments`.
  3. If an alignment path exists:
     - If the active page expands to a single slot and maps to a valid target slot → `.aligned(targetPage)`.
     - If the active page is a spread occupying two slots → take the first mapped slot (in reading order) that resolves; if neither resolves → `.gap`.
     - If the slot falls in an unpaired run or outside covered runs → `.gap`.
  4. If no alignment path exists between the two editions in `detail.alignments` → `.unaligned`.
- **Rendering in companion half:**
  - `.aligned(p)` → load page `p` from the companion `PageProvider`.
  - `.gap` → centered, non-error message matching web: `"\(companionLabel) has no page here."`
  - `.unaligned` → centered, non-error message: `"\(companionLabel) is not aligned with \(activeLabel)."` (never silently shows a guessed page).
- *(Existing `EditionMapper.targetPage(...)` keeps proportional fallback for single-edition manual switching when unaligned, so existing switch behavior does not regress.)*

### 5.5 Offline Support, Loading, and Progress Ownership

- **Persisting sidecar alignments:** Persist `TaiyakuWorkDetail`'s alignment graph (`hub`, `reading`, `alignments`, and edition slot geometry) per `(sourceID, volumeID)` in `Storage` alongside existing `PersistedEditionLayout` whenever work detail is fetched or downloaded. Delete on source removal or address/account change (matching existing cleanup rules).
- **Companion `PageProvider`:** Constructed via the existing `providerFactory(companionEdition)` so downloaded companion editions read from local CBZ archives and non-downloaded editions stream via `RemotePageProvider`.
- **Independent side loading and errors:** `MangaPageCell`'s existing per-side `PageSlotStatusState` already tracks left and right loading spinners and retryable errors independently. If the companion edition is unavailable offline (not downloaded) or fails to fetch, only the companion half displays an error/offline prompt with Retry; the active edition stays readable.
- **Prefetching:** Warm companion pages for the current active slot and adjacent active slots (ahead/behind in reading direction) alongside active-edition prefetching, matching web's `comparePrefetchTargets`.
- **Progress and checked saves:** Only the active edition emits `onProgressChange`, participates in `ReaderPositionGate` / `ServerPositionOffer` conflict resolution, and triggers `EndOfVolumeCoordinator`. Companion never writes position.

---

## 6. Track 2: EPUB `/book`-First Engine, `Compare editions`, and `Interlinear`

### 6.1 Engine Boundary and Fallback

- **Taiyaku server EPUB works** open in the new `/book`-backed reader engine across all three modes (`One edition`, `Compare editions`, `Interlinear`).
- **`EPUBArchive` stays intact** and handles:
  1. OPDS catalogs (Komga / Stump) and local imported `.epub` files.
  2. **Runtime fallback (agent call):** Online `/api/works/{work}/book` `403` (download-only accounts where `can_stream = false` while `/download` is permitted), `404` (older servers without `/book`), or `/book` fetch failures when a local/downloadable `.epub` is available fall back transparently to `EPUBArchive` (`One edition` only). The edition menu explains why `Compare editions` and `Interlinear` are unavailable (for example, account does not permit streaming, or server does not support book alignment).
  3. Offline fallback when opening a downloaded Taiyaku EPUB whose `/book` cache entry has not yet been pinned (e.g. downloaded prior to this feature or on a download-only account).
- Only editions with `mediaKind == .epub` appear in the book edition switcher and companion picker.
- **Offline per-edition gating (decided: 2b):** When offline, `Compare editions`, `Interlinear`, and edition switching only use editions explicitly downloaded (matching manga's per-edition offline model and downloaded/cloud badges). Even though a single pinned `/book` JSON contains text for all editions of the work, undownloaded editions remain unavailable offline. If the user is offline with only 1 downloaded EPUB edition and their saved preference is `Compare editions` or `Interlinear`, the effective mode falls back to `One edition` without erasing the preference, and the edition menu notes that another edition must be downloaded to compare offline.

### 6.2 Server API Client and Offline Cache

- **API client (`TaiyakuAPI`):**
  - `fetchBook(work: String, etag: String?) async throws -> TaiyakuBookFetchResult` calling `GET /api/works/{work}/book` with `If-None-Match` when cached, returning `.notModified` (HTTP 304) or `.document(TaiyakuBookDocument, etag: String?)`.
  - Decode the full `/api/works/{work}/book` schema matching `web/src/book.ts`:
    - `title`, `hub`
    - `editions[key]`: `label`, `language`, `page_progression_direction`, `blocks` (`text`, `heading`, `sentences: [[Int]]`, `line`, `marks`), `figures` (`before`, `image`, `alt`, `width`, `height`, `link`, `page`, `document`), `document_starts`, `image_version`, `progress_revision`
    - `alignments[key]`: `blocks: [[Int]]` (`[hubStart, hubEnd, edStart, edEnd]`), `sentences: [[Int]]`
  - Image endpoint helper: `GET /api/works/{work}/{edition}/book/images/{index}` with `?v={image_version}` when present.
- **Local cache and download pinning (`Storage` / `AppFileDirectories`, decided: 1a):**
  - Keep existing single-file `.epub` downloads (`DownloadManager`, `ZIPVerifier`, `AppFileDirectories.completedDownload`) intact so download-only accounts, background transfers, and `EPUBArchive` fallback keep working unchanged.
  - Store cached `/book` JSON + ETag + fetched image files keyed by `(sourceID, workSlug)` with **two retention tiers**:
    1. **Pinned (downloaded books):** As part of download completion for a Taiyaku EPUB edition (after the `.epub` transfer and ZIP verification finish), run a follow-up pinning step that fetches and pins `/api/works/{work}/book` JSON and downloads referenced book images for that downloaded edition into the download-backed store before marking the download `.completed`. If the server returns `403` (download-only account) or `404` (older server without `/book`), skip pinning cleanly and still complete the `.epub` download. Once a streaming account's download shows completed, offline `/book` reading (and offline Compare/Interlinear once 2+ editions are downloaded) is guaranteed ready. Pinned data is never evicted by Settings → Clear Cache, and is cleaned up when the volume's EPUB downloads are deleted or the source is edited/removed.
    2. **Streamed cache:** Cached in the evictable book cache directory (respecting `defaultEPUBCacheLimitBytes`, cleared by Settings → Clear Cache and source edit/removal).
  - **Open-time revalidation:** If a cached `/book` exists, render immediately from disk (zero loading flash) and revalidate with `If-None-Match` in the background when online. If HTTP 200 returns updated content (for example, new server pins or a refreshed file), write the new cache entry; apply it cleanly without losing the reader's active block (or on next open if mid-gesture — exact timing left to builder).

### 6.3 Pure-Swift Book Alignment & Document Logic (`TaiyakuKit`)

Port the pure alignment algorithms from `web/src/book.ts` into a pure-Swift module (testable under `swift test` on macOS and pinned against shared test vectors in `docs/contracts/`):

1. **`blockSpan(book, from, to, blockIndex) -> Range<Int>`:** Maps a block index from one edition to its counterpart block range in another (direct or composed through `book.hub`). Used for aligned edition switching in `One edition`.
2. **`alignedRows(book, primary, companion) -> [AlignedBookRow]`:** Produces minimal synchronized `[primaryRange, companionRange]` rows from start to end of both editions, closing whenever both reach the same hub block (matching `web/src/book.ts`'s `rows()` / `columns()`).
3. **`sentenceMap(book, from, to) -> [Range<Int>]` and `sentenceSpan(book, from, to, sentenceIndex) -> Range<Int>`:** Single-pass mapping of every sentence in `from` to its counterpart sentence range in `to`, composing through `book.hub` (matching `web/src/book.ts`). Used by `Interlinear` (including showing a shared translation once after the last source sentence that maps to it) and by `Compare` double-tap sentence highlight.
4. **TOC extraction:** Groups consecutive `heading == true` blocks into TOC entries with block indices (matching web's `Contents` panel).
5. **In-book search:** Case-insensitive substring search over the active edition's `blocks` (and optionally showing match context), returning `(blockIndex, utf16Range)` for highlighting and next/previous match stepping across all three modes.
6. **Progress math:** Character-count cumulative offsets across `blocks` for accurate chapter and book progress percentages in Scroll mode, and exact 0-based `blockIndex` for server `slot` sync.

### 6.4 View Modes, Layout, and `Aa` Settings Parity

- **Preferences (`BookReaderPreferences`):**
  - Add `editionViewMode: BookEditionViewMode` (`.oneEdition`, `.compare`, `.interlinear`; default `.oneEdition`).
  - Add `hideInterlinearTranslation: Bool` (default `false`).
  - Both persist across sessions; when opening a 1-edition or non-Taiyaku book, effective view mode falls back to `.oneEdition` without overwriting the stored preference.
- **Top HUD edition menu (matching web's book top bar):**
  - Single labelled menu exposing:
    - `One edition`
    - `Compare editions` (shown/enabled when ≥ 2 book editions exist and `/book` data is available)
    - `Interlinear` (shown/enabled when ≥ 2 book editions exist and `/book` data is available)
    - `Hide translation` toggle (visible when `Interlinear` is active)
  - Edition pickers & swap:
    - In `One edition`: pick active edition (jumps via `blockSpan` to exact aligned block and briefly highlights landed block(s), respecting Reduce Motion).
    - In `Compare editions`: when HUD chrome is visible, show a slim two-column header bar directly over the two columns naming each edition, with pickers to change either column and a one-tap swap button (matching web's compared columns bar, visible only with chrome).
    - In `Interlinear`: show active + companion edition pickers and a quick swap button inside the edition menu.
- **Responsive layout rules:**
  - **`One edition`:** Single column, or two columns on viewports ≥ `760 pt` when `Paged` + `Two Columns on Wide Screens` are on (identical to today). Supports vertical Japanese when `writingDirection` resolves vertical (`docs/contracts/book-japanese.json`).
  - **`Compare editions`:**
    - Wide viewports (`>= 760 pt`, i.e. iPad portrait/landscape and large iPhone landscape): 2 equal-width columns laid out **row-by-row** (`AlignedBookRow`), so paired passages start on the same horizontal baseline and never drift.
    - Narrow viewports (`< 760 pt`, i.e. iPhone portrait): stacks each aligned row vertically (active passage followed by companion passage with a subtle visual separator), matching web.
    - Works in both `Scroll` and `Paged` modes (with Slide / Fade / Instant transitions).
    - Forces horizontal writing direction (never vertical, matching web) and disables `Two Columns on Wide Screens` in `Aa` with a brief explanation (`"Not available while comparing editions"`).
  - **`Interlinear`:**
    - Single column at every viewport width (works equally well on iPhone portrait and iPad).
    - Under each sentence (or group of sentences sharing one translation, shown once after the last sentence in the group — matching web), renders the companion edition's aligned sentence(s) in a dimmed secondary style.
    - When `Hide translation` is on, each translation renders as a tappable muted bar; tapping reveals that translation in place (tapping again hides it) without affecting other bars.
    - Works in both `Scroll` and `Paged` modes. Forces horizontal writing direction and disables `Two Columns on Wide Screens` in `Aa`.
- **`Aa` Settings integration:**
  - Applies all existing `BookThemeCSSGenerator` themes (`docs/contracts/book-appearance.json`), fonts, font size, line spacing, margins, justification, and page transitions to the `/book` HTML renderer.
  - **Furigana toggle:** Visible whenever *any shown edition* is Japanese (active or companion, matching `docs/contracts/book-japanese.json`), toggling `<rt>` display across all shown text.
  - **Writing direction control:** Visible only in `One edition` when the active edition is Japanese (hidden or disabled with note in `Compare` and `Interlinear`, matching web).
  - **Reset:** Resets `Aa` typography/theme controls while leaving `editionViewMode` and chosen editions untouched (matching web).

### 6.5 Rich Text, Media, and Interactive Behaviors

- **HTML generation & sandboxing:** Render escaped `Block.text` with UTF-16 `Mark` ranges (`italic`, `bold`, `sup`, `sub`, `ruby`, `link`, `image`) and `Block.line` verse numbers in the margin. Wrap each sentence (`Block.sentences`) in a lightweight `<span data-ed="..." data-s="...">` so sentence tapping and interlinear interleaving have exact targets.
- **Double-tap sentence highlight in `Compare editions`:** Double-tapping a sentence in either column highlights that sentence and its `sentenceSpan` counterpart(s) in the other column (using a subtle theme-aware tint). Tapping elsewhere, swapping editions, or leaving `Compare` clears the highlight (matching web). Single-tap outer-third page turns in `Paged` mode respect the double-tap disambiguation window in `Compare` so double-tapping a sentence near the edge does not accidentally turn the page (matching web's `TAP_MS` rule).
- **Figures and images:**
  - Served into `WKWebView` via a custom `WKURLSchemeHandler` reading from the local book image cache (fetching & caching on demand when online, showing a clean broken/offline placeholder if unavailable offline).
  - Full-page figures (`figure.page == true`) center cleanly on their own page in `One edition` `Paged` mode (matching web).
  - Tapping a non-linked figure opens a simple full-screen image viewer sheet; tapping a linked figure follows its link.
- **Links and footnotes:**
  - `link.note == true`: opens a compact footnote popup sheet showing the target block(s) with a **Go to note** action (matching web).
  - Internal `link.block`: jumps to that block and displays a transient **Back** pill to return to the previous block.
  - External `link.url`: opens in `SFSafariViewController` / system browser (same as existing `BookReaderView`).

### 6.6 Position Anchoring, Progress Sync, and Checked Saves

- **Canonical anchor:** Every mode tracks `(activeEditionKey, blockIndex, charOffsetInBlock)`.
- **Mode switches, resizes, and font changes:** Re-anchor to `(blockIndex, charOffsetInBlock)` so switching between `One edition`, `Compare editions`, and `Interlinear` — or rotating the iPad / changing font size — lands on the exact same sentence without drifting.
- **Server progress sync & checked saves:**
  - `PUT /api/works/{work}/progress` writes `activeEditionKey` with `slot = blockIndex` (exact server block index — no percentage rounding!) and uses `edition.progress_revision` for `end` observations (`kind: "epub"`).
  - Active edition alone owns progress writes, `ReaderPositionGate`, `ServerPositionOffer` conflict prompts, and `EndOfVolumeCoordinator`.
  - When a server position arrives for a book edition (`GET /api/works/{work}/progress` or `409` conflict), `BookLocator` carries the exact `blockIndex` alongside `bookProgress` so reopening or accepting a conflict offer lands on the exact block.

---

## 7. Shared Cross-Track Pieces

1. **Companion Edition Store:** Small persistence helper in `Storage` storing `lastCompanionEditionKey` per `(sourceID, volumeID)`, shared by both Manga Compare and EPUB Compare/Interlinear.
2. **Shared Alignment Contract (recommended for Track 2):** Add a compact JSON test contract in `docs/contracts/` (e.g. `book-alignment-layout.json`) exercising `rows()`, `blockSpan()`, and `sentenceMap()` (including hub composition, 1:N / N:1 links, empty/gap sides, and shared interlinear translations) loaded by both `web/tests/` and `TaiyakuKitTests` so Swift and TypeScript cannot silently diverge.

---

## 8. Left to the Builder

- Exact Swift file and type organization across `CoreModels`, `TaiyakuAPI`, `Storage`, `ReaderEngine`, and `AppUI`.
- Exact SQLite migration numbering and table/column DDL for persisted sidecar alignments, book cache metadata, and companion preferences.
- HTML/CSS class naming, JS bridge message shapes, and paged-column pagination/re-anchoring script details inside `WKWebView` (following existing `BookWebView` / `BookThemeCSSGenerator` patterns).
- Optional iPad hardware keyboard shortcut for quick active↔companion swap (must not conflict with existing `Space` = page forward in manga).
- Exact Dynamic Type wrapping/truncation layout for the HUD edition controls and compared column header bar (following `clients/ios/README.md` Liquid Glass conventions).
- Exact unit-test and Simulator verification plan (including hand-mutation checks per `AGENTS.md`).
