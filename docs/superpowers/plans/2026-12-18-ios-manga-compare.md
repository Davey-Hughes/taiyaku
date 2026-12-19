# iOS Manga Compare (`Compare editions`) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a `Compare editions` side-by-side layout mode to the iOS manga reader (`MangaReaderView` / `MangaReaderViewController`) matching web's Compare UX and iOS's `Double Spread` spine-seam feel, including offline alignment persistence and companion edition selection.

**Architecture:** Extend `PageLayoutMode` with `.compare`, add exact gap-aware L0 correspondence resolution to `EditionMapper`, persist `TaiyakuWorkDetail` JSON and per-volume companion selection in `Storage` (without adding a `TaiyakuAPI` dependency to `Storage`), extend `PagePrefetchCache` to warm active and companion editions concurrently, and extend `PageSlot` + `MangaPageCell` + `MangaReaderViewController` in-place so the active and companion editions render side-by-side at the center seam with active-only progress authority.

**Tech Stack:** Swift 6 / SwiftPM (`TaiyakuKit`), UIKit (`MangaReaderViewController`, `MangaPageCell`), SwiftUI (`MangaReaderView`, `AppRouter`, `SettingsView`), GRDB (`Storage`), Swift Testing (`swift test`), XcodeGen / `xcodebuild` (Simulator verification).

**Spec:** [docs/superpowers/specs/2026-12-18-ios-side-by-side-editions-design.md](../specs/2026-12-18-ios-side-by-side-editions-design.md) (Track 1: Sections 1–5, 7–8)

## Global Constraints

- Pure-Swift core logic in `TaiyakuKit` must remain unit-testable on macOS via `swift test --package-path clients/ios/Packages/TaiyakuKit` without an iOS Simulator.
- `Storage` depends only on `CoreModels` and `GRDB` (never `TaiyakuAPI`).
- Wide-screen side-by-side threshold is `BookThemeCSSGenerator.twoColumnMinWidth` (`760.0` pt); narrower viewports or single-edition comic volumes fall back to `.single` without overwriting the user's saved `.compare` preference.
- RTL places Companion on the left and Active on the right; LTR places Active on the left and Companion on the right.
- Exact companion placeholder copy:
  - Aligned gap: `"\(companionLabel) has no page here."`
  - Missing alignment: `"\(companionLabel) is not aligned with \(activeLabel)."`
- Only the active edition owns progress writes (`onProgressChange`), checked-save `knew` state, `ServerPositionOffer` reconciliation, and `EndOfVolumeCoordinator`.
- Never use the word "folder" in UI text, docs, or new code; use "directory".
- Follow `AGENTS.md` hand-mutation discipline before trusting new tests, and update `clients/ios/README.md` in the same PR.

## Review Focus

1. **Identical page numbers on both sides (`activePage == companionPage`):** When active edition page 4 sits beside companion edition page 4 and only the companion fails to load (or finishes second), side-keyed loading/error/retry state must never overwrite or retry the active half (pinned in Task 4 & Task 5).
2. **Offline Compare with 1 downloaded edition and 1 cloud edition:** When active is downloaded locally and companion returns `nil` or fails offline, active remains readable and saves progress while only the companion half shows a retryable error (pinned in Task 5).
3. **Spread page in active edition with half-paired alignment:** When an active spread page expands to two slots and only the second slot (in reading order) aligns to the companion, correspondence must resolve `.aligned(pageIndex)` rather than `.gap`; when neither aligns on an aligned pair, it must return `.gap` and never fall back proportionally (pinned in Task 1).
4. **Compact-width rotation and 1-edition fallback preserving saved preference:** Selecting `.compare` then opening a 1-edition volume or rotating below `760.0` pt must render `.single`, keep `ReaderPreferences.layoutMode == .compare`, and restore `.compare` once wide enough on a 2+ edition comic (pinned in Task 1, Task 5, & Task 6).
5. **Source edit/deletion purging stale alignments and companion choices:** Deleting a Taiyaku source or changing its URL/kind/credentials must remove persisted `taiyaku_work_details` and `companion_editions` rows so a re-added source never reads stale alignment runs (pinned in Task 2 & Task 6).

---

## File Map

- Modify: `clients/ios/Packages/TaiyakuKit/Sources/CoreModels/ReaderPreferences.swift` — add `PageLayoutMode.compare`.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/EditionMapper.swift` — add `EditionPageCorrespondence` and `EditionMapper.correspondence(...)`.
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaComparePolicy.swift` — pure-Swift compare eligibility, fallback, companion resolution/swap, side ordering, and placeholder copy.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/DatabaseManager.swift` — add migration `v14_sidecar_alignments_and_companion`.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/ProgressStore.swift` — persist/fetch/clear `taiyaku_work_details` JSON blobs and include both new tables in `clearCheckedSaveState(forSourceID:...)`.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/ReaderLayoutStore.swift` — persist/fetch/clear `companion_editions` per volume.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/CatalogStore.swift` — clear `taiyaku_work_details` and `companion_editions` in `deleteSource(id:)`.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/PagePrefetchCache.swift` — support concurrent active + companion prefetching without cross-edition eviction.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/SpreadLayoutCalculator.swift` — add `CompareCompanionSlot` and `PageSlot.compare(...)`; handle `.compare` in `buildSlots`.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaPageCell.swift` — side-keyed `PageSlotStatusState`, centered non-error placeholder view for `.gap`/`.unaligned`, side-aware `onRetrySide`, and `.compare` seam layout.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/ReaderFilmstripView.swift` — ensure `.compare` slots render as active single-page filmstrip thumbnails.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaReaderViewController.swift` — dual-provider compare engine, `preferredLayoutMode` vs effective `layoutMode`, viewport-width updates, companion switching/swapping, dual-edition prefetch, active-only progress.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaReaderView.swift` — viewport-width observation, `Compare editions` menu entry, dual-edition switcher/swap pill, HUD side labels, hiding `regroupMenu` in compare.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/SettingsView.swift` — add `Compare Editions` tag to default page layout picker.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift` — persist/load `TaiyakuWorkDetail` JSON for offline Compare, persist/load companion edition choice, pass into `MangaReaderView`.
- Modify: `clients/ios/README.md` — document Manga `Compare editions`.

---

### Task 1: `PageLayoutMode.compare`, `EditionPageCorrespondence`, and `MangaComparePolicy`

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/CoreModels/ReaderPreferences.swift:16-22`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/EditionMapper.swift:1-160`
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaComparePolicy.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/SettingsView.swift:44-49`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/CoreModelsTests/CoreModelsTests.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift`
- Create Test: `clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/MangaComparePolicyTests.swift`

**Interfaces:**
- Consumes: `TaiyakuWorkDetail`, `Edition`, `ReadingDirection`, `BookThemeCSSGenerator.twoColumnMinWidth` (`760.0`)
- Produces:
  - `PageLayoutMode.compare` (`rawValue == "compare"`)
  - `public enum EditionPageCorrespondence: Sendable, Equatable { case aligned(pageIndex: Int); case gap; case unaligned }`
  - `EditionMapper.correspondence(fromEdition: String, pageIndex: Int, toEdition: String, detail: TaiyakuWorkDetail) -> EditionPageCorrespondence`
  - `MangaComparePolicy` with:
    - `static let minViewportWidth: Double` (`760.0`, equal to `BookThemeCSSGenerator.twoColumnMinWidth`)
    - `static func isAvailable(editions: [Edition]) -> Bool` (≥ 2 editions with `mediaKind == .comic`)
    - `static func effectiveLayoutMode(preferred: PageLayoutMode, editions: [Edition], viewportWidth: Double) -> PageLayoutMode`
    - `static func resolvedCompanionEdition(activeEditionKey: String, preferredCompanionKey: String?, editions: [Edition]) -> Edition?`
    - `static func sideOrder(readingDirection: ReadingDirection) -> (leftIsCompanion: Bool, rightIsCompanion: Bool)`
    - `static func gapMessage(companionLabel: String) -> String`
    - `static func unalignedMessage(companionLabel: String, activeLabel: String) -> String`

- [ ] **Step 1: Write failing tests for `PageLayoutMode.compare`, `EditionMapper.correspondence`, and `MangaComparePolicy`**

In `Tests/CoreModelsTests/CoreModelsTests.swift`: update the `PageLayoutMode.allCases` set assertion (around line 147) to include `.compare` and add a Codable round-trip test for `"compare"`.

In `Tests/TaiyakuAPITests/TaiyakuAPITests.swift`: add tests covering:
- Direct aligned edge, inverted aligned edge, and two-leg hub-composed alignment returning `.aligned(pageIndex:)`.
- Unpaired run (`b: nil`) or uncovered slot on an aligned pair returning `.gap` (never proportional fallback).
- Missing alignment edge (empty `alignments` or disconnected edition) returning `.unaligned`.
- Active spread page occupying two slots where slot 0 is unpaired and slot 1 pairs to page `q` returning `.aligned(q)` (Review Focus #3); and where neither slot pairs returning `.gap`.

In `Tests/ReaderEngineTests/MangaComparePolicyTests.swift`: add tests covering:
- `isAvailable` requires ≥ 2 `.comic` editions (1 comic + 1 epub → `false`; 2 comics → `true`).
- `effectiveLayoutMode`: `.compare` at `760.0` pt with 2 comics → `.compare`; at `759.9` pt → `.single`; at `1024.0` pt with 1 comic → `.single`; non-`.compare` modes pass through unchanged (Review Focus #4).
- `resolvedCompanionEdition`: uses valid `preferredCompanionKey` when distinct from active; falls back to next comic edition wrapping around when `preferredCompanionKey` is `nil`, missing, non-comic, or equal to active.
- `sideOrder`: `.rtl` → `(leftIsCompanion: true, rightIsCompanion: false)`; `.ltr` → `(leftIsCompanion: false, rightIsCompanion: true)`.
- Exact copy: `gapMessage("Raw") == "Raw has no page here."` and `unalignedMessage(companionLabel: "Raw", activeLabel: "English") == "Raw is not aligned with English."`.

- [ ] **Step 2: Run targeted tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "CoreModelsTests|EditionMapper|MangaComparePolicyTests"`
Expected: FAIL (missing `.compare`, `correspondence`, `MangaComparePolicy`).

- [ ] **Step 3: Implement `.compare`, `EditionMapper.correspondence`, `MangaComparePolicy`, and `SettingsView` tag**

1. Add `case compare` to `PageLayoutMode` in `Sources/CoreModels/ReaderPreferences.swift:17-21`.
2. Add `Text("Compare Editions").tag(PageLayoutMode.compare)` to `Picker("Page Layout", ...)` in `Sources/AppUI/SettingsView.swift:44-48`.
3. Add `EditionPageCorrespondence` and `EditionMapper.correspondence(fromEdition:pageIndex:toEdition:detail:)` in `Sources/TaiyakuAPI/EditionMapper.swift`:
   - Collect all slot indices in `fromSlots` whose `.page == pageIndex` (in reading order, 1 slot for a regular page, 2 slots for a spread).
   - Resolve direct/inverted edge or two-leg hub composition; if no path exists, return `.unaligned`.
   - For each source slot index in order, look up `counterpart(in:slot:)` (through hub if composed); return `.aligned(pageIndex: clampedTarget)` on first valid match; if none match, return `.gap`.
   - Keep `EditionMapper.targetPage(...)` returning proportional fallback on `.gap` and `.unaligned` so manual edition switching stays unchanged.
4. Create `Sources/ReaderEngine/MangaComparePolicy.swift` implementing the exact signatures above.
5. Update exhaustive switches on `PageLayoutMode` in `MangaReaderViewController.swift`, `MangaReaderView.swift`, `SpreadLayoutCalculator.swift`, and `MangaReaderTurnTests.swift` only where needed so the package compiles (treating `.compare` as `.single` temporarily until Tasks 4–6 wire compare behavior).

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "CoreModelsTests|TaiyakuAPITests|MangaComparePolicyTests"`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/
git commit -m "Add compare layout mode, gap-aware EditionMapper correspondence, and MangaComparePolicy"
```

---

### Task 2: Persist Sidecar Alignments & Companion Edition Choice in `Storage`

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/DatabaseManager.swift:504-515`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/ProgressStore.swift:940-1205`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/ReaderLayoutStore.swift:210-237`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/CatalogStore.swift:90-126`
- Create Test: `clients/ios/Packages/TaiyakuKit/Tests/StorageTests/ComparePersistenceTests.swift`

**Interfaces:**
- Consumes: `DatabaseManager`, `SourceVolumeMatch`
- Produces:
  - Migration `v14_sidecar_alignments_and_companion` creating:
    - `taiyaku_work_details (volumeID TEXT PRIMARY KEY, sourceID TEXT NOT NULL, detailJSON TEXT NOT NULL, updatedAt REAL NOT NULL)` with index on `sourceID`
    - `companion_editions (volumeID TEXT PRIMARY KEY, sourceID TEXT NOT NULL, companionEditionKey TEXT NOT NULL, updatedAt REAL NOT NULL)` with index on `sourceID`
  - On `ProgressStore`:
    - `public func saveWorkDetailJSON(_ data: Data, volumeID: String, sourceID: String) throws`
    - `public func fetchWorkDetailJSON(volumeID: String) throws -> Data?`
  - On `ReaderLayoutStore`:
    - `public func saveCompanionEditionKey(_ editionKey: String, volumeID: String, sourceID: String) throws`
    - `public func fetchCompanionEditionKey(volumeID: String) throws -> String?`
    - `public func clearCompanionEditionKey(volumeID: String) throws`
  - Source cleanup: `CatalogStore.deleteSource(id:)` and `ProgressStore.clearCheckedSaveState(forSourceID:resetPendingKnewToEmpty:)` both delete matching rows from `taiyaku_work_details` and `companion_editions` (`WHERE sourceID = :sourceID OR \(volumeMatch)`).

- [ ] **Step 1: Write failing storage tests in `Tests/StorageTests/ComparePersistenceTests.swift`**

Cover:
- Saving and fetching `Data` round-trips through `ProgressStore.saveWorkDetailJSON` / `fetchWorkDetailJSON`, overwriting on upsert.
- Saving, overwriting, fetching, and clearing `companionEditionKey` via `ReaderLayoutStore`.
- `ProgressStore.clearCheckedSaveState(forVolumeID:)` leaves `taiyaku_work_details` intact (just like `taiyaku_edition_layouts`).
- `ProgressStore.clearCheckedSaveState(forSourceID:resetPendingKnewToEmpty: true)` deletes both `taiyaku_work_details` and `companion_editions` for that source while leaving another source's rows intact (Review Focus #5).
- `CatalogStore.deleteSource(id:)` deletes both `taiyaku_work_details` and `companion_editions` for that source while leaving another source's rows intact (Review Focus #5).

- [ ] **Step 2: Run storage tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter ComparePersistenceTests`
Expected: FAIL (methods not defined).

- [ ] **Step 3: Add migration `v14_sidecar_alignments_and_companion` and storage methods**

1. Register `v14_sidecar_alignments_and_companion` in `DatabaseManager.swift` after `v13_pending_offer_seq_floor`.
2. Add `saveWorkDetailJSON` and `fetchWorkDetailJSON` to `ProgressStore.swift` beside `saveEditionLayouts` / `fetchEditionLayout`, and add `"taiyaku_work_details"` and `"companion_editions"` to the table list in `clearCheckedSaveState(forSourceID:resetPendingKnewToEmpty:)`.
3. Add `saveCompanionEditionKey`, `fetchCompanionEditionKey`, and `clearCompanionEditionKey` to `ReaderLayoutStore.swift` (also clear `companion_editions` in `clearAllLayoutState(volumeID:)`).
4. Add `taiyaku_work_details` and `companion_editions` deletion to `CatalogStore.deleteSource(id:)`.

- [ ] **Step 4: Run all `StorageTests` to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter StorageTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/Storage/ clients/ios/Packages/TaiyakuKit/Tests/StorageTests/
git commit -m "Persist Taiyaku work detail alignments and companion edition choices in Storage"
```

---

### Task 3: Dual-Edition Prefetching in `PagePrefetchCache`

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/PagePrefetchCache.swift:1061-1160`
- Create Test: `clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/ComparePrefetchCacheTests.swift`

**Interfaces:**
- Consumes: `PagePrefetchCache`, `PageProvider`
- Produces:
  - `public struct ComparePrefetchWindow: Sendable` holding `editionKey: String`, `pageIndices: [Int]`, `provider: any PageProvider`
  - Extended `PagePrefetchCache.prefetch(around:pageCount:editionKey:provider:extraPages:companion:)` (default `companion: ComparePrefetchWindow? = nil`) that:
    - Includes `companion`'s `(editionKey, pageIndex)` keys in `keepKeys` so active and companion entries never evict or cancel each other.
    - Schedules fetch tasks for `companion.pageIndices` using `companion.provider` alongside active pages (prioritizing visible/current active + companion pages first, then lookahead/lookbehind).
    - Leaves existing single-edition callers untouched (`companion: nil`).

- [ ] **Step 1: Write failing tests in `Tests/ReaderEngineTests/ComparePrefetchCacheTests.swift`**

Cover:
- Calling `prefetch(..., editionKey: "en", ..., companion: ComparePrefetchWindow(editionKey: "raw", pageIndices: [4, 5], provider: rawProvider))` caches both `("en", 4)` and `("raw", 4)` with distinct image payloads (same page index, different editions).
- Calling `prefetch` a second time for page 5 retains still-in-window companion page 4 and cancels out-of-window companion pages without cancelling in-window active pages.
- Passing `companion: nil` cancels previously scheduled companion tasks as before (no regression to single-edition mode).

- [ ] **Step 2: Run prefetch tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter ComparePrefetchCacheTests`
Expected: FAIL (`ComparePrefetchWindow` not defined).

- [ ] **Step 3: Implement `ComparePrefetchWindow` and companion-aware retention/scheduling in `PagePrefetchCache.swift`**

Keep the existing single-edition overload behavior identical when `companion == nil`; when `companion != nil`, merge companion keys into `keepKeys` before pruning in-flight tasks, and schedule missing companion pages via `companion.provider`.

- [ ] **Step 4: Run `ReaderEngineTests` prefetch tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "ComparePrefetchCacheTests|PageLoadCoordinatorTests|ReaderImageSpeedTests"`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/PagePrefetchCache.swift clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/ComparePrefetchCacheTests.swift
git commit -m "Support concurrent active and companion prefetching in PagePrefetchCache"
```

---

### Task 4: `PageSlot.compare`, Side-Keyed Status State, and `MangaPageCell` Seam Layout

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/SpreadLayoutCalculator.swift:5-115`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaPageCell.swift:26-610`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/ReaderFilmstripView.swift:75-175,280-290,420-435`
- Create Test: `clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/MangaCompareSlotCellTests.swift`

**Interfaces:**
- Consumes: `EditionPageCorrespondence`, `MangaComparePolicy`, `ReadingDirection`
- Produces:
  - `public enum CompareCompanionSlot: Sendable, Hashable { case aligned(pageIndex: Int, label: String); case gap(label: String); case unaligned(companionLabel: String, activeLabel: String) }`
  - `PageSlot.compare(activePage: Int, companion: CompareCompanionSlot)`
    - `primaryPageIndex` returns `activePage`.
    - `pageIndices` returns `[activePage]` (active edition only, so active-page lookup and filmstrip stay unambiguous).
    - `contains(page:)` checks `activePage == page`.
  - `SpreadLayoutCalculator.buildCompareSlots(activePageCount: Int, activeLabel: String, companionLabel: String, correspondence: (Int) -> EditionPageCorrespondence) -> [PageSlot]`
  - `PageSlotStatusState` side-keyed APIs:
    - `func activeSide(for readingDirection: ReadingDirection) -> MangaPageSide`
    - `func companionSide(for readingDirection: ReadingDirection) -> MangaPageSide`
    - `mutating func markLoading(side: MangaPageSide)`, `markLoaded(side: MangaPageSide)`, `markError(_ message: String, side: MangaPageSide)`, `placeholderMessage(for side: MangaPageSide) -> String?`
    - Existing page-index helpers remain working for `.single` / `.pair`.
  - `MangaPageCell`:
    - `configure(slot: PageSlot, readingDirection: ReadingDirection, leadingImage: UIImage?, trailingImage: UIImage?) -> UUID`: for `.compare`, `leadingImage` is the active page image and `trailingImage` is the companion page image (placed via RTL/LTR seam geometry identical to `.pair`: RTL → companion left, active right; LTR → active left, companion right).
    - `setImage(_ image: UIImage, forSide side: MangaPageSide, token: UUID)` and `showError(_ message: String, forSide side: MangaPageSide, token: UUID)` and `setLoading(forSide side: MangaPageSide, token: UUID)`.
    - `onRetrySide: ((MangaPageSide) -> Void)?` (called alongside existing `onRetryPage` for `.single`/`.pair`).
    - Centered non-error placeholder label rendered in the companion half when `companion` is `.gap` or `.unaligned` (`userInteractionEnabled = false` so taps/swipes pass through).

- [ ] **Step 1: Write failing tests in `Tests/ReaderEngineTests/MangaCompareSlotCellTests.swift`**

Cover:
- `SpreadLayoutCalculator.buildCompareSlots` builds 1 slot per active page (`0..<activePageCount`) mapping `.aligned`, `.gap`, and `.unaligned` accurately, with `primaryPageIndex == activePage` and `slotIndex(forPage:in:)` matching each active page.
- `PageSlotStatusState` with `.compare(activePage: 4, companion: .aligned(pageIndex: 4, label: "Raw"))` in both `.rtl` and `.ltr`:
  - Marking companion side failed sets error ONLY on companion side while active side stays loaded (Review Focus #1).
  - Marking active side loaded does not clear companion loading or error state (Review Focus #1).
  - `.gap(label: "Raw")` exposes placeholder `"Raw has no page here."` on companion side with no loading spinner and no error overlay.
  - `.unaligned(companionLabel: "Raw", activeLabel: "English")` exposes `"Raw is not aligned with English."` on companion side with no loading spinner and no error overlay.
- `FilmstripPresentationBuilder` renders `.compare` slots as active single-page thumbnails (`label(for:)` is `"\(activePage + 1)"`, no regroup split/join actions).

- [ ] **Step 2: Run slot/cell tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter MangaCompareSlotCellTests`
Expected: FAIL (`CompareCompanionSlot` not defined).

- [ ] **Step 3: Implement `CompareCompanionSlot`, `PageSlot.compare`, side-keyed `PageSlotStatusState`, `MangaPageCell` compare rendering, and `ReaderFilmstripView` handling**

1. Add `CompareCompanionSlot`, `PageSlot.compare`, and `SpreadLayoutCalculator.buildCompareSlots` in `SpreadLayoutCalculator.swift`.
2. Extend `PageSlotStatusState` and `MangaPageCell` in `MangaPageCell.swift`:
   - Side-keyed loading/loaded/error/placeholder state so identical page numbers never collide.
   - Add two lightweight non-interactive placeholder labels (`leftPlaceholderLabel`, `rightPlaceholderLabel`) laid out in `layoutStatusOverlays(in:)` on the two halves, styled with subtle secondary white text on the dark reader canvas.
   - Lay out `.compare` in `layoutImageViews()` and `layoutStatusOverlays(in:)` using the exact same two-half spine-seam geometry as `.pair` (RTL: companion left / active right; LTR: active left / companion right).
   - Wire `onRetrySide` from `leftErrorOverlay` / `rightErrorOverlay`.
3. Update `ReaderFilmstripView.swift` switches on `PageSlot` so `.compare(let activePage, _)` uses `activePage` identically to `.single(activePage)`.

- [ ] **Step 4: Run `ReaderEngineTests` to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "MangaCompareSlotCellTests|SpreadLayoutTests"`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/SpreadLayoutCalculator.swift clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaPageCell.swift clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/ReaderFilmstripView.swift clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/MangaCompareSlotCellTests.swift
git commit -m "Add compare slot, side-keyed cell status, and spine-seam placeholder layout"
```

---

### Task 5: `MangaReaderViewController` Compare Mode Engine

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaReaderViewController.swift`
- Create Test: `clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/MangaCompareEngineTests.swift`

**Interfaces:**
- Consumes: `MangaComparePolicy`, `EditionMapper.correspondence`, `ComparePrefetchWindow`, `PageSlot.compare`, `MangaPageCell` side-keyed methods
- Produces on `ReaderSnapshot`:
  - `public let preferredLayoutMode: PageLayoutMode` (user's chosen mode before compact/1-edition fallback)
  - `public let layoutMode: PageLayoutMode` (effective rendered mode)
  - `public let companionEditionKey: String?`
  - `public let companionEditionLabel: String?`
  - `public let isCompareAvailable: Bool`
- Produces on `MangaReaderViewController`:
  - New init & `updateConfiguration` parameters: `initialCompanionEditionKey: String? = nil`, `initialViewportWidth: Double = 1024.0`, `onCompanionEditionChange: (@MainActor (_ editionKey: String) -> Void)? = nil`
  - `public func setViewportWidth(_ width: Double)` (re-evaluates effective layout mode via `MangaComparePolicy.effectiveLayoutMode` and rebuilds slots cleanly while keeping current active page if effective mode flips between `.compare` and `.single`)
  - `public func setCompanionEdition(to editionKey: String)` (updates companion edition/provider, notifies `onCompanionEditionChange`, rebuilds compare slots, reloads keeping current page, prefetches)
  - `public func swapActiveAndCompanion()` (swaps active ↔ companion, switches active to the companion's aligned page or nearest fallback via `EditionMapper.targetPage`, sets old active as new companion, notifies `onCompanionEditionChange`, emits active-only progress on subsequent turns)

- [ ] **Step 1: Write failing tests in `Tests/ReaderEngineTests/MangaCompareEngineTests.swift`**

Using `MangaReaderHarness` (or direct `MangaReaderViewController` pure-Swift state/coordinator helpers testable on macOS), cover:
- Opening a 2-comic volume with `preferredLayoutMode: .compare` at width `1024`: `snapshot.layoutMode == .compare`, `snapshot.preferredLayoutMode == .compare`, `snapshot.companionEditionKey` defaults to the second comic edition, slots are `.compare` matching `EditionMapper.correspondence`.
- Shrinking viewport width to `390`: `snapshot.layoutMode == .single`, `snapshot.preferredLayoutMode == .compare`; widening back to `844`: `snapshot.layoutMode == .compare` on the same active page (Review Focus #4).
- Opening a 1-comic volume with `preferredLayoutMode: .compare` at width `1024`: `snapshot.layoutMode == .single`, `snapshot.preferredLayoutMode == .compare`, `snapshot.isCompareAvailable == false` (Review Focus #4).
- `setCompanionEdition(to:)` on a 3-comic volume updates `snapshot.companionEditionKey`, invokes `onCompanionEditionChange`, and rebuilds compare slots against the new companion.
- `swapActiveAndCompanion()` flips active ↔ companion, moves to the companion's aligned page, and subsequent page turns emit `onProgressChange` strictly for the new active edition (never the companion).
- When `providerFactory(companion)` returns `nil` or throws an offline error while `providerFactory(active)` succeeds: active page loads and advances normally, progress emits for active, and companion side records a retryable error without disrupting active (Review Focus #2).
- When `activePage == companionPage` and only companion fails, retrying companion side reloads only companion via `companionProvider` (Review Focus #1).
- `MangaKeyboardNavigationPolicy.step(for:readingDirection:layoutMode: .compare)` matches `.single`/`.doubleSpread` in both `.rtl` and `.ltr`.

- [ ] **Step 2: Run engine tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter MangaCompareEngineTests`
Expected: FAIL (new snapshot properties and controller methods missing).

- [ ] **Step 3: Implement Compare mode in `MangaReaderViewController.swift`**

1. Track `preferredLayoutMode`, `viewportWidth` (seeded from `initialViewportWidth` and kept in sync inside `viewDidLayoutSubviews` whenever `view.bounds.width > 0` changes), `preferredCompanionEditionKey`, `companionEdition`, and `companionProvider` (built via `providerFactory(companionEdition)`).
2. Derive effective `layoutMode` via `MangaComparePolicy.effectiveLayoutMode(preferred:editions:viewportWidth:)`.
3. Update all `PageLayoutMode` switches (`MangaKeyboardNavigationPolicy`, `configureFlowLayout`, `scrollToDisplayIndex`, `handleTap`, `updateSettledPageFromScroll`, `sizeForItemAt`, `scrollViewWillBeginDragging`, `scrollViewWillEndDragging`) so `.compare` uses horizontal single-page paging identically to `.single` / `.doubleSpread`.
4. Update `rebuildSlots()`: when effective `layoutMode == .compare` and `companionEdition != nil`, build slots via `SpreadLayoutCalculator.buildCompareSlots` backed by `workDetail` + `EditionMapper.correspondence` (returning `.unaligned` when `workDetail == nil`).
5. Update `showPages(in:at:)` and side-keyed retry handling:
   - Load active page from `currentProvider` into `activeSide`.
   - For `.aligned(let companionPage, _)`: load from `companionProvider` into `companionSide` (if `companionProvider == nil`, show retryable `"Available online"` / offline error on `companionSide` without affecting `activeSide`).
   - For `.gap` / `.unaligned`: no companion load; cell renders placeholder.
6. Update `prefetchAroundCurrentPage` and `collectionView(_:prefetchItemsAt:)` to pass a `ComparePrefetchWindow` when in `.compare` mode with a non-nil `companionProvider` (warming current and adjacent active slots' `.aligned` companion pages).
7. Update `switchEdition(to:)`: if the target equals `companionEdition?.key`, set the old active edition as `preferredCompanionEditionKey` (effectively swapping sides, matching web!). Keep `emitProgress()` strictly bound to `currentEdition`.

- [ ] **Step 4: Run all `ReaderEngineTests` to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter ReaderEngineTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaReaderViewController.swift clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/MangaCompareEngineTests.swift
git commit -m "Wire compare layout mode, dual providers, and companion swapping into MangaReaderViewController"
```

---

### Task 6: `MangaReaderView` HUD, `AppRouter` Offline Persistence, and Docs

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaReaderView.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift`
- Modify: `clients/ios/README.md`
- Create Test: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/MangaCompareSessionTests.swift`

**Interfaces:**
- Consumes: `ProgressStore.saveWorkDetailJSON` / `fetchWorkDetailJSON`, `ReaderLayoutStore.saveCompanionEditionKey` / `fetchCompanionEditionKey`, `MangaReaderViewController` compare APIs, `MangaComparePolicy`
- Produces:
  - `MangaReaderView` accepts `initialCompanionEditionKey: String? = nil` and `onCompanionEditionChange: (@MainActor (_ editionKey: String) -> Void)? = nil`.
  - `ReaderSession` carries `initialCompanionEditionKey: String?` and hydrates `workDetail` from `ProgressStore.fetchWorkDetailJSON(volumeID:)` when `workDetailCache` is cold/offline.
  - `AppEnvironment.persistWorkDetail(_ detail: TaiyakuWorkDetail, volumeID: String, sourceID: String)` persists both `editionLayouts` and encoded `TaiyakuWorkDetail` JSON in all three work-detail fetch paths (`fetchWorkDetailCached`, `fetchTaiyakuWorkDetailThrowing`, `prepareTaiyakuReader`).

- [ ] **Step 1: Write failing session & persistence tests in `Tests/AppUITests/MangaCompareSessionTests.swift`**

Cover:
- Fetching `TaiyakuWorkDetail` online persists work detail JSON; clearing in-memory `workDetailCache` and opening the volume offline via `makeReaderSession` / `prepareTaiyakuReader` still populates `session.workDetail` with intact `alignments`.
- Saving a companion edition key for a 3-edition volume persists across sessions and is passed as `initialCompanionEditionKey` on reopen.
- Editing a Taiyaku source's URL/credentials or deleting the source clears persisted `workDetail` JSON and companion edition key (Review Focus #5).
- `MangaReaderPreferencesIsolation.applying(to:layoutMode:instantPageTurns:)` preserves `.compare` without altering `readingDirection`, and opening a 1-edition volume with saved `.compare` never overwrites `environment.preferences.layoutMode` (Review Focus #4).
- `MangaReaderView.layoutModeTitle(.compare) == "Compare Editions"` and `MangaReaderView.availableLayoutModes(isCompareAvailable:)` includes `.compare` iff `isCompareAvailable == true`.

- [ ] **Step 2: Run session tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter MangaCompareSessionTests`
Expected: FAIL (new wiring missing).

- [ ] **Step 3: Implement `MangaReaderView` HUD + viewport tracking, `AppRouter` persistence, and `clients/ios/README.md` update**

1. In `MangaReaderView.swift`:
   - Measure container width using `GeometryReader` (matching existing `MangaReaderView.swift` height measurement) to seed `initialViewportWidth` into `MangaReaderRepresentable` and forward width changes to `bridge.controller?.setViewportWidth(Double(width))` (complementing `viewDidLayoutSubviews`).
   - Filter `layoutModeMenu` via `availableLayoutModes(isCompareAvailable: bridge.snapshot.isCompareAvailable)` so `Compare Editions` appears only for 2+ comic editions; checkmark reflects `bridge.snapshot.preferredLayoutMode`; pass the chosen mode to `notifyPreferencesChange(layoutMode: mode)`.
   - Add `layoutModeTitle(.compare)` → `"Compare Editions"` and `layoutModeIcon(.compare)` → `"rectangle.split.2x1"` (SF Symbol).
   - Hide `regroupMenu` whenever `bridge.snapshot.layoutMode != .doubleSpread` (already guarded; verify).
   - When `bridge.snapshot.layoutMode == .compare`:
     - Update `editionPickerPill` label to show `"\(activeLabel) ⇄ \(companionLabel)"` (truncated cleanly for Dynamic Type) and menu sections:
       1. `Swap Editions` (`bridge.controller?.swapActiveAndCompanion()`)
       2. `Active Edition` picker (picking companion swaps)
       3. `Companion Edition` picker (shown when comic editions count ≥ 3)
     - Render subtle side-aligned edition labels near the top below the top HUD **only when `bridge.showHUD` is true** (respecting `MangaComparePolicy.sideOrder(readingDirection:)` so the reader always sees which side is Active vs Companion).
2. In `AppRouter.swift`:
   - Add `persistWorkDetail(_ detail: TaiyakuWorkDetail, volumeID: String, sourceID: String)` (encoding `TaiyakuWorkDetail` and calling both `persistEditionLayouts` and `progressStore.saveWorkDetailJSON`) and call it in `fetchWorkDetailCached`, `fetchTaiyakuWorkDetailThrowing`, and `prepareTaiyakuReader`.
   - Load cached `TaiyakuWorkDetail` from `progressStore.fetchWorkDetailJSON(volumeID:)` in `makeReaderSession` (and offline fallback in `prepareTaiyakuReader`) when `workDetailCache` has no entry.
   - Load/save `companionEditionKey` via `readerLayoutStore` and wire `initialCompanionEditionKey` and `onCompanionEditionChange` into `MangaReaderView`.
3. Update `clients/ios/README.md`: add a concise **Compare editions (Manga)** section describing side-by-side layout on wide screens (iPad / landscape), RTL/LTR ordering, gap handling, companion selection/swap, and offline alignment caching.

- [ ] **Step 4: Run full `TaiyakuKit` SwiftPM unit tests + XcodeGen & Simulator builds**

Run:
```bash
swift test --package-path clients/ios/Packages/TaiyakuKit
xcodegen generate --spec clients/ios/project.yml
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' build
```
*(Also run `ReaderOnScreenTests` on Simulator per `clients/ios/README.md` if Simulator runtime is booted, and hand-mutate at least one key invariant per new test suite per `AGENTS.md`.)*
Expected: all SwiftPM tests pass and both iPhone and iPad Simulator builds succeed cleanly.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/
git commit -m "Wire Manga Compare HUD, viewport fallback, and offline alignment persistence"
```
