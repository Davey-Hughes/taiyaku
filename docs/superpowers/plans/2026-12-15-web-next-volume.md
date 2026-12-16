# Taiyaku Web Seamless Next-Volume Flow Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Port PR #443's bidirectional two-step volume-boundary pill and flash-free staged in-place handoff to both the web comic reader (`App.tsx`) and EPUB book reader (`BookReader.tsx`) with zero Rust server changes.

**Architecture:** Build pure TypeScript core modules for same-media-kind adjacent-volume resolution (`nextVolume.ts`) and bidirectional state machine / pointer-anchored layout / scroll-overscroll tracking (`volumeBoundary.ts`), render a shared floating pill and >350 ms loading pill (`VolumeBoundaryBanner.tsx`), and coordinate flash-free dual-mounted transitions inside a `ReaderSessionHost.tsx` wrapper in `Routes.tsx` that isolates staged readers until `onReady` promotes them and replaces the URL while preserving `back.ts` / `keptPage.ts` series-page state.

**Tech Stack:** TypeScript (~7.0), React 19, React Router 8, Vitest 5 (`node`, `jsdom`, and Playwright `browser` projects), Biome 2, Vite 8.

**Spec:** `docs/superpowers/specs/2026-12-15-web-next-volume-design.md`

## Global Constraints

- Work in a clean git worktree branched off `origin/main` (do not touch `clients/ios/` or Rust crates). Copy `web/node_modules` into the worktree rather than symlinking it (`AGENTS.md`).
- Zero new runtime or dev dependencies in `web/package.json`.
- Zero Rust server or API changes; use existing `GET /api/library/works/{slug}` (`workDetail`) and `GET /api/library/series/{id}` (`oneSeries`).
- Say "directory", never "folder", in UI text, docs, and new code.
- Keep comments focused on *why* / invariants (no history markers — `scripts/check-comments.mjs` fails them).
- Rule 1 (`startup.ts`): nothing except `App.tsx` value-imports `resolver.ts` (type-only imports are allowed).
- CSS colors must use `tokens.css` variables so `web/tests/index.css.test.ts` contrast checks stay green.
- Exact timing/geometry constants from spec: `ARM_DURATION_MS = 5000`, `SERIES_EDGE_DURATION_MS = 2500`, `RETRIGGER_GUARD_MS = 250`, `LOADING_PILL_DELAY_MS = 350`, `FINGER_CLEARANCE_PX = 72`, `HORIZONTAL_MARGIN_PX = 16`, `VERTICAL_OVERSCROLL_PX = 44`, `VERTICAL_EDGE_TOLERANCE_PX = 24`, `WHEEL_GESTURE_IDLE_MS = 250`, `WHEEL_OVERSCROLL_PX = 80`.
- Exact copy rules from spec:
  - Repeat labels: `'tap' -> 'Tap again'`, `'click' -> 'Click again'`, `'swipe' -> 'Swipe again'`, `'scroll' -> 'Scroll again'`, `'keyboard' -> 'Press again'`.
  - Armed next: `End of ${currentShortLabel} · ${repeatLabel} for ${targetShortLabel}` (+ trailing chevron).
  - Armed previous: (leading chevron +) `Start of ${currentShortLabel} · ${repeatLabel} for ${targetShortLabel}`.
  - End of series (`inSeries: true`): `End of ${label} · End of series` (or `End of series` if empty); standalone (`inSeries: false`): `End of ${label}` (or `End of volume` if empty).
  - Start of series (`inSeries: true`): `Start of ${label} · Start of series` (or `Start of series` if empty); standalone (`inSeries: false`): `Start of ${label}` (or `Start of volume` if empty).
- Paged EPUB boundary triggers use existing `BookReader` inputs only (outer-third clicks/taps + keyboard; no touch-swipe boundary gesture in paged EPUBs). Scroll-mode EPUBs support edge-pinned touch pull, discrete wheel/trackpad overscroll, and keyboard.

## Review Focus

1. **Staged reader side-effect isolation:** A hidden staged reader must never attach `window` `keydown` listeners, mutate `document.title`, fire `onSeries`, accept Tab focus (`inert`), or write `putProgress` before promotion; while staging is in flight, active-reader input must be locked so stray presses or `Escape` cannot race promotion or call `onLeave`. (Pinned in Tasks 5, 6, 7.)
2. **Wheel/trackpad momentum fling anti-double-fire:** Scrolling *into* the start or end edge in one fling must never arm on arrival; a second wheel burst inside `250 ms` must never confirm; only an idle-separated (`>= 250 ms`) gesture starting already at the edge and accumulating `>= 80 px` arms, and a subsequent idle-separated gesture confirms. (Pinned in Tasks 2, 8.)
3. **External navigation and Escape racing an in-flight handoff:** Pressing browser Back/Forward while Vol. N+1 is staging must abort staging cleanly and never let a late `onReady` overwrite the URL; pressing `Escape` while loading cancels staging without leaving Vol. N. (Pinned in Task 5.)
4. **Comic mid-volume gap/borrowed suppression and peeking (`viewing !== authority`):** A mid-volume `gap` or `borrowed` page with no paired offer must never arm end-of-volume; peeking on the final group must arm-and-confirm in 2 steps (never 3), and clicking Cancel or hitting an error must leave Vol. N's saved progress and `authority` untouched because completion flushes on promotion only. (Pinned in Task 6.)
5. **Broken opening/ending figure during staged EPUB handoff:** A failing cover or trailing illustration image on a staged EPUB must still settle and promote the readable book rather than hanging forever on the loading pill or aborting into `handoffError`. (Pinned in Tasks 7, 8.)

## File Structure

- Create `web/src/nextVolume.ts` — pure same-media-kind adjacent-volume resolver, short-label formatter, and edition carry-over selector.
- Create `web/src/volumeBoundary.ts` — pure bidirectional boundary state machine, pointer-anchored `bannerCenterPoint` layout calculator, and `ScrollBoundaryTracker` (touch pull + idle-separated wheel overscroll).
- Create `web/src/useVolumeBoundary.ts` — thin React hook wrapping `volumeBoundary.ts` timers, auto-disarm, and `oneSeries` lookup.
- Create `web/src/VolumeBoundaryBanner.tsx` — floating boundary pill overlay, polite `aria-live` status region, and >350 ms loading pill with Cancel.
- Create `web/src/ReaderSessionHost.tsx` — dual-mounted staging host owning `active`/`staging`/`handoffError`, input lock, `Escape` cancellation, URL replacement, and recoverable error dialog.
- Modify `web/src/reading.ts` & `web/src/startup.ts` — accept optional `VolumeHandoff` (`carriedEdition`, `landAtEnd`) in `restore` and `openWork`.
- Modify `web/src/keptPage.ts` — preserve an already-mounted hidden series page when replacing a reader URL with the same `BENEATH_ADDRESS`.
- Modify `web/src/Routes.tsx` — mount `ReaderSessionHost` for `/read/:work` and `/book/:work`.
- Modify `web/src/gestures.ts` — tag `turn` gestures with `via: 'tap' | 'swipe'` so `App.tsx` distinguishes click/tap vs swipe copy.
- Modify `web/src/App.tsx` — add `staged`, `inputLocked`, `handoff`, `onReady`, `onStageError`, `onVolumeTransition`; wire paged/spread/compare and scroll boundary triggers; flush completion in `commitOutgoing`; handle `landAtEnd`.
- Modify `web/src/bookPages.ts` — add `turnWithResult` returning `'moved' | 'boundary' | 'in-flight'`.
- Modify `web/src/BookReader.tsx` — add `staged`, `inputLocked`, `handoff`, `onReady`, `onStageError`, `onVolumeTransition`; gate `onReady` on `openingFigures` with error fallback; wire paged click/tap/keyboard and scroll touch-pull/wheel/keyboard boundaries (horizontal and `vertical-rl`); handle `landAtEnd` via `placeBookEnd` and `carriedEdition` via `counterpart`.
- Modify `web/src/styles/reader.css` & `web/src/styles/book.css` — styles for `.reader-stage-hidden`, `.volume-boundary-overlay`, `.volume-boundary-pill`, loading pill, and handoff error overlay using `tokens.css` variables.
- Create/update tests across `node` (`*.test.ts`), `jsdom` (`*.test.tsx`), and `browser` (`*.browser.test.tsx`).

---

### Task 1: Pure adjacent-volume and edition carry-over resolver

**Files:**
- Create: `web/src/nextVolume.ts`
- Test: `web/tests/nextVolume.test.ts`

**Interfaces:**
- Consumes: `WorkCard` (`web/src/library.ts`), `volumeWords` (`web/src/readerTitle.ts`)
- Produces:
  ```ts
  export type ReaderMediaKind = 'comic' | 'book'

  export interface AdjacentVolumeHint {
    readonly slug: string
    readonly currentShortLabel: string
    readonly targetShortLabel: string
    readonly targetTitle: string
    readonly carriedEditionKey?: string
  }

  export interface AdjacentVolumes {
    readonly currentShortLabel: string
    readonly previous?: AdjacentVolumeHint
    readonly next?: AdjacentVolumeHint
    readonly inSeries: boolean
  }

  export function volumeShortLabel(work: Pick<WorkCard, 'volume' | 'volume_end' | 'title'>): string
  export function resolveAdjacentVolumes(
    currentSlug: string,
    works: readonly WorkCard[],
    kind: ReaderMediaKind,
    activeEditionKey: string | undefined,
  ): AdjacentVolumes | undefined
  ```

- [ ] **Step 1: Write the failing unit tests in `web/tests/nextVolume.test.ts`**

Write tests covering:
- `volumeShortLabel`: whole number (`1` -> `'Vol. 1'`), fractional (`1.5` -> `'Vol. 1.5'`), range (`1, 3` -> `'Vol. 1–3'`), unnumbered title (`null, null, '  Side Story  '` -> `'Side Story'`), blank title (`null, null, '   '` -> `'this volume'`).
- `resolveAdjacentVolumes`:
  - Returns `undefined` when `currentSlug` is absent from `works`.
  - Resolves immediate `previous` and `next` in `works` order; first volume has `previous: undefined`, last volume has `next: undefined`.
  - Mixed series (comic + book works): `'comic'` skips book-only works, `'book'` skips comic-only works, and a mixed work containing both comic and book editions matches both kinds.
  - Edition carry-over: carries `activeEditionKey` only when the target volume has an edition with `e.key === activeEditionKey` AND matching media kind (`kind === 'book' ? e.book === true : !e.book`); otherwise `carriedEditionKey` is `undefined`.
  - Missing-file volumes (`missing > 0`): preserved as the immediate adjacent target rather than skipped.

- [ ] **Step 2: Run tests to verify they fail**

Run: `pnpm -C web exec vitest run --project node tests/nextVolume.test.ts`
Expected: FAIL because `../src/nextVolume` does not exist.

- [ ] **Step 3: Implement `web/src/nextVolume.ts`**

Implement `volumeShortLabel` (delegating numbered/range works to `volumeWords(work.volume, work.volume_end)` from `./readerTitle`) and `resolveAdjacentVolumes` matching the exact signature and filtering rules above.

- [ ] **Step 4: Run tests to verify they pass**

Run: `pnpm -C web exec vitest run --project node tests/nextVolume.test.ts`
Expected: PASS (all assertions green).

- [ ] **Step 5: Commit**

```bash
git add web/src/nextVolume.ts web/tests/nextVolume.test.ts
git commit -m "Add pure adjacent-volume and edition carry-over resolver"
```

---

### Task 2: Pure boundary state machine, anchor layout, and scroll overscroll tracker

**Files:**
- Create: `web/src/volumeBoundary.ts`
- Test: `web/tests/volumeBoundary.test.ts`

**Interfaces:**
- Consumes: `AdjacentVolumeHint` (`web/src/nextVolume.ts`)
- Produces:
  ```ts
  export const ARM_DURATION_MS = 5000
  export const SERIES_EDGE_DURATION_MS = 2500
  export const RETRIGGER_GUARD_MS = 250
  export const LOADING_PILL_DELAY_MS = 350
  export const FINGER_CLEARANCE_PX = 72
  export const HORIZONTAL_MARGIN_PX = 16
  export const VERTICAL_OVERSCROLL_PX = 44
  export const VERTICAL_EDGE_TOLERANCE_PX = 24
  export const WHEEL_GESTURE_IDLE_MS = 250
  export const WHEEL_OVERSCROLL_PX = 80

  export type VolumeBoundaryDirection = 'previous' | 'next'
  export type VolumeBoundaryInteraction = 'tap' | 'click' | 'swipe' | 'scroll' | 'keyboard'

  export interface VolumeBoundaryAnchor {
    readonly normalizedX: number
    readonly normalizedY: number
  }

  export type VolumeBoundaryBannerState =
    | { readonly kind: 'hidden' }
    | { readonly kind: 'armed-next'; readonly hint: AdjacentVolumeHint; readonly interaction: VolumeBoundaryInteraction }
    | { readonly kind: 'armed-previous'; readonly hint: AdjacentVolumeHint; readonly interaction: VolumeBoundaryInteraction }
    | { readonly kind: 'end-of-series'; readonly currentShortLabel: string; readonly inSeries: boolean }
    | { readonly kind: 'start-of-series'; readonly currentShortLabel: string; readonly inSeries: boolean }

  export type VolumeBoundaryAction =
    | { readonly kind: 'armed'; readonly direction: VolumeBoundaryDirection; readonly hint: AdjacentVolumeHint }
    | { readonly kind: 'confirmed'; readonly direction: VolumeBoundaryDirection; readonly hint: AdjacentVolumeHint }
    | { readonly kind: 'show-series-edge'; readonly direction: VolumeBoundaryDirection }
    | { readonly kind: 'ignored' }

  export interface VolumeBoundaryMachine {
    readonly state: VolumeBoundaryBannerState
    readonly armedAt?: number
  }

  export function initialBoundaryMachine(): VolumeBoundaryMachine
  export function clampAnchor(normalizedX: number, normalizedY: number): VolumeBoundaryAnchor
  export function repeatActionLabel(interaction: VolumeBoundaryInteraction): string
  export function bannerMessage(state: VolumeBoundaryBannerState): string | undefined
  export function attemptBoundary(
    machine: VolumeBoundaryMachine,
    input: {
      direction: VolumeBoundaryDirection
      target?: AdjacentVolumeHint
      currentShortLabel: string
      inSeries: boolean
      interaction: VolumeBoundaryInteraction
      now: number
    },
    guardMs?: number,
  ): { machine: VolumeBoundaryMachine; action: VolumeBoundaryAction }
  export function confirmArmedBoundary(
    machine: VolumeBoundaryMachine,
  ): {
    machine: VolumeBoundaryMachine
    confirmed?: { direction: VolumeBoundaryDirection; hint: AdjacentVolumeHint }
  }
  export function disarmBoundary(): VolumeBoundaryMachine

  export interface BannerLayoutInput {
    containerWidth: number
    containerHeight: number
    pillWidth: number
    pillHeight: number
    anchor?: VolumeBoundaryAnchor
    horizontalMargin?: number
    topSafeClearance: number
    bottomSafeClearance: number
    fingerClearance?: number
  }
  export function bannerCenterPoint(input: BannerLayoutInput): { x: number; y: number }

  export interface ScrollEdgeState {
    readonly atStart: boolean
    readonly atEnd: boolean
  }
  export interface ScrollBoundaryTracker {
    onDragStart(edge: ScrollEdgeState, coord: number): void
    onDragEnd(edge: ScrollEdgeState, coord: number, sign?: 1 | -1): VolumeBoundaryDirection | undefined
    onDragCancel(): void
    onWheel(edge: ScrollEdgeState, signedDelta: number, now: number): VolumeBoundaryDirection | undefined
    reset(): void
  }
  export function createScrollBoundaryTracker(): ScrollBoundaryTracker
  ```

- [ ] **Step 1: Write the failing unit tests in `web/tests/volumeBoundary.test.ts`**

Write tests covering:
- `repeatActionLabel` for all 5 interaction kinds (`Tap again`, `Click again`, `Swipe again`, `Scroll again`, `Press again`).
- `bannerMessage` for armed-next, armed-previous, end-of-series (`inSeries: true` vs `false` + empty label), start-of-series (`inSeries: true` vs `false` + empty label), and hidden (`undefined`).
- `attemptBoundary`:
  - `hidden` -> `armed-next` -> `ignored` within `< 250 ms` -> `confirmed` at `>= 250 ms` (resets to `hidden`).
  - `hidden` -> `armed-previous` -> `confirmed` after `>= 250 ms`.
  - Opposite direction while armed (`armed-next` + `'previous'`) immediately re-arms in the new direction (`armed-previous`) with fresh `armedAt`.
  - Missing `target` produces `end-of-series` / `start-of-series` and `show-series-edge`.
- `confirmArmedBoundary`: confirms immediately even at `0 ms` (bypasses bounce guard) and returns `confirmed: undefined` when not armed.
- `bannerCenterPoint`:
  - `anchor: undefined` centers horizontally at `containerHeight - bottomSafeClearance - pillHeight / 2`.
  - `anchor` places pill `72 + pillHeight / 2` above tap when room exists; flips below when near top safe clearance; picks larger gap when squeezed; clamps horizontally within `[margin + pillWidth/2, width - margin - pillWidth/2]`; handles non-finite inputs safely.
- `createScrollBoundaryTracker` (Review Focus #2):
  - Drag pull: `startedAtEnd: false` arriving at bottom never fires; `startedAtEnd: true` pulling `43 px` does not fire; pulling `>= 44 px` while still at end fires `'next'`; mirrored for `'previous'`; `sign: -1` handles `vertical-rl` reversed axis.
  - Wheel overscroll: wheel fling starting with `atEnd: false` and arriving at `atEnd: true` does not fire; starting at `atEnd: true` with cumulative delta `>= 80 px` fires `'next'` once and consumes that gesture so further events within `< 250 ms` return `undefined`; after a `>= 250 ms` idle gap, a second `>= 80 px` gesture fires `'next'` again.

- [ ] **Step 2: Run tests to verify they fail**

Run: `pnpm -C web exec vitest run --project node tests/volumeBoundary.test.ts`
Expected: FAIL because `../src/volumeBoundary` does not exist.

- [ ] **Step 3: Implement `web/src/volumeBoundary.ts`**

Implement all pure functions and `createScrollBoundaryTracker`, porting `VolumeBoundaryBannerLayout.centerPoint` arithmetic directly from PR #443 (`80c706c0`).

- [ ] **Step 4: Run tests to verify they pass**

Run: `pnpm -C web exec vitest run --project node tests/volumeBoundary.test.ts`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add web/src/volumeBoundary.ts web/tests/volumeBoundary.test.ts
git commit -m "Add pure volume-boundary state machine, layout, and overscroll tracker"
```

---

### Task 3: `useVolumeBoundary` hook and `VolumeBoundaryBanner` UI + CSS

**Files:**
- Create: `web/src/useVolumeBoundary.ts`
- Create: `web/src/VolumeBoundaryBanner.tsx`
- Modify: `web/src/styles/reader.css` (append `.volume-boundary-*`, `.reader-stage-hidden`, and `.handoff-error-*` rules)
- Modify: `web/src/styles/book.css` (ensure `.volume-boundary-overlay` clears book chrome cleanly if book-specific overrides are needed)
- Test: `web/tests/VolumeBoundaryBanner.test.tsx`

**Interfaces:**
- Consumes: `AdjacentVolumeHint`, `AdjacentVolumes`, `ReaderMediaKind`, `resolveAdjacentVolumes`, `volumeShortLabel` (`nextVolume.ts`); `oneSeries`, `libraryParam`, `type WorkDetail` (`library.ts`); `beneathAddress` (`back.ts`); state machine & layout from `volumeBoundary.ts`
- Produces:
  ```ts
  export interface VolumeTransitionRequest {
    readonly direction: VolumeBoundaryDirection
    readonly hint: AdjacentVolumeHint
    readonly commitOutgoing: () => void
  }

  export function useVolumeBoundary(options: {
    work: string
    kind: ReaderMediaKind
    detail: WorkDetail | undefined
    activeEditionKey: string | undefined
    staged: boolean
    disabled: boolean
    library?: number
    onConfirm: (direction: VolumeBoundaryDirection, hint: AdjacentVolumeHint) => void
  }): {
    readonly bannerState: VolumeBoundaryBannerState
    readonly anchor: VolumeBoundaryAnchor | undefined
    readonly attempt: (
      direction: VolumeBoundaryDirection,
      interaction: VolumeBoundaryInteraction,
      anchor?: VolumeBoundaryAnchor,
    ) => void
    readonly confirmArmed: () => void
    readonly disarm: () => void
  }

  export interface VolumeBoundaryBannerProps {
    state: VolumeBoundaryBannerState
    anchor?: VolumeBoundaryAnchor
    chromeVisible: boolean
    topClearance?: number
    bottomClearance?: number
    animated?: boolean
    onConfirm: () => void
  }
  export function VolumeBoundaryBanner(props: VolumeBoundaryBannerProps): ReactNode

  export interface VolumeLoadingPillProps {
    label: string
    onCancel: () => void
  }
  export function VolumeLoadingPill(props: VolumeLoadingPillProps): ReactNode
  ```

- [ ] **Step 1: Write the failing component & hook tests in `web/tests/VolumeBoundaryBanner.test.tsx`**

Write jsdom tests covering:
- `VolumeBoundaryBanner`:
  - Renders nothing visible when `state.kind === 'hidden'`.
  - Renders an interactive `<button>` with `aria-label` naming current & target volume title for `armed-next` (with trailing chevron) and `armed-previous` (with leading chevron); clicking calls `onConfirm`.
  - Renders current-volume text in a truncating span (`min-width: 0; overflow: hidden; text-overflow: ellipsis`) and action+target text in a `flex-shrink: 0` span so long unnumbered titles never truncate the repeat prompt.
  - Renders non-interactive pill and polite `role="status"` text for `end-of-series` and `start-of-series` (both `inSeries: true` and `false`).
- `VolumeLoadingPill`:
  - Renders `Opening Vol. 2…` and a `Cancel` button that invokes `onCancel`.
- `useVolumeBoundary`:
  - While `oneSeries` is still pending, `attempt('next', 'click')` does NOT flash `end-of-series`.
  - Once `oneSeries` resolves, first `attempt` arms and auto-disarms after `5000 ms` (`vi.advanceTimersByTime`); second `attempt` after `>= 250 ms` calls `onConfirm(direction, hint)`; `end-of-series` auto-disarms after `2500 ms`.
  - Changing `activeEditionKey` or setting `disabled: true` immediately disarms an armed pill.
  - Passes `library` query argument through to `oneSeries(series.id, library)`.
  - Unfiled work (`detail.series === null`) transitions immediately to `inSeries: false` without calling `oneSeries`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `pnpm -C web exec vitest run --project jsdom tests/VolumeBoundaryBanner.test.tsx`
Expected: FAIL because `VolumeBoundaryBanner` and `useVolumeBoundary` do not exist.

- [ ] **Step 3: Implement `web/src/useVolumeBoundary.ts`, `web/src/VolumeBoundaryBanner.tsx`, and CSS rules in `web/src/styles/reader.css`**

- `useVolumeBoundary.ts`: fetches `oneSeries(detail.series.id, library)` when `!staged && detail?.series` (aborting/ignoring stale responses on cleanup), memoizes `AdjacentVolumes` from `resolveAdjacentVolumes`, tracks auto-disarm timeout ref, and disarms on `disabled`, `staged`, or `activeEditionKey` change.
- `VolumeBoundaryBanner.tsx`: renders `.volume-boundary-overlay` (`position: fixed; inset: 0; pointer-events: none; z-index: 25`), measures the pill element via `useLayoutEffect` + `ResizeObserver` (with safe jsdom fallback when `ResizeObserver` is absent or rect is 0), computes `bannerCenterPoint`, renders `<button>` for armed states and `<div>` for series-edge states, plus `<div role="status" aria-live="polite" className="visually-hidden">`. Also exports `VolumeLoadingPill`.
- `web/src/styles/reader.css`: add styles for `.reader-stage-hidden`, `.volume-boundary-overlay`, `.volume-boundary-pill-anchor`, `.volume-boundary-pill`, `.volume-boundary-pill-armed`, `.volume-boundary-loading`, and `.handoff-error-backdrop` using `tokens.css` variables (`--surface`, `--text`, `--line`, `--accent`, `--font-ui`, `--text-ui`) and honoring `@media (prefers-reduced-motion: reduce)`.

- [ ] **Step 4: Run tests and CSS contrast checks**

Run: `pnpm -C web exec vitest run --project jsdom tests/VolumeBoundaryBanner.test.tsx && pnpm -C web exec vitest run --project node tests/index.css.test.ts`
Expected: PASS for both test files.

- [ ] **Step 5: Commit**

```bash
git add web/src/useVolumeBoundary.ts web/src/VolumeBoundaryBanner.tsx web/src/styles/reader.css web/tests/VolumeBoundaryBanner.test.tsx
git commit -m "Add useVolumeBoundary hook and floating boundary banner UI"
```

---

### Task 4: Comic handoff restoration (`carriedEdition` + `landAtEnd`) and `keptPage.ts` series-page reuse

**Files:**
- Modify: `web/src/reading.ts:57-73`
- Modify: `web/src/startup.ts:126-172`
- Modify: `web/src/keptPage.ts:133-145,200-206`
- Test: `web/tests/reading.test.ts`
- Test: `web/tests/startup.test.ts`
- Test: `web/tests/keptPage.test.ts`

**Interfaces:**
- Produces:
  ```ts
  // web/src/reading.ts
  export interface VolumeHandoff {
    readonly carriedEdition?: string
    readonly landAtEnd?: boolean
  }

  export function restore(
    progress: StoredProgress | undefined,
    hub: string,
    resolver: Resolver,
    handoff?: VolumeHandoff,
  ): ReadingState

  // web/src/startup.ts
  export function openWork(
    ports: StartupPorts,
    slug: string,
    handoff?: VolumeHandoff,
  ): Promise<Opened>
  ```

- [ ] **Step 1: Write the failing unit tests in `web/tests/reading.test.ts`, `web/tests/startup.test.ts`, and `web/tests/keptPage.test.ts`**

Add tests covering:
- `reading.test.ts`:
  - `restore` with `{ carriedEdition: 'jp' }` and `progress: undefined` -> `{ authority: 'jp', slot: 0, viewing: 'jp' }`.
  - `restore` with `{ carriedEdition: 'jp' }` and `progress: { edition: 'jp', slot: 12 }` -> `{ authority: 'jp', slot: 12, viewing: 'jp' }`.
  - `restore` with `{ carriedEdition: 'jp' }` and `progress: { edition: 'en', slot: 12 }` -> `{ authority: 'en', slot: 12, viewing: 'jp' }` (shows carried edition at saved position without clobbering authority).
  - `restore` with `{ carriedEdition: 'missing' }` falls back to normal `restore(progress, hub, resolver)`.
  - `restore` with `{ carriedEdition: 'jp', landAtEnd: true }` -> `{ authority: 'jp', slot: count - 1, viewing: 'jp' }`.
  - `restore` with `{ landAtEnd: true }` and no valid `carriedEdition` -> final slot of `progress.edition` (if valid) else `hub`.
- `startup.test.ts`:
  - `openWork(ports, slug, { carriedEdition: 'jp', landAtEnd: true })` passes `handoff` to `restore` and seeds `previous` relative to `state.authority`.
- `keptPage.test.ts`:
  - Replacing `/read/vol-1` with `/read/vol-2` carrying the same `BENEATH_ADDRESS` (`/series/7?edition=jp`) keeps the already-mounted hidden `page` (`page.id` unchanged, `pending: undefined`).
  - Replacing `/read/vol-1` with `/read/other-series` carrying a different `BENEATH_ADDRESS` still drops the old kept page and sets `pending`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `pnpm -C web exec vitest run --project node tests/reading.test.ts tests/startup.test.ts tests/keptPage.test.ts`
Expected: FAIL on the new assertions.

- [ ] **Step 3: Implement updates in `web/src/reading.ts`, `web/src/startup.ts`, and `web/src/keptPage.ts`**

- `reading.ts`: export `VolumeHandoff` and update `restore` with the exact precedence from §4.6 of the spec.
- `startup.ts`: accept optional `handoff?: VolumeHandoff` on `openWork` and forward it to `restore`.
- `keptPage.ts`: in `underReader`, when `readerAt(from)` and `pages.page !== undefined && beneathAddress(to.at.location.state) === addressOf(pages.page)`, preserve `pages.page` instead of setting `page: undefined`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `pnpm -C web exec vitest run --project node tests/reading.test.ts tests/startup.test.ts tests/keptPage.test.ts`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add web/src/reading.ts web/src/startup.ts web/src/keptPage.ts web/tests/reading.test.ts web/tests/startup.test.ts web/tests/keptPage.test.ts
git commit -m "Support handoff edition carry-over, landAtEnd, and kept series page reuse"
```

---

### Task 5: `ReaderSessionHost` and `Routes.tsx` staged handoff wiring

**Files:**
- Create: `web/src/ReaderSessionHost.tsx`
- Modify: `web/src/Routes.tsx:85-167,298-305`
- Test: `web/tests/ReaderSessionHost.test.tsx`
- Test: `web/tests/Routes.test.tsx`

**Interfaces:**
- Consumes: `ReaderMediaKind` (`nextVolume.ts`), `VolumeHandoff` (`reading.ts`), `LOADING_PILL_DELAY_MS`, `VolumeBoundaryDirection` (`volumeBoundary.ts`), `VolumeTransitionRequest` (`useVolumeBoundary.ts`), `VolumeLoadingPill` (`VolumeBoundaryBanner.tsx`), `LoadFailure` (`ReaderFailed.tsx`), `BENEATH`, `BENEATH_ADDRESS`, `useBack`, `type Destination` (`back.ts`), `ReaderDrawn` (`keptPage.ts`), `readsSeriesUnder` (`browseModule.ts`)
- Produces:
  ```ts
  export interface ReaderHostProps {
    work: string
    onLeave: () => void
    leaveTo: Destination
    leavesToSeries: boolean
    onSeries: (series: WorkDetail['series']) => void
    putsSeriesUnder: boolean
    onDrawn: () => void
    library?: number
    staged?: boolean
    inputLocked?: boolean
    handoff?: VolumeHandoff
    onReady?: () => void
    onStageError?: (failure: LoadFailure) => void
    onVolumeTransition?: (request: VolumeTransitionRequest) => void
  }

  export function ReaderSessionHost({
    kind,
    draw,
  }: {
    kind: ReaderMediaKind
    draw: (props: ReaderHostProps) => ReactNode
  }): ReactNode
  ```

- [ ] **Step 1: Write the failing tests in `web/tests/ReaderSessionHost.test.tsx`**

Write jsdom tests using a lightweight stub reader component passed to `draw` covering:
- **Staged mount & zero-remount promotion (Review Focus #1):**
  - Calling `onVolumeTransition` mounts Vol. 2 in `.reader-stage-hidden` (`aria-hidden="true"`, `inert`) with `staged: true` and passes `inputLocked: true` to Vol. 1.
  - While staging, Vol. 1 stays mounted and visible.
  - When Vol. 2 fires `onReady`, `commitOutgoing()` runs, Vol. 2 is promoted with the **same mount instance** (its ref/mount counter stays `1`, `staged` flips `true -> false`), Vol. 1 unmounts, and the URL replaces to `/read/vol-2` (or `/book/vol-2`) preserving `BENEATH` and `BENEATH_ADDRESS` in `location.state`.
- **>350 ms loading pill & Cancel:**
  - Loading pill is hidden at `349 ms` and visible at `350 ms` (`Opening Vol. 2…` + `Cancel`).
  - Clicking `Cancel` or pressing `Escape` unmounts the staged reader, clears `inputLocked` on Vol. 1, does NOT call `commitOutgoing()`, and keeps the URL on `/read/vol-1`.
- **Handoff error recovery:**
  - When staged Vol. 2 calls `onStageError({ kind: 'missing', work: 'vol-2' })`, `handoffError` dialog renders `Could not open Vol. 2`, the missing-files message, **Back to Vol. 1**, **Try again**, and **Back to the series** (or library). `commitOutgoing()` was NOT called.
  - Clicking **Back to Vol. 1** (or pressing `Escape`) closes the dialog and leaves Vol. 1 interactive with mount count still `1` (zero reload).
  - Clicking **Try again** mounts a fresh staged Vol. 2 instance (incremented `id`).
  - Clicking **Back to the series** calls `onLeave()`.
- **External navigation racing staging (Review Focus #3):**
  - If the router URL changes externally (e.g. browser Back or navigating to `/read/vol-9`) while Vol. 2 is staging, staging is cancelled immediately and a late `onReady` from the abandoned Vol. 2 does not overwrite `/read/vol-9`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `pnpm -C web exec vitest run --project jsdom tests/ReaderSessionHost.test.tsx`
Expected: FAIL because `../src/ReaderSessionHost` does not exist.

- [ ] **Step 3: Implement `web/src/ReaderSessionHost.tsx` and wire `web/src/Routes.tsx`**

- `ReaderSessionHost.tsx`:
  - Uses `useParams`, `useLocation`, `useNavigate`, `useBack`, and `ReaderDrawn`. Computes optional `library` from `beneathAddress(location.state)` via `libraryParam` (ignoring `'invalid'`) and passes it to `draw` so `App` and `BookReader` remain router-free in unit tests.
  - Holds `active`, `staging`, `loadingVisible` (350 ms timer), and `handoffError` state plus monotonic `nextSlotId` and `promotedWorkRef`.
  - Listens for `window` `keydown` (`Escape`) only while `staging !== undefined || handoffError !== undefined` (calling `event.preventDefault()` and `event.stopImmediatePropagation()` so the active reader never intercepts it).
  - Renders active slot (with `inert` + `pointer-events: none` wrapper when locked), hidden staging slot (`className="reader-stage-hidden"`, `aria-hidden="true"`, `inert`), `VolumeLoadingPill` when `loadingVisible`, and accessible error dialog when `handoffError` is set.
  - On promotion: calls `staging.commitOutgoing()`, updates `active` to `{ id: staging.id, work: staging.work, handoff: staging.handoff }`, clears `staging`, records `promotedWorkRef.current = staging.work`, and calls `navigate(nextPath, { replace: true, state: preservedState })` carrying forward `BENEATH` and `BENEATH_ADDRESS`.
- `Routes.tsx`: replace `Reader` / `BookRoute` / `ReaderRoute` / `WayOut` with `ReaderSessionHost` mounting `LazyApp` (inside `.reader-route` per slot or wrapping host) and `LazyBookReader` with `key={slot.id}` — note: keep `.reader-route` wrapping the comic host so `:root:has(.reader-route, .reader)` stays continuous across swaps.

- [ ] **Step 4: Run tests to verify they pass**

Run: `pnpm -C web exec vitest run --project jsdom tests/ReaderSessionHost.test.tsx tests/Routes.test.tsx tests/Routes.lazy.test.tsx tests/keptPage.routes.test.tsx`
Expected: PASS across all route and host tests.

- [ ] **Step 5: Commit**

```bash
git add web/src/ReaderSessionHost.tsx web/src/Routes.tsx web/tests/ReaderSessionHost.test.tsx
git commit -m "Add ReaderSessionHost for flash-free staged volume handoffs"
```

---

### Task 6: Wire comic reader (`App.tsx` + `gestures.ts`) for bidirectional boundaries and staging isolation

**Files:**
- Modify: `web/src/gestures.ts:50-56,110-143`
- Modify: `web/src/App.tsx` (`AppProps`, `openWork` call, `useDocumentTitle`, `onSeries`, `onKeyDown`, `readerIntent`, `endPress`, `TurnButtons`, `useProgressWrite`, `ComicEndObserver`, `onDrawn` / `onReady` / `onStageError`, scroll boundary listeners, `VolumeBoundaryBanner` render)
- Test: `web/tests/gestures.test.ts`
- Test: `web/tests/App.test.tsx`

**Interfaces:**
- Consumes: `ReaderHostProps` (`ReaderSessionHost.tsx`), `useVolumeBoundary`, `VolumeTransitionRequest` (`useVolumeBoundary.ts`), `VolumeBoundaryBanner` (`VolumeBoundaryBanner.tsx`), `createScrollBoundaryTracker`, `clampAnchor`, `VERTICAL_EDGE_TOLERANCE_PX` (`volumeBoundary.ts`), `openWork` with `handoff` (`startup.ts`)
- Produces: updated `PageGesture` (`{ kind: 'turn'; by: 1 | -1; via: 'tap' | 'swipe' }`) and full `ReaderHostProps` implementation on `App`.

- [ ] **Step 1: Write the failing tests in `web/tests/gestures.test.ts` and `web/tests/App.test.tsx`**

- In `web/tests/gestures.test.ts`: assert tap turns return `via: 'tap'` and swipe turns return `via: 'swipe'`.
- In `web/tests/App.test.tsx`: add focused tests covering:
  - **Two-step forward & backward arm/confirm (single, two-page spread, RTL & LTR):**
    - Stepping onto the final group does NOT arm; a second forward press (keyboard `ArrowLeft` in RTL / `ArrowRight` in LTR, outer-third mouse click -> `Click again`, touch tap -> `Tap again`, horizontal swipe -> `Swipe again`) arms the pill; repeating after `>= 250 ms` (or clicking the pill immediately) calls `onVolumeTransition` with `{ direction: 'next', hint: { slug: 'vol-2', carriedEditionKey: activeViewing }, commitOutgoing }`.
    - Mirror at group 0 for backward transition (`direction: 'previous'`).
    - Works with chrome/HUD open; suppressed when Help/Settings/Credits/Account/Note editor/Review/Correction mode is open.
    - Pressing `Escape` while armed disarms the pill without closing chrome or calling `onLeave`.
    - Navigating away from the edge or swapping editions disarms an armed pill.
  - **Mid-volume gap & peeking (Review Focus #4):**
    - Stepping forward on a `gap` or `borrowed` page in the middle of a volume does NOT arm end-of-volume.
    - Peeking (`viewing !== authority`) on the final group arms on press 1 and confirms on press 2, carrying `viewing` as `carriedEditionKey`. If the full group is visible at confirmation, `commitOutgoing()` saves the final slot with `end: { kind: 'comic', at }`.
  - **Scroll-mode overscroll:**
    - Wheel fling arriving at bottom does not arm; discrete wheel overscroll `>= 80 px` starting at bottom arms (`Scroll again`); second idle-separated wheel gesture confirms.
    - Touch pull `>= 44 px` starting at bottom arms (`Swipe again`).
  - **`staged` & `inputLocked` isolation (Review Focus #1):**
    - With `staged={true}`: `keydown` does nothing, `document.title` is not set, `onSeries` does not fire, `putProgress` is not called, `onReady` fires when initial page image loads (or immediately on a gap), and `onStageError` fires on `openWork` rejection OR initial page `<img>` `error` event.
    - When `staged` flips `true -> false`: `onSeries` and `document.title` activate and keyboard navigation works.
    - With `handoff={{ carriedEdition: 'jp', landAtEnd: true }}`: opens on final slot of `'jp'`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `pnpm -C web exec vitest run --project node tests/gestures.test.ts && pnpm -C web exec vitest run --project jsdom tests/App.test.tsx`
Expected: FAIL on the new assertions.

- [ ] **Step 3: Implement updates in `web/src/gestures.ts` and `web/src/App.tsx`**

- `gestures.ts`: add `via: 'tap' | 'swipe'` to the `'turn'` variant of `PageGesture`.
- `App.tsx`:
  - Accept `library`, `staged = false`, `inputLocked = false`, `handoff`, `onReady`, `onStageError`, `onVolumeTransition` in `AppProps` (no `react-router` hook inside `App.tsx` so standalone tests keep working).
  - Forward `handoff` to `openWork(STARTUP_PORTS, work, handoff)`. In scroll mode with `handoff?.landAtEnd`, jump `.page-area` scroll to bottom on first mount.
  - Gate `useDocumentTitle`, `onSeries` notification, `window` `keydown` subscription (`!staged && !inputLocked`), `useProgressWrite`, `ComicEndObserver`, and `useFlushOnHide` on `!staged`.
  - Fire `onReady` once initial group image(s) load (or immediately if initial `display` is `'gap'`), and fire `onStageError` on `openWork` failure or initial-image `error` while `staged` before `onReady`.
  - Compute explicit group-edge boundary check inside `readerIntent` (`shown.kind === 'at'` and `groupIndex === grouped.length - 1` for forward / `0` for backward), passing `{ interaction, anchor }` from `endPress`, `onKeyDown`, and `TurnButtons`.
  - Wire `createScrollBoundaryTracker()` onto `.page-area` in `mode === 'scroll'` (touch/pointer drag, discrete wheel, and `ArrowUp`/`ArrowDown`/`PageUp`/`PageDown` at edges).
  - Intercept `Escape` when `boundary.bannerState.kind !== 'hidden'` to disarm first.
  - Build `commitOutgoing()` to flush `writeProgress`, `saveNotes`, and any O809 completion captured for `shown.edition` at confirmation.
  - Render `<VolumeBoundaryBanner>` inside `.reader` when `!staged`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `pnpm -C web exec vitest run --project node tests/gestures.test.ts && pnpm -C web exec vitest run --project jsdom tests/App.test.tsx`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add web/src/gestures.ts web/src/App.tsx web/tests/gestures.test.ts web/tests/App.test.tsx
git commit -m "Wire comic reader for volume boundaries and staged handoffs"
```

---

### Task 7: Wire book reader (`bookPages.ts` + `BookReader.tsx`) for bidirectional boundaries and staging isolation

**Files:**
- Modify: `web/src/bookPages.ts:1410-1466`
- Modify: `web/src/BookReader.tsx` (`Props`, opening `Place` with `handoff`, `placeBookEnd` on `landAtEnd`, `staged`/`inputLocked` isolation, `openingFigures`-gated `onReady`, `onStageError`, paged tap/click/keyboard boundary triggers, scroll touch-pull/wheel/keyboard boundary triggers for horizontal & `vertical-rl`, `commitOutgoing`, `VolumeBoundaryBanner` render)
- Test: `web/tests/bookPages.test.tsx`
- Test: `web/tests/BookReader.test.tsx`

**Interfaces:**
- Consumes: `ReaderHostProps` (`ReaderSessionHost.tsx`), `useVolumeBoundary`, `VolumeTransitionRequest` (`useVolumeBoundary.ts`), `VolumeBoundaryBanner` (`VolumeBoundaryBanner.tsx`), `createScrollBoundaryTracker`, `clampAnchor`, `VERTICAL_EDGE_TOLERANCE_PX` (`volumeBoundary.ts`), `counterpart` (`book.ts`), `placeBookEnd`, `flowOf` (`bookPages.ts`)
- Produces:
  ```ts
  // web/src/bookPages.ts
  export type TurnOutcome = 'moved' | 'boundary' | 'in-flight'
  export function turnWithResult(
    text: HTMLElement | null,
    by: number,
    transition?: PageTransition,
  ): TurnOutcome
  ```
  and full `ReaderHostProps` implementation on `BookReader`.

- [ ] **Step 1: Write the failing tests in `web/tests/bookPages.test.tsx` and `web/tests/BookReader.test.tsx`**

- In `web/tests/bookPages.test.tsx`:
  - `turnWithResult` returns `'moved'` when turning between interior pages (or scrolling in scroll mode when not at edge), `'boundary'` when already at page 0 (`by < 0`) or final page/spread (`by > 0`), and `'in-flight'` when a slide animation is still settling onto the edge (anti-double-fire).
- In `web/tests/BookReader.test.tsx`:
  - **Paged mode (horizontal LTR + Japanese `vertical-rl`, single page & two-page spread):**
    - Turning past the last page via outer-third click (`Click again`), touch tap (`Tap again`), or keyboard (`ArrowRight` in LTR, `ArrowLeft` in `vertical-rl`, `PageDown` -> `Press again`) arms and confirms on second action, passing `carriedEditionKey: place.edition`.
    - Mirror at page 0 for `'previous'`.
    - Dragging on paged EPUB boundary page does NOT arm a swipe boundary (preserves text selection).
    - Works with chrome bars open; suppressed when any panel (`help`, `settings`, `account`, `contents`, `search`, `note`, `notes`, `lookup`, `read-aloud`), `figure`, `footnote`, `pinning`, `selected`, or `peek` is open.
    - Pressing `Escape` while armed disarms before closing bars or leaving.
  - **Scroll mode (horizontal & `vertical-rl`):**
    - Edge-pinned touch pull (`>= 44 px` along scroll axis) arms `Swipe again`; discrete wheel overscroll (`>= 80 px`, `250 ms` idle gap) arms `Scroll again`; keyboard at edge arms `Press again`.
  - **`handoff` opening (`carriedEdition` & `landAtEnd`):**
    - Unopened book with `{ carriedEdition: 'ja' }` opens at block 0 of `'ja'`.
    - Previously read book in `'en'` with `{ carriedEdition: 'ja' }` maps `saved.slot` via `counterpart` into `'ja'`.
    - `{ carriedEdition: 'ja', landAtEnd: true }` opens `'ja'` and invokes `placeBookEnd`.
  - **`staged` / `inputLocked` isolation & `openingFigures` readiness (Review Focus #1 & #5):**
    - With `staged={true}`: `keydown` ignored, `document.title` untouched, `onSeries` held until promoted, `putProgress` suppressed.
    - With no visible opening figures, `onReady` fires right after initial placement.
    - With a visible opening figure (`openingFigures` non-empty), `onReady` waits until the `<img>` fires `load`, AND if the `<img>` fires `error`, `onReady` still fires gracefully (never calling `onStageError`).
    - When `openBook` rejects or the work has no book edition while `staged`, calls `onStageError` instead of rendering `<Message>`.
  - **Completion flush on promotion:** `commitOutgoing()` flushes `save`. If the ending was visible at confirmation, it writes the ordinary resume block with `end: { kind: 'epub', revision }` on a forward transition.

- [ ] **Step 2: Run tests to verify they fail**

Run: `pnpm -C web exec vitest run --project jsdom tests/bookPages.test.tsx tests/BookReader.test.tsx`
Expected: FAIL on the new assertions.

- [ ] **Step 3: Implement updates in `web/src/bookPages.ts` and `web/src/BookReader.tsx`**

- `bookPages.ts`: extract `turnWithResult(text, by, transition)` and have `turn(...)` delegate to it so existing callers stay unchanged. For `!flow.paged` (scroll mode), compute current scroll offset vs `0` / `maxScroll` so `turnWithResult` returns `'boundary'` when already at the edge and `'moved'` otherwise.
- `BookReader.tsx`:
  - Accept `library`, `staged = false`, `inputLocked = false`, `handoff`, `onReady`, `onStageError`, `onVolumeTransition` in `Props` (no `react-router` hook inside `BookReader.tsx` so standalone tests keep working).
  - Apply `handoff.carriedEdition` and `handoff.landAtEnd` when building `opening: Place` and running `placeBookEnd(host, targetEdition)` in the placement `useLayoutEffect`.
  - Gate `useDocumentTitle`, `onSeries`, `window` `keydown` (`!staged && !inputLocked`), `save` / `putProgress`, and `visibilitychange`/`pagehide` flush on `!staged`.
  - Gate `onReady` on initial placement + settling of every `<img>` matching `openingFigures` (listening to both `load` and `error`, plus an immediate check for `img.complete`, with a clean fallback if no matching `<img>` is mounted).
  - Route `openBook` failure and missing-book-edition to `onStageError` when `staged === true`.
  - Wire `turnReading` to check `turnWithResult` and call `boundary.attempt(...)` on `'boundary'` (or `boundary.disarm()` on `'moved'`).
  - Wire `createScrollBoundaryTracker()` in scroll mode (`!pagedPref || comparing`), mapping scroll axis/sign from `flowOf(text)` (`vertical` vs `horizontal` `vertical-rl`).
  - Render `<VolumeBoundaryBanner>` inside `.book-reader` when `!staged`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `pnpm -C web exec vitest run --project jsdom tests/bookPages.test.tsx tests/BookReader.test.tsx`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add web/src/bookPages.ts web/src/BookReader.tsx web/tests/bookPages.test.tsx web/tests/BookReader.test.tsx
git commit -m "Wire book reader for volume boundaries and staged handoffs"
```

---

### Task 8: Playwright browser verification, docs update, and full local gate

**Files:**
- Create: `web/tests/volumeBoundary.browser.test.tsx`
- Modify: `docs/guide/reading.md` (document two-step next/previous volume flow in web readers)
- Modify: `docs/status.md` (update web test counts if changed; note web seamless next-volume flow)

**Interfaces:**
- Consumes: `ReaderSessionHost`, `VolumeBoundaryBanner`, `App`, `BookReader`, `Routes`

- [ ] **Step 1: Write Playwright browser tests in `web/tests/volumeBoundary.browser.test.tsx`**

Write real-layout browser tests covering:
- **Pointer-anchored pill placement & HUD clamping:** Clicking near top edge flips pill below the tap point with `>= 72 px` clearance; clicking near bottom with chrome open clamps pill strictly above the bottom bar; clicking near left/right edges keeps pill inside horizontal margins.
- **EPUB backward `landAtEnd` placement (horizontal paged, `vertical-rl` paged, and scroll):** Staged backward handoff lands genuinely at the final page/scroll position *before* becoming visible, with zero layout flash.
- **Broken opening figure on staged EPUB (Review Focus #5):** Staged book whose cover image returns 404 still promotes and displays readable text.
- **Comic decode-gated staged swap:** Active comic volume stays visible while staged volume loads and decodes its first page image, then swaps cleanly with URL replaced and no blank frame.
- **Scroll-mode wheel overscroll (Review Focus #2):** Real DOM scroll container arriving at bottom in one wheel burst does not arm; idle-separated second burst arms; third burst confirms.

- [ ] **Step 2: Run the Playwright browser tests**

Run: `pnpm -C web exec vitest run --project browser tests/volumeBoundary.browser.test.tsx`
Expected: PASS in Chromium (and any configured browser engines).

- [ ] **Step 3: Update docs (`docs/guide/reading.md` and `docs/status.md`)**

- Add a short section to `docs/guide/reading.md` describing moving between volumes at the start or end of a comic or book (two-step pill, edition carry-over, Cancel / Back on error).
- Recount web `node`, `jsdom`, and `browser` test totals from the real runs and update `docs/status.md` (`AGENTS.md` rule).

- [ ] **Step 4: Run formatting, lint, comment guard, and full local gate**

Run:
```bash
pnpm -C web run lint
node scripts/check-comments.mjs origin/main
scripts/check-all.sh
```
Expected: `lint` clean, `check-comments.mjs` passes, and `scripts/check-all.sh` ends with `all green` (or quote its exact final line).

- [ ] **Step 5: Commit**

```bash
git add web/tests/volumeBoundary.browser.test.tsx docs/guide/reading.md docs/status.md
git commit -m "Add browser tests and docs for web seamless next-volume flow"
```
