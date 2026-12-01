# The page under the reader — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Back from a reader to the history entry directly under it shows that library page as it was left (the same `<img>` elements, at its kept scroll), because the page stayed mounted and hidden under the reader; then the page re-reads once, as every return does.

**Architecture:** `Routes.tsx`'s `AppRoutes` draws a page slot (every route but the two readers, in a keyed `<Activity>`, reading its location from a `UNSAFE_LocationContext` provider the route layer fills) and after it a reader slot. A new `web/src/keptPage.ts` holds the rules (a pure `arrive` over each location the router delivers) and the hook that applies them: it holds the kept page's store entries (`reads.ts`'s new `hold`), mounts a page the tab never drew once the reader reports its first page, and counts reveals, which `usePage`, the scroll keeper, the volume panel and the shell read to behave as on an arrival.

**Tech Stack:** React 19.2.8 (`Activity`), react-router 8.3 (`UNSAFE_LocationContext`, `matchPath`, `parsePath`), TypeScript, Vite, vitest 4.1 (`node`, `jsdom`, `browser` projects), biome.

**Spec:** `docs/superpowers/specs/2026-11-28-page-under-reader-design.md`

## Global Constraints

- One page is kept: `KEPT_PAGES = 1` (`web/src/keptPage.ts`).
- The page kept is the entry directly under a reader (`/read/:work` and `/book/:work` alike) while it is `/series/:id`, or `/` (Library view, search hits included) only under "Where you came from" (`backFromReading: 'whereYouCameFrom'`).
- Unchanged: where every way out goes, O431's entries, `BENEATH`'s value, ruling 3, the store's rules, `IDLE_KEPT = 50`, the scroll keeper's landing rules, the progress wait (`OPENING_SAVE_WAIT_MS`, two seconds), the server's cover caching.
- Not built: the hold, the cover keeper, the warm-up. Nothing in `covers-on-back`'s `web/src` is carried over; its tests may be read.
- A comment says why only (reason, invariant, what breaks); no history, measurements or PR story.
- Every new test is watched failing against the hand mutation named for it, applied to production code and reverted. Assert per element (each `<img>` by identity); mutate booleans and orderings both ways.
- Browser tests that navigate: real clicks and keys through `vitest/browser`'s `page` and `userEvent`, navigation outside `act()`, three rounds; focus the page before a real key; click by `getByRole`; run each new browser test alone with `-t` as well as in its project.
- `W=/home/davey/projects/taiyaku/.claude/worktrees/page-under-reader`, `E=/home/davey/projects/taiyaku/.superpowers/sdd/page-under-reader-evidence`. The shell is zsh with noclobber (start a log with `>|`); `cd` is zoxide, so use `builtin cd`.
- A pass is judged on whole projects: `builtin cd $W/web && ./node_modules/.bin/vitest run --project <node|jsdom|browser> --reporter=default >| $E/<log> 2>&1; echo $? >| $E/<exit>`, read with `grep -a 'Tests ' $E/<log>`; then `./node_modules/.bin/biome check ./src ./tests` and `./node_modules/.bin/tsc -b`. A red run: `... run --project <p> --reporter=default tests/<file> -t '<name>'`.
- `web/node_modules` is copied with `cp -a` from the main checkout, never symlinked; vitest is called as `./node_modules/.bin/vitest`.
- The full gate is the controller's: `flock /run/user/1000/taiyaku-duet5-gate.lock env -u TAIYAKU_CORPUS NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8 CARGO_BUILD_JOBS=12 scripts/check-all.sh >| <log> 2>&1; echo $? >| <exit>`. CI never runs the browser project; only a local gate covers it. New source files fall under the coverage `include` and `scripts/coverage-floor.mjs`.

## Review Focus

Five failure modes the spec implies that would bite a person, most likely first; each has a test in the task that owns the code.

1. **A Back before the hidden page is built.** A Continue-row book left within a second: the series page must draw as today, and the reads still out must not mount a page later. Task 7, "draws the series page as today on a Back before it is built …".
2. **A key in the reader caught by the page under it.** On the phone an `on-select` tap opens a volume's panel before the reader opens (`volumePanel.ts`:166), and that panel's capture-phase Escape handler stops propagation (`volumePanel.ts`:293-330). Task 6, browser, "a key pressed in the reader reaches nothing in the page under it".
3. **The page under a rewritten or reloaded reader drawn from the wrong address.** `?edition=` picks the covers (`Series.tsx`:426) and `?library=` the works (`Series.tsx`:313-317), while `BENEATH` holds the path only (`Routes.tsx`:118, `back.ts`:284). Task 3's two mark tests and Task 7's reload test.
4. **The hidden DOM acting on the document.** `:root:has(.volumes, .page-head[data-panel])` (`library.css`:761) and `:root:has(.library.menu-open)` (`shell.css`:744) match a hidden page and would set the root under the reader. Task 5, browser, the root test.
5. **Old progress after the reveal.** A revealed tree keeps `usePage`'s `listed` (`usePage.ts`:111, 123-162), so it would read nothing; the re-read must go through the store, whose `seriesRead` waits for the reader's saves (`pageReads.ts`:54-78). Task 6, "reads the series page again once on the way back, after the reader's last progress save …".

---

### Task 1: Covers on a page's first screen load at once

**Files:**
- Modify: `web/src/library.ts` (add after `coverSizes`, :261-267), `web/src/Cover.tsx` (:38-64), `web/src/SeriesGrid.tsx` (:43-55), `web/src/Series.tsx` (`VolumeCover` :259-276, its uses :569, :577), `web/src/Library.tsx` (`ContinueCard` :107-118, its uses :728, :735)
- Test: `web/tests/library.test.ts`, `web/tests/Series.test.tsx`, `web/tests/Library.test.tsx`

**Interfaces:** Produces `firstScreenCovers(coverSize: number, width: number, height: number): { grid: number; row: number }` and `Cover({ src, title, eager }: { src: string | null; title: string; eager?: boolean })`.

**Decision (spec §10, "first screen").** A page drawn hidden has no layout to measure, so the first screen is an upper bound from the window and the cover size: columns `= max(1, floor(width / coverSize))` (a tile is at least the cover size wide, `library.css`:125, :395), rows `= ceil(height / (coverSize * 1.5))` (covers are 2:3, `library.css`:311); `grid = columns × rows`, `row = columns` (the Continue row is one row of tile-wide cards). Each list computes it in render from `coverSizeOf(useBrowsePrefs())`, `window.innerWidth` and `window.innerHeight`, and passes `eager` for index `i < grid` (series tiles, volumes) or `i < row` (Continue cards). `Cover` writes `loading="eager"` or `loading="lazy"`.

- [ ] **Step 0: Set up the worktree** (once, for every task)
  ```
  cp -a /home/davey/projects/taiyaku/web/node_modules $W/web/node_modules
  cp -a /home/davey/projects/taiyaku/crates/taiyaku-wasm/pkg $W/crates/taiyaku-wasm/pkg
  mkdir -p $E
  ```
- [ ] **Step 1: Write the failing tests**
  ```ts
  // library.test.ts, beside 'cover sizes'
  it('bounds the covers a first screen can show by the window and the cover size', () => {
    expect(firstScreenCovers(144, 390, 844)).toEqual({ grid: 8, row: 2 })
    expect(firstScreenCovers(144, 1024, 768)).toEqual({ grid: 28, row: 7 })
    expect(firstScreenCovers(240, 200, 300)).toEqual({ grid: 1, row: 1 })
  })
  // Series.test.tsx: window 1024×768 set with Object.defineProperty, default cover size, 30 volumes
  it('loads the first screen of volume covers at once and the rest lazily', ...)
    const covers = [...host.querySelectorAll('.volumes img')]
    expect(covers).toHaveLength(30)
    covers.forEach((img, i) => expect([i, img.getAttribute('loading')]).toEqual([i, i < 28 ? 'eager' : 'lazy']))
  // Library.test.tsx: the same window, 30 series, 9 Continue cards
  it('loads the first screen of series covers and Continue cards at once and the rest lazily', ...)
    // '.grid img': i < 28 eager, else lazy; '.continue img': i < 7 eager, else lazy
  ```
  Mutations: `max(1, …)` dropped (third case); rows by `floor` (first case gives 6); `i <= grid` (index 28); `i >= grid` (index 0); `Cover` ignoring `eager`.
- [ ] **Step 2: Run each alone and see it fail**: `firstScreenCovers` not exported; `'lazy'` at index 0.
- [ ] **Step 3: Implement** as decided above.
- [ ] **Step 4: Pass** the `node` and `jsdom` projects, biome and tsc.
- [ ] **Step 5: Commit**
  `git -C $W add web/src/library.ts web/src/Cover.tsx web/src/SeriesGrid.tsx web/src/Series.tsx web/src/Library.tsx web/tests/library.test.ts web/tests/Series.test.tsx web/tests/Library.test.tsx && git -C $W commit -m "Covers on a page's first screen load at once rather than lazily, so a page drawn hidden or from scratch does not wait on the lazy-load observer"`

### Task 2: The store can hold a kept page's entries

**Files:**
- Modify: `web/src/reads.ts` (`drawn`/`trim` :149-169, new exports after `subscribe` :328-351, `heldCounts` :353-356)
- Test: `web/tests/reads.test.ts` (in 'the bound on entries nothing draws (IDLE_KEPT)', :706)

**Interfaces:** Produces `hold(addresses: Iterable<string>): () => void`, `drawnAddresses(): string[]`, `heldCounts(): { slots: number; listened: number; pinned: number }`.

**Rules.** A hold pins each address (a count per address); `trim` neither drops nor counts a pinned slot. A pin is not a listener: `drawn()`, `invalidate`, `markStale` and `apply`'s `beforeMark` check are unchanged, so a held address is marked stale and read by nobody. The answer releases its own pins once, a second call does nothing, and it does not trim: the next landing does. `emptyReads` leaves pins to their holders.

- [ ] **Step 1: Write the failing tests**
  ```ts
  it('keeps a held entry past the idle bound, and lets it go once released', async () => {
    await readSet([A]); const release = hold([A.address])
    await readSet(others(IDLE_KEPT + 1)); expect(entryOf(A)?.answer).toBe('a')
    release(); await readSet(others(1, 'more')); expect(entryOf(A)).toBeUndefined()
  })
  it('marks a held entry stale on invalidate and sends nothing for it')
    // hold([A.address]); await invalidate(A); expect([fetchesOf(A), entryOf(A)?.stale]).toEqual([1, true])
  it('lets go of one hold only, however often its answer is called')
    // const one = hold([A.address]); hold([A.address]); one(); one(); expect(heldCounts().pinned).toBe(1)
  it('names the addresses something draws')
    // subscribe A and B: [...drawnAddresses()].sort() is [A, B]; A's off: [B]
  ```
  Mutations: `trim` ignoring pins; the answer not unpinning; `drawn()` counting pins (a request goes out); a decrement on every call; `drawnAddresses` naming every slot.
- [ ] **Step 2: Run each alone, see it fail.**
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Pass** the `node` project, biome, tsc.
- [ ] **Step 5: Commit** `git -C $W add web/src/reads.ts web/tests/reads.test.ts && git -C $W commit -m "The read store can hold a page's entries past the idle bound without counting them as drawn"`

### Task 3: A reader's mark carries the full address of the entry under it

**Files:**
- Modify: `web/src/back.ts` (constants :51-63; the mark :279-300)
- Test: `web/tests/back.hook.test.tsx` (its expected states `[BENEATH]: SERIES`, `OVER` at :388, :518, :557, and any other the run names)

**Interfaces:** Produces `BENEATH_ADDRESS = 'seriesBeneathAddress'` and `beneathAddress(state: unknown): string | undefined`.

The stamp (`back.ts`:284-288) writes `[BENEATH_ADDRESS]: from` (the address the reader was pushed from, query included); the rewrite (`back.ts`:295-300) writes `[BENEATH_ADDRESS]: seriesPage`, the entry it makes. Nothing in `back.ts` reads it; `under()`, `go` and every `BENEATH` comparison are unchanged.

- [ ] **Step 1: Write the failing tests**, with the file's `reading` harness (:278)
  ```ts
  it('marks a reader opened from its series page with that page’s whole address', ...)
    // reading(['/', '/series/41?edition=en&library=2'], SERIES); push READER
    expect(r.history().entries.at(-1)).toEqual([READER, { [BENEATH]: SERIES, [BENEATH_ADDRESS]: '/series/41?edition=en&library=2' }])
  it('marks a reader that put its series page under itself with that page’s path', ...)
    // reading(['/'], SERIES); push READER; an input
    expect(r.history().entries.at(-1)).toEqual([READER, { [BENEATH]: SERIES, [BENEATH_ADDRESS]: SERIES }])
  ```
  Mutations: the stamp writes `seriesPage`; the rewrite writes `from`.
- [ ] **Step 2: Run alone, see both fail**; then update the existing expectations to carry the new field.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Pass** the `jsdom` project, biome, tsc.
- [ ] **Step 5: Commit** `git -C $W add web/src/back.ts web/tests/back.hook.test.tsx && git -C $W commit -m "A reader's O431 mark also carries the full address of the entry under it, query included"`

### Task 4: The rules for the page under a reader

**Files:**
- Create: `web/src/keptPage.ts`
- Test: create `web/tests/keptPage.test.ts` (`node`)

**Interfaces:** Consumes `beneathAddress` (Task 3). Produces:
```ts
export const KEPT_PAGES = 1
export const READER_PATHS = ['/read/:work', '/book/:work'] as const   // Routes.tsx's two reader routes use these
export function readerAt(pathname: string): boolean                    // matchPath against READER_PATHS
export type LocationValue = ContextType<typeof UNSAFE_LocationContext>
export interface Arrival { readonly at: LocationValue; readonly idx: number | undefined }
export interface Page { readonly id: number; readonly hidden: boolean; readonly at?: LocationValue; readonly address?: string }
export interface Pages { readonly page?: Page; readonly pending?: string; readonly drawn: boolean; readonly reveals: number; readonly nextId: number; readonly last: Arrival }
export function firstPages(arrival: Arrival): Pages
export function arrive(pages: Pages, arrival: Arrival, putsUnder: boolean): Pages
export function readerDrew(pages: Pages): Pages
export function buildPage(pages: Pages, address: string): Pages
export const Reveals: Context<number>            // 0 outside a page slot
export function useReveals(): number
export function useOnReveal(reset: () => void): void
export const ReaderDrawn: Context<() => void>    // a no-op outside AppRoutes
```
`useOnReveal` (first written here; its tests are Task 6's):
```ts
export function useOnReveal(reset: () => void): void {
  const reveals = useContext(Reveals)
  const [seen, setSeen] = useState(reveals)
  if (seen !== reveals) {
    setSeen(reveals)
    reset()
  }
}
```
Its comment's why: it runs in the render that shows the page, so the commit that unhides it already holds the reset, where an effect would paint a frame of the old state first; `reset` sets this component's state and clears refs idempotently, since a render React throws away runs it again.

**Rules of `arrive`** (from = `pages.last`, to = the arrival; *keepable*: `/series/:id`, or `/` where `putsUnder` is false; *address*: `pathname + search`; *the page's address*: `page.address` if set, else the address of `page.at.location`):

| row | arrival | when | result | its test fails against |
|---|---|---|---|---|
| A1 | to a reader from a library page by PUSH | from keepable, fewer than `KEPT_PAGES` hidden | page hidden with `at` = from's value; `drawn` false | keepable ignoring `putsUnder` (A2) |
| A2 | the same | from not keepable (`/` under "Series page", `/proposals`) | page dropped | `/` kept under both settings |
| A3 | to a reader from a library page by POP | `from.idx === to.idx - 1`, from keepable (a Forward) | as A1 | idx check dropped (A4) or reversed |
| A4 | the same | otherwise (a Back into a reader, or no idx) | page dropped | `>=` for `===` |
| A5 | to a reader from a library page by REPLACE | — | page dropped | REPLACE taken as PUSH |
| B1 | to a reader from a reader at the same pathname (the stamp's REPLACE, the rewrite's PUSH) | — | page, pending and `drawn` unchanged | `drawn` reset here |
| B2 | to a reader from a reader at another pathname | — | page and pending dropped, `drawn` false | the pathname compare dropped |
| C1 | after A or B, to carries `BENEATH_ADDRESS` u | the hidden page's address is u, or pending is u | unchanged | compared by path only |
| C2 | the same | otherwise | hidden page dropped, pending u | pending left unset |
| D1 | to a library page from a reader by POP | page hidden, and to's key is its location's key (no `address`) or to's address is its `address` (built) | shown: `hidden` false, `at` dropped, same id, `reveals` + 1, pending dropped | a new id on reveal; key and address compares swapped |
| D2 | to a library page from a reader | otherwise (another entry, any PUSH or REPLACE, a page not built yet) | a new page shown (new id), pending dropped | the old id kept |
| E1 | to a library page from a library page | — | the page shown stays (same id) | a new id per arrival |
| F1 | `firstPages`: a reader carrying `BENEATH_ADDRESS` u | — | no page, pending u | page built at once |
| F2 | `firstPages`: a reader with `BENEATH` alone, or no mark | — | no page, no pending | falling back to `BENEATH` |
| F3 | `firstPages`: a library page | — | page shown, id 0 | — |
| G1 | `readerDrew` | — | `drawn` true | — |
| G2 | `buildPage(p, u)` | pending is u and `last` is a reader | page hidden, `address` u, `at` = `{ location: { ...parsePath(u), hash: '', state: null, key: 'kept' }, navigationType: 'POP' }`, new id, pending dropped | the pending check dropped (G3) |
| G3 | the same | otherwise | unchanged | — |

- [ ] **Step 1: Write the failing tests**: one per row, named for it (`'A1: hides the series page a reader is pushed over'` …), each building `at` values with a helper `loc(path, key, type, state?)` and asserting the whole resulting `Pages` with `toEqual`.
- [ ] **Step 2: Run, see them fail** (module missing).
- [ ] **Step 3: Implement**; then apply each row's mutation, see its test fail, revert.
- [ ] **Step 4: Pass** the `node` project, biome, tsc.
- [ ] **Step 5: Commit** `git -C $W add web/src/keptPage.ts web/tests/keptPage.test.ts && git -C $W commit -m "The rules for which page stays mounted under a reader, as a pure function over each arrival"`

### Task 5: The route layer keeps the page under a reader

**Files:**
- Modify: `web/src/keptPage.ts` (add `useKeptPages`), `web/src/Routes.tsx` (imports :18-19; `WayOut` :106-121; `AppRoutes` :154-238), `web/src/browseModule.ts` (beside `putsSeriesUnder`, :79-88), `web/src/styles/library.css` (:760-764), `web/src/styles/shell.css` (:744-746)
- Test: create `web/tests/keptPage.routes.test.tsx` (`jsdom`) and `web/tests/keptPage.browser.test.tsx` (`browser`)

**Interfaces:** Consumes `hold`, `drawnAddresses`, `heldCounts` (Task 2); Task 4's rules and contexts. Produces `useKeptPages(): { page: (Page & { at: LocationValue }) | undefined; reveals: number; readerDrawn: () => void }` and `readsSeriesUnder(): boolean` (the load and `putsSeriesUnder` that `Routes.tsx`:108-112 does, which `WayOut` now calls too).

**Decisions:**
- **The kept page's location** goes through `<UNSAFE_LocationContext.Provider value={page.at}>` around a `<Routes>` given no `location`. Not `<Routes location>`: react-router 8.3 wraps the matches in a provider of its own only when `location` is given, with `navigationType: "POP"` (`react-router/dist/development/lib/hooks.js`:593-623), so giving it to a hidden page and not to a shown one changes the tree's shape (a remount), and giving it always reads every arrival as a POP. The hook hands the router's own value while the page is shown and the kept one while hidden, so `useLocation` and `useNavigationType` inside read the page's own address, key and state.
- **The same place in the tree:** `AppRoutes` renders `{page && <Activity key={page.id} mode={page.hidden ? 'hidden' : 'visible'}>…</Activity>}` first, around the provider, `<Reveals.Provider value={reveals}>` and `PAGE_ROUTES`; then, where `readerAt(pathname)`, `<ReaderDrawn value={readerDrawn}>` around `READER_ROUTES`. Both tables are module-level elements (`PAGE_ROUTES`: :158-232 and :235; `READER_ROUTES`: :233-234), so the hidden tree is not rendered again when the reader's entry changes. The page slot comes first so that the commit hiding it runs its layout cleanups, where the scroll keeper saves the page's scroll (`scrollKeeper.ts`:146-168), before the reader's nodes go in.
- **Arrivals:** `useKeptPages` reads `useContext(UNSAFE_LocationContext)` and applies `arrive` in render whenever that object changes (state from the previous render), with `idx` from `window.history.state` as `back.ts`:146-149 reads it, and `putsUnder` from `readsSeriesUnder()`.
- **The hold:** in the commit that hides a page drawn before, a layout effect takes `hold(drawnAddresses())`; layout effects run before that commit's passive cleanups unsubscribe the page. It is released in the cleanup of a passive effect that lasts while that page is hidden, which runs in the same synchronous flush in which the revealed page subscribes again, so no landing can trim between them.
- **The document root:** the two `:root:has()` rules become `:root:not(:has(.reader-route, .reader)):has(…)`, the way `reader.css`:24 names a drawn reader, so a page under a reader sets nothing on the root.
- **Sign-out** drops the page with no code of its own: `Gate.tsx`:120 draws `Login` in place of `AppRoutes`, which unmounts the slot and runs the hold's cleanup.

- [ ] **Step 1: Write the failing tests.** `jsdom`: `MemoryRouter`; `App` and `BookReader` mocked with a stand-in that draws buttons "leave" (`onLeave`), "in series N" (`onSeries({ id: N, title })`) and "drawn" (`onDrawn`), and calls `useDocumentTitle('Reader')`; `library`'s `status`, `home`, `grid`, `oneSeries`, `work` mocked as `back.browser.test.tsx`:118-128 does; series 7 "Seven", volumes 1 and 3 comics and 2 a book, covers `thumb(n)` as `covers-on-back`'s `coversOnBack.test.tsx` builds them. "Back" is a probe's `navigate(-1)`: under `MemoryRouter` `useBack` finds no `idx`, so "leave" steps back only where the series page is under the reader, after "in series 7".
  ```ts
  it('shows the same covers of the series page a comic or a book was opened from, by its way out and by Back', ...)
    // for [Volume 1, Volume 2] × ["in series 7" then "leave", Back]:
    const before = [...host.querySelectorAll('.volumes img')]; expect(before).toHaveLength(3)
    // open the volume's link, then go back that way
    ;[...host.querySelectorAll('.volumes img')].forEach((img, i) => expect(img).toBe(before[i]))
  it('draws the page under the reader hidden, with its own address')
    const shell = host.querySelector<HTMLElement>('.library')
    expect([shell?.style.display, shell?.querySelector('h1')?.textContent]).toEqual(['none', 'Seven'])
  it('keeps the Library view under a reader opened from it under “Where you came from”')
    // after Back, every '.continue img' and '.grid img' is the element before
  it('keeps nothing under a reader opened from the Library view under “Series page” until a series page is put under it')
    // while reading: host.querySelector('.library') is null; after Back, '.grid img'[0] is not the element before
  it('drops the kept page where the way out lands elsewhere')
    // from /series/7 open Volume 1, "in series 8", "leave" (O431's replace to /series/8):
    expect([before[0].isConnected, host.querySelector('main') === mainBefore]).toEqual([false, false])
  it('holds the kept page’s reads past the idle bound, and lets them go once it is shown')
    // while reading: await readSet(51 reads nothing draws)
    expect([entryOf(seriesRead(7))?.answer?.series.title, heldCounts().pinned]).toEqual(['Seven', 2])
    // after Back: expect(heldCounts().pinned).toBe(0)
  it('takes the title from the reader while it is open and from the page once it is shown')
    // reading: 'Reader — taiyaku'; after Back: 'Seven — taiyaku'
  it('holds nothing once signed out under a kept page')
    // a gate stand-in drawing AppRoutes or nothing; signed out while reading: heldCounts().pinned is 0
  ```
  `browser` (`BrowserRouter`, mocks as `back.browser.test.tsx`:44-130, the stand-in reader leaving on `l` and `Escape` heard on `window`):
  ```ts
  it('sets nothing on the document root from the page under the reader at a phone’s width, round after round')
    // page.viewport(390, 844); series 7: getComputedStyle(document.documentElement).scrollbarGutter is 'stable';
    // click Volume 1 by role: 'auto'; the reader's Series button: 'stable'
  ```
  Mutations: a new slot id on reveal (D1); the router's value handed to the hidden page (its routes then meet `/read/v1` and `*` navigates to `/`); keepable ignoring `putsUnder`; the old id kept on D2; the hold not taken, or released at hide; `mode` always `'visible'` inside a `display: none` wrapper (the title test); the release dropped from the cleanup; the `:not(:has(…))` removed.
- [ ] **Step 2: Run each alone, see it fail.**
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Pass** the `jsdom` and `browser` projects (`Routes.test.tsx` and `back.browser.test.tsx` among them, unchanged), the browser test alone with `-t`, biome, tsc.
- [ ] **Step 5: Commit** `git -C $W add web/src/keptPage.ts web/src/Routes.tsx web/src/browseModule.ts web/src/styles/library.css web/src/styles/shell.css web/tests/keptPage.routes.test.tsx web/tests/keptPage.browser.test.tsx && git -C $W commit -m "The page under a reader stays mounted and hidden in an Activity, reading its own address, and Back to its entry shows the same tree"`

### Task 6: A page shown again arrives as a return does

**Files:**
- Modify: `web/src/usePage.ts` (:106-162), `web/src/scrollKeeper.ts` (`Drawn` :91-96, `useKeptScroll` :105-144), `web/src/volumePanel.ts` (:159-213), `web/src/Shell.tsx` (:177-207)
- Test: `web/tests/usePage.test.tsx`, `web/tests/keptPage.routes.test.tsx`, `web/tests/keptPage.browser.test.tsx`

**Interfaces:** Consumes `useReveals`, `useOnReveal`, `Reveals` (Task 4) and the page slot (Task 5).

**Changes:**
- `usePage`: the read effect's dependencies become `[key, reveals]`; a ref keeps the count it last read for, and a new count empties `listed` first, so every address is read as on an arrival. The reveal re-runs the effect anyway (`Activity` reconnects every effect), but with `listed` kept it reads nothing. `settled` and `readBy` stay.
- `useKeptScroll`: `Drawn` carries the count it was made for, and a new count is a new arrival for the same key, which the reveal's `POP` lands at the entry's kept scroll (`scrollKeeper.ts`:121). The rules do not change.
- `useVolumePanel`: `useOnReveal` sets `open` to `undefined` and clears `opened`, `choosing` and `leaving`; this covers the series page's panels and the Continue row's (`Library.tsx`:530).
- `Shell`: `useOnReveal` sets `menuOpen` false and `wasOpen.current` false, without which the focus effect (:200-207) would focus ☰ on the reveal.
- Focus (spec §10): nothing takes it on the reveal, as on Back today: no screen focuses on a `POP` arrival (`Library.tsx`:400-407), and the reader's removal leaves focus on `<body>`.

- [ ] **Step 1: Write the failing tests**
  ```ts
  // usePage.test.tsx: a probe page under <Reveals.Provider value={n}><Activity mode={…}>
  it('reads every address again when its page is shown from hidden, drawing the kept answers meanwhile')
    // visible, n 0: fetches [1, 1]; hidden; visible, n 1: fetches [2, 2] and the probe shows 'a1 b1' before they answer, 'a2 b2' after
  // keptPage.routes.test.tsx
  it('reads the series page again once on the way back, after the reader’s last progress save, drawing what it had until then')
    // once the page is drawn, api.progressSavedWithin mocked to a deferred; after Back: oneSeries called once, 3 tiles drawn;
    // the save settles: twice; the answer (4 volumes) lands: 4 tiles, the 3 kept tiles' imgs the elements before
  it('closes a volume’s panel left open under the reader, and leaves focus on the body')
    // panel 'button': press 'details for Volume 2', open Volume 1, Back:
    expect([host.querySelector('.tile-panel'), document.activeElement]).toEqual([null, document.body])
  it('draws the phone menu left open closed in the commit that shows the page')
    // open ☰, a probe pushes '/read/v1'; a MutationObserver on '.library' from before Back:
    // no 'class' record comes after the 'style' record that shows it, and '.library' lacks 'menu-open'
  // keptPage.browser.test.tsx: BrowserRouter, 60 volumes
  it('comes back to the series page at the scroll it was left at, by the Series button, L, Escape and Back, round after round')
    // at 390×844 (the document scrolls) and 1280×800 (<main> scrolls): scroller().scrollTop = 600;
    // click 'Volume 31' by role; leave that way; expect.poll(() => scroller().scrollTop).toBe(600); every tile the element before
  it('a key pressed in the reader reaches nothing in the page under it')
    // panel 'on-select': hover Volume 1 (its panel drawn), click its link, focus the page, press Escape: the series page is shown
  it('keeps the page under a reader entered by Forward, and shows it again on Back, round after round')
    // series → reader → Back → history.forward() → the reader → Back: every tile the element before
  ```
  Mutations: the count dropped from `usePage`'s effect; dropped from `Drawn`'s compare (at 390 the document stays where the reader left it; at 1280 Chromium may keep `<main>`'s offset across `display: none`, so that width is pinned by identity, and the report says which); `useOnReveal` removed from `useVolumePanel`, then from `Shell`; the page hidden by CSS alone (Task 5's `mode` mutation: the panel's capture handler stops the Escape); A3's idx check reversed.
- [ ] **Step 2: Run each alone, see it fail.**
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Pass** the `jsdom` and `browser` projects, each browser test alone with `-t`, biome, tsc.
- [ ] **Step 5: Commit** `git -C $W add web/src/usePage.ts web/src/scrollKeeper.ts web/src/volumePanel.ts web/src/Shell.tsx web/tests/usePage.test.tsx web/tests/keptPage.routes.test.tsx web/tests/keptPage.browser.test.tsx && git -C $W commit -m "A page shown again from under a reader re-reads, lands at its kept scroll and closes its panels and menu, as an arrival does"`

### Task 7: The page the tab never drew

**Files:**
- Modify: `web/src/App.tsx` (`AppProps` :313-332, `App` :334-340, an effect above `if (!session) return null` using `pageAreaRef` :739), `web/src/BookReader.tsx` (`Props` :214-225, :489-495, an effect above the guard at :1833), `web/src/Routes.tsx` (`ReaderWay` :80-85, `WayOut` :106-121), `web/src/pageReads.ts` (add `seriesPageRead` after :71-78), `web/src/Series.tsx` (:288-317), `web/src/keptPage.ts` (`useKeptPages`)
- Test: `web/tests/App.test.tsx`, `web/tests/BookReader.test.tsx`, create `web/tests/keptPage.built.test.tsx` (`jsdom`), and `web/tests/keptPage.browser.test.tsx` (`browser`, Task 5's file)

**Interfaces:** Consumes `pending`, `drawn`, `readerDrew`, `buildPage`, `ReaderDrawn` (Task 4), `hold` (Task 2). Produces `AppProps.onDrawn?: () => void`, `BookReader`'s `onDrawn?: () => void`, `ReaderWay.onDrawn: () => void` (`WayOut` passes `useContext(ReaderDrawn)`), `seriesPageRead(id: string | undefined, params: URLSearchParams): ReturnType<typeof seriesRead> | undefined`.

**Decisions:**
- **The first page's signal** (main has none): `App` calls `onDrawn` once per mount when an `<img>` in its page area (`pageAreaRef`, :2909) has loaded: at once where one is `complete` with a `naturalWidth`, else at the first `load` heard in the capture phase on the area, as the swap effect listens (:1624-1627). `BookReader` calls it once, from a passive effect, the first time `book` and `place` are both set (the render past :1833 draws the text). A failed load never calls it.
- **A reader never pushes another reader:** `App.tsx` and `BookReader.tsx` import nothing from react-router, the top bar's one link goes to `/series/:id` (`TopBar.tsx`:155), and `BookRuns.tsx`'s `Linked` (:133-169) opens an outside address in a new tab or a block of the book. The one reader-to-reader push is O431's rewrite of the same address (`back.ts`:299), row B1; any other is row B2 and keeps nothing.
- **The build:** while `pending` is set and `drawn` true, `useKeptPages` holds and `readSet`s `[seriesPageRead(id, params), LIBRARY_STATUS]` parsed from the pending address, then applies `buildPage`, which refuses if the reader has gone or the address changed. The hold passes to the built page until it is shown or dropped, released as in Task 5.
- `seriesPageRead` takes `Series.tsx`:288-317's parse with its comments, so the page and the build read one address.
- **`decode()` is not built** (spec §10). If the phone's first frame after a reveal lacks covers that asked nothing of the network, `useKeptPages` would call `decode()` on each `complete` `<img>` under the slot's top node once the page is hidden or built and its covers have loaded, never awaited by the reveal, so no frame is held.

- [ ] **Step 1: Write the failing tests**
  ```ts
  // App.test.tsx
  it('tells its route once, when its first page’s image has loaded')
    // session loaded: expect(onDrawn).not.toHaveBeenCalled(); the page area's img dispatches 'load': 1 call; a second 'load': still 1
  // BookReader.test.tsx
  it('tells its route once, when its text is drawn')
    // before getBook answers: 0; after: 1; after a page turn: 1
  // keptPage.built.test.tsx: MemoryRouter; navigator.userActivation { isActive: true }, so the rewrite runs as the answer lands
  it('draws a Continue book’s series page hidden only once the book has drawn its first page, and shows those covers on Back')
    // '/' → the Continue card 'Volume 2' (/book/v2) → "in series 7": expect(library.oneSeries).not.toHaveBeenCalled()
    // "drawn": oneSeries called once, with (7, undefined), and status read again; once they land, 3 '.volumes img' under a display:none '.library'
    // "leave": every img the element before, shown
  it('draws a reloaded reader’s series page hidden from its mark’s whole address')
    // entries [{ pathname: '/series/7', state: { cameFrom: '/' } }, { pathname: '/read/v1', state: { [BENEATH]: '/series/7', [BENEATH_ADDRESS]: '/series/7?edition=en&library=2' } }], index 1
    // "drawn": oneSeries called with (7, 2); img i's src starts with thumb(i + 1) + '0' (the 'en' cover); Back: the same elements
  it('keeps nothing under a reloaded reader whose mark has no address')
    // the same without BENEATH_ADDRESS; "drawn": no '.library', oneSeries not called
  it('draws the series page as today on a Back before it is built, and the reads still out then mount nothing')
    // "drawn" with oneSeries deferred; "leave": one '.library', shown; the answer lands: still one, the same element
  it('sets no title from the series page drawn hidden')
    // built: 'Reader — taiyaku'; after "leave": 'Seven — taiyaku'
  // keptPage.browser.test.tsx: BrowserRouter, covers served over http as real images (as covers-on-back's browser test served them)
  it('loads the first screen of a Continue book’s series page while it is drawn hidden, round after round')
    // the Continue card 'Volume 2', "drawn": expect.poll: every first-screen '.volumes img' is complete with naturalWidth > 0 while '.library' is display:none;
    // its Series button: those imgs are the elements before, each complete in the first frame after the click (read in a requestAnimationFrame)
  ```
  Mutations: `onDrawn` on the session's load, before the image, and with no once-guard (`App`); on `book` alone, and on every `place` (`BookReader`); the build not waiting for `drawn`; the page mounted before its reads land (no covers drawn hidden); built from `BENEATH`; `buildPage` without its pending check; `mode` `'visible'` in a `display: none` wrapper (title); `Cover` ignoring `eager` (Task 1), so the hidden page's covers never load (the browser test).
- [ ] **Step 2: Run each alone, see it fail.**
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Pass** the `jsdom` and `browser` projects (`App.browser.test.tsx` and `back.browser.test.tsx` among them), biome, tsc.
- [ ] **Step 5: Commit** `git -C $W add web/src/App.tsx web/src/BookReader.tsx web/src/Routes.tsx web/src/pageReads.ts web/src/Series.tsx web/src/keptPage.ts web/tests/App.test.tsx web/tests/BookReader.test.tsx web/tests/keptPage.built.test.tsx && git -C $W commit -m "A series page put under a reader is drawn hidden once the reader has drawn its first page, after a reload too"`

### Task 7b: The series name in the reader's top bar goes the way out's way

The owner's ruling (2026-11-28): where the reader's way out goes to its series page, the series name under the title (`TopBar.tsx`:155, a `<Link>` push today) does what the "‹ Series" button does; Back from it then goes further back, not into the reader. Where the way out goes elsewhere ("Where you came from", a reader not opened from its series page), the name stays a push, as today.

**Files:**
- Modify: `web/src/back.ts` (`useBack`'s return, :344-349), `web/src/Routes.tsx` (`ReaderWay` :80-85, `WayOut` :106-121), `web/src/TopBar.tsx` (props and the link, :150-160), `web/src/App.tsx` and `web/src/BookReader.tsx` (their `TopBar` call sites, BookReader :2383-2402)
- Test: `web/tests/back.hook.test.tsx`, `web/tests/TopBar.test.tsx` (create if absent, `jsdom`), `web/tests/keptPage.browser.test.tsx`

**Interfaces:** Produces `useBack(...): Destination & { go: () => void; toSeries: boolean }` (`toSeries` true exactly where it returns `destination(seriesPage)`), `ReaderWay.leavesToSeries: boolean`, `TopBarProps.seriesLeaves?: boolean`.

**Rule:** where `seriesLeaves` is true, a plain primary click on the series link (`button === 0`, no `metaKey`, `ctrlKey`, `shiftKey` or `altKey`) calls `preventDefault()` and `onLeave()`; the `href` stays, so a modified click or a middle click opens the page as a link does.

- [ ] **Step 1: Write the failing tests**
  ```ts
  // back.hook.test.tsx
  it('says the way out goes to the series page where it does, and not where it goes back where it came from')
    // seriesPage given, putsUnder true: toSeries true; putsUnder false and not under: false; no seriesPage: false
  // TopBar.test.tsx
  it('takes the way out on a plain click of the series name where the way out goes to that series page')
    // seriesLeaves: click → onLeave called once, the router's location unchanged
  it('leaves a modified click and a click without seriesLeaves to the link')
    // ctrl-click with seriesLeaves: onLeave not called; plain click without it: location '/series/7', onLeave not called
  // keptPage.browser.test.tsx
  it('shows the page under the reader by the series name as by the Series button, round after round')
    // series 7 → Volume 1 → click the series name by role: every '.volumes img' the element before; history.length unchanged from the reader's
  ```
  Mutations: `toSeries` always true (the "Where you came from" case pushes no more); the modifier check dropped; `preventDefault` dropped (the browser test sees a new entry and new elements); `seriesLeaves` not passed from `App`, then from `BookReader`.
- [ ] **Step 2: Run each alone, see it fail.**
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Pass** the `jsdom` and `browser` projects, the browser test alone with `-t`, biome, tsc.
- [ ] **Step 5: Commit** `git -C $W add web/src/back.ts web/src/Routes.tsx web/src/TopBar.tsx web/src/App.tsx web/src/BookReader.tsx web/tests/back.hook.test.tsx web/tests/TopBar.test.tsx web/tests/keptPage.browser.test.tsx && git -C $W commit -m "The series name in a reader's top bar takes the way out where the way out goes to that series page, so it shows the page under the reader as left"`

### Task 8: Docs

**Files:** `docs/status.md` (web test counts :183-185; O230 :1903; O440 :2106; the O440 bullet :6477-6481), `docs/superpowers/specs/2026-10-28-loading-library-design.md` (ruling 5, :80-82), `docs/notes.md` (a new section at the end)

- [ ] **Step 1: Read the house style**: `grep -an '^| O4[23][0-9] ' docs/status.md | cut -c1-300`, and a row built but not yet closed.
- [ ] **Step 2: O440** stays `[ ]`. Its lead says what was built (the page kept under a reader in React's `Activity`, the store's hold, the mark's address, first-screen covers eager, a page the tab never drew drawn hidden after the reader's first page) and that it closes on the owner's iPhone evidence (spec §8); the text before it follows `*As filed:*`; the files column names `keptPage.ts`'s `useKeptPages`, `Routes.tsx`'s `AppRoutes`, `reads.ts`'s `hold`, `back.ts`'s `BENEATH_ADDRESS`, `Cover.tsx`'s `Cover`. The bullet at :6477-6481 says the same in a line.
- [ ] **Step 3: O230** stays `[ ]`, adding what this covers (Back from a reader to the Library view under "Where you came from" shows it as left) and what it leaves (Back with no reader open, such as a series page to the Library view; keeping two pages, "C", waits on the phone's memory figure).
- [ ] **Step 4: Ruling 5** gets `*Revised 2026-11-28 (O440):*`: a reader keeps the page under it mounted and hidden; under "Where you came from" that page can be the Library view, which reverses ruling 5 for that case only (spec `2026-11-28-page-under-reader-design.md`).
- [ ] **Step 5: `docs/notes.md`** gets "## O440: the page under a reader (2026-11-28)": `investigate-2.md`'s findings (the page draws from the kept read and does not wait for it; the covers waited for WebKit's lazy-load observer and came from the disk cache 352–389 ms after each return; the branch's hold showed black for its 150 ms cap; why the headless harnesses missed it; the two open questions), with its WebKit citations, and this branch's decisions from Tasks 1, 5 and 7.
- [ ] **Step 6: The web test counts** at :183-185 from the summary lines of the last `node`, `jsdom` and `browser` runs.
- [ ] **Step 7: Commit** `git -C $W add docs/status.md docs/notes.md docs/superpowers/specs/2026-10-28-loading-library-design.md && git -C $W commit -m "Docs: O440 and O230 say what the page under a reader builds and what is left, and the loading design's ruling 5 gets a dated note"`

Every figure written here is a claim the controller's claim check verifies.

### Task 9: The live harness, main against the branch

**Files:** evidence under `$E/harness/`; `docs/notes.md` (Task 8's section), `docs/status.md` (O440's row)

- [ ] **Step 1: Leave :4396 alone.** PID 3624842 there serves `covers-on-back`'s build to the owner over the tailnet (:10000); the controller retires it at the device check. The harness uses 127.0.0.1:4394 (main) and 127.0.0.1:4395 (the branch); check both are free with `ss -ltnp`.
- [ ] **Step 2: Builds.** `git -C $W diff --stat origin/main -- crates` is empty, so one release server serves both: `CARGO_BUILD_JOBS=12 CARGO_TARGET_DIR=$E/harness/target cargo build --release` in `$W`. Two bundles: the branch's `vite build --outDir $E/harness/dist-branch`, and main's from `git -C $W archive 6db57e52 web | tar -x -m -C $E/harness/main-src` with `node_modules` and the wasm `pkg` copied as in Task 1, into `$E/harness/dist-main`.
- [ ] **Step 3: Servers and library** as `harness-3.md`'s Setup: `harness2/lib` reused after checking it holds copies (no link count above 1), a fresh database per side, `user promote local`, `match_by_content = 0`, `scan_interval_secs = 0`, the 12 Continue cards seeded; main on 127.0.0.1:4394, the branch on 127.0.0.1:4395, each with `--log-requests`.
- [ ] **Step 4: Run** `harness3/scripts/flash.mjs` and `m1.mjs`, unmodified, in `run-seq3.sh`'s order against each side (A desk and phone with and without `--gc`, B "Where you came from" at 1440 and 390 with and without `--gc`, B "Series page" 12 cards with `--gc` and `--net slow`, A `--pressure`, the four `m1` variants). Skip `diag-keep.mjs` and `flash-holdprobe.mjs`, which read `covers-on-back`'s keeper and hold.
- [ ] **Step 5: Record** in Task 8's section a table, main against branch, of returns whose first frame lacked a cover, and of covers asked of the server on returns (from the request logs); add a line to O440's row.
- [ ] **Step 6: Isolation and cleanup**: `find /home/davey/temp/manga-test -newer <marker>` prints nothing; stop both servers by PID; delete `$E/harness/target`.
- [ ] **Step 7: Commit** `git -C $W add docs/notes.md docs/status.md && git -C $W commit -m "Docs: the live harness's figures for the page under a reader, main against the branch"`

---

## Controller: device check

Not an implementer's task. Serve Task 9's two bundles to the owner's iPhone over the tailnet's TLS. In Safari's Web Inspector the owner records, on `main` and then on the branch:

1. A reader opened from its series page, left by the Series button.
2. The same, left by the edge swipe.
3. A Continue-row book under "Series page", left once its first page shows.

For each: the Network tab (no thumbnail request on the return), Timelines' first frame after it (covers painted), and the Memory timeline with the reader open (the branch's excess over `main` is the kept page's cost). The figures go to `docs/notes.md`'s O440 section; O440 then gets its five-part close; the owner decides on C from the memory figure. A first frame lacking covers with no request is the `decode()` case in Task 7.

## Spec coverage

| spec | tasks |
|---|---|
| §1 Why | 8 (notes) |
| §2 the page under, the ways back (the series name: 7b), after a reload, the Continue row, panels closed, one page, first-screen covers | 4, 5, 6 (ways back), 3 and 7 (reload, Continue row), 6 (panels), 4 (`KEPT_PAGES`), 1 |
| §3 goals, non-goals, anti-goals | 5 (keys, root, title), 6 (re-read), 9 and the device check (phone goals, memory) |
| §4 ruling 3, O431, ruling 5, Activity, held entries, scroll | 6, 3, 8, 5, 2 and 5, 6 |
| §5 Activity chosen, B, C deferred | 5, 4 |
| §6 the owner's rulings | 1, 4, 5, 6, 7 |
| §7 route layer, which location, page never drawn, reveal, held, dropped, not built | 5, 4, 7, 6, 2 and 5, 4 and 5, Global Constraints |
| §8 tests, harness, iPhone | 1–7, 9, the device check |
| §9 docs | 8, 9 |
| §10 left to the builder | 5 (place in the tree, matching), 6 (re-read, focus), 2 and 5 (held), 1 (first screen), 7 (`decode()`, reader to reader) |
