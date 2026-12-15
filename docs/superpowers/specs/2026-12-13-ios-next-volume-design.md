# Taiyaku iOS Seamless Next-Volume Flow Design (Manga + EPUB)

Date: 2026-12-13
Status: Ready for approval (builder check complete)
Location: `clients/ios/Packages/TaiyakuKit/` (zero Rust server or `web/` changes)

---

## 1. Intent and Why

Today, reaching the last page of a manga volume or EPUB in Taiyaku iOS is a dead end: `MangaReaderViewController` silently ignores further forward taps/swipes, and `BookReaderViewController` flashes `"End of book"`. To keep reading a series, the reader has to open the HUD, dismiss the full-screen reader, return to `SeriesDetailView`, find Volume N+1, and tap it.

This design adds a unified, low-friction **two-step end-of-volume handoff** across both the manga reader and the EPUB reader:
1. Trying to advance past the final page shows a small floating Liquid Glass notification pill naming what ended and what comes next (for example, `End of Vol. 1 · Tap again for Vol. 2`).
2. Advancing a second time (or tapping the pill directly) marks Volume N completed, flushes progress, and swaps smoothly into Volume N+1 **in place** inside the same full-screen reader session, carrying over the active edition when available.

Both manga/comics and EPUBs share the exact same interaction rhythm, visual pill, and state machine so switching between formats feels seamless.

---

## 2. Goals, Non-Goals, and Anti-Goals

### Goals
- **Identical UX across manga and EPUB:** Both `MangaReaderView` and `BookReaderView` use the same two-step arm-and-advance state machine and shared Liquid Glass notification pill.
- **Accidental-overshoot protection:** Reaching the final page does not immediately leave the volume; a reader must intentionally advance past the end once to arm the prompt, then advance again (or tap the pill) to switch volumes.
- **Input parity:** Tap-forward, swipe/pull past the final boundary (paged/spread RTL & LTR, manga vertical scroll, EPUB paged & scroll), and hardware keyboard forward (arrow keys respecting reading direction, Space, Page Down) all use the same two-step flow; tapping the armed pill advances immediately.
- **Flicker-free in-place volume swap:** Switching from Volume N to Volume N+1 happens inside the existing `.fullScreenCover` without dismissing/re-presenting the modal, flashing `SeriesDetailView`, or firing `didDismissReaderSession()` mid-transition.
- **Smart edition & media-kind carry-over:** Opening Volume N+1 stays within the same `MediaKind` (`.comic` → `.comic`, `.epub` → `.epub`) and preserves the current `editionKey` when Volume N+1 offers that edition, falling back cleanly to saved progress / default edition.
- **Reliable progress & offline recovery:** Volume N's completed progress is persisted and synced (when online) before switching; if Volume N+1 cannot be loaded (for example, offline and not downloaded), the reader shows a recoverable error with **Back to <Vol. N>**, **Try Again**, and **Close**.
- **Works across all sources:** Taiyaku servers, OPDS catalogs (indexed series), and Local imports all resolve the next volume from local SQLite (`CatalogStore.fetchVolumes`).
- **Pure-Swift testability:** Series ordering, edition carry-over, swipe-boundary math, and the two-step arm/disarm state machine live in pure Swift testable via `swift test --package-path clients/ios/Packages/TaiyakuKit` on macOS.

### Non-Goals
- **Previous-volume backward jump** (swiping backward past page 1 into Volume N-1) — deferred; easy to add later on the same host mechanism if desired.
- **Full-screen interstitial cover cards, ratings, or "Download Next Volume" prompts** — the user explicitly chose a small notification + second-tap flow rather than an interstitial screen.
- **Auto-downloading or pre-fetching Volume N+1 in the background** — Volume N+1 loads through the normal reader hydration path when confirmed.
- **Server-side or web changes** — `taiyaku-serve` and `web/` are untouched.
- **Vertical Japanese (`vertical-rl`) scroll-axis math** — owned by a separate parallel session (`ios-epub-vertical`).

### Anti-Goals (Failure Conditions)
- **Single-gesture double-fire:** A fast swipe that lands *on* the final page must never simultaneously arm the end-of-volume prompt, and a single overscroll bounce must never both arm and trigger the jump in one gesture.
- **Full-screen cover dismiss/re-present flicker:** Replacing `AppEnvironment.activeReaderSession` directly on `.fullScreenCover(item:)` would tear down and re-present the cover, flashing the screen underneath and colliding with `AppEnvironment`'s deferred deep-link (`taiyaku://connect`) and root-alert coordination.
- **Lost completion state:** Advancing into Volume N+1 while leaving Volume N stuck at 99% / unread on `SeriesDetailView` or Continue Reading.
- **Merge conflicts with `ios-epub-vertical`:** Modifying `BookThemeCSSGenerator.swift` or `BookChapterBoundaryDetector.swift` when a single boundary callback in `BookReaderViewController.swift` suffices.

---

## 3. Constraints

- **Parallel-branch isolation:** Another active session is building EPUB vertical Japanese (`tategaki`). This feature MUST NOT modify `BookThemeCSSGenerator.swift` or `BookChapterBoundaryDetector.swift`, and should keep edits in `BookReaderViewController.swift` minimal and localized (a single end-of-book callback + scroll-mode bottom overscroll hook).
- **Platform & build:** Deployment target is iOS 17.0+, universal iPhone + iPad. All UIKit/SwiftUI views remain guarded behind `#if canImport(UIKit)` where needed so `swift test --package-path clients/ios/Packages/TaiyakuKit` passes on macOS.
- **Liquid Glass conventions (`clients/ios/README.md`):** Use `TaiyakuDesign` primitives (`.taiyakuGlassSurface(in: Capsule(), role: .mediaOverlay(), interactive: ...)` and `TaiyakuChromeMetrics`), never nest glass-on-glass, and keep `#available(iOS 26.0, *)` + `.ultraThinMaterial`/Ink scrim fallbacks for iOS 17–18.
- **Zero binary assets in git** and zero changes to `Cargo.toml`, Rust crates, or `web/`.

---

## 4. Approaches Considered

### Approach A: Armed Liquid Glass Notification Pill + In-Place Session Swap (Selected)
- First forward advance past the final page arms a small bottom Liquid Glass pill (`End of Vol. 1 · Tap again for Vol. 2`) for 5 seconds (disarming immediately on backward turn, HUD toggle, edition switch, or jump).
- Second forward advance (or tapping the pill directly) flushes Volume N's completed progress and swaps the active `ReaderSession` in place inside a `ReaderSessionHostView` wrapping `ReaderPresentationView` (re-keyed via `.id(currentSession.id)`), keeping `RootNavigationView`'s single `.fullScreenCover` intact.
- **Why selected:** Matches the user's exact requested rhythm ("small notification + tap again", identical across manga and EPUB), eliminates modal dismiss/re-present flicker, preserves `AppEnvironment`'s modal/deep-link invariants, and stays isolated from the parallel vertical Japanese branch.

### Approach B: Armed Notification Pill + Replace `AppEnvironment.activeReaderSession`
- Same two-step UI, but advancing calls `environment.openReader(...)` directly, replacing the `.fullScreenCover(item:)` binding on `RootNavigationView`.
- **Why rejected:** SwiftUI dismisses and re-presents the full-screen cover when the bound item's identity changes, flashing `SeriesDetailView` between volumes and firing `didDismissReaderSession()` mid-handoff (which can race with queued deep links or root alerts).

### Approach C: Passive Persistent "Next Volume" Pill on the Final Page
- Shows the pill automatically as soon as the reader lands on the last page without waiting for an advance attempt.
- **Why rejected:** Draws chrome over the final page artwork or afterword text before the reader finishes it, and skips the explicit "file ended → tap again" confirmation rhythm requested by the user.

---

## 5. Detailed Design

### 5.1 Next-Volume & Edition Resolution (`NextVolumeResolver`)

Add a pure-Swift resolver (in `AppUI` alongside `AppEnvironment`, using `CoreModels` types) with a lightweight descriptor passed into both readers:

```swift
public struct NextVolumeHint: Sendable, Equatable {
    public let volumeID: String
    public let currentShortLabel: String   // e.g. "Vol. 1" or truncated title
    public let nextShortLabel: String      // e.g. "Vol. 2" or truncated title
    public let nextVolumeTitle: String
}
```

**Resolution rules:**
1. Fetch the series's volumes in canonical display order via `catalogStore.fetchVolumes(seriesID: currentVolume.seriesID, includeEPUB: true)` (`ORDER BY COALESCE(volumeNumber, 1e18) ASC, title ASC, id ASC` — matching `SeriesDetailView`).
2. Filter to volumes compatible with the active session's `MediaKind` (`activeMediaKind`, `.comic` or `.epub`):
   - A volume matches `.epub` if `volume.mediaKind == .epub` or any of its effective editions has `mediaKind == .epub`.
   - A volume matches `.comic` if `volume.mediaKind == .comic` or any of its effective editions has `mediaKind == .comic`.
3. Locate the current volume by `id` in the filtered list; if it is not found (e.g., an ad-hoc `openOPDSPublication` not indexed into a series) or is the last element, return `nil`.
4. Otherwise, select the immediately following volume (`filtered[index + 1]`).
5. **Edition carry-over** when constructing the next `ReaderSession`:
   - Inspect `effectiveEditions(for: nextVolume)` filtered to `activeMediaKind`.
   - Pick the edition key in strict precedence order:
     1. `currentEditionKey` if present in the filtered editions (e.g., `"jp"` → `"jp"`).
     2. `nextVolume.progress?.editionKey` if present in the filtered editions.
     3. First edition with `isDefault == true`.
     4. First filtered edition.
6. **Initial page / locator for Volume N+1:** Follow `AppEnvironment.openReader`'s existing rule: if Volume N+1 has incomplete saved progress for the chosen edition, resume it; if completed or unread, start at page 0 / beginning of chapter 0.
7. **Short label formatting (`shortLabel(for:)`):**
   - If `volume.volumeNumber` is present: format whole numbers as `"Vol. 2"` and fractional numbers cleanly as `"Vol. 2.5"` (avoiding trailing `.0`).
   - Otherwise: use `volume.title` trimmed (the UI applies single-line middle/tail truncation so long titles never wrap awkwardly).

### 5.2 Shared Two-Step State Machine (`EndOfVolumeCoordinator`)

Add a pure-Swift, `@MainActor` (or pure-logic value type + lightweight controller) state machine in `ReaderEngine` shared by both `MangaReaderView` and `BookReaderView`:

```swift
public enum EndOfVolumeBannerState: Sendable, Equatable {
    case hidden
    case armedNextVolume(NextVolumeHint)
    case endOfSeries(currentShortLabel: String)
}
```

**Transitions & timing:**
- **Constants:**
  - `armDuration`: `5.0` seconds (auto-disarms back to `.hidden`).
  - `endOfSeriesNoticeDuration`: `2.5` seconds (auto-dismisses back to `.hidden`).
  - `retriggerGuardInterval`: `0.25` seconds (250ms debounce immediately after transitioning `.hidden` → `.armedNextVolume` so a single physical overscroll bounce or paired scroll/tap callback cannot both arm and advance in one gesture).
- **Event: `handleAdvancePastEnd(nextVolume: NextVolumeHint?, currentShortLabel: String, now: Date)`:**
  - If `nextVolume == nil`:
    - Transition to `.endOfSeries(currentShortLabel: currentShortLabel)` and reset the 2.5s auto-dismiss timer. Never triggers volume advance.
    - Returns `.showEndOfSeries`.
  - If `nextVolume != nil`:
    - When state is `.hidden` or `.endOfSeries`:
      - Transition to `.armedNextVolume(nextVolume)`, record `armedAt = now`, start 5.0s disarm timer.
      - Returns `.armed(nextVolume)` (caller fires light haptic).
    - When state is `.armedNextVolume(let armed)`:
      - If `now.timeIntervalSince(armedAt) < retriggerGuardInterval`: ignore (bounce guard), returns `.ignored`.
      - Otherwise: transition to `.hidden`, cancel timer, return `.confirmed(armed)` (caller fires medium/soft confirmation haptic and triggers `onAdvanceToNextVolume`).
- **Event: `confirmArmedVolume()` (direct tap on the armed pill):**
  - Bypasses the 250ms bounce guard (a deliberate tap on the pill itself is unambiguous).
  - If currently `.armedNextVolume(let armed)`: transition to `.hidden`, cancel timer, return `.confirmed(armed)`.
- **Event: `disarm()`:**
  - Immediately clears state to `.hidden` and cancels any active timer.
  - Invoked on: leaving the final page/slot/chapter, opening the reader HUD, opening TOC/Search/Appearance/Edition sheets, or switching edition.

### 5.3 Shared Liquid Glass Notification Pill (`EndOfVolumeBannerView`)

Create a single shared SwiftUI view in `ReaderEngine` (`EndOfVolumeBannerView.swift`) used by both `MangaReaderView` and `BookReaderView`:

- **Layout & geometry:**
  - Floating bottom-centered capsule aligned to `TaiyakuChromeMetrics.bottomFloatMargin(isRegularWidth:)` (`12pt` regular / `20pt` compact bottom, `14pt` horizontal outer margin).
  - Uses `.taiyakuGlassSurface(in: Capsule(), role: .mediaOverlay(), interactive: isArmed)` (gives `Glass.clear` + Ink tint on iOS 26, `.ultraThinMaterial` + Ink scrim on iOS 17–18, legible over bright white manga/book pages and dark themes alike).
  - Never nests glass-on-glass.
- **Content:**
  - `.armedNextVolume(hint)`:
    - Rendered as a tappable `Button` calling `confirmArmedVolume()`.
    - Copy: `"End of \(hint.currentShortLabel) · Tap again for \(hint.nextShortLabel)"` with a subtle `chevron.forward` SF Symbol trailing icon (single line, `.lineLimit(1)`, `.truncationMode(.tail)`, `.font(.subheadline.weight(.medium))`, light foreground with subtle drop shadow matching existing reader media-overlay labels).
    - Accessibility: `.accessibilityLabel("End of \(hint.currentShortLabel). Next volume: \(hint.nextVolumeTitle)")`, `.accessibilityHint("Double-tap to open next volume.")`.
  - `.endOfSeries(let label)`:
    - Non-interactive capsule: `"End of \(label) · End of series"` (or `"End of series"` when `label` is empty).
    - Accessibility: `.accessibilityLabel("End of series")`.
- **Animation & coexistence:**
  - `.transition(.move(edge: .bottom).combined(with: .opacity))` with `.easeOut(duration: 0.18)`.
  - Opening the reader HUD calls `disarm()`, so the pill never collides with the bottom scrubber/filmstrip HUD.
  - In `BookReaderView`, while `EndOfVolumeBannerView` is visible, temporarily suppress `showSearchStepperPill` (or disarm on opening search) so two bottom pills never stack awkwardly.

### 5.4 Reader Boundary Detection (Manga + EPUB)

#### Manga Reader (`MangaReaderViewController` + `MangaReaderView`)
Add `public var onReachEndOfVolume: (@MainActor () -> Void)?` to `MangaReaderViewController`, and wire it through `MangaReaderView`:

1. **Tap-forward & hardware keyboard forward:**
   - In `stepForward(animated:)`, when `!slots.isEmpty` and `currentSlot == slots.count - 1` (already on the final slot), call `onReachEndOfVolume?()` instead of silently returning.
   - Because tap-zone handling (`handleTap(normalizedX:)`) and keyboard commands (if/when bound, plus add standard arrow/Space/PageUp/PageDown `UIKeyCommand`s if missing in `MangaReaderViewController` — verify during planning) route through `stepForward`, tap and keyboard share identical behavior automatically.
2. **Swipe-past-end (horizontal `.single` / `.doubleSpread` & `.vertical` scroll):**
   - Add a pure-Swift helper `MangaEndBoundaryDetector` (tested on macOS via `swift test`) that evaluates `scrollViewWillBeginDragging` + `scrollViewWillEndDragging`:
     - Record `dragStartWasAtEnd: Bool` in `scrollViewWillBeginDragging`:
       - Horizontal `.single` / `.doubleSpread`: `true` iff current settled slot is `slots.count - 1` (i.e., `displayIndex == 0` when `readingDirection == .rtl`, or `displayIndex == slots.count - 1` when `readingDirection == .ltr`).
       - Vertical `.vertical`: `true` iff `contentOffset.y >= maxOffsetY - 24` (where `maxOffsetY = max(0, contentSize.height - bounds.height)`).
     - In `scrollViewWillEndDragging(_:withVelocity:targetContentOffset:)`:
       - Require `dragStartWasAtEnd == true` (guarantees a swipe *onto* the final page can never simultaneously arm the banner!).
       - Horizontal RTL: trigger if `contentOffset.x < -overscrollThreshold` (e.g. `36pt`) OR (`contentOffset.x <= 2` and `velocity.x < -0.35`).
       - Horizontal LTR: trigger if `contentOffset.x > maxOffsetX + overscrollThreshold` OR (`contentOffset.x >= maxOffsetX - 2` and `velocity.x > 0.35`).
       - Vertical scroll: trigger if `contentOffset.y > maxOffsetY + overscrollThreshold` (e.g. `44pt`).
       - When triggered, dispatch `onReachEndOfVolume?()` on main actor.
   - Note: `MangaPageCell` pinch-zoom pans its inner `UIScrollView`; inner scroll views only hand off to the outer `UICollectionView` at edges, and `dragStartWasAtEnd` only evaluates the outer `collectionView` drag.
3. **Disarming:**
   - Whenever `currentPageIndex` / current slot moves away from the final slot, or `showHUD` becomes `true`, or edition changes, call `endOfVolume.disarm()`.

#### EPUB Reader (`BookReaderViewController` + `BookReaderView`)
Keep `BookReaderViewController.swift` edits strictly minimal and leave `BookThemeCSSGenerator.swift` and `BookChapterBoundaryDetector.swift` completely untouched:

1. Add `public var onReachEndOfBook: (@MainActor () -> Void)?` to `BookReaderViewController`.
2. In `turnToNextChapter()` (currently lines 518–523):
   ```swift
   guard currentChapterIndex + 1 < archive.spine.count else {
       if let onReachEndOfBook {
           onReachEndOfBook()
       } else {
           onNotice?("End of book")
       }
       return
   }
   ```
   This single hook automatically covers:
   - Paged tap-forward at end of final chapter (`turnToNextPage()` → `turnToNextChapter()`).
   - Paged swipe-past-end (`BookChapterBoundaryDetector.resolveEndDragging` → `.nextChapter` → `turnToNextChapter()`).
   - Hardware keyboard forward (`Right Arrow`, `Space`, `Page Down` → `turnToNextPage()` → `turnToNextChapter()`).
   - Scroll-mode tap-forward at bottom of final chapter (`turnToNextPage()` → `turnToNextChapter()`).
3. **Scroll-mode bottom overscroll pull:**
   - In `BookReaderViewController`'s `scrollViewWillBeginDragging` / `scrollViewWillEndDragging`, when `preferences.layoutMode == .scroll` and `currentChapterIndex == archive.spine.count - 1`:
     - Record `scrollDragStartAtBottom = (scrollView.contentOffset.y >= maxOffsetY - 24)`.
     - On `scrollViewWillEndDragging`, if `scrollDragStartAtBottom && scrollView.contentOffset.y > maxOffsetY + 44`, dispatch `turnToNextChapter()` on main actor (reusing the exact same `onReachEndOfBook` path).
4. **Disarming in `BookReaderView`:**
   - Call `endOfVolume.disarm()` whenever `bridge.snapshot.chapterIndex` changes, `bridge.snapshot.pageInChapter` moves backward (or changes away from final page), `bridge.showHUD` becomes `true`, `showSearchPanel`/`showTOCSheet`/`showAppearanceSheet`/`showEditionSheet` opens, or `activeEditionKey` changes.

### 5.5 In-Place Session Swap & Progress Lifecycle (`ReaderSessionHostView` + `AppEnvironment`)

Refactor `RootNavigationView`'s `.fullScreenCover(item: $environment.activeReaderSession)` presentation to host a thin `ReaderSessionHostView(initialSession: session)`:

```text
RootNavigationView
  └─ .fullScreenCover(item: $environment.activeReaderSession)
       └─ ReaderSessionHostView (owns currentSession + previousSession)
            └─ ReaderPresentationView(session: currentSession, ...)
                 .id(currentSession.id)
```

**Lifecycle & invariants:**
1. **Preparing a `ReaderSession` without mutating `activeReaderSession`:**
   - Extract `AppEnvironment.makeReaderSession(volume:editionKey:page:) -> ReaderSession` from `openReader(...)` so both `openReader` and in-place next-volume handoff construct sessions through one canonical code path (including edition filtering, saved-progress resume vs. completed restart, and regroup breakpoints).
2. **Computing `nextVolumeHint` for the active session:**
   - `ReaderPresentationView` asks `environment.nextVolumeCandidate(after: session.volume, activeEditionKey: currentKey, activeMediaKind: currentMediaKind)` (pure lookup in `CatalogStore`).
   - Re-evaluates if the user switches editions inside the current volume (so the carry-over key tracks the edition actually being read when the user reaches the end!).
3. **Executing the handoff (`advanceToNextVolume`):**
   - Step 1: Flush Volume N's completed progress synchronously to `ProgressStore` and trigger an immediate (non-debounced) remote sync if Volume N is on a Taiyaku server:
     - For manga: `pageIndex = max(0, totalPages - 1)`, `isCompleted = true`.
     - For EPUB: final chapter/locator (`bookProgress = 1.0`, `isCompleted = true`).
     - Ensure `flushPendingUserProgressIfNeeded()` also runs so no in-flight progress is dropped.
   - Step 2: Recalculate series unread count (`environment.recordSeriesProgressChange(seriesID: session.volume.seriesID)` — updates SQLite/UI unread counts **without** clearing `activeReaderSession`).
   - Step 3: Build `nextSession = environment.makeReaderSession(volume: nextVolume, editionKey: preferredEditionKey, page: nil)` (with `explicitEditionKey: nil` so if `preferredEditionKey` matches via carry-over we pass it intentionally — wait: pass `editionKey: carriedEditionKey` only when `nextVolume` actually has that edition key, and note that `prepareTaiyakuReader` respects `explicitEditionKey` so remote hydration keeps the carried-over edition rather than snapping back to another edition!).
   - Step 4: `ReaderSessionHostView` stores `previousSession` (snapshot of Volume N at its final page/locator) and replaces `currentSession = nextSession` inside a short `.easeInOut(duration: 0.18)` crossfade.
4. **Teardown ownership (critical bug prevention):**
   - `ReaderPresentationView.onDisappear` MUST ONLY cancel its own `editionSwitchTask` and call `flushPendingUserProgressIfNeeded()` — it must **NOT** call `environment.finishReaderSession(seriesID:)` (which sets `activeReaderSession = nil`).
   - `ReaderSessionHostView.onDisappear` (and explicit close buttons) calls `environment.finishReaderSession(seriesID: currentSession.volume.seriesID)` once when the full-screen reader actually closes.
5. **Error / offline recovery when Volume N+1 fails to open (handoff-scoped):**
   - If `nextSession` hits `loadError` (for example, offline and Volume N+1 is not downloaded, or network error), `ReaderPresentationView`'s existing "Unable to Open Volume" error view displays:
     - **Try Again** (existing)
     - **Back to <Vol. N>** (shown when `previousSession != nil`; restores `previousSession` in place so the reader isn't kicked out of the reader unexpectedly)
     - **Close** (existing; dismisses reader and refreshes `SeriesDetailView`)
   - **Comic handoff error promotion (builder-check call):** Today `prepareTaiyakuReader` does not throw offline when synced editions already have `pageCount > 0`, and OPDS direct-stream or download-only comics skip initial hydration and mount `MangaReaderView` directly. To ensure **Back to <Vol. N>** works reliably for offline manga handoffs *without* altering single-volume `openReader` or `prepareTaiyakuReader` semantics:
     - When `previousSession != nil` (i.e., an in-place next-volume handoff) and the target is a comic:
       1. If `makePageProvider(...)` returns `nil` or `pageCount == 0` for the resolved edition, immediately surface `loadError` (`"'<edition>' is not available offline."`) instead of mounting `MangaReaderView`'s empty-state view.
       2. Wire a lightweight `onInitialPageLoadFailure: (@MainActor (String) -> Void)?` callback from `MangaReaderViewController` → `MangaReaderView` → `ReaderPresentationView` that fires only if the initial target page fails to load before any page in the handoff session has rendered (promoting into `loadError` with **Try Again**, **Back to <Vol. N>**, and **Close**). Cached pages still open normally offline.
6. **Deep-link (`taiyaku://connect`) & modal compatibility:**
   - Because `RootNavigationView`'s `.fullScreenCover(item: $environment.activeReaderSession)` remains the exact same cover across volume transitions, `didPresentReaderSession()` and `didDismissReaderSession()` fire only once per overall reading session. If a `taiyaku://connect` deep link arrives during Volume N+1, setting `activeReaderSession = nil` cleanly dismisses `ReaderSessionHostView`, flushes Volume N+1's progress, and promotes the connect sheet as before.

---

## 6. Decisions Made vs. Left to the Builder

### Decided by the user
- Both manga/comics and EPUBs must behave identically at the end of a volume.
- Interaction: a small notification that the current volume ended, requiring a second tap/advance to open the next volume (Approach A: armed Liquid Glass pill + in-place session swap).
- Edition carry-over (same edition key + same media kind when available, else fallback to saved progress / default), `"End of series"` notice on the last volume, and input parity across tap/swipe/keyboard.

### Calls made here (confirm or override)
- **Auto-disarm timeout:** 5 seconds for the armed next-volume pill; 2.5 seconds for `"End of series"`.
- **Bounce guard:** 250ms debounce between arming and accepting a second swipe/tap trigger (direct tap on the pill bypasses the guard).
- **Direct tap on pill:** Tapping the armed pill itself advances immediately (in addition to tapping/swiping forward anywhere on the page).
- **Overscroll thresholds:** `36pt` horizontal overscroll (or `0.35` velocity at boundary) for paged manga; `44pt` vertical overscroll for continuous-scroll manga and scroll-mode EPUB.
- **Error recovery:** Show a **Back to <Vol. N>** button on `ReaderPresentationView`'s load-error view when an in-place handoff fails, and promote handoff-only comic offline/initial-page failures (nil provider, zero pages, or failed first page before any page renders) into `loadError` so offline manga handoffs recover identically to EPUBs without changing single-volume `openReader` behavior.
- **Carry-over & remote hydration:** Pass carried-over `editionKey` into `nextSession` so `prepareTaiyakuReader` keeps the reader's active edition (e.g., `"jp"` → `"jp"`) while still syncing/reconciling remote reading progress for that edition.

### Left to the builder (implementation plan phase)
- Exact haptic intensity selection (`light` on arm, `soft`/`medium` on confirm).
- Exact SwiftUI transition curve and accessibility identifier names for UI/unit tests.
- Whether `MangaReaderViewController` also needs `UIKeyCommand` additions if hardware keyboard arrows/Space aren't already wired there.
- Exact test fixture structure for `NextVolumeResolver`, `EndOfVolumeCoordinator`, `MangaEndBoundaryDetector`, and `ReaderSessionHostView` / `AppEnvironment` lifecycle tests.

---

## 7. Verification Plan

1. **Pure-Swift unit tests (`swift test --package-path clients/ios/Packages/TaiyakuKit`):**
   - `NextVolumeResolverTests`: series ordering, same-`MediaKind` filtering in mixed manga+EPUB series, edition carry-over precedence, last-volume / standalone returning `nil`, whole vs. fractional `shortLabel` formatting.
   - `EndOfVolumeCoordinatorTests`: hidden → armed → confirmed sequence, 250ms bounce guard, direct pill confirm bypassing guard, 5s auto-disarm, disarm on navigation/HUD, `nextVolume == nil` showing `"End of series"` without advancing.
   - `MangaEndBoundaryDetectorTests`: LTR and RTL horizontal overscroll & velocity detection, rejecting swipe *onto* the final page (`dragStartWasAtEnd == false`), vertical scroll bottom overscroll.
   - `AppUITests`: `makeReaderSession` parity with `openReader`, completed progress flush + unread count recalculation without clearing `activeReaderSession`, deep-link dismissal mid-Volume-N+1, handoff-scoped comic error promotion (nil provider / initial-page failure), and `previousSession` restoration on load error.
2. **Simulator builds:**
   - `xcodegen generate --spec clients/ios/project.yml`
   - Build for both iPhone and iPad Simulators (`xcodebuild ... build`).
3. **On-device verification (iPad Pro M5):**
   - Manga (RTL double-spread + single-page + vertical scroll): verify swipe/tap past final page arms pill, second tap/swipe opens Vol. 2 in-place with matching edition, Vol. 1 shows completed on Series Detail after closing, and final volume shows `"End of series"`.
   - EPUB (paged + scroll): verify tap/swipe past final page of final chapter arms identical pill, second tap/swipe opens Vol. 2 EPUB in-place, and offline failure offers **Back to Vol. 1**.
