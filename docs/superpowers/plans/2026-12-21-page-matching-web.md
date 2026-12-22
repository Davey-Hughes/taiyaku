# Page matching across editions, web: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** In the web reader's One page layout when flipping editions, and in Compare editions, draw the other edition's page at the scale and place of the read page's art, measured in the browser ahead of time and kept there.

**Architecture:** A pure matcher finds the uniform scale and shift that lay one page over another. A module Web Worker runs it on the server's `?w=512` renditions, which the main thread loads as images and hands over as `ImageBitmap`s, one pair at a time, once the reader rests on a place. Results go to a bounded `localStorage` cache keyed by member file and page. `PageView` chooses a correction when it presents a picture, keeps it while that picture shows, and draws it as a transform on the `<img>`, inside `Viewport`'s zoom; `App.tsx` names the read page as the anchor for the flipped page and for the Compare editions companion.

**Tech Stack:** TypeScript 7, React 19, Vite 8 (worker bundling), Vitest 5 (`node`, `jsdom` and `browser` projects), Playwright for the checks against a scratch server.

**Spec:** `docs/superpowers/specs/2026-12-21-page-matching-design.md`, with its measurements in `docs/notes.md`, "Page matching across editions: measurements and a prototype (2026-12-21)". Read both before any task. iOS gets its own plan; nothing here touches `clients/ios/`.

## Global Constraints

- Layouts: One page when flipping (Space, or 1 to 9) and Compare editions, nothing else. In Two pages and Scroll through the pages nothing is measured and nothing is corrected.
- The read page is drawn exactly as today and never moves. Flipping, the anchor is the authority's page at `state.slot` and the page moved is the one `display` draws for `viewing`. In Compare editions the anchor is the read cell's page and the page moved is the companion.
- The measurement, as the design's table has it: grey at 480 px high from the `?w=512` rendition; skip a pair when either page's aspect is at least 1, or either page's grey standard deviation is below 20 on a 0 to 255 scale; the template is the central 60% of A (20% to 80% across and down); level 1 at 120 px, scales 0.80 to 1.24 step 0.02, shift ±7 px about centred; level 2 at 240 px, level 1's scale ±0.02 step 0.005, ±2 px about level 1's shift; level 3 at 480 px, level 2's ±0.005 step 0.0025, ±2 px about level 2's; a position whose B window has variance below 25 per pixel is not scored. A score of at least 0.45 is a match. B to A is `s' = 1/s`, `dx' = -dx/s`, `dy' = -dy/s`.
- The correction: `k = s * hA / hB` and a translate of `(-dx * hA, -dy * hA)`, where `hA` and `hB` are the art heights the reader draws in each page's box, `upscaleToFit` included. Flipping, the scale is about the centre of B's art. In Compare editions it is about the seam edge, and the sideways shift is left out. B is clipped to its own cell (`PageView`'s wrapper already has `overflow: hidden`).
- A matched pair draws its own correction. A weak pair (score below 0.45), a blank one, or one not measured yet draws the typical correction of its pair of member files, or none. A landscape page on either side draws none.
- The typical correction is per pair of member files: the median `s` of that pair's matched pages, and `dx` and `dy` the medians over matched pages whose read page has the same parity within its file. The median of an even count is the upper middle value.
- A page on screen is never redrawn with a new correction. The correction is chosen when its picture is presented and kept until another picture is presented, or until the page's role changes (the setting turned off, a different anchor).
- Waiting: a pair not measured when its page is ready waits up to `WAIT_CAP_MS = 500`, except when that page's previous change came less than `RAPID_MS = 350` before. Both are the prototype's values; Task 7 confirms or changes them by measurement.
- Ahead of time: `REST_MS = 150` after the reader stops at a place, and once the visible decodes have settled (`pageCohort.settled()`), measure the place, the two after it and the one before, against the companion when comparing, else Space's target, else the next edition. One pair at a time, in a module worker; a window for a place the reader has left is dropped.
- The cache: `localStorage` under `taiyaku.page-match.`, one key per pair of member files (by `sha256`), entries by page within member, stored with `MATCHER_VERSION`; at most 32 pairs of files, the least recently used dropped first, and 400 pages each. A storage error drops the stored pairs and never fails the reader.
- The setting: a `ReaderModule` with id `page-match`, label `Page matching` and `defaults: { enabled: true }`. Off draws what the reader draws today.
- Zoom: when both sides of a flip are drawn lined up with the read page, a zoomed view carries across unchanged; otherwise the existing pillarbox carry stays (`mapView`, `swapStep`). Compare editions zooms both cells as one group, as today.
- No timing or debug hook ships. Task 7's checks watch the page from outside the app.
- Contract and test pages are generated, never published pages.
- Text: "directory", never "folder". Comments say why (the reason, the invariant), never history or measurements. The comment guard (`scripts/check-comments.mjs`) fails a bare date in a comment, so a comment cites the design by its path, or the notes by "Page matching across editions" without the date. Commit messages are plain sentences with no prefix and no attribution lines. Nothing committed names a machine path, a host or a scan source; real volumes go by series title and volume (RuriDragon v01, Kaguya-sama v01, Miss Kobayashi's Dragon Maid v08, Oshi no Ko v01).
- Every new test is checked by hand-mutation (AGENTS.md; `docs/ci.md`, "Hand-mutation, and the two ways it lies"): apply the defect it names, watch it fail, revert.

## Review Focus

1. **The window resized, or an iPad rotated, with a lined-up page on screen.** It should stay lined up at the new size: the correction is recomputed from the kept measurement and the new box, never kept in pixels. Tests: Task 4, `keeps a lined-up page lined up when its box resizes`; Task 5, `stays lined up after the window is resized`.
2. **A page's role changing under it.** Space in Compare editions makes the other edition the read one, and a turn after a flip makes the viewed edition the read one. The read page must be plain and the other lined up with it. Tests: Task 5, `a turn after a flip draws the new read page plain` and `Space in Compare editions lines the companion up with the new read page`.
3. **Joined spreads and wide pages on either side.** Drawn as today and never measured. Tests: Task 2, `draws no correction for a landscape page`; Task 3, `matchJob refuses half a joined spread` and `pairsAround skips a joined spread`.
4. **Storage full, blocked, corrupt, or written by an older matcher.** The reader keeps working and measures the pairs again. Tests: Task 2's cache cases for a quota error, a store that throws, an unparseable value and another `MATCHER_VERSION`.
5. **Upscale to fit off, with renditions smaller than their box.** Heights come from the drawn sizes, so small pages line up at their own size. Tests: Task 2, `uses the natural height when upscaling is off`; Task 5, `with Upscale to fit off, small pages line up at their own size`.

---

## File Structure

New, in one directory `web/src/pageMatch/`, since its pieces change together:

| File | Holds |
| --- | --- |
| `matcher.ts` | Pure: `Gray`, `toGray`, `resize`, `matchPages`, `measurePair`, `invert`, the thresholds and `MATCHER_VERSION`. |
| `cache.ts` | `PageRef`, `MatchPair`, `DrawFit`, `pairKey`, `createMatchCache` (storage, bounds, the typical correction), `correctionFor`, the `pageMatchCache` instance. |
| `draw.ts` | `WAIT_CAP_MS`, `RAPID_MS`, the decoded-frame registry (`noteFrame`, `frameFor`, `shapeFor`), `artHeight`, `correction`, `gatedImage`, and the `PageMatch` interface `PageView` takes. |
| `measurer.ts` | `MatchJob`, `createMeasurer` (one job at a time, stale windows dropped), the `pageMeasurer` instance. |
| `load.ts` | Browser glue: loads two pages as images, starts the worker, `measureInWorker`. |
| `worker.ts` | The module worker: bitmaps to grey, then `measurePair`. |
| `plan.ts` | `REST_MS`, `MEASURE_LONG_EDGE`, `flipTarget`, `matchJob`, `pairsAround`, `pageMatchFor`. |

Also new: `web/src/modules/pageMatch.ts` (the setting), `docs/contracts/page-match.json`, `web/tests/support/pageScenes.ts` (a pure rasteriser of a contract scene), `web/tests/support/servedScenes.ts` (browser only: PNGs of scenes, served at page addresses), tests in `web/tests/pageMatch/`, `web/tests/PageView.match.browser.test.tsx` and `web/tests/pageMatch.browser.test.tsx`.

Modified: `web/src/PageView.tsx`, `web/src/GroupView.tsx`, `web/src/App.tsx`, `web/src/swapView.ts`, `web/src/modules/registry.ts`, `web/src/prefs.ts` (its doc), `web/vite.config.ts` (coverage exclusions), `web/tests/contracts.test.ts`, `web/tests/swapView.test.ts`, `web/tests/modules/registry.test.ts`, `docs/contracts/README.md`, `docs/guide/reading.md`, `docs/status.md`, `docs/notes.md`.

Commands, from the repository root:

- a node or jsdom test file: `pnpm -C web exec vitest run --project node tests/<path>` (`--project jsdom` for `*.test.tsx`)
- a browser test file: `pnpm -C web exec vitest run --project browser tests/<path>` (needs Playwright's browsers; CI never runs these, the local gate does)
- types and lint: `pnpm -C web typecheck && pnpm -C web lint`

---

### Task 1: The matcher and its shared contract

**Files:**
- Create: `web/src/pageMatch/matcher.ts`, `docs/contracts/page-match.json`, `web/tests/support/pageScenes.ts`, `web/tests/pageMatch/matcher.test.ts`
- Modify: `web/tests/contracts.test.ts` (a `describe('page-match contract')` beside the others, through its `loadContract`), `docs/contracts/README.md` (a row)

**Interfaces:**
- Consumes: nothing.
- Produces, in `matcher.ts`:
  ```ts
  export interface Gray { width: number; height: number; data: Float32Array }
  export interface Placement { score: number; s: number; dx: number; dy: number }
  export type Measurement = // as in Step 5
  export const MATCH_SCORE = 0.45
  export const BLANK_DEVIATION = 20
  export const LANDSCAPE_ASPECT = 1
  export const GRAY_HEIGHT = 480
  export const MATCHER_VERSION = 1
  export function toGray(rgba: ArrayLike<number>, width: number, height: number): Gray
  export function resize(page: Gray, width: number, height: number): Gray
  export function matchPages(a: Gray, b: Gray): Placement
  export function measurePair(a: Gray, b: Gray): Measurement
  export function invert(m: Measurement): Measurement
  ```
  and in `web/tests/support/pageScenes.ts`:
  ```ts
  export type Shape =
    | { rect: [number, number, number, number]; ink: number }
    | { disc: [number, number, number]; ink: number }
  export interface Scene { width: number; shapes: Shape[] }
  export interface ScenePage { width: number; height: number; scene?: string; art?: [left: number, top: number, height: number] }
  export function sceneGray(page: ScenePage, scenes: Record<string, Scene>): Gray
  ```

- [ ] **Step 1: Write the contract,** `docs/contracts/page-match.json`, exactly as below. Every case was run through the matcher in Step 5 while this plan was written: the matched cases came back within 0.0019 of their `s` and 0.0011 of their `dx` and `dy`, and the mismatched pairs scored at most 0.115.

```json
{
  "about": "Generated page pairs for the page matcher, docs/superpowers/specs/2026-12-21-page-matching-design.md, \"The measurement\". No published page is used. A page is width by height pixels of grey 255. A scene's shapes are in units of its art's height, from the art's top-left; a page's art places the scene at [left, top, height] in pixels. A pixel takes the ink of the last shape holding its centre (x + 0.5, y + 0.5): a rect holds x0 <= u < x1 and y0 <= v < y1, a disc the points within its radius. s is the scale B needs, drawn at A's height, to match A; dx and dy are B's offset in A's page heights.",
  "matchScore": 0.45,
  "blankDeviation": 20,
  "landscapeAspect": 1,
  "grayHeight": 480,
  "tolerance": { "s": 0.004, "dx": 0.003, "dy": 0.003 },
  "scenes": {
    "panels": {
      "width": 0.68,
      "shapes": [
        { "rect": [0.02, 0.02, 0.66, 0.3], "ink": 0 },
        { "rect": [0.028, 0.028, 0.652, 0.292], "ink": 255 },
        { "rect": [0.02, 0.33, 0.32, 0.7], "ink": 0 },
        { "rect": [0.028, 0.338, 0.312, 0.692], "ink": 255 },
        { "rect": [0.35, 0.33, 0.66, 0.7], "ink": 0 },
        { "rect": [0.358, 0.338, 0.652, 0.692], "ink": 255 },
        { "rect": [0.02, 0.73, 0.66, 0.98], "ink": 0 },
        { "rect": [0.028, 0.738, 0.652, 0.972], "ink": 255 },
        { "disc": [0.15, 0.16, 0.08], "ink": 60 },
        { "rect": [0.3, 0.06, 0.55, 0.12], "ink": 120 },
        { "disc": [0.5, 0.22, 0.05], "ink": 30 },
        { "rect": [0.06, 0.4, 0.2, 0.62], "ink": 90 },
        { "disc": [0.24, 0.5, 0.06], "ink": 150 },
        { "rect": [0.4, 0.38, 0.62, 0.46], "ink": 40 },
        { "disc": [0.52, 0.58, 0.09], "ink": 110 },
        { "rect": [0.42, 0.62, 0.48, 0.68], "ink": 0 },
        { "disc": [0.12, 0.85, 0.07], "ink": 70 },
        { "rect": [0.25, 0.78, 0.6, 0.82], "ink": 20 },
        { "rect": [0.3, 0.86, 0.5, 0.95], "ink": 130 },
        { "disc": [0.58, 0.9, 0.04], "ink": 50 }
      ]
    },
    "other": {
      "width": 0.68,
      "shapes": [
        { "rect": [0.02, 0.02, 0.4, 0.55], "ink": 0 },
        { "rect": [0.028, 0.028, 0.392, 0.542], "ink": 255 },
        { "rect": [0.43, 0.02, 0.66, 0.98], "ink": 0 },
        { "rect": [0.438, 0.028, 0.652, 0.972], "ink": 255 },
        { "rect": [0.02, 0.58, 0.4, 0.98], "ink": 0 },
        { "rect": [0.028, 0.588, 0.392, 0.972], "ink": 255 },
        { "disc": [0.3, 0.25, 0.1], "ink": 40 },
        { "rect": [0.06, 0.1, 0.18, 0.45], "ink": 140 },
        { "disc": [0.55, 0.4, 0.07], "ink": 90 },
        { "rect": [0.47, 0.6, 0.62, 0.9], "ink": 30 },
        { "disc": [0.2, 0.78, 0.12], "ink": 160 },
        { "rect": [0.1, 0.66, 0.36, 0.7], "ink": 10 }
      ]
    },
    "bands": {
      "width": 0.68,
      "shapes": [
        { "rect": [0, 0, 0.68, 0.06], "ink": 0 },
        { "rect": [0, 0.94, 0.68, 1], "ink": 0 }
      ]
    },
    "speck": {
      "width": 0.68,
      "shapes": [
        { "rect": [0.32, 0.47, 0.36, 0.53], "ink": 0 }
      ]
    }
  },
  "cases": [
    {
      "name": "the same page",
      "a": { "width": 340, "height": 480, "scene": "panels", "art": [23.12, 24, 432] },
      "b": { "width": 340, "height": 480, "scene": "panels", "art": [23.12, 24, 432] },
      "expect": { "kind": "matched", "s": 1, "dx": 0, "dy": 0 }
    },
    {
      "name": "b printed smaller and lower",
      "a": { "width": 340, "height": 480, "scene": "panels", "art": [23.12, 24, 432] },
      "b": { "width": 340, "height": 480, "scene": "panels", "art": [30.6, 44, 410] },
      "expect": { "kind": "matched", "s": 1.05366, "dx": 0, "dy": 0.01976 }
    },
    {
      "name": "the same pair the other way",
      "a": { "width": 340, "height": 480, "scene": "panels", "art": [30.6, 44, 410] },
      "b": { "width": 340, "height": 480, "scene": "panels", "art": [23.12, 24, 432] },
      "expect": { "kind": "matched", "s": 0.94907, "dx": 0, "dy": -0.01875 }
    },
    {
      "name": "b printed larger on a narrower page",
      "a": { "width": 340, "height": 480, "scene": "panels", "art": [23.12, 24, 432] },
      "b": { "width": 322, "height": 480, "scene": "panels", "art": [7.32, 14, 452] },
      "expect": { "kind": "matched", "s": 0.95575, "dx": 0, "dy": 0 }
    },
    {
      "name": "b shifted left and up",
      "a": { "width": 340, "height": 480, "scene": "panels", "art": [23.12, 24, 432] },
      "b": { "width": 340, "height": 480, "scene": "panels", "art": [13.12, 16, 432] },
      "expect": { "kind": "matched", "s": 1, "dx": -0.02083, "dy": -0.01667 }
    },
    {
      "name": "b shifted far down",
      "a": { "width": 340, "height": 480, "scene": "panels", "art": [23.12, 24, 432] },
      "b": { "width": 340, "height": 480, "scene": "panels", "art": [23.12, 43, 432] },
      "expect": { "kind": "matched", "s": 1, "dx": 0, "dy": 0.03958 }
    },
    {
      "name": "b with wide side margins and a shift",
      "a": { "width": 340, "height": 480, "scene": "panels", "art": [23.12, 24, 432] },
      "b": { "width": 372, "height": 480, "scene": "panels", "art": [50.2, 25, 420] },
      "expect": { "kind": "matched", "s": 1.02857, "dx": 0.015, "dy": -0.01071 }
    },
    {
      "name": "b much smaller",
      "a": { "width": 340, "height": 480, "scene": "panels", "art": [23.12, 24, 432] },
      "b": { "width": 340, "height": 480, "scene": "panels", "art": [44.8, 56, 380] },
      "expect": { "kind": "matched", "s": 1.13684, "dx": 0.00947, "dy": 0.01421 }
    },
    {
      "name": "b much larger",
      "a": { "width": 340, "height": 480, "scene": "panels", "art": [34, 40, 400] },
      "b": { "width": 340, "height": 480, "scene": "panels", "art": [9.92, 11, 462] },
      "expect": { "kind": "matched", "s": 0.8658, "dx": -0.00541, "dy": 0.00361 }
    },
    {
      "name": "a different page",
      "a": { "width": 340, "height": 480, "scene": "panels", "art": [23.12, 24, 432] },
      "b": { "width": 340, "height": 480, "scene": "other", "art": [23.12, 24, 432] },
      "expect": { "kind": "weak" }
    },
    {
      "name": "a different page the other way",
      "a": { "width": 340, "height": 480, "scene": "other", "art": [23.12, 24, 432] },
      "b": { "width": 340, "height": 480, "scene": "panels", "art": [23.12, 24, 432] },
      "expect": { "kind": "weak" }
    },
    {
      "name": "art only outside the middle",
      "a": { "width": 340, "height": 480, "scene": "bands", "art": [23.12, 24, 432] },
      "b": { "width": 340, "height": 480, "scene": "panels", "art": [23.12, 24, 432] },
      "expect": { "kind": "weak" }
    },
    {
      "name": "a page with one small mark",
      "a": { "width": 340, "height": 480, "scene": "panels", "art": [23.12, 24, 432] },
      "b": { "width": 340, "height": 480, "scene": "speck", "art": [23.12, 24, 432] },
      "expect": { "kind": "blank" }
    },
    {
      "name": "an empty page",
      "a": { "width": 340, "height": 480, "scene": "panels", "art": [23.12, 24, 432] },
      "b": { "width": 340, "height": 480 },
      "expect": { "kind": "blank" }
    },
    {
      "name": "a landscape page",
      "a": { "width": 340, "height": 480, "scene": "panels", "art": [23.12, 24, 432] },
      "b": { "width": 700, "height": 480, "scene": "panels", "art": [203.12, 24, 432] },
      "expect": { "kind": "landscape" }
    },
    {
      "name": "a square page",
      "a": { "width": 480, "height": 480, "scene": "panels", "art": [93.12, 24, 432] },
      "b": { "width": 340, "height": 480, "scene": "panels", "art": [23.12, 24, 432] },
      "expect": { "kind": "landscape" }
    }
  ]
}
```

- [ ] **Step 2: Write `sceneGray`** to the rule in the contract's `about`: grey 255 everywhere, then for each pixel `u = (x + 0.5 - left) / height` and `v = (y + 0.5 - top) / height`, and the ink of the last shape holding `(u, v)`. It is test support, outside `src/`; the iOS tests keep their own copy of the same few lines.

- [ ] **Step 3: Write the failing tests.** In `web/tests/contracts.test.ts`:

```ts
describe('page-match contract', () => {
  const contract = loadContract<PageMatchContract>('page-match.json')
  it('shares the thresholds the matcher uses', () => {
    expect(contract.matchScore).toBe(MATCH_SCORE)
    expect(contract.blankDeviation).toBe(BLANK_DEVIATION)
    expect(contract.landscapeAspect).toBe(LANDSCAPE_ASPECT)
    expect(contract.grayHeight).toBe(GRAY_HEIGHT)
  })
  for (const c of contract.cases) {
    it(`measures ${c.name}`, () => {
      const got = measurePair(
        sceneGray(c.a, contract.scenes),
        sceneGray(c.b, contract.scenes),
      )
      expect(got.kind).toBe(c.expect.kind)
      if (got.kind === 'matched' && c.expect.kind === 'matched') {
        expect(Math.abs(got.s - c.expect.s)).toBeLessThanOrEqual(contract.tolerance.s)
        expect(Math.abs(got.dx - c.expect.dx)).toBeLessThanOrEqual(contract.tolerance.dx)
        expect(Math.abs(got.dy - c.expect.dy)).toBeLessThanOrEqual(contract.tolerance.dy)
      }
    })
  }
})
```

(`PageMatchContract` is a local type of the file's shape.) In `web/tests/pageMatch/matcher.test.ts`:
- `resize to the same size returns the page itself`: `expect(resize(g, g.width, g.height)).toBe(g)`.
- `resize keeps a flat page flat`: a 340 by 480 page of 128 resized to 85 by 120 and to 400 by 565 holds 128 everywhere, within 1e-3.
- `toGray weighs red, green and blue as 0.299, 0.587 and 0.114`: `toGray([255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255], 3, 1).data` is close to `[76.245, 149.685, 29.07]` (4 places).
- `matchPages finds the placement the prototype found`, which pins the search where the contract's tolerances cannot: for the contract's case `b printed smaller and lower`, `score` close to 0.9528 (4 places), `s` to 1.055, `dx` to `0.5 / 480` and `dy` to `10 / 480` (6 places). Its defects: level 3 skipped, or the template widened to 10% to 90%.
- `matchPages scores nothing when A's middle is flat`: the case `art only outside the middle` gives `{ score: -1, s: 1, dx: 0, dy: 0 }`.
- `invert undoes a measurement`: `invert({ kind: 'matched', score: 0.9, s: 1.25, dx: 0.02, dy: -0.01, aspectA: 0.7, aspectB: 0.68 })` has `s` 0.8, `dx` -0.016, `dy` 0.008 and the aspects swapped; `invert(invert(m))` equals `m` to 12 places; a `weak` one keeps its score and swaps its aspects.

- [ ] **Step 4: Run** `pnpm -C web exec vitest run --project node tests/pageMatch/matcher.test.ts tests/contracts.test.ts`. Expected: FAIL, `../src/pageMatch/matcher` not found.

- [ ] **Step 5: Write `web/src/pageMatch/matcher.ts`.** The search is below; it exists nowhere else, and it returns the prototype's numbers case for case (the pinned test holds that; under Node's type stripping it gave the same values for all sixteen cases). Around it:
  - `Measurement` is `{ kind: 'matched'; score; s; dx; dy; aspectA; aspectB }`, `{ kind: 'weak'; score; aspectA; aspectB }`, `{ kind: 'blank'; aspectA; aspectB }` or `{ kind: 'landscape'; aspectA; aspectB }`, all numbers; the aspects are each grey's `width / height`.
  - `toGray` is luma with the weights in its test.
  - `measurePair` decides in this order: either aspect at least `LANDSCAPE_ASPECT` is `landscape`; either page's population standard deviation below `BLANK_DEVIATION` is `blank`; otherwise `matchPages`, `matched` at `score >= MATCH_SCORE` and `weak` with its score below.
  - `invert` applies `s' = 1/s`, `dx' = -dx/s`, `dy' = -dy/s` to a matched one and swaps the aspects of any.

```ts
/**
 * The page matcher: the uniform scale and shift that lay page B over page A,
 * found by normalised cross-correlation, coarse to fine. Pure and DOM-free so
 * the worker can run it and the node tests and the shared contract
 * (`docs/contracts/page-match.json`) can hold it. The values are the design's
 * table: `docs/superpowers/specs/2026-12-21-page-matching-design.md`,
 * "The measurement".
 */

/** A greyscale page, row by row: 0 is black, 255 white. */
export interface Gray {
  width: number
  height: number
  data: Float32Array
}

/**
 * Where B lies over A: the correlation, the scale B needs (drawn at A's
 * height) to match A, and B's offset in A's page heights.
 */
export interface Placement {
  /** -1 when no position could be scored. */
  score: number
  s: number
  dx: number
  dy: number
}

export type Measurement =
  | {
      kind: 'matched'
      score: number
      s: number
      dx: number
      dy: number
      aspectA: number
      aspectB: number
    }
  | { kind: 'weak'; score: number; aspectA: number; aspectB: number }
  | { kind: 'blank'; aspectA: number; aspectB: number }
  | { kind: 'landscape'; aspectA: number; aspectB: number }

/** At least this is a match: `docs/notes.md`, "Page matching across editions", has the scores it sits between. */
export const MATCH_SCORE = 0.45
/** A page whose grey deviates less than this is nearly blank and has nothing to lock on to. */
export const BLANK_DEVIATION = 20
/** A page at least this wide for its height is a joined spread or a wide page: no counterpart lines up with it. */
export const LANDSCAPE_ASPECT = 1
/** Both pages are compared this many pixels high. */
export const GRAY_HEIGHT = 480
/** Stored with every cached measurement: a change to this file measures every pair again. */
export const MATCHER_VERSION = 1
/** A window of B flatter than this per pixel is not scored: its correlation would be noise over a spread near zero. */
const FLAT_VARIANCE = 25

interface Taps {
  first: number
  weights: Float32Array
}

/**
 * Triangle-filter taps taking `from` samples to `to`. Shrinking widens the
 * triangle to the ratio, so every source sample counts and a downscale does
 * not alias; each output's taps sum to one.
 */
function taps(from: number, to: number): Taps[] {
  const ratio = from / to
  const reach = Math.max(1, ratio)
  const all: Taps[] = []
  for (let out = 0; out < to; out++) {
    const centre = (out + 0.5) * ratio
    const first = Math.max(0, Math.trunc(centre - reach + 0.5))
    const end = Math.min(from, Math.trunc(centre + reach + 0.5))
    const weights = new Float32Array(end - first)
    let total = 0
    for (let i = first; i < end; i++) {
      const weight = Math.max(0, 1 - Math.abs((i - centre + 0.5) / reach))
      weights[i - first] = weight
      total += weight
    }
    for (let i = 0; i < weights.length; i++) weights[i] /= total
    all.push({ first, weights })
  }
  return all
}

/** `page` resampled to `width` by `height`, across then down; the page itself when the size is unchanged. */
export function resize(page: Gray, width: number, height: number): Gray {
  if (page.width === width && page.height === height) return page
  const across = taps(page.width, width)
  const down = taps(page.height, height)
  const rows = new Float32Array(width * page.height)
  for (let x = 0; x < width; x++) {
    const { first, weights } = across[x]
    for (let y = 0; y < page.height; y++) {
      const start = y * page.width + first
      let sum = 0
      for (let i = 0; i < weights.length; i++)
        sum += page.data[start + i] * weights[i]
      rows[y * width + x] = sum
    }
  }
  const data = new Float32Array(width * height)
  for (let y = 0; y < height; y++) {
    const { first, weights } = down[y]
    for (let i = 0; i < weights.length; i++) {
      const weight = weights[i]
      const start = (first + i) * width
      for (let x = 0; x < width; x++)
        data[y * width + x] += weight * rows[start + x]
    }
  }
  return { width, height, data }
}

const atHeight = (page: Gray, height: number): Gray =>
  resize(page, Math.round((page.width * height) / page.height), height)

/** `centre` ± `half` in `step`s; the epsilon keeps the last step, which float addition can land a hair past. */
function steps(centre: number, half: number, step: number): number[] {
  const all: number[] = []
  for (let s = centre - half; s <= centre + half + 1e-9; s += step) all.push(s)
  return all
}

/**
 * One level of the search. A's middle, 20% to 80% across and down, is the
 * template, so margins that differ between scans do not count; it is matched
 * against B scaled by each of `scales` at `height`, at every whole-pixel
 * position within `reach` of `from`'s shift.
 */
function searchLevel(
  a: Gray,
  b: Gray,
  height: number,
  scales: number[],
  from: { dx: number; dy: number },
  reach: number,
): Placement {
  const top = Math.round(0.2 * height)
  const left = Math.round(0.2 * a.width)
  const rows = Math.round(0.8 * height) - top
  const cols = Math.round(0.8 * a.width) - left
  const n = rows * cols
  const template = new Float32Array(n)
  let mean = 0
  for (let y = 0; y < rows; y++)
    for (let x = 0; x < cols; x++)
      mean += template[y * cols + x] = a.data[(y + top) * a.width + x + left]
  mean /= n
  let energy = 0
  for (let i = 0; i < n; i++) {
    template[i] -= mean
    energy += template[i] * template[i]
  }
  const norm = Math.sqrt(energy)
  let best: Placement = { score: -1, s: 1, dx: 0, dy: 0 }
  // A flat middle correlates with nothing, so nothing is scored.
  if (norm < 1) return best
  const bWidth = (b.width * height) / b.height
  for (const s of scales) {
    const w = Math.round(bWidth * s)
    const h = Math.round(height * s)
    const scaled = resize(b, w, h).data
    const cx = Math.round(from.dx * height + left - a.width / 2 + w / 2)
    const cy = Math.round(from.dy * height + top - height / 2 + h / 2)
    for (let y0 = cy - reach; y0 <= cy + reach; y0++) {
      if (y0 < 0 || y0 + rows > h) continue
      for (let x0 = cx - reach; x0 <= cx + reach; x0++) {
        if (x0 < 0 || x0 + cols > w) continue
        let cross = 0
        let sum = 0
        let squares = 0
        for (let y = 0; y < rows; y++) {
          const start = (y0 + y) * w + x0
          const t = y * cols
          for (let x = 0; x < cols; x++) {
            const v = scaled[start + x]
            cross += v * template[t + x]
            sum += v
            squares += v * v
          }
        }
        const spread = squares - (sum * sum) / n
        if (spread < FLAT_VARIANCE * n) continue
        const score = cross / (Math.sqrt(spread) * norm)
        if (score > best.score)
          best = {
            score,
            s,
            dx: (x0 - w / 2 - (left - a.width / 2)) / height,
            dy: (y0 - h / 2 - (top - height / 2)) / height,
          }
      }
    }
  }
  return best
}

/** The scale and shift that lay `b` over `a`, coarse to fine; a level that scores nothing ends the search. */
export function matchPages(a: Gray, b: Gray): Placement {
  // Levels 1 and 2 shrink B from one 240 px copy, level 3 from 480 px.
  const b240 = atHeight(b, 240)
  const one = searchLevel(
    atHeight(a, 120), b240, 120, steps(1.02, 0.22, 0.02), { dx: 0, dy: 0 }, 7,
  )
  if (one.score < 0) return one
  const two = searchLevel(
    atHeight(a, 240), b240, 240, steps(one.s, 0.02, 0.005), one, 2,
  )
  if (two.score < 0) return two
  return searchLevel(
    atHeight(a, 480), atHeight(b, 480), 480, steps(two.s, 0.005, 0.0025), two, 2,
  )
}
```

- [ ] **Step 6: Run** the Step 4 command. Expected: PASS, the sixteen contract cases and the unit tests.

- [ ] **Step 7: Hand-mutate,** one at a time, and watch each fail what it names, then revert: the sign of `dx` flipped (`b shifted left and up`); level 2 searched about 0 instead of level 1's shift (`b shifted far down`); `>` for `>=` in the landscape test (`a square page`); `BLANK_DEVIATION = 13` (`a page with one small mark`); level 3 skipped (`matchPages finds the placement the prototype found`). The variance floor has no generated case that fails without it: it is carried from the design's table and checked in review.

- [ ] **Step 8: Add the row** to `docs/contracts/README.md`'s table:

```markdown
| `page-match.json` | The page matcher's thresholds (match score 0.45, blank deviation 20, landscape aspect 1, grey at 480 px) and generated page pairs whose scale and shift it must recover within tolerance, or refuse as weak, blank or landscape | Web `web/tests/contracts.test.ts` |
```

  The iOS plan adds its own tests to the last column.

- [ ] **Step 9:** `pnpm -C web typecheck && pnpm -C web lint`. Expected: clean.

- [ ] **Step 10: Commit.**

```bash
git add web/src/pageMatch/matcher.ts web/tests/pageMatch/matcher.test.ts web/tests/support/pageScenes.ts web/tests/contracts.test.ts docs/contracts/page-match.json docs/contracts/README.md
git commit -m "Add the page matcher and its shared contract"
```

---

### Task 2: The cache and the correction's geometry

**Files:**
- Create: `web/src/pageMatch/cache.ts`, `web/src/pageMatch/draw.ts`, `web/tests/pageMatch/cache.test.ts`, `web/tests/pageMatch/draw.test.ts`

**Interfaces:**
- Consumes: Task 1's `Measurement`, `invert`, `LANDSCAPE_ASPECT`, `MATCHER_VERSION`; `viewport.ts`'s `Frame`; `decode.ts`'s `ImageFactory` and `Decodable`; `modules/fit.ts`'s `ArtworkHug`.
- Produces, in `cache.ts`:
  ```ts
  /** A page by the member file holding it and its index within that file. */
  export interface PageRef { sha256: string; page: number }
  /** `a` is the read page, `b` the page drawn to line up with it. */
  export interface MatchPair { a: PageRef; b: PageRef }
  /** A correction to draw; `aspectA` only where it came from this pair's own measurement. */
  export interface DrawFit { s: number; dx: number; dy: number; aspectA?: number }
  export const CACHE_PREFIX = 'taiyaku.page-match.'
  export interface CacheLimits { filePairs: number; pagesPerFilePair: number }
  export const CACHE_LIMITS: CacheLimits // { filePairs: 32, pagesPerFilePair: 400 }
  export interface MatchCache {
    /** Oriented `a` to `b`, whichever way it was stored. */
    get(pair: MatchPair): Measurement | undefined
    /** `measurement` is oriented `a` to `b`. */
    put(pair: MatchPair, measurement: Measurement): void
    typical(pair: MatchPair): DrawFit | undefined
  }
  export function pairKey(pair: MatchPair): string
  export function createMatchCache(storage: () => Storage | undefined, limits?: CacheLimits): MatchCache
  export function correctionFor(cache: MatchCache, pair: MatchPair): DrawFit | undefined
  export const pageMatchCache: MatchCache // over globalThis.localStorage
  ```
  and in `draw.ts`:
  ```ts
  export const WAIT_CAP_MS = 500
  export const RAPID_MS = 350
  export function noteFrame(src: string, frame: Frame): void
  /** The frame decoded at this address exactly. */
  export function frameFor(src: string): Frame | undefined
  /** A frame decoded for this page at any size: the address without its `w`. */
  export function shapeFor(src: string): Frame | undefined
  export function artHeight(box: { width: number; height: number }, frame: Frame, upscale: boolean): number
  export interface Correction { k: number; x: number; y: number; origin: string }
  export function correction(
    fit: DrawFit,
    at: { box: { width: number; height: number }; anchor: Frame; drawn: Frame; upscale: boolean; hug: ArtworkHug },
  ): Correction | undefined
  export function gatedImage(make: ImageFactory, wait?: () => Promise<unknown>, capMs?: number): ImageFactory
  /** What `PageView` needs to draw a page lined up with the read page. */
  export interface PageMatch {
    /** Names the pair and the anchor: a new key with the same picture on screen is a change of role. */
    key: string
    /** The read page's address as the reader draws it. */
    anchor: string
    /** Read when a picture is presented, and kept while it shows. */
    fit(): DrawFit | undefined
    /** Settles once the pair is measured, or failed; waited on up to the cap. */
    measured(): Promise<void>
  }
  ```

**The stored format** (this plan is where it is decided):
- One entry serves both directions. The pair's low side is `a` when `a.sha256 < b.sha256`, or when the digests are equal and `a.page <= b.page`; otherwise `b`. The key is `taiyaku.page-match.<low sha256>.<high sha256>` and its value `{"v": MATCHER_VERSION, "pages": {"<low page>.<high page>": entry}}`, each entry the measurement oriented low to high as an array, numbers rounded to 4 places: `[1, score, s, dx, dy, aspectLow, aspectHigh]` matched, `[2, score, aspectLow, aspectHigh]` weak, `[3, aspectLow, aspectHigh]` blank, `[4, aspectLow, aspectHigh]` landscape.
- `taiyaku.page-match.index` lists the file-pair ids (`<low>.<high>`), most recently used first. A put moves its id to the front and removes the keys past `filePairs`; a cache's first read of an id moves it to the front once. Past `pagesPerFilePair` a pair of files drops its oldest entries first.
- Each read takes the stored string and parses it only when it changed, so another tab's writes and a test's `localStorage.clear()` are seen. A value with another `v`, or one that does not parse, reads as empty and the next put replaces it.
- A storage call that throws: a read answers empty; a write removes every key under `taiyaku.page-match.` and keeps this session's measurements in memory, from which `get` and `typical` still answer.

- [ ] **Step 1: Write the failing cache tests** in `web/tests/pageMatch/cache.test.ts`, over a `Map`-backed `Storage` and a variant whose `setItem` throws a `QuotaExceededError` `DOMException`. Two digests, `'aa…'` and `'bb…'`, stand for the files.
  - `a measurement serves both directions`: put a to b, matched, `s` 1.05, `dx` 0.01, `dy` -0.02; `get` of b to a equals `invert` of it (4 places).
  - `keeps measurements across a reload`: a second cache over the same storage reads it.
  - `stores a pair of files under one key`: the storage holds `taiyaku.page-match.aa….bb…` and the index, and nothing else.
  - `reads another matcher version as empty`, `reads an unparseable value as empty`, `reads as empty when the store throws on read`.
  - `drops the least recently used pair of files`: limits `{ filePairs: 2, pagesPerFilePair: 3 }`; puts in file pairs 1, 2 and 3 leave 1's key gone; with a `get` of 1 before putting 3, 2's goes instead.
  - `drops the oldest pages of a pair of files`: a fourth page under a limit of 3 drops the first.
  - `a quota error drops the stored pairs and keeps this session's`: after the throwing put no key starts with `taiyaku.page-match.`, `taiyaku.prefs.layout` is still there, and `get` still answers the pair.
  - `works with no store`: `createMatchCache(() => undefined)` keeps and answers in memory.
  - `the typical scale is the median of the matched pages of that pair of files`: matched `s` 1.02, 1.04 and 1.10, beside a weak and a blank pair, give 1.04; with 1.06 added, 1.06.
  - `the typical shift comes from pages on the same side`: read pages 2 and 4 matched with `dx` 0.010 and 0.012, read pages 3 and 5 with -0.010 and -0.008: for read page 6 `dx` is 0.012, for read page 7 -0.008, and `dy` likewise; with no matched page of that parity, 0.
  - `the typical correction is oriented to the pair asked`: asked b to a, it is the medians of the inverted measurements, sided by b's page.
  - `another pair of files does not count`, and `there is no typical correction before a page has matched`.
  - `correctionFor`: matched gives its own `s`, `dx`, `dy` and `aspectA`; weak, blank or unmeasured gives the typical one, or none; landscape gives none even beside a typical one.

- [ ] **Step 2: Write the failing geometry tests** in `web/tests/pageMatch/draw.test.ts`.
  - `artHeight`: upscaling, a 700 by 1000 frame is 1000 high in an 800 by 1000 box and 857.14 in a 600 by 1000 box; not upscaling, a 350 by 500 frame is 500 high in an 800 by 1000 box.
  - `correction when flipping`: fit `{ s: 1.05, dx: 0.01, dy: -0.02 }`, box 600 by 1000, anchor 700 by 1000, drawn 650 by 1000, upscaling, hug `centre`: `hA` 857.14 and `hB` 923.08 give `k` 0.975, `x` -8.571, `y` 17.143 and `origin` `'50% 50%'`.
  - `correction in Compare editions`: the same with hug `left-edge` gives `x` 0 and `'0% 50%'`; with `right-edge`, `'100% 50%'`.
  - `uses the natural height when upscaling is off`: anchor 400 by 560, drawn 380 by 532, box 800 by 1000: `k` is `s * 560 / 532`.
  - `draws no correction for a landscape page`: drawn 1400 by 1000, or anchor 1000 by 1000, gives `undefined`.
  - `draws no correction without a box or a decoded frame`: a 0 by 0 box, or a 0 by 0 frame, gives `undefined`.
  - `the frame registry`: `frameFor` answers the exact address only; `shapeFor` answers the same page noted at another `w`; the 65th address noted pushes out the first.
  - `gatedImage`, with fake timers and a fake `Decodable` carrying `naturalWidth` and `naturalHeight`: `notes the size a page decoded to`; `holds the present until the measurement`; `stops waiting at the cap` (pending at 499 ms, settled at 500); `does not wait when not asked`; `a failed decode is not held` (the outer `decode` rejects at once, so `decodeTo` presents as it does today); `a failed measurement ends the wait`.

- [ ] **Step 3: Run** `pnpm -C web exec vitest run --project node tests/pageMatch/cache.test.ts tests/pageMatch/draw.test.ts`. Expected: FAIL, modules not found.

- [ ] **Step 4: Write `cache.ts`** to the stored format above. `correctionFor`: `landscape` gives `undefined`, `matched` gives `{ s, dx, dy, aspectA }`, anything else `cache.typical(pair)`. `pageMatchCache` reaches `globalThis.localStorage` lazily and inside a `try`, since node has none and a blocked store throws when touched.

- [ ] **Step 5: Write `draw.ts`.** `artHeight` is `min(box.height, box.width / aspect)`, and at most `frame.h` when not upscaling, which is what `pageStyle`'s `auto` sizes draw. `correction` gives `undefined` for a box or frame without area, or either aspect at least `LANDSCAPE_ASPECT`; else `k = s * hA / hB`, `y = -dy * hA`, `x = hug === 'centre' ? -dx * hA : 0`, and `origin` `'50% 50%'`, `'0% 50%'` or `'100% 50%'` for `centre`, `left-edge` and `right-edge`, which is the art's centre or its seam edge wherever `pageStyle`'s `objectPosition` puts the art. The registry is a `Map` trimmed to 64 entries in insertion order, with `shapeFor` keyed by the address with its `w` parameter removed. `gatedImage` wraps each `Decodable`, forwarding `src`; its `decode` awaits the inner one (rejecting as it does), notes the frame where the image has `naturalWidth` and `naturalHeight`, and then, given `wait`, races `wait()` (a rejection counts as settled) against `capMs` (default `WAIT_CAP_MS`).

- [ ] **Step 6: Run** the Step 3 command. Expected: PASS.

- [ ] **Step 7: Hand-mutate** and watch each fail, then revert: a stored entry oriented the wrong way (`a measurement serves both directions`); the shift's median over every page (`the typical shift comes from pages on the same side`); the quota error swallowed without removing keys (`a quota error drops…`); `x = -dx * hA` for every hug (`correction in Compare editions`); `upscale` ignored (`uses the natural height when upscaling is off`); `>` for `>=` on the aspect (`draws no correction for a landscape page`).

- [ ] **Step 8:** `pnpm -C web typecheck && pnpm -C web lint`, then commit.

```bash
git add web/src/pageMatch/cache.ts web/src/pageMatch/draw.ts web/tests/pageMatch/cache.test.ts web/tests/pageMatch/draw.test.ts
git commit -m "Cache page measurements and work out the correction to draw"
```

---

### Task 3: Measuring in a worker, and what to measure

**Files:**
- Create: `web/src/pageMatch/measurer.ts`, `web/src/pageMatch/load.ts`, `web/src/pageMatch/worker.ts`, `web/src/pageMatch/plan.ts`, `web/tests/pageMatch/measurer.test.ts`, `web/tests/pageMatch/plan.test.ts`, `web/tests/support/servedScenes.ts`, `web/tests/pageMatch/load.browser.test.tsx`
- Modify: `web/vite.config.ts` (`coverage.exclude`)

**Interfaces:**
- Consumes: Tasks 1 and 2; `reading.ts`'s `ReadingState`; `resolver.ts`'s `At`; `modules/prefetch.ts`'s `SlotGroup`; `pageSize.ts`'s `SIZE_LADDER`.
- Produces:
  ```ts
  // measurer.ts
  /** One pair, and the addresses of its two pages at the smallest rendition. */
  export interface MatchJob { pair: MatchPair; a: string; b: string }
  export type Measure = (a: string, b: string) => Promise<Measurement>
  export interface Measurer {
    /** Replaces the window's jobs not yet started; `stale` is asked before each starts, and a stale window is dropped whole. */
    ahead(jobs: MatchJob[], stale: () => boolean): void
    /** Measures this pair before any window job. Settles when it is cached or has failed, at once if cached already; never rejects. */
    ensure(job: MatchJob): Promise<void>
  }
  export function createMeasurer(cache: MatchCache, measure: Measure): Measurer
  export const pageMeasurer: Measurer // createMeasurer(pageMatchCache, measureInWorker)

  // load.ts
  export function measureInWorker(a: string, b: string): Promise<Measurement>

  // worker.ts
  export interface WorkerJob { id: number; a: ImageBitmap; b: ImageBitmap }
  export type WorkerReply = { id: number; measurement: Measurement } | { id: number; error: string }

  // plan.ts
  export const REST_MS = 150
  /** `SIZE_LADDER[0]`: the server's smallest rendition, 512. */
  export const MEASURE_LONG_EDGE: number
  export function flipTarget(state: ReadingState, previous: string, editions: string[]): string | undefined
  export function matchJob(
    read: { at: At | undefined; small: string | undefined },
    other: { at: At | undefined; small: string | undefined },
  ): MatchJob | undefined
  export function pairsAround(groups: SlotGroup[], slot: number, job: (slot: number) => MatchJob | undefined): MatchJob[]
  export function pageMatchFor(job: MatchJob, anchor: string, cache?: MatchCache, measurer?: Measurer): PageMatch

  // web/tests/support/servedScenes.ts, browser only
  export const TEST_SCENES: Record<string, Scene>
  /** A base64 PNG of the page. */
  export function scenePng(page: ScenePage): Promise<string>
  export function serveScenes(pageFor: (edition: string, page: number) => ScenePage | undefined): Promise<void>
  ```

- [ ] **Step 1: Write the failing measurer tests** in `web/tests/pageMatch/measurer.test.ts`, with a fake `measure` that records its calls and answers each from a deferred, over `createMatchCache(() => undefined)`: `measures one pair at a time`; `skips a pair the cache holds, either way round`; `drops the rest of a window once it is stale`; `a later window replaces the jobs not yet started`; `ensure goes ahead of the window`; `ensure joins the pair being measured` (one call, both settle together); `ensure settles at once for a cached pair`; `stores what it measured`; `a failed pair is not tried again, and its waiters are released` (the `ensure` promise resolves, nothing is left unhandled, and a later `ahead` with the pair makes no call).

- [ ] **Step 2: Write the failing plan tests** in `web/tests/pageMatch/plan.test.ts`:
  - `flipTarget`: viewing the authority gives `previous`; viewing another edition gives the authority; `previous` equal to the edition viewed gives the next edition in `editions`; one edition gives `undefined`.
  - `matchJob builds the pair from each page within its file`: `{ a: { sha256, page }, b: { sha256, page } }` from each `At`, with the two small addresses.
  - `matchJob refuses half a joined spread` (an `At` with `half`), a missing `At`, or a missing address.
  - `pairsAround measures the place, the two after it and the one before, in that order`; `pairsAround stops at either end`; `pairsAround skips a joined spread` (a group with `spread`); `pairsAround skips a place with no counterpart` (`job` gives `undefined`).
  - `pageMatchFor`: two anchors, or two pairs, give two keys; `fit()` reads `correctionFor` when called, so a measurement put afterwards is seen; `measured()` calls the measurer's `ensure` with the job.

- [ ] **Step 3: Run** `pnpm -C web exec vitest run --project node tests/pageMatch/measurer.test.ts tests/pageMatch/plan.test.ts`. Expected: FAIL.

- [ ] **Step 4: Write `measurer.ts` and `plan.ts`.** The measurer holds the jobs `ensure` asked for, the current window and its `stale`, one job in flight, the waiters per `pairKey`, and a session set of pairs that failed. After each job it starts the next asked-for job, else the next window job while `stale()` is false, skipping what the cache holds. `pairsAround` takes the group holding `slot`, then the groups at +1, +2 and -1, by each one's first slot.

- [ ] **Step 5: Run** the Step 3 command. Expected: PASS. Hand-mutate and watch each fail, then revert: two jobs in flight at once (`measures one pair at a time`); `stale` asked only when the window is set (`drops the rest of a window once it is stale`); window jobs before asked-for ones (`ensure goes ahead of the window`); -1 before +1 (`pairsAround measures the place…`).

- [ ] **Step 6: Write `worker.ts` and `load.ts`.**
  - `worker.ts` types `self` locally as `{ onmessage: ((event: MessageEvent<WorkerJob>) => void) | null; postMessage(reply: WorkerReply): void }`, since the app's `lib` is DOM, not WebWorker. Each bitmap is drawn onto an `OffscreenCanvas` `GRAY_HEIGHT` high (its width rounded from the aspect) with `imageSmoothingQuality = 'high'` and `willReadFrequently`, closed, and read through `toGray`; the reply is `measurePair(a, b)`, or the error's text.
  - `measureInWorker` rejects at once where `Worker`, `createImageBitmap` or `OffscreenCanvas` is missing (jsdom, older engines), so a reader there is untouched. Each page loads as an `Image` with `fetchPriority = 'low'` and `decode()`, so the browser's cache and cookies, and the tests' request interception, all see it; then `createImageBitmap(image)`, and both bitmaps are transferred. The worker is made on first use, written literally as `new Worker(new URL('./worker.ts', import.meta.url), { type: 'module' })`, since Vite bundles a worker only in that form. Its `error` event rejects every pending job and drops the worker, so the next job starts a new one.

- [ ] **Step 7: Write `web/tests/support/servedScenes.ts`.** `TEST_SCENES` is the contract's `panels` scene, copied, because `docs/` is outside what Vite serves the browser project (`server.fs.allow`). `scenePng` rasterises with `sceneGray` and encodes through `OffscreenCanvas.convertToBlob({ type: 'image/png' })`. `serveScenes` answers `*/api/works/*/pages/*` through a CDP `Fetch` session as `support/comicArtwork.ts`'s `serveComicArtwork` does: by edition and page index from the address, at any `w`, with a 404 where `pageFor` gives nothing, and it stops on `onTestFinished`.

- [ ] **Step 8: Write the failing browser test** `web/tests/pageMatch/load.browser.test.tsx`, `measureInWorker recovers the scale of two generated pages`: two `data:image/png;base64,` addresses from `scenePng`, A 680 by 960 with art `[46.24, 48, 864]` and B 640 by 960 with art `[41.2, 88, 820]`; `measureInWorker` gives `matched`, `s` within 0.004 of `864 / 820`, `dx` within 0.003 of 0 and `dy` within 0.003 of `(864 / 820) * 18 / 960`. Run `pnpm -C web exec vitest run --project browser tests/pageMatch/load.browser.test.tsx`: it passes once Step 6 is in. Hand-mutate: post the two bitmaps the wrong way round; watch it fail; revert.

- [ ] **Step 9: Exclude the browser glue from coverage.** Add to `web/vite.config.ts`'s `coverage.exclude`, each with its reason beside it as the others have: `'src/pageMatch/worker.ts'` (it runs inside a Web Worker, which neither the node nor the jsdom project can start; `load.browser.test.tsx` drives it) and `'src/pageMatch/load.ts'` (it loads images and starts the worker, which only a browser does; the same test drives it).

- [ ] **Step 10:** `pnpm -C web typecheck && pnpm -C web lint && pnpm -C web build`. Expected: clean, and the build emits a worker chunk: `ls web/dist/assets | rg -i worker` lists one.

- [ ] **Step 11: Commit.**

```bash
git add web/src/pageMatch web/tests/pageMatch web/tests/support/servedScenes.ts web/vite.config.ts
git commit -m "Measure page pairs one at a time in a module worker"
```

---

### Task 4: The setting, and a page drawn lined up

**Files:**
- Create: `web/src/modules/pageMatch.ts`, `web/tests/PageView.match.browser.test.tsx`
- Modify: `web/src/PageView.tsx`, `web/src/modules/registry.ts` (the array and its doc), `web/tests/modules/registry.test.ts`, `web/src/prefs.ts` (its doc only)

**Interfaces:**
- Consumes: Task 2's `PageMatch`, `DrawFit`, `correction`, `gatedImage`, `noteFrame`, `frameFor`, `shapeFor`, `WAIT_CAP_MS`, `RAPID_MS`.
- Produces:
  ```ts
  // modules/pageMatch.ts
  export interface PageMatchPrefs { enabled: boolean }
  export const pageMatchModule: ReaderModule<PageMatchPrefs>
  // { id: 'page-match', label: 'Page matching', defaults: { enabled: true } }

  // PageView.tsx, one prop more
  /** The read page this page lines up with; without it the page is drawn as it always was. */
  match?: PageMatch
  ```
  A lined-up `<img>` carries a `data-lined-up` attribute; Task 6's zoom carry reads it.

**What `PageView` does with `match`** (each line has a test below):
- Every buffered decode goes through `gatedImage`, so every decoded page's frame is noted. With `match`, and unless this instance's `src` last changed less than `RAPID_MS` before, it waits on `match.measured()` up to `WAIT_CAP_MS`.
- `show(next)` keeps, beside `shown`, what was chosen for that picture: `match.key`, and, when `match.fit()` gives a fit, the drawn frame (`frameFor(next)`) and the anchor's (upscaling: `shapeFor(match.anchor)`, or failing that the fit's `aspectA` as a frame one unit high; not upscaling: `frameFor(match.anchor)`). All three, or no correction.
- With the same picture on screen, a different `match?.key` (no `match` included) chooses again at once: that is a change of role, not a new measurement.
- A `useLayoutEffect` with no dependency list sets the `<img>`'s `transform` (`translate(${x}px, ${y}px) scale(${k})`), `transform-origin` and `data-lined-up` from `correction(kept fit, { box: the wrapper's clientWidth and clientHeight, the kept frames, upscale: fit.upscaleToFit, hug })`, or clears them. A `ResizeObserver` on the wrapper runs the same function (guarded with `typeof ResizeObserver === 'undefined'` for jsdom, as `Library.tsx` does). Set imperatively so the transform lands in the commit that draws the picture, before it paints; `pageStyle` sets neither property, so React never overwrites them.
- `onLoad` on the `<img>` notes its frame, so a page drawn the plain way is known when it is next an anchor.

- [ ] **Step 1: Write the failing tests.** `registry.test.ts`: `'page-match'` after `'borrow'`, and the title says fifteen. `web/tests/PageView.match.browser.test.tsx` mounts `PageView` in a sized box with `fit={fitModule.defaults}`, its pages `scenePng` data addresses, and a `match` of `{ key, anchor, fit: () => fitNow, measured: () => gate.promise }`:
  - `wears its correction from the frame its picture appears`: from A with no `match` to B with one, a `MutationObserver` on the `<img>`'s `src` records `style.transform` at the change to B: already `correction(…)`'s value. While B decodes, A's transform is empty.
  - `a measurement that lands while the page shows does not move it`: `fit` gives nothing when B is presented and a fit afterwards; a re-render with a fresh `match` of the same key, and a resize of the box, leave no transform and no `data-lined-up`; the next picture presented takes the fit.
  - `waits for the measurement up to the cap`: with `measured` pending, A is still drawn 200 ms after B decoded, and resolving it draws B lined up. Never resolving, B is drawn by 700 ms and not before 450.
  - `does not wait during rapid presses`: two `src` changes 100 ms apart, the second with a pending `measured`, draw the second within 250 ms.
  - `a change of role redraws the page as it now is`: the same `src` with `match` removed clears the transform and `data-lined-up` in that commit.
  - `keeps a lined-up page lined up when its box resizes` (Review Focus 1): the box from 600 to 900 wide gives the transform `correction(…)` gives for the new box.
  - `a page first drawn the plain way stays plain when it loads`: a fresh `PageView` with `match` on an undecoded `src` has no transform at first and none after `load`.

- [ ] **Step 2: Run** `pnpm -C web exec vitest run --project node tests/modules/registry.test.ts` and `pnpm -C web exec vitest run --project browser tests/PageView.match.browser.test.tsx`. Expected: FAIL.

- [ ] **Step 3: Write `modules/pageMatch.ts`,** its doc saying what it governs, that it claims no keys, why it is on by default, and that off draws the reader as it was; append it to `registry.ts`'s array after `borrowModule`, with a paragraph in that file's doc beside `borrowModule`'s. In `prefs.ts`'s namespace doc, name `pageMatch/cache.ts` as the sibling namespace `taiyaku.page-match.` the doc asks a cache to take.

- [ ] **Step 4: Change `PageView.tsx`** as described above. Its doc gains a paragraph: the correction follows the picture on screen (`displayed`), not `src`, or the outgoing picture would wear the incoming page's correction for a whole decode; it is chosen at present and kept, so a page never moves while it is on screen; the wait sits in the decode gate.

- [ ] **Step 5: Run** the Step 2 commands, then the tests that already hold `PageView` and its gate: `pnpm -C web exec vitest run --project jsdom tests/PageView.test.tsx tests/GroupView.test.tsx`, `pnpm -C web exec vitest run --project node tests/decode.test.ts` and `pnpm -C web exec vitest run --project browser tests/PageView.browser.test.tsx`. Expected: PASS, with no existing test changed.

- [ ] **Step 6: Hand-mutate** and watch each fail, then revert: the correction read from `src` instead of `displayed` (`wears its correction…`); the fit chosen on every render (`a measurement that lands…`); the `RAPID_MS` check dropped (`does not wait during rapid presses`); `match` compared by identity instead of `key` (`a measurement that lands…`); the `ResizeObserver` dropped (`keeps a lined-up page…`).

- [ ] **Step 7:** `pnpm -C web typecheck && pnpm -C web lint`, then commit.

```bash
git add web/src/modules/pageMatch.ts web/src/modules/registry.ts web/src/prefs.ts web/src/PageView.tsx web/tests/modules/registry.test.ts web/tests/PageView.match.browser.test.tsx
git commit -m "Draw a page lined up with the read page when asked to"
```

---

### Task 5: Lining up the flipped page and the compared page

**Files:**
- Create: `web/tests/pageMatch.browser.test.tsx`
- Modify: `web/src/GroupView.tsx`, `web/src/App.tsx`, `docs/guide/reading.md`, `docs/status.md`

**Interfaces:**
- Consumes: Task 3's `matchJob`, `pageMatchFor`, `MEASURE_LONG_EDGE`; Task 4's `pageMatchModule` and `PageView`'s `match`.
- Produces: `GroupViewProps.match?: PageMatch`, handed to the one-slot branch's `PageView` (the two-page branch takes none). In `App.tsx`: `pageMatchPrefs = sliceFor(prefsMap, pageMatchModule)` beside `borrowPrefs`, above the `!session` guard since Task 6's effect reads it; and below the guard `smallAt(edition, slot)`, the page's `?w=512` address (`pageUrl` with `MEASURE_LONG_EDGE` and the slot's `assetVersion`, as `pageAt` builds its own), `undefined` where `slotAt` has no page.

- [ ] **Step 1: Write the failing browser tests** in `web/tests/pageMatch.browser.test.tsx`. Set up as `comicEnd.scrollbars.browser.test.tsx` does (its `vi.mock`s of `../src/resolver`, `../src/api` and `../src/library`, and its `MemoryRouter` mount), with the sidecar and pairs `App.browser.test.tsx`'s `beforeEach` builds: two editions, `raw` (the hub) and `en`, of six pages paired one to one (`fakeResolver`, whose `memberPage` gives the edition's name as the digest), the reader saved at `raw` slot 2, and `serveScenes`: every `raw` page 680 by 960 with art `[46.24, 48, 864]`, every `en` page 640 by 960 with art `[41.2, 88, 820]`, so `en`'s art is 5.1% smaller and lower than `raw`'s. `artBox(img)` is `notes.ts`'s `paintedBox` of the image's rect and natural size, with the scene's art placed inside it. *Lined up* means heights within 0.5%, and centres within 0.5% of the read page's art height, across and down.
  - `a flip draws the other edition's art where the read page's art is`: 800 by 1000, One page; Space; once `en` is drawn, its art is lined up with `raw`'s before the flip.
  - `Compare editions draws the companion level with the read page and meeting it at the seam`: 1400 by 900, Compare editions (`taiyaku.prefs.layout` `{"mode":"compare"}`): heights and vertical centres within the bounds; the companion's painted page starts at its cell's seam edge, within 1 px, and paints nothing into the read cell.
  - `the read page is never moved`: after the flip, and in Compare editions, the read page's `<img>` has no transform and no `data-lined-up`.
  - `with Page matching off, both editions are drawn as today` (`taiyaku.prefs.page-match` `{"enabled":false}`): after the flip the art heights differ by more than 3% and no `<img>` has a transform. This is also the evidence that the test can see a mismatch.
  - `a turn after a flip draws the new read page plain` (Review Focus 2): Space, then ArrowRight: the `en` page has no transform; Space again: the `raw` page is lined up with `en`'s art.
  - `Space in Compare editions lines the companion up with the new read page` (Review Focus 2): the read cell's `en` page is plain, and the companion's `raw` page is lined up with it.
  - `a page once drawn is not moved`: with nothing cached, Space before the reader has rested: the transform recorded when `en`'s `src` changes is the one there a second later.
  - `with Upscale to fit off, small pages line up at their own size` (Review Focus 5): `taiyaku.prefs.fit` with `upscaleToFit: false`, pages served at half size (340 by 480 with art `[23.12, 24, 432]`, 320 by 480 with `[20.6, 44, 410]`), 800 by 1000: lined up after the flip.
  - `stays lined up after the window is resized` (Review Focus 1): Compare editions at 1400 by 900, then 1100 by 900: still lined up.

- [ ] **Step 2: Run** `pnpm -C web exec vitest run --project browser tests/pageMatch.browser.test.tsx`. Expected: FAIL (no transform anywhere), except the module-off case.

- [ ] **Step 3:** Hand `match` through `GroupView`'s one-slot branch.

- [ ] **Step 4: Wire `App.tsx`,** all of it only with `pageMatchPrefs.enabled`:
  - Flipping: when `layout === 'single'` and `at` is drawn for an edition other than `state.authority`, `drawGroup` passes `pageMatchFor(job, anchor)`, where `job` is `matchJob({ at: resolver.memberPage(state.authority, state.slot), small: smallAt(state.authority, state.slot) }, { at: resolver.memberPage(at.edition, at.slot), small: smallAt(at.edition, at.slot) })` and `anchor` is the authority's page as the reader drew it (`pageUrl` with `pageLongEdge` and its `assetVersion`, as `pageAt` builds it for the edition it draws). No `job`, no `match`.
  - Compare editions: `companionPage` passes `pageMatchFor(job, pageAt(at.slot))` to its `PageView`, the `job` built the same way from the read slot (`shown.edition`, `at.slot`) and the companion's slot.
  - Two pages and Scroll get none: `layout` decides, and `GroupView`'s two-page branch ignores `match`.

- [ ] **Step 5: Run** the Step 2 command, then `pnpm -C web exec vitest run --project jsdom tests/App.test.tsx tests/GroupView.test.tsx` and `pnpm -C web exec vitest run --project browser tests/App.browser.test.tsx`. Expected: PASS. An existing test that counts page requests or images may now see `?w=512` loads: turn the module off in that test's storage setup rather than loosening its count, and say which tests in the commit message.

- [ ] **Step 6: Hand-mutate** and watch each fail, then revert: the flip anchored to `state.viewing` (`a flip draws…`); the companion's `match` handed to the read cell (`the read page is never moved`); the companion's `job` built the other way round (`Compare editions draws…`).

- [ ] **Step 7: Docs,** in this commit, since the behaviour lands here.
  - `docs/guide/reading.md`: a section `### Lining up two editions` before `### Moving between volumes`. In One page, flipping with Space or 1 to 9, and in Compare editions, the other edition's page is scaled and moved so its art sits on the art of the page being read, which is drawn as always. The browser measures each pair of pages itself, a moment after you stop on a page, and keeps what it measured, so this fetches small copies of the other edition's pages while you read. A pair it cannot match (a nearly blank page, pages too unlike, a wide page or a joined spread) is drawn with the usual correction for that pair of files, or as it is. Two pages and Scroll through the pages are drawn as they are. Settings, Page matching, turns it off.
  - `docs/status.md`, "What is built", the `web/` row: add `page-match` to the modules it lists, after `borrow`, with a parenthesis in the row's style: the other edition's page drawn at the read page's scale and place in One page flipping and Compare editions, measured in a module worker once the reader rests and kept in `localStorage` (the design's path). Count the modules that sentence names and those `registry.ts` holds, and set its two numbers ("ten … of thirteen" today, against fourteen registered before this change) to the counts.

- [ ] **Step 8:** `pnpm -C web typecheck && pnpm -C web lint`, then commit.

```bash
git add web/src/GroupView.tsx web/src/App.tsx web/tests/pageMatch.browser.test.tsx docs/guide/reading.md docs/status.md
git commit -m "Line up the flipped page and the compared page with the read page"
```

---

### Task 6: Measuring ahead of time, and zoom across a lined-up flip

**Files:**
- Modify: `web/src/App.tsx`, `web/src/swapView.ts`, `web/tests/swapView.test.ts`, `web/tests/pageMatch.browser.test.tsx`, `docs/guide/reading.md`

**Interfaces:**
- Consumes: Task 3's `pageMeasurer`, `pairsAround`, `flipTarget`, `matchJob`, `REST_MS`; `modules/prefetch.ts`'s `superseded`; Task 4's `data-lined-up`; Task 5's `pageMatchPrefs` and `smallAt`.
- Produces, in `swapView.ts`:
  ```ts
  export interface CarriedSwap {
    from: Drawn
    edition: string
    /** The outgoing art sat where the read page's art is drawn. */
    lined: boolean
  }
  export function carrySwap(drawn: DrawnPage | undefined, frame: Frame | undefined, leaving: string | undefined, enabled: boolean, lined: boolean): CarriedSwap | undefined
  export type SwapStep = /* the four kinds today */ | { kind: 'keep' }
  export function swapStep(carried: CarriedSwap, stillCurrent: boolean, to: DrawnPage | undefined, frame: Frame | undefined, box: { width: number; height: number } | undefined, viewing: string | undefined, mapKind: MapKind, lined: boolean): SwapStep
  /** Whether the image drawing `url` carries `PageView`'s `data-lined-up`. */
  export function linedUp(images: Iterable<{ src: string; hasAttribute(name: string): boolean }>, url: string): boolean
  ```

- [ ] **Step 1: Write the failing tests.**
  - `web/tests/swapView.test.ts`: `a swap between two lined-up pages keeps the view` (`carried.lined` and `lined` give `keep`); `a swap onto a page drawn as it is still maps the view` (either false gives `apply`); `keep waits for the incoming page to decode` (no frame gives `wait`); `a swap replaced while it waited is still done` (`done` comes before `keep`); `carrySwap records whether the outgoing page was lined up`; `linedUp reads the mark on the image drawing the page`.
  - `web/tests/pageMatch.browser.test.tsx`:
    - `resting on a page measures its pairs before any flip`: open on `raw` slot 2 in One page and press nothing: `taiyaku.page-match.en.raw` comes to hold the pages `1.1`, `2.2`, `3.3` and `4.4`.
    - `turning quickly measures nothing until the reader rests`: once those are stored, ArrowRight three times 50 ms apart: no request for a `?w=512` address starts from the first press until 150 ms after the last (a `PerformanceObserver` of `resource` entries); then `5.5` is stored.
    - `a zoomed view carries across a lined-up flip unchanged`: `=` twice, then Space: once `en` is drawn, the `Viewport` wrapper's `transform` is the same string as before the flip, and the art is lined up.
    - `without a correction, a zoomed flip maps the view as before`: the module off, the same presses change the wrapper's `transform`.

- [ ] **Step 2: Run** `pnpm -C web exec vitest run --project node tests/swapView.test.ts` and `pnpm -C web exec vitest run --project browser tests/pageMatch.browser.test.tsx`. Expected: FAIL on the new cases.

- [ ] **Step 3: The zoom carry.** `swapStep` answers, in order: `done`, `drop`, `wait` (undecoded, then no box), `keep` when `carried.lined && lined`, then `apply`. In `App.tsx`, `recordSwap` passes `lined = layoutRef.current === 'single' && (state.viewing === state.authority || linedUp(host.querySelectorAll('img'), drawn.url))`, the state read from `sessionRef.current`; the swap effect's `attempt` asks the same of `to.url` against the state it runs for, and on `keep` clears the carry and leaves `view` alone.

- [ ] **Step 4: Measuring ahead.** In `App.tsx`, beside the prefetch effect and above the guard for the reason that effect's comment gives, an effect that returns unless `pageMatchPrefs.enabled`, `mode === 'single'`, the opening is not staged and `viewSettled`. It reads `sessionRef.current`; `display(state, resolver)` must be `at`; `other` is `companion ?? flipTarget(state, previous, editions)`. The jobs are `pairsAround(groupedRef.current, shownNow.slot, slot => matchJob(the read page at slot, the page a swap to other finds for it))`, the counterpart found as the prefetch effect's `companion.resolve` finds it. `stale` is the prefetch effect's (`superseded(queuedFor, now)`, or a changed companion), or a changed `previous`. After `REST_MS`, then `pageCohort.settled()`, unless cancelled or stale: `pageMeasurer.ahead(jobs, stale)`. Its dependencies are the prefetch effect's position and companion triggers, with `pageMatchPrefs.enabled` and `session?.previous`; its cleanup clears the timer and marks it cancelled. Turning faster than `REST_MS` therefore schedules nothing, which is the design's "nothing is scheduled during rapid presses".

- [ ] **Step 5: Run** the Step 2 commands, then `pnpm -C web exec vitest run --project jsdom tests/App.test.tsx`. Expected: PASS.

- [ ] **Step 6: Hand-mutate** and watch each fail, then revert: `REST_MS = 0` (`turning quickly measures nothing…`); the jobs built against the viewed edition itself (`resting on a page measures…`); `keep` without `carried.lined` (`a swap onto a page drawn as it is…`); `setView` on `keep` (`a zoomed view carries…`).

- [ ] **Step 7:** In `docs/guide/reading.md`'s new section, add: zoomed in, a flip onto a lined-up page keeps the same view, since its art is where the other page's was.

- [ ] **Step 8:** `pnpm -C web typecheck && pnpm -C web lint`, then commit.

```bash
git add web/src/App.tsx web/src/swapView.ts web/tests/swapView.test.ts web/tests/pageMatch.browser.test.tsx docs/guide/reading.md
git commit -m "Measure page pairs ahead of time and keep a zoomed view across a lined-up flip"
```

---

### Task 7: The gate, the line-up check and the speed check

**Files:**
- Modify: `docs/notes.md` (the section "Page matching across editions: measurements and a prototype (2026-12-21)"); `web/src/pageMatch/draw.ts` only if Step 5 changes a constant.
- Never committed: the check scripts, the server's files and their output, all in the task's scratch directory outside the repository, which the handoff names.

- [ ] **Step 1: The gate,** with `TAIYAKU_CORPUS` unset: `scripts/check-all.sh > "$SCRATCH/gate.log" 2>&1; echo "exit $?"`, then read the log's last line. Expected: `exit 0`, and a last line `all green, except NOT MEASURED:` whose list includes the corpus checks. Quote that line in the report. A failure in a job this branch does not touch: run that job on `main` before calling it this branch's. A coverage floor failing on a new file is met with tests, not an exclusion.

- [ ] **Step 2: The scratch server.** Copy the raw and English archives of the four volumes, RuriDragon v01, Kaguya-sama v01, Miss Kobayashi's Dragon Maid v08 and Oshi no Ko v01, from a copy of the real library (never the library itself) into the scratch directory. Align each: `taiyaku align <raw> -- <en> --name-a raw --name-b en --write <volume>/taiyaku.json` (`docs/guide/aligning.md`). Serve the four sidecars with `taiyaku serve … --db <scratch>/library.db --addr 127.0.0.1:8080` and a first account (`docs/guide/accounts.md`), then `pnpm -C web build && pnpm -C web preview`, which proxies `/api` to it.

- [ ] **Step 3: The line-up check,** adapted from the prototype's driver, with Playwright from `web/node_modules`. For each work, pages 24 to 132 every 12th, open `/read/<work>?edition=raw&page=<n>`. One page at 1032 by 1376: wait until the place's pairs are stored (read the `taiyaku.page-match.` key from outside), screenshot the read page's painted art box, press `2`, screenshot the same box. Compare editions at 1376 by 1032: screenshot the read cell's box and a box of the same size in the companion's cell, placed mirror-wise about the seam. Compare each pair of screenshots with the committed matcher (`web/src/pageMatch/matcher.ts` runs in Node as it is, under type stripping): `|s - 1|` is the size mismatch, `|dx|` and `|dy|` the offsets; a pair scoring under 0.5 is too unlike to compare and is counted apart, as is a page with no counterpart. Run with the module off (`taiyaku.prefs.page-match` `{"enabled":false}`) and on. Pass: on, the size mismatch's 90th percentile is at most 0.5% in both layouts.

- [ ] **Step 4: The speed check,** the prototype's actions at 1376 by 1032 and device scale 2: first flip, repeat flip, page turn and fast page turning in One page; page turn and fast page turning in Compare editions; off and on, two rounds each. Key press to screen is measured from outside: an init script records each `keydown`'s time and, through a `MutationObserver` on the page images' `src`, the time of the first frame after the change (`requestAnimationFrame`, then a task). Report typical and 90th percentile per action. Pass: for each action, on's typical and 90th percentile fall within the range off gave over its two rounds, widened by 3 ms. An action that fails stops the work: report it to the owner rather than tuning past it.

- [ ] **Step 5: Set the two constants by measurement.** The cold first flip: clear the cache and press `2` before the 150 ms rest, ten times. If its 90th percentile sits within 20 ms of `WAIT_CAP_MS`, the cap is cutting measurements short: report it, and change the cap only with the owner. For `RAPID_MS`: fast page turning in Compare editions must never wait, so its times match off's. Change either constant only on these numbers; a change runs Step 1 again.

- [ ] **Step 6: Record** in `docs/notes.md`'s section, as bullets after "The owner's pick": the built web reader's line-up table in the shape of the prototype's (off and on; typical, 90th, worst; per layout; the pairs compared and those set apart), the speed table in the shape of the existing one, the cold first flip, the two constants and why they stand, the gate's last line, and what was not measured (Firefox, WebKit, a real network, an iPad). Volumes by series title and volume only; no paths and no hosts.

- [ ] **Step 7: Commit.**

```bash
git add docs/notes.md
git commit -m "Record the web page matching line-up and speed checks"
```
