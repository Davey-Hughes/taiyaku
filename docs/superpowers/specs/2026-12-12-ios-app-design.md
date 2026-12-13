# Taiyaku iOS App Design (v1: Manga Reader)

Date: 2026-12-12
Status: Ready for approval (builder check complete)
Location: `clients/ios/` (in this monorepo, alongside `web/` and future `clients/android/`)

---

## 1. Intent and Why

Build a native iOS (iPhone and iPad) manga/comic and ebook reader that combines:
1. **Panels-grade manga reading** — smooth 120Hz page turns, crisp high-resolution rendering, natural zoom/pan, and 2-page spread reading with regroup-page (shift pairing by 1 page).
2. **Taiyaku web's library UI** — cover-first series grids, a Continue Reading row, and Series → Volume views, even when browsing generic OPDS servers (replacing Panels' filesystem-like OPDS browsing).
3. **First-class taiyaku server support** — multi-edition grouping under one work, edition switching without losing your place, and synced reading progress.
4. **Clean download management** — a predictable queue, clear offline status, and straightforward storage cleanup.

Long-term, the app will also include a Yomu-grade EPUB reader (Phase 2) sharing the same library, download manager, and OPDS 2.0 foundation. v1 focuses exclusively on manga/comics so the core reading experience, library UI, and download system ship solid.

---

## 2. Goals, Non-Goals, and Anti-Goals

### Goals (v1)
- **Panels-grade manga reader:** smooth paged/spread/continuous-scroll modes, RTL & LTR reading directions, 2-page spread with regroup-page, sharp zoom/pan, and zero-stutter page prefetching and background decoding.
- **Taiyaku-style library UX across all sources:** Continue Reading row, cover-first series grid, and Series → Volume detail view whether backed by `taiyaku serve`, Komga, or Stump.
- **First-class `taiyaku serve` integration:** browse libraries and works, switch between editions of a volume (using page correspondence when present, otherwise same/proportional page index), and sync reading progress.
- **OPDS 2.0 + OPDS 1.2/PSE support:** tested against Komga and Stump, mapping feeds into the unified library model with a clean fallback when a feed does not expose clear series hierarchy.
- **Clean download management:** download individual volumes or series for offline reading, see active/queued/completed/failed states in one place, pause/cancel/retry, and inspect/delete storage per series without losing reading progress.
- **Local CBZ support:** open and read downloaded CBZs and imported local CBZ files through the same archive reader engine.
- **Full local development without a paid Apple Developer account:** build, run, and test on iOS Simulator and sideload to personal devices via a free Apple ID (Xcode 27.2).

### Non-Goals (v1)
- **EPUB reader** — deferred to Phase 2 (architecture leaves a clean reader-engine seam and uses OPDS 2.0 Readium Web Publication Manifests to prepare for it).
- **L1 affine zoom/pan transforms and sidecar file editing** — `taiyaku-serve` does not currently store per-page affine transforms, and on-disk sidecar files may be dropped in favor of DB-backed work JSON. v1 consumes only the HTTP JSON payload from `GET /api/works/{work}`.
- **L2 text regions, dictionary lookup, and annotations/notes** — deferred to later phases.
- **Server administration / curation UI** — library scanning, rules, user management, and backups stay on `taiyaku web`.
- **iCloud / CloudKit sync, TestFlight, App Store distribution** — deferred until a paid Apple Developer account is active.
- **Android client** — repo layout reserves `clients/android/`, but no Android code is built in v1.
- **CBR (RAR) / PDF support in v1** — deferred unless needed; v1 targets CBZ/ZIP archives and streamed images (JPEG, PNG, WebP, JXL where supported by iOS).

### Anti-Goals (what would make this a failure even if it technically works)
- **Filesystem-style OPDS browsing** where the user has to click through raw server folder trees just to see their series covers.
- **Sluggish or blurry manga rendering** — visible stutter on page flips, main-thread image decoding hiccups, or blurry zoomed pages.
- **Opaque download state** — stuck downloads with no retry/cancel, duplicate copies eating storage, or unclear offline availability.
- **Tight coupling to on-disk sidecar files** — the iOS client must never assume sidecar files exist on the server; it only consumes `taiyaku-serve`'s HTTP API.

---

## 3. Constraints

- **Monorepo placement:** `clients/ios/` inside the `taiyaku` repository. Linux Forgejo CI (`ci.yml`) must not break or require macOS runners to build the iOS app.
- **Project structure:** SwiftPM-first (`clients/ios/Packages/TaiyakuKit` or workspace-local `Package.swift`) for ~95% of code + XcodeGen (`clients/ios/project.yml`) for the thin iOS app shell. `.xcodeproj` is generated and gitignored.
- **Tooling:** Xcode 27.2 installed locally; `swift test` runs pure-Swift unit tests directly in the terminal without booting the Simulator.
- **Platform floor (builder/designer call):** iOS 17.0+, universal iPhone + iPad (iPad is a primary target for 2-page manga spreads).
- **No paid Apple Developer account required for development:** no entitlements that require a paid team (no iCloud, Push Notifications, or App Groups) in v1.
- **No Rust server changes required in v1:** the iOS client talks to `taiyaku-serve` as it exists today.
- **Networking / TLS:** production servers (e.g. `taiyaku.example.com`) use standard HTTPS; test and home servers over LAN or Tailscale (`100.64.0.0/10`) may use plain HTTP, so `Info.plist` allows arbitrary HTTP loads for user-configured self-hosted servers (self-signed HTTPS trust-on-first-use UI is deferred).

---

## 4. Approaches Considered

### Approach A: Pure Native Swift + Dual Source Adapter (Selected)
- **UI & Reader:** SwiftUI for library, series, downloads, and settings; UIKit (`UICollectionView` / `UIPageViewController` + `UIScrollView` + background image decoding) for the 120Hz manga reader.
- **Sources:** One internal `LibrarySource` abstraction backed by two adapters:
  1. `TaiyakuAdapter` talking directly to `taiyaku-serve`'s JSON API (`crates/taiyaku-serve/src/routes.rs`).
  2. `OPDSAdapter` supporting OPDS 2.0 (primary) and OPDS 1.2 + OPDS-PSE (fallback) for Komga and Stump.
- **Edition switching:** Pure-Swift decoding of `GET /api/works/{work}` (editions list, page counts, optional L0 page correspondence).
- **Why selected:** Fastest builds, zero Rust cross-compile friction in Xcode, trivial `swift test`, full access to taiyaku-native features (progress sync, Continue Reading, multi-edition) without cramming them into OPDS XML, and Panels-level native rendering smoothness.

### Approach B: Native Swift UI + Rust `taiyaku-core` via UniFFI (XCFramework)
- Same SwiftUI + UIKit app, but compiles `taiyaku-core` into an iOS XCFramework via UniFFI.
- **Why rejected for v1:** Sidecar alignment math isn't needed up front (only simple JSON decoding of editions + optional page map). Adds Rust iOS cross-compilation targets, UniFFI glue, and slower build/CI setup with little v1 payoff. Because `TaiyakuKit` isolates edition resolution in its own SwiftPM target, UniFFI can be swapped in later if L2/EPUB alignment justifies it.

### Approach C: OPDS-Only Client
- Same SwiftUI + UIKit app, talking to `taiyaku serve`, Komga, and Stump solely via OPDS.
- **Why rejected:** Gives up `taiyaku-serve`'s native progress sync, Continue Reading across devices, richer series/library metadata, and future notes/corrections unless custom extensions are bolted onto OPDS.

---

## 5. Architecture

### 5.1 Repository & Package Layout (`clients/ios/`)

```
clients/ios/
├── project.yml                  # XcodeGen spec for thin iOS app shell + UI tests
├── App/                         # Thin app entry point, Info.plist, Assets.xcassets
├── Packages/
│   └── TaiyakuKit/
│       ├── Package.swift
│       ├── Sources/
│       │   ├── CoreModels/      # Source, Series, Volume, Edition, Progress, DownloadItem
│       │   ├── TaiyakuAPI/      # taiyaku-serve HTTP JSON client + auth + edition lookup
│       │   ├── OPDSClient/      # OPDS 2.0 (RWPM JSON) + OPDS 1.2/PSE XML parser & normalizer
│       │   ├── ArchiveReader/   # Local CBZ/ZIP random-access reader + page provider protocol
│       │   ├── Storage/         # Local SQLite store (catalog cache, progress, download queue)
│       │   ├── DownloadEngine/  # Background URLSession download manager + disk accounting
│       │   ├── ReaderEngine/    # UIKit 120Hz manga reader (single, 2-page + regroup, vertical)
│       │   └── AppUI/           # SwiftUI library, series, downloads, sources, settings views
│       └── Tests/               # Pure-Swift unit tests runnable via `swift test`
└── README.md                    # Setup: xcodegen generate, swift test, simulator run
```

Pure-Swift modules (`CoreModels`, `TaiyakuAPI`, `OPDSClient`, `ArchiveReader`, `Storage`, `DownloadEngine`) avoid UIKit/SwiftUI imports where possible so `swift test` executes in seconds from the terminal.

### 5.2 Unified Data Model & Source Adapters

All sources project into one normalized model so the library UI is identical across servers:

- **Source:** `{ id, kind: .taiyaku | .opds | .local, name, baseURL, authRef }`
- **Series:** `{ id, sourceID, title, coverURL, volumeCount, unreadCount, updatedAt }`
- **Volume (Work):** `{ id, sourceID, seriesID, title, volumeNumber, coverURL, editions: [Edition], progress }`
- **Edition:** `{ id, key, label, pageCount, isDefault, downloadState }`
- **ReadingProgress:** `{ volumeID, editionKey, pageIndex, totalPages, isCompleted, updatedAt }`

#### Taiyaku Adapter (First-Class)
- **Auth:** Uses `taiyaku-serve`'s existing `Authorization: Basic` auth (supports both `tyk_` API keys and username/password credentials, stored in iOS Keychain). Does not rely on browser `HttpOnly` session cookies or `Origin` headers, so it works cleanly with `URLSessionConfiguration.background` downloads and requires zero server changes.
- **Catalog:** `GET /api/works` (and libraries/series endpoints) → directly maps to `Series` and `Volume` with all `Edition` entries.
- **Work details & editions:** `GET /api/works/{work}` → parses edition keys, page counts, and optional L0 page correspondence map.
- **Page streaming:** `GET /api/works/{work}/{edition}/pages/{index}` with device-appropriate `longEdge` parameter (matching `web/src/api.ts`) for fast, sharp rendering over Wi-Fi/cellular. Because `taiyaku-serve` renders pages server-side, streamed reading works even when the server-side file is CBR or PDF.
- **Offline download:** Download CBZ via `taiyaku-serve`'s download endpoint (or fall back to parallel page bundle if a work has no single CBZ download), storing edition metadata alongside it.
- **Progress sync:** `GET/PUT /api/works/{work}/progress` — pulls latest position per edition and pushes updates on page turn (debounced) and reader close. Offline progress changes queue locally and reconcile on reconnect (newest timestamp wins).

#### Mixed / Unsupported Formats in Catalogs (Designer Call)
- All catalog entries from `taiyaku-serve`, Komga, and Stump are persisted in local SQLite with their `format` / `mediaKind` (`comic` vs `epub`) so Phase 2 EPUB support requires no full re-index.
- **CBR & PDF:** Streaming works automatically through server-rendered page endpoints (`taiyaku-serve`, Komga/Stump OPDS-PSE). Local/offline archive reading in v1 is CBZ-only.
- **EPUB (`book: true` or `application/epub+zip`):** Persisted in SQLite, excluded from v1 manga "Download All", and hidden in the manga library view (or optionally shown with an "EPUB — coming in Phase 2" badge) so series counts stay accurate and nothing crashes when tapped.

#### OPDS Adapter (Komga & Stump)
- **Protocol negotiation:** Auto-detect OPDS 2.0 (JSON, `application/opds+json`) vs OPDS 1.2 (Atom XML, `application/atom+xml`). Prefer OPDS 2.0 when available; fall back to OPDS 1.2 + OPDS-PSE.
- **Auth:** HTTP Basic Auth (stored in Keychain) and optional custom headers/API key for Komga/Stump.
- **Library normalization (key UX goal):**
  - Instead of exposing raw OPDS navigation folders as the primary UI, the adapter inspects Komga/Stump catalog structure (OPDS 2.0 `groups` / `navigation` / `publications` and `belongsTo.series`, or OPDS 1.2 series/collection links) to build a cached **Series → Volumes** index in local SQLite.
  - A secondary "Browse Catalog" drill-down remains available inside a source for arbitrary OPDS feeds or collections that don't fit Series → Volumes cleanly.
- **Reading modes:** Support both **streaming** (via OPDS-PSE `pse:stream` / OPDS 2.0 `images` reading order) and **CBZ download** (via acquisition link `application/vnd.comicbook+zip` or `application/zip`).

#### Local Files Adapter
- Import CBZ files via iOS Files picker (or Share Sheet) into the app's local library directory, grouped optionally by folder/series name, using the exact same `ArchiveReader` used for downloaded volumes.

---

### 5.3 Library UI (Taiyaku Web-Inspired)

- **Navigation structure (designer call):** Tab bar on iPhone / collapsible sidebar on iPad with 4 top-level destinations:
  1. **Library** — Continue Reading horizontal row at top, followed by a cover-first **Series Grid** (adaptive columns, clean aspect-ratio covers, unread badge, source filter pill).
  2. **Downloads** — Active queue (progress bar, pause/resume/cancel/retry), Downloaded tab grouped by Series with size per series/volume and swipe-to-delete (deletes files only, keeps reading progress).
  3. **Sources** — Configured servers (`taiyaku`, Komga, Stump, Local), connection status, manual refresh, and fallback raw OPDS catalog browser.
  4. **Settings** — Default reader preferences (direction, layout, regroup behavior, theme), cache size limit, and app info.
- **Series Detail screen:** Cover header, metadata, "Download All / Download Unread" action, and a clean grid/list of **Volumes** with progress bars, offline indicators, and edition count badges (for taiyaku works).
- **Volume Action / Edition Picker:** Tapping a volume opens it directly in the reader (resuming last edition + page). Long-press or info button offers edition selection, download/remove download, and mark read/unread.

---

### 5.4 Manga Reader Engine (Panels-Grade)

Built in UIKit wrapped in a SwiftUI `UIViewControllerRepresentable` for full control over gestures, memory, and 120Hz animation:

- **Page Provider abstraction:** `protocol PageProvider` with implementations for `LocalCBZPageProvider` (random-access ZIP entry extraction) and `RemotePageProvider` (HTTP streaming with disk + memory cache). Adding EPUB in Phase 2 introduces a parallel `BookReaderView` behind the same `ReaderRouter`.
- **Rendering pipeline:**
  - Decode images off the main thread (`CGImageSource` / `UIImage.preparingForDisplay()`), downsampling to display scale × max zoom cap to prevent OOM on large scans while keeping zoomed-in linework razor-sharp.
  - Prefetch window: current spread ± 3 pages decoded in memory (`NSCache` bounded by memory pressure) + disk cache for streamed pages.
  - Native iOS support for JPEG, PNG, WebP, and JPEG XL (iOS 17+ ImageIO supports JXL natively).
- **Layout modes:**
  1. **Single Page** (RTL or LTR horizontal swipe / tap zones).
  2. **Two-Page Spread** (iPad & landscape iPhone):
     - Auto-detects wide/landscape pages (aspect ratio > 1.0) and displays them solo so double-page spreads are never paired with another page.
     - **Regroup Pages toggle:** shifts single-page pairing by 1 page (e.g. cover solo vs paired), remembered per volume/edition just like Panels and taiyaku web.
  3. **Vertical Continuous Scroll** (for webtoons or preference).
- **Zoom & Pan:** Per-page `UIScrollView` with pinch-to-zoom, double-tap smart zoom, smooth pan at 120Hz, and clean handoff to page swipe at horizontal edges.
- **Taiyaku Edition Swap (in-reader):**
  - Quick edition switcher button in the reader HUD (and configurable gesture/double-tap shortcut).
  - Switching editions keeps your place: uses L0 page correspondence from `GET /api/works/{work}` if present, otherwise maps by same page index (clamped) or proportional ratio when page counts differ.
  - **Mixed local/remote hot-swap:** `ReaderEngine` supports switching seamlessly between `LocalCBZPageProvider` and `RemotePageProvider` within a single reader session. Swapping from a downloaded edition to a non-downloaded edition streams on demand when online (and shows a clear offline notice if disconnected).
  - Holds the outgoing page on screen until the incoming edition's page is decoded (preventing blank flash, matching taiyaku web's decode gate).
- **Reader HUD:** Tap center to toggle minimal top/bottom bars: title + edition pill, page scrubber with thumbnails/page count, reading mode & regroup toggle, and brightness/direction quick menu.

---

### 5.5 Download Manager

- **Multi-edition download behavior:**
  - **Default:** Tapping Download on a multi-edition volume or Download All on a series prompts to pick which edition(s) to download.
  - **Configurable setting:** Users can change the default in Settings to either **current/default edition only** or **all editions**.
- Backed by `URLSessionConfiguration.background` so downloads continue reliably when backgrounded.
- Persistent queue in SQLite: `queued`, `downloading(bytesReceived, totalBytes)`, `paused`, `completed(localPath, byteSize)`, `failed(reason)` — keyed per `(sourceID, volumeID, editionKey)` so multi-edition fan-out tracks each edition cleanly and groups storage under its volume/series.
- Concurrency cap (default 2 simultaneous downloads) to avoid saturating home servers.
- Atomic writes: download to temporary file, verify ZIP header (for CBZ), then move into final path (`Application Support/Downloads/<sourceID>/<volumeID>/<editionKey>.cbz`).
- Deleting a download removes the local file and resets `downloadState` to `.remote`, while preserving `ReadingProgress`.
- Downloaded editions automatically use `LocalCBZPageProvider` with zero network dependency.

---

## 6. Decisions Made vs. Left to the Builder

### Decided by the user
- Monorepo location (`clients/ios/`), with room for `clients/android/`.
- SwiftPM + XcodeGen project structure.
- Approach A (Pure Native Swift: SwiftUI shell + UIKit manga reader, dual Taiyaku API + OPDS adapter).
- v1 scope: Manga + taiyaku editions + Komga/Stump OPDS (2.0 + 1.2 fallback) + downloads (EPUB in Phase 2).
- Lightweight edition switching in v1 (no L1 affine transforms or on-disk sidecar assumptions).
- Library UX modeled on taiyaku web even over OPDS; Panels-grade manga reader with 2-page regroup; improved download management.
- Multi-edition downloads: prompt to pick edition(s) by default, with a Settings option for current/default-only or all-editions; mixed local/remote edition swapping streams on demand when online.
- Networking: standard HTTPS (e.g. `taiyaku.example.com`) plus plain HTTP for LAN/Tailscale test servers.

### Calls proposed here (confirm or override)
- **iOS 17.0+** deployment target, universal iPhone + iPad.
- **SQLite (via GRDB.swift)** for local catalog cache, progress, and download queue (instead of SwiftData, for predictable migrations and easy pure-Swift `swift test` support).
- **ZIPFoundation** (or pure-Swift/zlib random-access ZIP reader) for fast CBZ entry access without extracting the whole archive to disk.
- **4-tab navigation** (Library, Downloads, Sources, Settings) on iPhone / sidebar on iPad.
- **Taiyaku auth** uses existing `Authorization: Basic` (for `tyk_` API keys and passwords) with zero server changes.
- **Mixed formats:** persist EPUB/CBR/PDF in SQLite for Phase 2 readiness, stream CBR/PDF via server page endpoints, keep EPUB excluded from v1 manga reader/downloads.
- **Local CBZ import** via iOS Files app included in v1 (reuses the download CBZ reader).

### Left to the builder (implementation plan phase)
- Exact SwiftUI visual styling, spacing, dark/light color tokens, and animations (matching taiyaku web's aesthetic).
- Exact tap-zone proportions and gesture thresholds in the reader.
- Exact SQLite schema DDL and cache eviction heuristics.
- Exact Komga/Stump OPDS endpoint detection heuristics and pagination batch sizes.
- Unit test fixtures (recorded Komga/Stump OPDS 2.0 & 1.2 responses, mock `taiyaku-serve` responses, sample CBZs).
