# Taiyaku Web Seamless Next-Volume Flow Design (Manga + EPUB)

Date: 2026-12-15
Status: Ready for approval (builder check complete)
Location: `web/` (zero Rust server or `clients/ios/` changes)
Reference: PR #443 (`80c706c0`, iOS seamless next-volume flow for manga and EPUB)

---

## 1. Intent and Why

Today, reaching the first or last page of a manga volume or EPUB in the Taiyaku web reader is a dead end: `App.tsx` ignores further turns past the first or last group, and `BookReader.tsx` stops at the first or last page/scroll edge. To keep reading a series, the reader has to open chrome, return to the series page, find the next (or previous) volume, and open it.

This design ports PR #443's **bidirectional two-step volume-boundary flow** and **staged flash-free handoff** to the web client across both the manga/comic reader (`App.tsx`) and the EPUB book reader (`BookReader.tsx`):

1. Trying to move past the final page/edge shows a small floating notification pill naming what ended and what comes next (for example, `End of Vol. 1 · Click again for Vol. 2 ›`). Trying to move before the first page/edge mirrors the same flow backward (`‹ Start of Vol. 2 · Click again for Vol. 1`).
2. Advancing a second time (or clicking/tapping the pill directly) flushes progress (on forward confirmation, marking Vol. N completed only when its ending is visibly shown; §4.6), stages the incoming volume hidden at full viewport size until its first content is ready, swaps in place with zero flash, updates the URL via history replacement so Back still returns to the series page, and carries over the active edition when available.

---

## 2. Goals, Non-Goals, and Anti-Goals

### Goals
- **Full PR #443 parity across manga and EPUB:** Both `App.tsx` and `BookReader.tsx` share one pure-TypeScript adjacent-volume resolver (`nextVolume.ts`), one bidirectional state machine + pointer-anchored layout calculator (`volumeBoundary.ts`), one floating pill + loading pill component (`VolumeBoundaryBanner.tsx`), and one staged handoff host (`ReaderSessionHost.tsx`).
- **Accidental-overshoot protection:** Reaching the first or final page never leaves the volume by itself. The reader must intentionally push past the boundary once to arm the pill, then repeat the action (after a 250 ms bounce guard) or click/tap the pill directly to transition.
- **Web input parity:**
  - Outer-third mouse click and touch/pen tap (`Click again` / `Tap again`).
  - Horizontal touch/pointer swipe in comic paged/spread/compare modes (`Swipe again`).
  - Keyboard navigation respecting reading direction (`ltr`, `rtl`, and EPUB `vertical-rl`) (`Press again`).
  - Scroll-mode overscroll (comic scroll and EPUB scroll) via edge-pinned touch pull (`Swipe again`) and discrete wheel/trackpad gesture (`Scroll again`).
  - Screen-reader `TurnButtons` and polite `aria-live` status announcements.
- **Flash-free staged in-place handoff:** Mounting the incoming volume in a hidden, full-viewport staged slot while the active volume stays painted prevents any black/paper flash, preserves `App.tsx` and `BookReader.tsx`'s mount-once-per-work (`key={work}`) invariant, shows a floating loading pill with **Cancel** after 350 ms, and recovers from load or first-page failures with **Back to \<Vol. N\>**, **Try again**, and **Back to \<series/library\>** without reloading Vol. N.
- **Same-media-kind adjacency & edition carry-over:** Transitions stay within the active reader's media kind (`comic` → `comic`, `book` → `book`) and preserve the currently viewed edition key when the adjacent volume offers a visible edition of the same media kind with that key.
- **Preserved Back semantics:** Volume transitions replace the current reader history entry (`navigate(nextUrl, { replace: true, state })`), preserving `back.ts`'s `BENEATH` / `BENEATH_ADDRESS` markers and `useBackTracker`'s `pushedFrom` chain so Back (`L` or browser Back) returns straight to the series page (or original entry) rather than stepping backward through every volume read.
- **Reliable completion & progress persistence:** Forward handoff flushes pending writes and records completion evidence (O809 `end` field) before swapping; staged background instances never write progress until promoted.
- **Zero server changes:** Uses existing `GET /api/library/works/{slug}` (`workDetail`) and `GET /api/library/series/{id}` (`oneSeries`), respecting `?library=N` when opened from a library-narrowed series page.

### Non-Goals
- Rust server or API route changes (O811's global edition preference when opening unopened volumes from Continue or the series page remains a separate item).
- Full-screen interstitial cover screens, ratings, or speculative pre-loading of Vol. N+1 before the reader reaches the boundary.
- Any changes under `clients/ios/`.

### Anti-Goals (Failure Conditions)
- **Single-gesture double-fire:** A turn, swipe, or scroll that lands *on* the first or last page must never simultaneously arm the pill; a single overscroll drag or trackpad inertia fling must never both arm and confirm.
- **Flash or premature teardown:** Unmounting Vol. N before Vol. N+1 has decoded its first group (comic) or laid out / placed its initial page including `placeBookEnd` (book).
- **Staged reader side-effect leaks:** A hidden staged reader stealing `window` `keydown` events, overwriting `document.title`, firing `onSeries` / `useBack` history rewrites, accepting keyboard focus (`Tab`), or emitting `putProgress` calls before promotion.
- **Re-entrant `App.tsx` / `BookReader.tsx`:** Dropping `key={work}` on either reader would violate their structural mount-once-per-work assumptions.
- **Silent skipping of missing volumes:** Skipping over a missing Vol. 2 straight to Vol. 3 without telling the reader.

---

## 3. Approaches Considered

| Approach | Summary | Trade-offs | Decision |
| --- | --- | --- | --- |
| **A. Dual-mounted `ReaderSessionHost` in `Routes.tsx`** | Keep active reader mounted and visible while mounting incoming volume in a hidden, `inert`, full-viewport staged slot with a `staged` prop isolating global listeners, title, back-rewrites, and progress writes until `onReady` promotes it and replaces the URL. | Adds a `staged` isolation guard to `App.tsx` and `BookReader.tsx` and briefly holds two reader trees during the handoff window; delivers true zero-flash swaps (including EPUB layout & `placeBookEnd`), instant **Cancel**, and instant **Back to Vol. N** on load or initial-page errors without reloading Vol. N. | **Chosen** |
| **B. Data-only preload before single-mount swap** | Pre-fetch next sidecar or `/book` JSON while Vol. N stays mounted, then replace the route and mount Vol. N+1 from cached data. | Avoids `staged` prop, but EPUB pagination/`placeBookEnd` and comic wasm + first-image decode run after Vol. N unmounts (visible flash), and post-fetch errors must reload Vol. N on **Back**. | Rejected |
| **C. Re-entrant `App.tsx` / `BookReader.tsx`** | Drop `key={work}` and swap volumes internally inside each reader component. | Breaks the documented mount-once-per-work invariant across both ~4,000-line readers and risks stale refs, debounces, notes, and correction state. | Rejected |

---

## 4. Detailed Design

### 4.1 Adjacent Volume & Edition Resolution (`web/src/nextVolume.ts`)

Pure module with no React or DOM dependencies (tested in Vitest `node`).

- **Inputs:**
  - `currentSlug: string`
  - `works: readonly WorkCard[]` (already ordered in `SERIES_ORDER` by `GET /api/library/series/{id}`)
  - `kind: 'comic' | 'book'`
  - `activeEditionKey: string | undefined`
- **Media-kind filtering:**
  - `matchesMediaKind(work, kind)`:
    - For `'book'`: `work.editions.some((e) => e.book === true)`
    - For `'comic'`: `work.editions.some((e) => !e.book)`
  - Keep `work.slug === currentSlug || matchesMediaKind(work, kind)`.
  - Do **not** skip works where `unreadable(work)` is true (our call, matching iOS): if an adjacent volume's files are missing, attempting to open it surfaces the recoverable missing-files handoff error with **Back to \<Vol. N\>** rather than silently jumping past a gap in the series.
- **Adjacency:**
  - Find `currentIndex` of `currentSlug` in the filtered list.
  - Next volume is `filtered[currentIndex + 1]`; previous volume is `filtered[currentIndex - 1]`.
- **Short labels (`shortLabel(work)`):**
  - If `work.volume !== null`, format with `volumeWords(work.volume, work.volume_end)` from `readerTitle.ts` (`Vol. 1`, `Vol. 1.5`, `Vol. 1–3`).
  - Otherwise use `work.title.trim() || 'this volume'`.
- **Edition carry-over:**
  - Find an edition `e` in `target.editions` where `e.key === activeEditionKey` and `(kind === 'book' ? e.book === true : !e.book)`.
  - If found, `carriedEditionKey = activeEditionKey`; otherwise `undefined`.
  - For a comic handoff, pass the eligible keys from the catalog as `comicEditionKeys`. The full sidecar includes EPUB editions without identifying their media kind.
- **Output (`AdjacentVolumes`):**
  ```ts
  export interface AdjacentVolumeHint {
    slug: string
    currentShortLabel: string
    targetShortLabel: string
    targetTitle: string
    carriedEditionKey?: string
    comicEditionKeys?: readonly string[]
  }

  export interface AdjacentVolumes {
    currentShortLabel: string
    previous?: AdjacentVolumeHint
    next?: AdjacentVolumeHint
    inSeries: boolean
  }
  ```
- **Fetching series works in the reader:**
  - Both `App.tsx` and `BookReader.tsx` already call `workDetail(work)` and receive `detail.series: { id, title } | null`.
  - When `detail.series !== null`, fetch `oneSeries(detail.series.id, library)` where `library` is extracted from `beneathAddress(location.state)` via `libraryParam` (if opened from a library-narrowed series page) so adjacent resolution matches the library scope the reader entered from (our call).
  - Track a tri-state `seriesStatus: 'loading' | 'ready' | 'failed'`:
    - While `'loading'`, boundary attempts do **not** flash `"End of series"` / `"Start of series"` prematurely (ignored until series resolves).
    - If `detail.series === null` (unfiled standalone work), `seriesStatus` becomes `'ready'` with `inSeries: false` and no `previous`/`next`.
    - If `oneSeries` fails, `seriesStatus` becomes `'failed'` (no `previous`/`next`, treated as boundary notice only rather than blocking reading).
    - If `workDetail` fails, stop waiting for a neighbor and allow ordinary completion saves.

### 4.2 Bidirectional Boundary State Machine & Anchor Layout (`web/src/volumeBoundary.ts`)

Pure TypeScript port of iOS `EndOfVolumeStateMachine`, `VolumeBoundaryBannerLayout`, and boundary overscroll helpers (tested in Vitest `node`).

- **Timing & geometry constants:**
  - `ARM_DURATION_MS = 5000`
  - `SERIES_EDGE_DURATION_MS = 2500`
  - `RETRIGGER_GUARD_MS = 250`
  - `LOADING_PILL_DELAY_MS = 350`
  - `FINGER_CLEARANCE_PX = 72`
  - `HORIZONTAL_MARGIN_PX = 16`
  - `VERTICAL_OVERSCROLL_PX = 44`
  - `VERTICAL_EDGE_TOLERANCE_PX = 24`
  - `WHEEL_GESTURE_IDLE_MS = 250`
  - `WHEEL_OVERSCROLL_PX = 80`
- **Interactions & repeat labels (our call for web-native wording):**
  - `'tap'` → `'Tap again'` (touch/pen pointer)
  - `'click'` → `'Click again'` (mouse pointer and screen-reader `TurnButtons`)
  - `'swipe'` → `'Swipe again'` (horizontal swipe or edge-pinned touch pull)
  - `'scroll'` → `'Scroll again'` (discrete wheel/trackpad overscroll in scroll mode)
  - `'keyboard'` → `'Press again'` (keyboard arrows, Space, PageUp, PageDown)
- **Banner states:**
  ```ts
  export type VolumeBoundaryDirection = 'previous' | 'next'
  export type VolumeBoundaryInteraction =
    | 'tap'
    | 'click'
    | 'swipe'
    | 'scroll'
    | 'keyboard'

  export interface VolumeBoundaryAnchor {
    normalizedX: number // clamped to [0, 1]
    normalizedY: number // clamped to [0, 1]
  }

  export type VolumeBoundaryBannerState =
    | { kind: 'hidden' }
    | {
        kind: 'armed-next'
        hint: AdjacentVolumeHint
        interaction: VolumeBoundaryInteraction
      }
    | {
        kind: 'armed-previous'
        hint: AdjacentVolumeHint
        interaction: VolumeBoundaryInteraction
      }
    | { kind: 'end-of-series'; currentShortLabel: string; inSeries: boolean }
    | { kind: 'start-of-series'; currentShortLabel: string; inSeries: boolean }
  ```
- **Copy rules:**
  - `armed-next`: `End of ${hint.currentShortLabel} · ${repeatLabel} for ${hint.targetShortLabel}` (+ trailing chevron)
  - `armed-previous`: (leading chevron +) `Start of ${hint.currentShortLabel} · ${repeatLabel} for ${hint.targetShortLabel}`
  - `end-of-series`:
    - When `inSeries` is `true`: `End of ${label} · End of series` (or `End of series` if label is empty)
    - When `inSeries` is `false` (standalone unfiled work — our call): `End of ${label}` (or `End of volume` if label is empty)
  - `start-of-series`:
    - When `inSeries` is `true`: `Start of ${label} · Start of series` (or `Start of series` if label is empty)
    - When `inSeries` is `false` (standalone unfiled work — our call): `Start of ${label}` (or `Start of volume` if label is empty)
- **State machine transitions:**
  - `attemptBoundary(machine, { direction, target, currentShortLabel, inSeries, interaction, now })`:
    - If `target === undefined`: clears `armedAt`, transitions to `end-of-series` (`next`) or `start-of-series` (`previous`), returns action `'show-series-edge'`.
    - If already armed in the **same** `direction`:
      - If `now - armedAt < RETRIGGER_GUARD_MS`: returns `'ignored'` without mutating state.
      - Otherwise clears to `hidden` and returns `{ kind: 'confirmed', direction, hint }`.
    - Otherwise (was `hidden`, series-edge, or armed in the opposite direction):
      - Transitions to `armed-next` or `armed-previous`, sets `armedAt = now`, returns `{ kind: 'armed', direction, hint }`.
  - `confirmArmed(machine)`:
    - Immediately confirms an `armed-next` or `armed-previous` state (bypassing the 250 ms bounce guard), resets to `hidden`, returns `{ direction, hint }`.
  - `disarm(machine)`: resets to `hidden`, clears `armedAt`.
- **Pointer-anchored layout (`bannerCenterPoint`):**
  - Exact port of iOS `VolumeBoundaryBannerLayout.centerPoint`:
    - Without `anchor` (keyboard, wheel without pointer point, `TurnButtons`): centered horizontally (`containerWidth / 2`) at `maxCenterY` (`containerHeight - bottomSafeClearance - pillHeight / 2`).
    - With `anchor`: horizontally at `anchor.normalizedX * containerWidth` clamped within `[horizontalMargin + pillWidth / 2, containerWidth - horizontalMargin - pillWidth / 2]`; vertically `72px + pillHeight / 2` above `anchor.normalizedY * containerHeight` when that fits within `[topSafeClearance + pillHeight / 2, maxCenterY]`, else `72px + pillHeight / 2` below when that fits, else whichever clamped side leaves more clearance from the tap point.
    - When chrome/HUD bars are visible, `topSafeClearance` and `bottomSafeClearance` include the measured (or default) top/bottom chrome heights plus 10 px gap so the pill never overlaps open bars.
- **React hook (`useVolumeBoundary`):**
  - Owns the pure state machine, current `displayAnchor`, auto-disarm `setTimeout` (5000 ms for armed, 2500 ms for series edge, cancelled on confirm/disarm/unmount), and returns `{ bannerState, anchor, attempt, confirmArmed, disarm }`.

### 4.3 Boundary Detection Across Modes & Inputs

#### Shared Disarm & Guard Rules
- **Chrome open:** Having the top/bottom HUD chrome visible does **not** block arming or confirming a boundary attempt (parity with iOS).
- **Blocking overlays:** Boundary attempts are ignored (and any armed banner is immediately disarmed) when any modal/panel/overlay is open:
  - Comic (`App.tsx`): `pending` (correction mode), `panelMode === 'edit'` or `'review'`, `helpVisible`, `settingsVisible`, `creditsVisible`, `accountOpen`, or `staged === true` or handoff in flight.
  - Book (`BookReader.tsx`): `figure`, `footnote`, `pinning`, `selected`, `peek`, `panel !== undefined`, or `staged === true` or handoff in flight.
- **Disarm on real movement or edition change:** Any successful page/group/scroll move away from the boundary, or switching viewed edition (`Space` / digit keys / edition menu), calls `disarm()`.
- **Reflow:** In scroll mode, recheck the edge when the scrollport or content changes, and check the live scroll position again before confirming. Scroll/reflow departure checks and direct pill activation both use the tolerance the arming gesture used: `VERTICAL_EDGE_TOLERANCE_PX` for a touch pull (`'swipe'`), 2 px otherwise. If scrolling or a reflow carries the edge farther than that tolerance, the pill dismisses without navigating.
- **Escape key:** If a boundary banner is armed/visible and no higher overlay is open, pressing `Escape` disarms the banner before falling through to closing chrome or leaving the reader (our call).

#### Comic Reader (`App.tsx`)
- **Single-page, Two-page spread, and Compare modes (`mode !== 'scroll'`):**
  - Check boundary explicitly from the currently displayed group rather than inferring from an unchanged `applyIntent` result:
    - Only arm/confirm when `shown.kind === 'at'` (suppressing boundary arming on `gap` or `borrowed` pages so an unaligned or shorter edition in the middle of a volume never falsely triggers end-of-volume).
    - Compute the logical step `dir = stepFor(intent.by, readingRef.current)` (`+1` = forward, `-1` = backward) and find `currentGroupIndex` for `shown.slot` in `groupedRef.current`.
    - Forward boundary when `dir === 1 && currentGroupIndex === grouped.length - 1`; backward boundary when `dir === -1 && currentGroupIndex === 0`.
    - Because this checks the displayed group directly, peeking (`viewing !== authority`) on the final group still uses a clean 2-step arm-and-confirm flow rather than requiring 3 presses, and never writes `authority` while only armed.
  - **Anti-double-fire:** Moving *onto* the first or last group has `currentGroupIndex` not yet at the edge before the step, so it advances into that group and never arms on the same press; only a subsequent step while already on the edge group arms.
  - Pass trigger metadata (`{ interaction, anchor }`) into `readerIntent`:
    - `endPress` (`gestures.ts`): extend `PageGesture` turn variant or inspect tap vs swipe in `endPress` so tap passes `interaction: event.pointerType === 'mouse' ? 'click' : 'tap'` and swipe passes `interaction: 'swipe'`, both with `anchor: { normalizedX: (event.clientX - box.left) / box.width, normalizedY: (event.clientY - box.top) / box.height }` (clamped).
    - Keyboard (`onKeyDown` → `intentOf`): passes `interaction: 'keyboard'`, `anchor: undefined`.
    - `TurnButtons`: passes `interaction: 'click'`, `anchor: undefined`.
- **Vertical scroll mode (`mode === 'scroll'`):**
  - Uses a shared pure `ScrollBoundaryTracker` helper in `volumeBoundary.ts` attached to `.page-area`:
    - **Touch/pen drag pull:** On `pointerdown` / `touchstart`, record whether `scrollTop <= VERTICAL_EDGE_TOLERANCE_PX` (`startedAtTop`) and whether `scrollTop >= maxScroll - VERTICAL_EDGE_TOLERANCE_PX` (`startedAtBottom`). On release, if `startedAtBottom` and still at bottom and finger dragged upward (`startY - endY >= VERTICAL_OVERSCROLL_PX`) while scroll did not advance away from bottom → fire `'next'` with `'swipe'` and release anchor. Mirror for `startedAtTop` + downward drag (`endY - startY >= VERTICAL_OVERSCROLL_PX`) → `'previous'`.
    - **Mouse wheel / trackpad overscroll:** Track wheel gesture sessions separated by `WHEEL_GESTURE_IDLE_MS` (250 ms). A gesture records `startedAtStart` / `startedAtEnd` on its **first** wheel event (so scrolling *into* the edge during one momentum fling has `startedAtEnd === false` and can never arm on arrival). When `startedAtEnd` is true, `scrollTop >= maxScroll - 2`, and cumulative `deltaY >= WHEEL_OVERSCROLL_PX` (normalized via `wheelNotches` / pixel delta) → fire `'next'` with `'scroll'` once for that gesture, then mark the gesture consumed until a `>= 250 ms` idle gap starts a fresh gesture (so one fling cannot both arm and confirm). Mirror for `startedAtStart` + `deltaY <= -WHEEL_OVERSCROLL_PX` → `'previous'`.
    - **Keyboard in scroll mode:** When `ArrowDown`/`PageDown` fires at bottom edge (`scrollTop >= maxScroll - 2`) or `ArrowUp`/`PageUp` fires at top edge (`scrollTop <= 2`), fire `'next'` / `'previous'` with `'keyboard'`.

#### Book Reader (`BookReader.tsx`)
- **Paged mode (`pagedPref && !comparing` — horizontal LTR/RTL & Japanese `vertical-rl`, single page & two-page spread):**
  - Add pure helper `turnWithResult(text, by, transition)` (or have `turn` return `'moved' | 'boundary' | 'in-flight'`) in `bookPages.ts`:
    - Uses the exact same `base`, `target`, and `inFlight` math `turn()` already computes.
    - If `inFlight` is true and moving toward the edge, completes/snaps the in-flight slide and returns `'in-flight'` (never arming during a slide that just arrived at the edge).
    - If `Math.abs(target - base) < 1` (already settled at page 0 for `by < 0` or last page/spread for `by > 0`), returns `'boundary'`.
    - Otherwise scrolls/turns and returns `'moved'` (which disarms any active boundary pill).
  - **Tap/click on outer thirds:** In `BookReader.tsx`'s `onPointerUp` where `pageTurnedBy(text.current, event.clientX)` triggers `turnReading(page)`, pass `{ interaction: event.pointerType === 'mouse' ? 'click' : 'tap', anchor }` using the pointer's normalized coordinates inside `.book-area`. When `turnWithResult` returns `'boundary'`, invoke `boundary.attempt(page > 0 ? 'next' : 'previous', ...)`.
  - **Keyboard:** In `BookReader.tsx`'s `act()` (after `readLeftward` maps physical arrows for `vertical-rl`), `turnReading(by, { interaction: 'keyboard' })` invokes `boundary.attempt` on `'boundary'`.
  - **No touch-swipe boundary gesture in paged EPUB mode (decided by user):** Paged EPUBs remain tap/click + keyboard-driven (matching interior pages and preserving drag-to-select text for notes and dictionary lookup).
- **Scroll mode (`!pagedPref || comparing` — horizontal top-to-bottom and `vertical-rl` right-to-left):**
  - Attach `ScrollBoundaryTracker` along the active scroll axis (`vertical` for horizontal text; `horizontal` with `rtl` sign for `vertical-rl` where `scrollLeft` runs `0` → `-maxScroll`):
    - Edge-pinned touch pull (`44 px`) → `'swipe'` with release anchor.
    - Idle-separated discrete wheel/trackpad overscroll (`80 px`, `250 ms` idle gap) → `'scroll'`.
    - Keyboard (`ArrowDown`/`PageDown`/`ArrowUp`/`PageUp`, and `ArrowLeft`/`ArrowRight` in `vertical-rl`) when already at scroll start/end → `'keyboard'`.

### 4.4 Floating Notification Pill & Loading Pill (`web/src/VolumeBoundaryBanner.tsx`)

- **Boundary pill:**
  - Full-viewport overlay (`.volume-boundary-overlay`, `position: fixed; inset: 0; pointer-events: none; z-index: 25`).
  - Inside it, a positioned wrapper (`.volume-boundary-pill-anchor`, `position: absolute; transform: translate(-50%, -50%)`) placed at `bannerCenterPoint(...)` calculated from container dimensions, measured pill dimensions (`useLayoutEffect` + `ResizeObserver`), `anchor`, and chrome clearances.
  - Armed states render a `<button type="button" className="volume-boundary-pill volume-boundary-pill-armed">` (`pointer-events: auto`) with `aria-label` (e.g. `End of Vol. 1. Next volume: <title>. Activate to open.`). Clicking/tapping it calls `onConfirm()` directly (bypassing the 250 ms bounce guard).
  - `end-of-series` / `start-of-series` states render a non-interactive `<div className="volume-boundary-pill">`.
  - Includes a visually-hidden `<div role="status" aria-live="polite" className="visually-hidden">` that announces the active message for screen readers.
  - Truncation protection (matching PR #443's review fix): the current-volume label truncates with `text-overflow: ellipsis` before the action + target label (`· Click again for Vol. 2`) shrinks, so the repeat prompt and target volume stay legible on narrow phones.
  - Visual styling: dark translucent pill matching Taiyaku's reader chrome (`--surface` / dark reader ink ground with `backdrop-filter: blur(12px)`, crisp 1 px `--line` border, subtle shadow, `border-radius: 999px`, `--font-ui` at `--text-ui`, `10px 16px` padding, visible `:focus-visible` ring), animating scale `0.94 → 1` and opacity over `150ms ease-out` unless `prefers-reduced-motion` / motion preference disables animation.
- **Loading pill (`> 350 ms` during staged handoff):**
  - Rendered by `ReaderSessionHost` when `loadingVisible === true`, centered near bottom clearance (`bottom: max(20px, bottomSafeClearance)`), showing a subtle spinner/pulse + `Opening ${targetLabel}…` and a **Cancel** button (`pointer-events: auto`).

### 4.5 Staged Flash-Free Handoff Host (`web/src/ReaderSessionHost.tsx` & `web/src/Routes.tsx`)

- **Mounting topology in `Routes.tsx`:**
  - Instead of mounting `<WayOut key={work}>` directly per route change, `READER_ROUTES` renders `<ReaderSessionHost kind="comic" />` for `/read/:work` and `<ReaderSessionHost kind="book" />` for `/book/:work`.
  - Because `ReaderSessionHost` is keyed by `kind` (not `work`), switching from `/read/vol-1` to `/read/vol-2` keeps the host mounted!
- **Host state:**
  ```ts
  export interface VolumeHandoff {
    carriedEdition?: string
    landAtEnd?: boolean
  }

  interface ReaderSlot {
    readonly id: number
    readonly work: string
    readonly handoff?: VolumeHandoff
  }

  interface StagingSlot extends ReaderSlot {
    readonly direction: VolumeBoundaryDirection
    readonly fromWork: string
    readonly fromLabel: string
    readonly targetLabel: string
  }

  interface HandoffError {
    readonly failure: LoadFailure
    readonly targetWork: string
    readonly targetLabel: string
    readonly fromLabel: string
    readonly direction: VolumeBoundaryDirection
    readonly handoff: VolumeHandoff
  }
  ```
- **External URL sync:**
  - On mount, `active = { id: 1, work: urlWork }`.
  - When `urlWork` changes because the user clicked browser Back/Forward or navigated via a link (i.e. `urlWork !== promotedWorkRef.current` and `urlWork !== active.work`): cancel any `staging` / `handoffError` and replace `active = { id: nextId(), work: urlWork }`.
  - When `ReaderSessionHost` promotes `staging` → `active`, it records `promotedWorkRef.current = staging.work` and calls `navigate(nextPath, { replace: true, state: preservedBeneathState })`.
- **Preserving `back.ts` and `keptPage.ts` across volume handoffs:**
  - `WayOut` / `useBack` stays mounted inside `ReaderSessionHost` for the active reader:
    - When `ReaderSessionHost` calls `navigate(nextPath, { replace: true, state })`, it carries over `BENEATH` and `BENEATH_ADDRESS` from `location.state`.
    - In `back.ts`, `useBackTracker` already copies `pushedFrom` on `REPLACE`, and `useBack` skips rewriting when `stateText(state, BENEATH) === seriesPage`.
    - In `keptPage.ts`, update `underReader` so that when navigating from one reader route to another whose `beneathAddress(to.at.location.state)` matches the already-kept hidden page's `addressOf(pages.page)`, the kept hidden series page stays mounted instead of tearing down and rebuilding (still re-fetching fresh read-state via `Reveals` when the user eventually leaves the reader).
- **Staged DOM layer & input lock while staging (matching PR #443 `isInteractive`):**
  - The host owns reader fullscreen across slot changes and exits fullscreen when the reader session ends. While staging or showing the handoff error, a delivered `Escape` keydown goes to handoff cancellation or dismissal.
  - Active slot renders normally (`key={active.id}`, `staged={false}`). While `staging !== undefined`, the active slot stays painted and visible, and becomes non-interactive (`inert` + `pointer-events: none`, suppressing its `window` `keydown` handler via an `inputLocked={staging !== undefined || handoffError !== undefined}` prop) so stray taps, scrolls, or `Escape` cannot race promotion or trigger `onLeave` mid-handoff. Only `ReaderSessionHost`'s `Escape` cancel handler and the >350 ms loading pill's **Cancel** button remain interactive while staging.
  - Staging slot (when present) renders in `<div className="reader-stage-hidden" aria-hidden="true" inert>` (`position: fixed; inset: 0; visibility: hidden; pointer-events: none; z-index: -1`) with `key={staging.id}` and `staged={true}`.
  - Note: in React 19, `inert={true}` is supported natively as a boolean attribute (verify in `web/package.json` React version; fallback ref `el.inert = true` works universally in React 18/19 and jsdom).
- **`staged` isolation contract on `App.tsx` and `BookReader.tsx`:**
  - New optional props on both `App` and `BookReader`:
    ```ts
    staged?: boolean
    inputLocked?: boolean
    handoff?: VolumeHandoff
    onReady?: () => void
    onStageError?: (failure: LoadFailure) => void
    onVolumeTransition?: (request: VolumeTransitionRequest) => void
    ```
  - While `staged === true`:
    - `useDocumentTitle` is suppressed (only called when `!staged`).
    - Global `window` `keydown` listener is not attached (also suppressed when `inputLocked === true`).
    - `onSeries` callback is held until `!staged` (fires immediately when promoted).
    - `useProgressWrite` / `ComicEndObserver` / `BookReader` `save` / `useFlushOnHide` do not write progress while `staged === true` (and `useProgressWrite`'s initial-load skip stays synchronized so promotion does not spuriously write slot 0).
    - `onReady()` fires once first visible content has genuinely settled:
      - **Comic (`App.tsx`):** `session` is loaded AND either (a) the initial displayed group's image(s) have decoded (`onShown` / `drawnRef.current` settled for the initial group) or (b) the initial view is a `gap`. If any initial image fires an error while `staged` before `onReady`, call `onStageError({ kind: 'thrown', message: 'The first page could not be loaded.' })`.
      - **Book (`BookReader.tsx`):** `book` is loaded, initial `place` (including `placeBookEnd` when `handoff?.landAtEnd`) has run in `useLayoutEffect`, AND any visible opening/ending figures (`openingFigures` from `figuresShown(host)`) have settled (`complete` / `load` / `error`). If a figure image fails to load, promote gracefully anyway (never aborting a readable text book into `handoffError` over a broken illustration; our call). Non-illustrated opening pages fire `onReady` immediately after `useLayoutEffect` placement.
    - `onStageError(failure)` fires instead of rendering `<ReaderFailed>` / book error screen when loading fails while `staged`.
  - When promoted (`staged` flips `true → false` on the **same mounted instance** with the same `key={id}`):
    - Component stays mounted (zero re-fetch, zero re-layout, zero decode flash!).
    - Effects gated on `!staged` activate cleanly: `keydown`, `document.title`, `onSeries`, `onDrawn`, and progress tracking.
- **Cancel & Error Recovery:**
  - Pressing **Cancel** on the >350 ms loading pill or pressing `Escape` while `staging` is pending clears `staging` and `loadingVisible`; the active reader remains right where it was.
  - When `onStageError` fires: clear `staging` and `loadingVisible`, and set `handoffError`. Render a centered modal/overlay (`role="dialog"`, `aria-modal="true"`) styled consistently with `ReaderFailed.tsx`:
    - Heading: `Could not open ${handoffError.targetLabel}`
    - Alert message: same `not-found` / `missing` / `thrown` copy as `ReaderFailed`.
    - Actions:
      1. **Back to `${handoffError.fromLabel}`** (primary button, auto-focused): clears `handoffError`, immediately returning to the still-mounted active volume with zero reload.
      2. **Try again**: clears `handoffError` and starts a fresh `staging` attempt with a new `id`.
      3. **Back to `${leaveTo.phrase || 'library'}`**: calls `onLeave()`.
    - Pressing `Escape` while `handoffError` is open activates **Back to `${handoffError.fromLabel}`**.

### 4.6 Edition Carry-Over, `landAtEnd`, and Completion Flushing

- **Comic opening (`startup.ts` + `reading.ts`):**
  - Extend `restore(progress, hub, resolver, handoff?: VolumeHandoff)`:
    - During a comic handoff, check the carried and saved editions against `comicEditionKeys`. Prefer the sidecar's hub when it is eligible, or the first eligible key still in the sidecar for the default.
    - `valid(ed)` requires an eligible edition with a slot space in the resolver.
    - If `handoff?.landAtEnd`:
      - `edition = valid(handoff.carriedEdition) ? handoff.carriedEdition : (valid(progress?.edition) ? progress!.edition : hub)`.
      - `count = resolver.slotCount(edition)!`.
      - Return `{ authority: edition, slot: Math.max(0, count - 1), viewing: edition }`.
    - Else if `valid(handoff?.carriedEdition)`:
      - `carried = handoff!.carriedEdition!`.
      - If `progress && progress.edition === carried` and `0 <= progress.slot < resolver.slotCount(carried)!`:
        return `{ authority: carried, slot: progress.slot, viewing: carried }`.
      - If `progress && valid(progress.edition)` and `0 <= progress.slot < resolver.slotCount(progress.edition)!`:
        return `{ authority: progress.edition, slot: progress.slot, viewing: carried }` (opens at their saved position while displaying the carried edition without overwriting their saved authority until they navigate).
      - Else: return `{ authority: carried, slot: 0, viewing: carried }`.
    - Else: existing `restore` behavior unchanged.
  - When `handoff?.landAtEnd` is true in `App.tsx`:
    - In `scroll` mode, initial scroll lands at the bottom (`scrollTop = scrollHeight`) instead of top.
    - Treat arrival at the end of Vol. N-1 as a passive placement. `finishedEdition.current` tracks saved completion independently, so an explicit Next can still save an unfinished ending.
- **Book opening (`BookReader.tsx`):**
  - Compute opening `Place` with `handoff`:
    - `carried = handoff?.carriedEdition && loaded.editions[handoff.carriedEdition] ? handoff.carriedEdition : undefined`.
    - If `handoff?.landAtEnd`:
      - `targetEdition = carried ?? (resumed ? saved.edition : loaded.hub)`.
      - Set `landAtEndPending.current = true` and `opening = { edition: targetEdition, block: Math.max(0, loaded.editions[targetEdition].blocks.length - 1) }`.
      - In the layout placement effect, when `landAtEndPending.current` is true, call `placeBookEnd(host, targetEdition)` (reusing the exact same helper that restores ended books!) and clear `landAtEndPending.current = false`.
    - Else if `carried`:
      - If `resumed && saved.edition === carried`: resume at `saved.slot` (and `restoreEnd` if revision matches).
      - If `resumed && saved.edition !== carried`: map `saved.slot` via `counterpart(loaded, saved.edition, carried, saved.slot)` (falling back to block `0` if unmapped) and open in `carried`.
      - Else (unopened): open at block `0` (with leading figures) of `carried`.
    - Else: existing opening behavior unchanged.
- **Flushing & marking completed on handoff promotion (our call):**
  - Each `onVolumeTransition` request carries a `commitOutgoing()` callback from the active reader, which `ReaderSessionHost` invokes right when `staging` promotes (not before), so clicking **Cancel** or hitting a handoff error leaves Vol. N's saved position and `authority` completely untouched!
  - Confirming Next is navigation. Capture O809 completion evidence only when the outgoing ending is visible at confirmation, before the reader locks. Missing artwork can prevent a completion write while still allowing the handoff.
  - **Comic (`App.tsx`) `commitOutgoing()`:**
    - Flushes `writeProgress.flush()` and `saveNotes.flush()`.
    - If the final group of the viewed edition drew successfully and that edition does not already have a saved finish, writes its final slot, `at = resolver.memberPage(shown.edition, last)`, and `end: { kind: 'comic', at }`. Both images of a pair must be visible. This includes a fully shown peek.
  - **Book (`BookReader.tsx`) `commitOutgoing()`:**
    - Flushes `save.flush()` and pending notes writes.
    - If the served revision is not already recorded as finished and `bookEndView` verified the ending, sends `putProgress(work, { edition: place.edition, slot, end: { kind: 'epub', revision } })`, where `slot` is the ordinary resume block and `revision` is the served `progress_revision`.
  - Because `putProgress` is tracked by `api.ts`'s `progressSavedWithin`, any subsequent return to the series page or reopening Vol. N sees the flushed completion state.

---

## 5. Decisions Made vs. Left to the Builder

### Decided by the user
- Full PR #443 parity on web across both manga/comic (`App.tsx`) and EPUB (`BookReader.tsx`): bidirectional next + previous (landing at end), edition carry-over, pointer-anchored pill, gesture-aware copy, staged flash-free handoff with >350 ms Cancel pill and Back-on-error recovery.
- Approach A: dual-mounted `ReaderSessionHost` in `Routes.tsx` with `staged` isolation prop.
- Paged EPUB boundary triggers match existing `BookReader` inputs (outer-third taps/clicks + keyboard; no touch-swipe boundary gesture in paged EPUBs, keeping drag-to-select clean; scroll-mode EPUBs still support edge-pinned touch pull + wheel/trackpad overscroll + keyboard).

### Calls made here (confirm or override)
- **Web-native repeat wording:** `"Click again"` for mouse clicks and screen-reader `TurnButtons`, `"Tap again"` for touch/pen taps, `"Swipe again"` for swipes and touch pulls, `"Scroll again"` for wheel/trackpad overscroll, `"Press again"` for keyboard.
- **Standalone (unfiled) works:** Show `End of <label>` / `Start of <label>` instead of `"End of series"` / `"Start of series"` when `detail.series === null`.
- **Missing adjacent volumes:** Do not silently skip unreadable volumes (`unreadable(w)`); resolve the immediate adjacent same-media-kind volume and surface the missing-files error with **Back to \<Vol. N\>** if opened (matching iOS).
- **Library-narrowed series scope:** Read optional `?library=N` from `beneathAddress(location.state)` when calling `oneSeries`, so a reader opened from a narrowed library page advances only within that library's view of the series.
- **Wheel overscroll debounce:** Require an idle-separated wheel gesture (`>= 250 ms` gap, `>= 80 px` past edge) starting already at the edge so one trackpad momentum fling never both arrives and arms, or both arms and confirms.
- **Escape key precedence:** Pressing `Escape` while a boundary pill is visible disarms it before closing chrome or leaving the reader; pressing `Escape` while a handoff is loading cancels the handoff; pressing `Escape` on a handoff error returns to the previous volume.
- **Comic boundary suppression on gaps/borrowed pages & completion timing:** Only arm comic volume boundaries when `shown.kind === 'at'` at the first/last group (never on mid-volume gaps/borrowed pages). Commit Vol. N's completion flush inside `ReaderSessionHost` on promotion rather than on initial confirm so **Cancel** or handoff errors leave Vol. N's saved progress and `authority` untouched.
- **Book `onReady` figure gating:** Wait for `openingFigures` (visible cover/ending illustrations) to settle before promoting a staged book, promoting gracefully if a figure image fails so a broken image never blocks a readable EPUB.
- **Kept series page reuse:** Keep an already-mounted hidden series page in `keptPage.ts` when replacing `/read/vol-1` → `/read/vol-2` with the same `BENEATH_ADDRESS`.

### Left to the builder (implementation plan phase)
- Exact CSS class names, transitions, and SVG chevron markup in `VolumeBoundaryBanner.tsx`, `reader.css`, and `book.css` (within `tokens.css` contrast rules verified by `index.css.test.ts`).
- Exact decomposition of `ScrollBoundaryTracker` inside `volumeBoundary.ts` vs. a small sibling module.
- Exact test file organization across `web/tests/*.test.ts` (node), `web/tests/*.test.tsx` (jsdom), and `web/tests/*.browser.test.tsx` (Playwright browser).

---

## 6. Verification Plan

1. **Node unit tests (`*.test.ts`):**
   - `nextVolume.test.ts`: series ordering, same-media-kind filtering across mixed comic+book series, range-volume labels (`Vol. 1–3`), unnumbered fallback labels, edition carry-over precedence, standalone/first/last returning `undefined`, unreadable volumes preserved rather than skipped.
   - `volumeBoundary.test.ts`: bidirectional state machine (`hidden` → armed → confirmed), 250 ms bounce guard, direct pill confirm bypassing guard, opposite-direction switch re-arming, series-edge vs standalone copy, `bannerCenterPoint` clamping (near top/bottom/left/right edges, open HUD clearances, `anchor: undefined` fallback), `ScrollBoundaryTracker` anti-double-fire (arrival fling rejected, idle-separated second gesture confirms, touch pull threshold 44 px).
   - `reading.test.ts` / `startup.test.ts`: `restore` with `carriedEdition` (same edition progress, different edition progress, unopened) and `landAtEnd`.
   - `keptPage.test.ts`: replacing reader URL with matching `BENEATH_ADDRESS` preserves the hidden series page.
2. **jsdom component tests (`*.test.tsx`):**
   - `VolumeBoundaryBanner.test.tsx`: armed next/previous rendering, direct click confirmation, aria-live announcements, truncation priority on long titles, loading pill (>350 ms delay + Cancel).
   - `ReaderSessionHost.test.tsx`: staged mount stays `inert` and hidden until `onReady`, promotes without remounting, updates URL via `replace: true` preserving `BENEATH` / `BENEATH_ADDRESS`, Cancel unmounts staged cleanly, load error and comic first-page error render **Back to Vol. N** (restoring active with zero reload) / **Try again** / **Back to series**, external browser Back cancels staging.
   - `App.test.tsx` & `BookReader.test.tsx`: boundary arm + confirm via tap/click/swipe/keyboard (LTR, RTL, vertical-rl), chrome-open compatibility, panel-open suppression, disarm on navigation/edition swap, completion flush on forward confirm, `staged={true}` isolation (no keydown hijack, no title overwrite, no progress write until promoted), backward `landAtEnd`.
3. **Browser tests (`*.browser.test.tsx` via Playwright):**
   - Real layout verification of `VolumeBoundaryBanner` anchor positioning + HUD clamping, real `placeBookEnd` on backward EPUB handoff (horizontal paged, vertical-rl paged, and scroll), real comic decode-gated staged swap without flash, and scroll-mode overscroll gesture behavior.
4. **Full local gate & live check:**
   - Run `scripts/check-all.sh` (including `browser` project) and report its exact final line.
   - Verify against a real library in a browser across both a multi-volume manga series and a multi-volume EPUB series (desktop mouse/keyboard + mobile viewport touch) before merging.
