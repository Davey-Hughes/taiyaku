# Page matching across editions: design

Date: 2026-12-21
Status: Approved by the owner, 2026-12-21
Location: `web/`, `clients/ios/` and `docs/` (no server change)

---

## Intent and why

When a volume has two editions, say the Japanese edition and the English
release, a reader can flip between them (Space or 1 to 9 on web; the edition
menu, or Swap Editions when comparing, on iOS) or show them side by side (Compare editions). Both readers fit
every page to its own box on its own, so the same art comes out at a different
size and place in each edition. A flip makes the art jump or shrink, and side by
side one page's panels sit smaller and lower than the other's. The owner sees
this on the iPad app and on web, flipping and side by side, and wants the two
editions to line up.

There are two causes (`docs/notes.md`, "Page matching across editions:
measurements and a prototype (2026-12-21)"):

1. **Different page shapes.** In a box narrower than the page, a page fills the
   width, so two pages of different aspect come out at different heights. Drawn
   at equal widths, the art differs by 4.1% typically. Side by side on a 13-inch
   iPad in landscape, 64% of pages are more than 2% off.
2. **Different scans.** Even drawn at equal heights, the art differs by 0.5%
   typically and by 3.5 to 5% in the worst volumes.

So each pair of pages is measured, and the other edition's page is drawn to
match the page being read.

## Goals

- In the one-page layout (web's One page, iOS's Single) when flipping, and in
  Compare editions on both, the other edition's art is drawn at the scale and position of the read
  edition's art. On the four volumes of the prototype check, the size mismatch
  is at most 0.5% at the 90th percentile, against 5.2% flipping and 6.5% side
  by side today.
- Page turns and flips are no slower than today: key press to screen stays
  within a few milliseconds of today's typical and 90th-percentile times.
- Measuring happens on the device and is kept there, so it works offline once a
  page has been measured.

## Non-goals

- **The two-page and scroll layouts** (web's Two pages and Scroll through the
  pages, iOS's Spread and Vertical). *(The owner's choice, 2026-12-21.)* A pair
  of pages meets at the spine, and the other edition's pair need not hold the
  same two pages, so a per-page correction there needs its own design. In
  those layouts nothing is corrected and nothing is measured.
- **Measuring on the server, or sharing measurements between devices.**
  Considered and left out (Approaches, 4). The cache key below would let it be
  added later.
- **Stitching two pages against a joined spread, or cropping a joined spread
  to its half.** That is O954.
- **Rotation, skew or per-panel alignment.** Only a uniform scale and a shift.
- **Carrying zoom across a flip on iOS.** iOS resets zoom on a flip today and
  keeps doing so.

## Anti-goals

- A page drawn and then moved or resized while it is on screen.
- A slower flip or page turn.
- Any change to how the page being read is drawn: only the other edition's page
  moves.
- A confident-looking correction on a pair that does not really match: a
  low-scoring measurement never draws its own numbers.

## Approaches

1. **Equal heights, no measurement.** Draw both pages at the same height. It
   fixes the first cause only, and leaves the worst volumes 3.5 to 5% off.
   Rejected.
2. **One measurement per volume, made on the server.** A scan pass measures each
   edition pair once and the page list carries it. It cannot follow
   page-to-page differences inside a scan, and it needs a server pass and an
   API change. Rejected.
3. **Each page pair measured on the device, ahead of time, and cached there.**
   *Chosen by the owner on 2026-12-21* after trying a web prototype in three
   modes: off, measured on the first flip, and measured ahead of time. Measuring
   on the first flip added about 73 to 83 ms to that flip; measuring ahead of
   time added nothing measurable.
4. **Approach 3, with each device sending its results to the server to share.**
   Measuring costs about as much as asking the server would (about 85 ms per
   pair in a browser, 26 ms in Swift, on an M2 Max), and an upload needs a write
   route, permissions and versioning. Left out.

## How it behaves

### Which page moves

The edition being read (web's `authority`) is drawn exactly as today. The other
edition's page, the one a flip shows or the companion in Compare editions, is
drawn with the measured correction so that its art lands on the read page's
art. Turning a page after a flip makes the viewed edition the one being read
(web's `navigate`), and from then on the other edition is corrected to it.
iOS switches its current edition at once on a flip, so there the edition read
before the flip stays the anchor until the next page turn. In Compare editions
the anchor is the page in the read cell, which after a flip there shows the
edition flipped to; the other cell's page is corrected to it. *(The writer's
call.)*

### The measurement

For a pair (page A of the edition being read, page B of the other):

1. Load both at a small size: the server's `?w=512` rendition, or a decoded
   copy of the page the device already holds. Convert to greyscale at 480 px
   high.
2. Skip the pair when either page is landscape (aspect at least 1: joined
   spreads and wide pages) or nearly blank (greyscale standard deviation below
   20 on a 0 to 255 scale).
3. Find the uniform scale `s` and shift `(dx, dy)` that best lay B over A by
   normalised cross-correlation. The template is the central 60% of A (20% to
   80% across and down) at each level, matched against B scaled by `s`,
   coarse to fine:

   | Level | Height | Scales tried | Shift searched |
   | --- | --- | --- | --- |
   | 1 | 120 px | 0.80 to 1.24, step 0.02 | ±7 px about centred |
   | 2 | 240 px | level 1's ±0.02, step 0.005 | ±2 px about level 1's |
   | 3 | 480 px | level 2's ±0.005, step 0.0025 | ±2 px about level 2's |

   A position where B's patch is nearly flat (variance below 25 per pixel) is
   not scored.
4. The result is the score `g` (the correlation), `s` (the scale B needs, drawn
   at A's height, to match A), `dx` and `dy` (in A's page heights), and both
   pages' aspect ratios.

One measurement serves both directions: B to A is `s' = 1/s`, `dx' = -dx/s`,
`dy' = -dy/s`. A score of at least 0.45 is a match. On 119 real pairs, correct
pairs scored at least 0.56 and deliberately wrong pairs at most 0.32. The
prototype's matcher, in TypeScript and a Swift port, is carried into the plan.

### The correction drawn

For a measured pair, with each page drawn `object-fit: contain` (or
`.scaleAspectFit`) in its own box:

- `hA` is the height A's art has, or would have, in its box, and `hB` the
  height B's art has in its box, both as the reader draws them today
  (`upscaleToFit` included).
- B is scaled by `k = s * hA / hB` and moved by `(-dx * hA, -dy * hA)`.
- Flipping, the scale is about the centre of B's art. In Compare editions it is
  about the edge at the seam, and the sideways shift is left out, so the seam
  stays where it is.
- B is clipped to its own cell, so an enlarged page can lose a sliver of its
  outer margin but never covers the read page.

### Pages without a usable measurement

- **The typical correction** is kept per pair of member files (the two
  archives the pages come from), since a work can hold several volumes and
  each is its own scan. It is the median `s` of that pair's matched pages so
  far, with `dx` and `dy` the medians over matched pages whose read page has
  the same parity within its file (left and right pages sit differently in a
  scan). *(The writer's call.)*
- **A low-scoring or blank pair** is drawn with the typical correction, or
  uncorrected if there is none yet.
- **A landscape page** is drawn uncorrected.
- **Not measured yet when the page is ready to draw:** wait for the
  measurement up to a short cap, then draw with the typical correction. During
  rapid presses (flips or turns in quick succession), do not wait. The
  companion in Compare editions does not wait either, since the pair is
  presented together and its wait would hold the read page too.
- **A page on screen is never redrawn with a new correction.** A measurement
  that lands while its page is showing is used the next time that page is
  drawn. (The prototype nudged the page into place instead.)

### Measuring ahead of time

- Once the reader has rested on a place for about 150 ms, measure the pairs for
  that place, the place before it and the two after it. The other edition is
  the Compare editions companion when comparing. Otherwise it is the edition a
  flip would show: Space's target, or the next edition when there is none.
- Off the main thread: a module Web Worker on web, a background task on iOS.
  One pair at a time, at low priority. Jobs for a place the reader has left are
  dropped, and nothing is scheduled during rapid presses.
- This downloads small renditions of the other edition's pages while reading.
  Today the other edition is fetched only in Compare editions, on both
  platforms.

### The cache

- Kept on the device only. A pair is keyed by each page's member file
  (its `sha256`, which the readers already have for every slot) and its page
  within that file, plus a matcher version. So a replaced file is measured
  again, a renumbered edition is not, and a changed matcher measures again.
  *(The writer's call.)*
- Web: `localStorage`, one key per pair of member files under a
  `taiyaku.page-match.`
  namespace beside `taiyaku.prefs.` (`prefs.ts`'s doc asks a cache to take a
  sibling namespace). It is bounded, dropping the least recently used keys
  first, and a quota error drops cached pairs rather than failing the reader.
- iOS: a GRDB table with its own migration, as `ReaderLayoutStore` keeps
  per-volume layout, and bounded the same way.
- Losing the cache only costs measuring again.

### The setting

- On by default, with a way to turn it off. Off draws exactly what the reader
  draws today.
- Web: a new `ReaderModule` with `defaults: { enabled: true }`, as
  `borrowModule` has, so the settings panel shows a checkbox.
- iOS: a `ReaderPreferences` boolean beside `instantPageTurns`, with a toggle
  in Settings. Reader settings do not sync between devices today, and this one
  does not either.

### Zoom (web)

- When a correction is drawn, a zoomed view carries across a flip unchanged,
  since B's art now sits where A's did. Without one, the existing
  `pillarbox` carry stays (`mapView`, `swapStep`).
- Compare editions zooms both cells as one group, as today.

## Where it touches

Web (`web/src`):

- `PageView.tsx`: the correction is a CSS transform on the `<img>`, inside
  `Viewport`'s transform, so the two compose. It must follow the source on
  screen (`displayed`), not the `src` prop, or the old picture wears the new
  correction for a whole decode. The decode gate is where the short wait goes.
- `viewport.ts`: `paintedIn` gives the art box; `mapView` and `swapView.ts`'s
  `swapStep` carry zoom.
- `App.tsx`: where the page group is drawn, the anchor page is passed to
  `PageView` (the read page when flipping, the read cell's page for the
  Compare editions companion); the swap path (`recordSwap` and the swap
  effect) carries zoom. The
  measuring schedule follows `modules/prefetch.ts`'s pattern of waiting for
  the cohort to settle and dropping stale windows.
- New: a pure matcher (node-testable), the worker, the cache, and the module.
  `web/` has no Web Worker today.

iOS (`clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine` unless noted):

- `MangaPageCell.layoutImageViews`: the single layout gets a computed fitted
  rect (it relies on `.scaleAspectFit` today). The correction is the image
  view's `transform`, inside the zooming container. Each pane clips, since the
  container does not.
- `MangaReaderViewController`: `switchEdition` and `decodeSwapTarget` wait
  for the measurement up to the cap; `showComparePages` draws the companion
  corrected.
- `PagePrefetchCache` and `TaiyakuClient`: a decoded page is reused when
  held, and a `?w=512` rendition is fetched otherwise.
- New: the matcher (plain Swift), the store (`Sources/Storage`, a GRDB
  migration) and the preference.

## Tests and acceptance

- **Matcher:** a shared contract, `docs/contracts/page-match.json`, of
  generated cases. Synthetic pages drawn from simple shapes are scaled,
  shifted and given different margins; no published page is used. Web's node
  tests and iOS's ReaderEngine tests both load it, recover `s`, `dx` and
  `dy` within its tolerances, and refuse flat and mismatched pairs. It gets a
  row in `docs/contracts/README.md`.
- **Drawing:** a web browser test draws two editions from generated images and
  measures where the art is painted after a flip and in Compare editions. On
  iOS, cell-frame tests in the manner of `MangaCompareSlotCellTests`.
- **Speed:** key press to screen, with matching on and off, for a first flip, a
  repeat flip, a page turn and fast page turning, in both layouts, on web and
  on the iPad. The iPad has not been measured yet. The iOS part therefore
  starts with a debug-only measure of press to paint (nothing measures it
  today) and records today's times. If matching then costs more than a few
  milliseconds there, the work stops and asks the owner. *(The writer's
  call.)*
- **Order:** web first, then iOS. The first pull request carries this design,
  the notes and O954.
- **Real library:** the line-up check on the four prototype volumes, with size
  mismatch at most 0.5% at the 90th percentile in both layouts. It runs on web,
  against a scratch server holding copies of the four volumes aligned with
  `taiyaku align`, as the prototype's did (the real library has no
  two-edition work yet). The check and the speed check watch the page from
  outside the app (screenshots, and the page's image changing and painting);
  no timing or debug hook ships. *(The writer's call.)*
- **iOS** gets no screenshot line-up check: unit tests of the correction and
  cell frames, then the owner's look on the iPad. *(The writer's call.)*

## Docs

- `docs/guide/reading.md`: what matching does, and the setting.
- `docs/notes.md`: the measurements behind this design (in this PR), and the
  results of the speed and line-up checks when built.
- `docs/status.md`: O954 opened in this PR; the "What is built" lines once it
  is built.

## Left to the builder

- The wait cap and what counts as rapid presses (the prototype used 500 ms and
  350 ms), set by measurement.
- The cache's bounds and how it evicts.
- How the worker is bundled by Vite, and whether iOS uses Accelerate.
- File, module and type names.
