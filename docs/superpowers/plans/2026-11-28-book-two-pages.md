# Two pages Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A paged book can be read as two facing pages, horizontal and vertical, turned two at a time, in Safari and Chromium, by a layout the reader picks.

**Architecture:** `.book-text` stays the one scroll container and the one copy of the text, its children the blocks. A spread is that box two pages wide: horizontally `column-count: 2`; vertically WebKit's `-webkit-column-axis` or Chromium's `column-wrap`, chosen by `@supports`. A blank page before a cover and a trailing spacer after the text are pseudo-elements, so no DOM walk sees them. `bookPages.ts` learns one more flow (`spread`), a page pitch of half the screen, and a real page count. Turns, `show`, the anchor and the thirds keep working in screens.

**Tech Stack:** React 19, TypeScript 7, CSS multi-column (levels 1 and 2), Vitest 4.1 (node, jsdom, and the browser project on Playwright 1.62.1 Chromium plus a new WebKit instance), biome.

**Spec:** `docs/superpowers/specs/2026-11-28-book-two-pages-design.md` (approved 2026-11-28). Every section number below (§) is the design's.

## Global Constraints

- The pref is `book-layout`'s `twoPages`, off by default, per browser (§6.1). Read it as `twoPages === true`, as `lookupToggled` reads `on`.
- Two pages applies only while paged and not compared. Interlinear takes it as the plain layout does. Vertical takes it only where `canSpreadVertically()` holds (§4, §6.3).
- Width and orientation never switch it (§4, §6.11).
- The engine path comes from `CSS.supports` and `@supports`, never from the user agent. WebKit's `-webkit-column-axis: horizontal` comes first, then Chromium's `column-wrap: wrap` with `column-height`, then today's one vertical page (§6.3).
- One copy of the text, so look-up, notes, the reading light, search marks and name marks need no second path (§4).
- Every page holds whole lines. No line is cut by the spine or an edge, and no line shows on two spreads or on none (§4).
- One-page reading is unchanged. Every new branch hangs on `data-spread` or `flow.spread`, and the one-page arithmetic in `bookPages.ts` is not touched (§4, §8).
- The readout reads `pages 80–81 of 669`, with an en dash. A spread with one real page reads `page N of M`. Blank pages get no number (§6.7).
- The spine is drawn in the ink's own colour (`currentColor`) and stays put as the pages turn (§6.2).
- Taps keep the reading area's thirds (O598, and the owner's "a" of 2026-11-28). Pinch stays the browser's: no `touch-action: none` anywhere (style pass §9.2, §6.10).
- Words follow #320: the switch is named "Two pages", and its hover text gives the state and the key.
- Code comments say why, never history or measurements; a comment may point at `docs/notes.md` or an O-number (CLAUDE.md).
- Component tests use `mount()` and `act()`. `@testing-library` is not a dependency.
- Shell: zsh with noclobber, so start a log with `>|`. Never write `cd x && …`. Run long commands into a log and read its summary lines; never pipe a gate through `tail`.

## Review Focus

1. **A note's mark or a verse number beside a block on the second page.** Both are set out in the margin, and the second page's left margin is the gutter. Expected: they stay on their own page's side of the spine. Owned by Task 3, test 6.
2. **A docked panel opened beside a spread** (search, notes, look-up at 1440×900). Expected: both pages narrow together, lines stay whole, and the place holds. Horizontal is Task 3, test 1 (a panel case); vertical is Task 5, test 6, where every width is a calculation that must subtract `--beside-panel`.
3. **Paper ground.** `.book-text[data-page="paper"]` sets `background` as a shorthand, and the spine is a `background-image`. Expected: the spine shows on paper and on the dark ground. Task 3, test 7.
4. **A search match, or the sentence read aloud, on the second page.** Expected: the reader stays on the spread and does not turn to a spread that starts with that page. Task 4, test 7.
5. **The end of the book in WebKit with an even count.** WebKit leaves block-end padding out of a multicol box's scrollable overflow, so the last spread can land short by the end padding even when no page is missing. Expected: the last spread lands exactly. Task 3, test 4 in the WebKit instance (Chromium cannot see this).

## Pre-flight: closed rulings no task may reverse

Grepped on 2026-11-28 through `docs/status.md`'s rows (closed ones included) and the reader specs (2026-09-17 style pass, 2026-11-16 search and vertical, 2026-11-17 tap look-up, 2026-11-18 place fixes). The vocabulary was: paged, page, turn, spread, cover, page image, readout, thirds, outer third, place, resumeBlock, size step, vertical, compare, interlinear. None of these conflicts with the design. Each still binds a spread:

- **Place rule (owner, 2026-11-18, place-fixes spec "Reopening"):** paged, the saved block is the first block whose first line is on the page showing, or else the top block. §6.8 reads it on the spread's first page that is not blank.
- **O573:** a fresh open lands on the first figure before block 0, on its page, and saves no place.
- **O558:** a page of figures alone before a heading, the cover among them, is that chapter's page and counts in its pages.
- **O571, O572, O574:** a page image takes a page of its own, centred, and sized by upscale-to-fit. A tap on it belongs to the page, and only a linked picture's middle third follows the link.
- **O579, O591:** an outer third turns at once outside compare. Compared, it waits `TAP_MS`.
- **O592–O594:** a tap turn leaves focus on the body, and the text takes `touch-action: manipulation`.
- **O598:** the thirds are the reading area's, not the text box's.
- **O552, O554:** a placing draws no block again. The wheel steps the size once a frame, and a step that changes nothing does nothing.
- **O600–O602 (#320):** the paged switch and the layouts are named in words, with the same words as hover text; ⚙ and ? show their keys. `twoPages` humanizes to "two pages", which matches the button, so open O603 is not widened.
- **2026-11-16 vertical spec:** vertical applies to Japanese editions only, off by default. In vertical, ← and a tap on the left third go forward.

These open rows touch the area. They are not this lane's to close, and no task works around them: O352 (Help's arrows in vertical), O361 (outer thirds turn rather than look up), O595–O597, O599 (a device check of the room beside the column), O603.

## What this plan settles that the design leaves open

**1. Geometry: one element, three paths.** Probed on 2026-11-28 in Playwright's WebKit (revision 2336) and Chromium, from `evidence/vprobe/b9_webkit_axis_onepage.html` and `b7_wrap_paged.html`:

- **Horizontal:** the spike's box, `column-count: 2`, two of today's page widths and capped at the area.
- **WebKit, vertical:** a box two pages wide does **not** work. Its columns take the box's whole width as their block length, and 98 text boxes crossed a page edge. What works is the probe's one-page box, but the clip does not have to be a wrapper. The same `.book-text` works with a content box one page wide, a block-end (left) padding of gutter + one page + side padding, `overflow: hidden` and `-webkit-column-axis: horizontal`. That probe gave 0 cut lines over 39 pages, showed text across both halves, and scrolled to `scrollLeft = −2400` exactly. To rebuild it: in `b9`, drop `#w`'s rule and give `#c` `width:560px; padding-left:600px; overflow:hidden`. With no wrapper, `readingArea`, `onPage`, `onScroll` and the ref all stay as they are.
- **Chromium, vertical:** `.book-text` two pages wide with `column-count: 1; column-wrap: wrap; column-height: <one page>; row-gap: <gutter>` (the `b7` probe, clean).

In every path, a spread is the box's `clientWidth`, and the page pitch is exactly half of it. The gutter is twice the side padding, as today's column gap is.

**2. Blanks.** Measured with 5 and 6 one-page blocks, with and without a cover, in all three paths:

- With no spacer, an odd count re-shows a page on the last turn in both engines. In WebKit even an even count lands short, by the end padding (24 px in the probe).
- A trailing `::after { break-before: column; block-size: 1.5 × one page }`, always present, made the last spread land exactly in all sixteen cases (three paths, both parities, with and without a cover, horizontal in both engines).
- A cover gets a leading `::before { block-size: one page; break-after: column }`, keyed on `data-cover`.

So no parity is ever measured, and the spike's `evenPages` and `data-pad` go. Turns clamp at the last spread that holds a real page. The real count is taken from the last child's last line at the page pitch, less the leading blank.

**3. Container units: the trap.** `column-height` takes no percentage in Chromium (`CSS.supports('column-height', '50%')` is false), so the vertical paths size from the area. Make `.book-area` an inline-size container while it holds a vertical spread, and use **`cqw`, never `cqi`**. On a `vertical-rl` element, `cqi` is its vertical axis: it found no container and fell back to the viewport's height, which made a 552 px page come out at 352. A custom property is resolved where it is used. `.book-text`'s own declarations therefore resolve against `.book-area`, while its children and its `::before` and `::after` resolve against `.book-text`'s content box. `--page-block`, used by page images and the blanks, is `100cqb` horizontally and in WebKit. In Chromium vertical it is half of `.book-text`'s content width less the gutter.

**4. Words and key.** The key is `f` ("facing"). It is bound nowhere in the app, and `buildRegistry` refuses collisions at startup. The hover text is `Two pages: on (f)` or `Two pages: off (f)`. Where it does nothing, it reads `Two pages: on, not while editions are compared (f)`, or `…, not for vertical text in this browser (f)`. The key's help label is "two pages side by side, while page turning is on". The settings panel says "two pages", from the key `twoPages`. Pinned here so that tests can assert them; the owner sees them at the iPad check.

**5. Test material.** `web/tests/support/botchan.ts` holds the probe page's text: *Botchan* chapter 一 whole and chapter 二 as far as the probe has it, from Aozora Bunko and in the public domain. It is kept as paragraphs in Aozora ruby notation (`｜親譲《おやゆず》`), with `botchan(opts)` returning a `Book` (`book.ts`): `language: 'ja'`, headings flagged, ruby as `{ kind: 'ruby', start, end, reading }` marks, and sentences split after 。. A scratch script, not committed, converts `evidence/vertical/index.html`'s `#flow` (`<ruby><rb>X</rb>…<rt>Y</rt>…</ruby>` → `｜X《Y》`). For the end and cover tests, `pageImages(n, { cover })` builds an edition of `n` pages: one short text block and `n − 1` page images (`figures` with `page: true`), each exactly one page wherever it lies. Without `cover` the text block comes first. With `cover`, one image is set before block 0, which makes it the cover. Counts of 5 against 6, with and without a cover, are then deterministic. The hand-check EPUB is under "Finishing".

**6. The WebKit instance.** `web/vite.config.ts`'s `browser` project gains a third instance, `{ browser: 'webkit', name: 'browser (webkit, two pages)', include: [TWO_PAGES] }` with `const TWO_PAGES = 'tests/**/*.spread.browser.test.tsx'`. The first Chromium instance already runs those files. `--project browser`, and so `test:browser` and `scripts/check-all.sh`, runs all three. It is local-gate only, since CI runs no browser project. Files under `TWO_PAGES` must not import `tests/support/touch.ts`: its `tapAt` drives CDP, which WebKit lacks. Tap tests therefore live in `bookTaps.browser.test.tsx`, which is Chromium only.

**7. Order.** §6.10 puts the separate zoom fix for both readers ahead of this lane. Before Task 1, confirm it has merged, then `git rebase origin/main`. If it has not merged, stop and say so (see "Left for the owner"). This plan builds nothing for the touch pinch. Its proof is the owner's iPad check.

*Note of 2026-11-30 (controller's call): the PR did not wait for the zoom fix either. The re-flow the owner saw on 2026-11-28 came from the probe page (`evidence/vertical/`), which sized its pages from the window and laid them out again on every resize. The owner's pinch check ran on this branch instead (`docs/notes.md`, "The owner's pinch check, 2026-11-30").*

## File structure

| File | Change |
|---|---|
| `web/src/modules/bookLayout.ts` | `twoPages`, `TWO_PAGES_KEY`, `TWO_PAGES_INTENT`, the key binding |
| `web/src/TopBar.tsx` | the Two pages switch beside Page turning |
| `web/src/bookPages.ts` | `Flow.spread`, `canSpreadVertically`, pitch, blanks, count, `turn` clamp, `Pages.to`, `resumeBlock` on the first page |
| `web/src/BookReader.tsx` | the pref and key, `data-spread` and `data-cover`, the layout effect's deps, the readout's words |
| `web/src/styles/book.css` | the spread rules after the paged block (the `.book-text[data-paged][data-compared]` rule) |
| `web/vite.config.ts`, `scripts/check-all.sh`, `docs/ci.md` | the WebKit instance, the install hint, the doc of the launches |
| `web/tests/support/botchan.ts`, `web/tests/support/spreads.ts` | the fixture, and the geometry checker (new) |
| `web/tests/bookTwoPages.spread.browser.test.tsx` | horizontal, end, cover, readout, place (new; Chromium and WebKit) |
| `web/tests/bookVerticalTwoPages.spread.browser.test.tsx` | vertical (new; Chromium and WebKit) |
| `web/tests/TopBar.test.tsx`, `BookReader.test.tsx`, `Settings.test.tsx`, `bookTaps.browser.test.tsx` | as each task says |
| `docs/status.md`, `docs/notes.md` | Task 7 |

## Before Task 1

- [ ] `git -C <worktree> rebase origin/main`. The build does not wait for the zoom fix (controller's call, 2026-11-28): only the owner's iPad pinch check and the PR do (§6.10). If the zoom fix has merged by then, rebase onto it before the gate. *(2026-11-30: the PR did not wait for the zoom fix; the pinch was checked on this branch. See the dated note under **7. Order.**)*
- [ ] `cp -a /home/davey/projects/taiyaku/web/node_modules <worktree>/web/` and `cp -a /home/davey/projects/taiyaku/crates/taiyaku-wasm/pkg <worktree>/crates/taiyaku-wasm/`. Copy, never symlink.
- [ ] `ls ~/.cache/ms-playwright` shows `webkit-2336`. If not, run `pnpm -C web exec playwright install webkit`.
- [ ] Record a baseline: `pnpm -C web run test:coverage` and `pnpm -C web run test:browser`, each run `>|` into its own log, with the pass counts read from the logs. These are the one-page tests that must pass unchanged.

Every task ends the same way:

1. Watch each new test fail against the defect named for it: hand-apply the defect, run the test, quote the failure in the report, restore.
2. Run the whole `node`, `jsdom` and `browser` projects, with `pnpm -C web typecheck` and `pnpm -C web run lint`. Run whole projects, never named files.
3. Commit.

A real-key browser test first focuses `[data-reader-page]` or the text, and is also run alone with `-t`. At least one place test per task switches layouts with a real click outside `act`, over three rounds (`act` hides transition races).

---

### Task 1: Test material and the WebKit instance

**Files:**
- Create: `web/tests/support/botchan.ts`, `web/tests/support/spreads.ts`, and `web/tests/bookTwoPages.spread.browser.test.tsx` (the smoke test only)
- Modify: `web/vite.config.ts` (`instances`, plus a `TWO_PAGES` const beside `SHOWN_SCROLLBARS`); `scripts/check-all.sh` (the browser step's install hint names `chromium webkit`); `docs/ci.md`, where it describes the browser project's launches (grep `scrollbars`)

**Interfaces:**
- Produces `botchan(opts?: { cover?: boolean }): Book`, a one-edition book (`hub: 'ja'`), and `pageImages(n: number, opts?: { cover?: boolean; language?: string }): Book`.
- Produces from `spreads.ts`:
  - `pageBoxes(text: HTMLElement): { first: DOMRect; second: DOMRect; spine: number }`. This is the two page content boxes now on screen, never computed from `bookPages.ts`. Each starts from the box's start edge (left horizontally, right when vertical) plus the start-edge padding plus `k × clientWidth / 2`, and is one pitch less a gutter of twice that padding. The first page is on the left horizontally and on the right when vertical.
  - `linesShown(text: HTMLElement): { id: string; rect: DOMRect; reading: boolean }[]`. These are the line boxes of every `[data-text]` text node that meet the box, with `rt` boxes flagged `reading` and `rp` skipped, as the probe's `textRects` does.
  - `everySpread(text: HTMLElement, step: () => Promise<void>): Promise<string[][]>`. This steps from the current spread until the scroll stops moving and returns the line ids shown on each spread.

- [ ] **Step 1:** write the WebKit smoke test, 'draws the Botchan fixture vertical, its readings beside their bases, in this engine'. It mounts `BookReader` with `botchan()` and `{ paged: true }` at 1180×820, as `bookPlace.browser.test.tsx`'s `opened` does (fetch stub, `book-text` prefs with `vertical: true`). It asserts `[data-vertical]`, at least one `rt`, and `linesShown` non-empty. Run `pnpm -C web exec vitest run --project browser tests/bookTwoPages.spread.browser.test.tsx --reporter=default >| <log> 2>&1`. Expect it to run in Chromium alone, since there is no WebKit instance yet.
- [ ] **Step 2:** add the instance and `TWO_PAGES`. Run again. Expect the test to pass in both `browser (chromium)` and `browser (webkit, two pages)`, each named in the log.
- [ ] **Step 3:** watched defects. (a) With the instance's `include` emptied, the log names no WebKit run of the file. This is a config check, not a test. (b) In `botchan.ts`, drop the ruby marks; the smoke test must fail on `rt`.
- [ ] **Step 4:** run the end-of-task checks, then commit with "Two pages: Botchan test material and a WebKit instance for the two-page tests".

### Task 2: The switch, its key and its words

**Files:**
- Modify: `web/src/modules/bookLayout.ts`; `web/src/TopBar.tsx` (props and the button after the paged switch, inside `.reader-layout`); `web/src/bookPages.ts` (`canSpreadVertically` beside `flowOf`); `web/src/BookReader.tsx` (`sliceFor(prefs, bookLayoutModule)`, the `vertical` and `comparing` consts, the key handler's `own?.intent` chain, `<TopBar …>`, the `.book-text` attributes, and the layout effect's deps `[place, vertical, mode, pagedPref, setIn]`)
- Test: `web/tests/TopBar.test.tsx`, `web/tests/BookReader.test.tsx`, `web/tests/Settings.test.tsx`

**Interfaces:**
- `BookLayoutPrefs.twoPages: boolean`. Defaults list `twoPages` after `paged`.
- `export const TWO_PAGES_KEY = 'f'` and `export const TWO_PAGES_INTENT = 'book-layout:two-pages'`.
- `TopBarProps` gains `twoPages?: boolean`, `onTwoPages?: () => void`, `twoPagesIdle?: string` and `twoPagesKey?: string`. The switch is drawn only while `paged` and `onTwoPages` are both set.
- `export function canSpreadVertically(): boolean` is false where `CSS` or `CSS.supports` is missing (jsdom). Otherwise it is `supports('-webkit-column-axis', 'horizontal') || (supports('column-wrap', 'wrap') && supports('column-height', '1px'))`.
- In `BookReader`, `spread = pagedPref && twoPages === true && !comparing && (!vertical || canSpreadVertically())`. `data-spread={spread || undefined}`. `data-cover` is set only on a spread whose shown edition's first figure with `before === 0` is `isPageImage`. Task 3's CSS and `bookPages` read both attributes.

- [ ] **Step 1: write the failing tests.**
  - TopBar: 'names the two-page switch in words while paged, its hover text saying whether it is on and its key'. The rows are `['Two pages', 'Two pages: off (f)', 'false']`, then on. Defect: drop the key from the title.
  - TopBar: 'draws no two-page switch while the text is not paged'. Defect: drop the `paged` condition.
  - TopBar: 'says why the switch does nothing, before its key'. The title is `Two pages: on, not while editions are compared (f)`. Defect: omit `twoPagesIdle`.
  - BookReader: 'draws Two pages beside Page turning while paged, and turns two pages on and off from it'. The stored slice gains `twoPages: true`, then `false`, and `.book-text`'s `data-spread` follows. Defect: wire `onTwoPages` to `paged`.
  - BookReader: 'sets no two pages scrolled, compared, or vertical where neither engine setting exists, and sets it vertical where one does'. Stub `CSS.supports` both ways, so the fixture can tell the guard is there. Defects: drop `!comparing`; drop the vertical guard.
  - BookReader: 'turns two pages on and off with f while paged, and leaves it with f while scrolled'. Defect: drop the `pagedPref` guard.
  - BookReader: 'marks a cover only where the edition opens on a page image'. Fixtures: a page image before block 0 (set); an ordinary figure before block 0 (unset); a page image before block 3 (unset). Defect: test `figures.length > 0`.
  - BookReader: 'lists f in the book's help under Layout', with the help's label. Defect: drop `keys` from the module.
  - Settings: 'draws two pages in the book's Layout section, unchecked by default'.
- [ ] **Step 2:** run `pnpm -C web exec vitest run --project jsdom tests/TopBar.test.tsx tests/BookReader.test.tsx tests/Settings.test.tsx` into a log. Expect the new tests to fail.
- [ ] **Step 3:** implement. The button's icon is the spike's open book (`two-page-spike`'s `TopBar.tsx`). The key toggles the pref only while paged. The layout effect's deps gain `spread`, so turning it on or off re-places on the anchor whatever route set it. Hover reasons: compared gives `not while editions are compared`; vertical with `!canSpreadVertically()` gives `not for vertical text in this browser`.
- [ ] **Step 4:** run the jsdom project and expect the new tests to pass. The one existing assertion that changes is `BookReader.test.tsx`'s 'pages on the switch in the bar, and back' stored-slice `JSON.stringify({ mode: 'scroll', paged: true, hideTranslation: false })`, which gains `twoPages: false` after `paged`. The slice gained a field, and the test's claim stands. Change no other existing test. If another one fails, its premise has moved: stop and report.
- [ ] **Step 5:** run the watched defects and the end-of-task checks, then commit with "Two pages: the switch, its key and its words".

### Task 3: Horizontal spreads: pages, cover and end

**Files:**
- Modify: `web/src/styles/book.css` (after `.book-text[data-paged][data-compared]`; the page-image rules switch from `100cqb` to `var(--page-block, 100cqb)`); `web/src/bookPages.ts` (`Flow`, `flowOf`, `pageSize`'s doc, new `pitchOf`, `blankBefore`, `pageCount`, `turn`)
- Test: `web/tests/bookTwoPages.spread.browser.test.tsx`

**Interfaces:**
- `Flow` gains `spread: boolean` (`data-spread`). `sideways` is unchanged in this task, since horizontal paged text is already sideways.
- `function pitchOf(text, flow): number` is `pageSize / 2` on a spread and `pageSize` otherwise. `function blankBefore(text): 0 | 1` is 1 on a spread carrying `data-cover`.
- `function pageCount(text, flow): number` on a spread is `pageHolding(text, text.lastElementChild, 'last', pitch) + 1 − blankBefore`. One page keeps today's `round(extent / size)`. `pageHolding` gains an optional `unit`.
- `turn(text, by)` on a spread goes to `clamp(round(progress / size) + by, 0, floor((blankBefore + pageCount − 1) / 2))`. One page is unchanged.

CSS, decided by the probe (the plan is the first place it exists; sizes are the builder's, §9):

```css
.book-text[data-paged][data-spread] { --page-block: 100cqb; /* + the spike's spine gradient as background-image */ }
.book-text[data-paged][data-spread]:not([data-vertical]) {
  width: min(100%, calc(2 * (var(--book-column-width) + 2 * var(--space-6))));
  column-count: 2;
}
.book-text[data-spread][data-cover]::before {
  content: ""; display: block; block-size: var(--page-block); break-after: column;
}
.book-text[data-spread]::after {
  content: ""; display: block; break-before: column; block-size: calc(1.5 * var(--page-block));
}
```

- [ ] **Step 1: write the failing tests** (horizontal, fixtures in English, at 1180×820, 820×1180 and 1440×900 unless named).
  1. 'lays every line of every spread inside one of its pages, and each line on one spread only'. Run it at the three sizes and once at 1440×900 with search docked. Uses `everySpread` and `pageBoxes`; each rect lies inside `first` or `second` within 0.5 px. Defects: `column-count: 1` on the spread; remove `::after`, which fails in WebKit.
  2. 'turns two pages on and back'. From the first spread, PageDown and → each show pages 3 and 4 (by `pageImages(8)`), and PageUp and ← each show 1 and 2. Defect: turn by `pitchOf`.
  3. 'sets the cover alone on the right page, the left one empty, and pairs the pages after it from the next spread'. `pageImages(5, { cover: true })`: the cover's box lies in `second`, and nothing meets `first`. Defect: remove `::before`.
  4. 'ends an odd count on a spread with its second page empty and an even count on its last two, and never shows a page twice'. Cases `pageImages(5)`, `(6)`, `(4, { cover: true })` and `(5, { cover: true })`. Each turns to the end, then turns once more. `scrollLeft === lastSpread × clientWidth` exactly, the figures shown are the expected ones, and the extra turn moves nothing. Defects: remove `::after` (Chromium fails odd, WebKit fails both, Review Focus 5); remove the clamp from `turn`.
  5. 'holds the end as page images load, after a resize, a size step, and a switch from one page to two'. Re-run the case-4 assertions after each. Images load by setting the mocked `bookImageUrl` to a real `data:image/png` before mount, and loading waits on `decode()`. Defect: compute the clamp once at mount and keep it.
  6. 'keeps a note's mark and a verse line's number beside the second page on its own side of the spine'. Defect: triple `[data-line]`'s margin offset in `book.css`.
  7. 'draws the spine on the dark ground and on paper'. `getComputedStyle(text).backgroundImage` contains `linear-gradient` for both `data-page` values, and `background-attachment` is not `local`. Defect: set the spine through a `background` shorthand of lower specificity than the paper rule.
  8. 'fits a wide picture within its page, not across the spine'. A 1600×400 `data:` page image on the second page; its `img` rect lies inside `second`. Defect: `max-inline-size: 200%` on page-image `img` under `[data-spread]`.
- [ ] **Step 2:** run `pnpm -C web exec vitest run --project browser tests/bookTwoPages.spread.browser.test.tsx --reporter=default` into a log. Expect failures in both instances.
- [ ] **Step 3:** implement the CSS and the `bookPages.ts` interfaces. `show`, `pageOf`, `topChild`, `anchorOf`, `shows` and `readingArea` stay unchanged: they work in screens and boxes, which a spread keeps.
- [ ] **Step 4:** run the file and expect a pass in both instances. Then run the watched defects and the end-of-task checks, and commit with "Two pages: horizontal spreads, a cover alone and an even end".

### Task 4: The readout and the place on a spread

**Files:**
- Modify: `web/src/bookPages.ts` (`Pages`, `pagesOf`, `resumeBlock`); `web/src/BookReader.tsx` (`position` and `chapter` after the `if (failed)` return)
- Test: `web/tests/bookTwoPages.spread.browser.test.tsx`

**Interfaces:**
- `interface Pages { at: number; to?: number; of: number; chapter?: { at: number; to?: number; of: number } }`. `to` is set only where the spread's second page is a real page, and for `chapter` only where that page is the same chapter's. Numbers count real pages: column `c` is page `c − blankBefore + 1`.
- `resumeBlock` on a spread reads today's rule on the spread's first non-blank column, `max(2 × spread, blankBefore)`, measured at the pitch. A block opening on the second page is never saved there.
- In `BookReader`, `pageWords(p: { at: number; to?: number; of: number }): string` returns `page N of M` or `pages N–K of M`, used for both `position` and `chapter`.

- [ ] **Step 1: write the failing tests.**
  1. 'reads a spread as its real pages, and a spread with an empty page as its one page'. `pageImages(4, { cover: true })` reads `page 1 of 4`, then `pages 2–3 of 4`, then `page 4 of 4`. `pageImages(5)` reads `pages 1–2 of 5`, then `pages 3–4 of 5`, then `page 5 of 5`. Counting the blank or the spacer would change both the numbers and the "of". Defect: drop `− blankBefore`.
  2. 'gives a page the same number with one page and with two'. Defect: as above.
  3. 'reads the chapter in pages, the second page only where it is the chapter's'. Fixture: heading 一 (short), page image, heading 二 (short), page image, heading 三. By O558, each image before a heading is that heading's chapter. Spread 0 reads the chapter as `page 1 of 1`, and spread 1 as `page 2 of 2`, not `pages 2–3`. Defect: drop the same-chapter check on `chapter.to`.
  4. 'saves the block that opens on the spread's first page, or the one carried onto it, never one opening on the second page'. The text fixture's expectations come from `pageBoxes` and the line rects (which block's first line lies in `first`, or else which block crosses into it), with a spread where only the second page opens a block. Defect: compare `on` and `page` in screens, as one page does.
  5. 'lands on the spread holding the place as two pages is turned on, and on its first page as it is turned off'. At 820×1180, where a page alone is wider than half a spread, so the two layouts' pages differ and a missing re-place shows. Run it from a page with an odd index, with real clicks outside `act`, over three rounds. Defect: drop `spread` from the layout effect's deps.
  6. 'keeps the place through a window resize, a size step by key, and a size step by ctrl and the wheel'. After each step, the anchored character is on the shown spread. Defect: `show` computing the page at the pitch.
  7. 'goes to a search match on the second page and stays on that spread' (Review Focus 4), and the same for reading aloud's sentence. Defect: as in 6.
- [ ] **Step 2:** run the file and expect failures.
- [ ] **Step 3:** implement.
- [ ] **Step 4:** run the file and expect a pass in both instances. Run the watched defects and the end-of-task checks, then commit with "Two pages: the readout counts real pages and the place is read on the first page".

### Task 5: Vertical spreads, by each engine's own setting

**Files:**
- Modify: `web/src/styles/book.css` (two `@supports` blocks; `.book-area:has(> .book-text[data-vertical][data-spread]) { container-type: inline-size }`); `web/src/bookPages.ts` (`sideways`)
- Test: `web/tests/bookVerticalTwoPages.spread.browser.test.tsx` with `botchan()` and `pageImages(n, { language: 'ja' })`, vertical on

**Interfaces:**
- `sideways(flow)` becomes `flow.vertical !== flow.paged || (flow.vertical && flow.spread)`. A vertical spread is sideways and leftward, so `blockStart`, `progress` and `setProgress` already turn it about.
- The CSS, per settled point 1. The WebKit block is `@supports (-webkit-column-axis: horizontal)`, with a content box one page wide and a left padding of gutter + page + pad. The Chromium block is `@supports (column-wrap: wrap) and (column-height: 1px) and (not (-webkit-column-axis: horizontal))`. The area's width is `100cqw − var(--beside-panel, 0px)`, resolved on `.book-text`. Height keeps today's vertical measure, capped at the area.

- [ ] **Step 1: write the failing tests** (at 1180×820, 820×1180 and 1440×900).
  1. 'lays every line of every spread inside one of its pages, the right page first, its readings within the box and short of the spine, and each line on one spread only'. It also asserts the engine path in force: `-webkit-column-axis` in WebKit and `column-wrap` in Chromium. Defects: in WebKit, a left padding one gutter short; in Chromium, `cqi` in place of `cqw` (settled point 3).
  2. 'turns two pages leftward: ← and PageDown on, → and PageUp back'. Defect: leave `sideways` as it was.
  3. 'sets the cover alone on the left page, the right one empty'. Defect: key the `::before` blank on `:not([data-vertical])`.
  4. 'ends an odd count with its left page empty, and never shows a page twice' (Task 3's case 4, vertical). Defect: remove `::after`.
  5. 'reads the right page first in the readout, and saves the block opening on it'. Defect: `blockStart` taking `rect.left` for a vertical spread.
  6. 'sets two narrower pages beside a docked panel, lines whole and the place kept' (Review Focus 2). Defect: drop `--beside-panel` from the width.
  7. 'keeps one vertical page, and says so on the switch, where neither engine setting exists'. Stub `CSS.supports` to false before mount: there is no `data-spread`, pages run down (`scrollHeight > clientHeight`), and the hover text is `…not for vertical text in this browser (f)`. Defect: set `data-spread` regardless.
- [ ] **Step 2:** run the file and expect failures.
- [ ] **Step 3:** implement.
- [ ] **Step 4:** run the file and expect a pass in both instances.
- [ ] **Step 5:** run the whole browser project. Watch `bookVertical`, `bookPages` and `bookPlace` especially, since `sideways` is shared. Run the watched defects, then commit with "Two pages: vertical spreads by WebKit's column axis and Chromium's column wrap".

### Task 6: Taps and the middle third over a spread

**Files:**
- Test: `web/tests/bookTaps.browser.test.tsx` (Chromium, `tapAt`). Production changes only if a test finds a defect, and then the task reports it.

- [ ] **Step 1: write the tests** (at 1180×820, horizontal and vertical).
  1. 'on a spread, turns two pages at once from a finger's tap on either outer third, leftward when vertical, and shows the bars from the middle'. Defect: thirds of the text box, not the area (`readingArea` → the text's own rect).
  2. 'on a spread, looks a word on the second page up from the middle third, and peeks at it on a double tap'. The word lies near the spine, inside the area's middle third. Defect: each page's own thirds, the option the owner turned down on 2026-11-28.
  3. 'compared, two pages on, a tap on an outer third waits as before and no spread is set'. Defect: drop `!comparing` from `spread`.
- [ ] **Step 2:** run them. If they already pass, the watched defects are the proof. If any fails, fix it and say what it was.
- [ ] **Step 3:** run the end-of-task checks, then commit with "Two pages: taps keep the reading area's thirds over a spread".

### Task 7: Docs, counts, PR body, gate

**Files:**
- Modify: `docs/status.md`, `docs/notes.md`, and `README.md` only if its feature list names paged reading (grep `Page turning` and `paged`)
- Create: `/home/davey/projects/taiyaku/.superpowers/sdd/2026-11-28-book-two-pages/pr-body.md`

- [ ] **Step 1: `docs/notes.md`.** Add a "Two pages" section holding the measurements this plan's decisions rest on: the WebKit wide-box failure, the end-padding shortfall, the sixteen spacer cases, `column-height` refusing `%`, and `cqi` on vertical text. Give each its probe and engine revision. Add the owner's iPad check once it has run.
- [ ] **Step 2: `docs/status.md` by the open-items ritual.** Open **O643** and close it in the same PR: the layout, its sites by symbol, and its tests. Open **O644**: Firefox keeps one vertical page, because it has neither engine setting; name what would reopen it. Open **O645 onward**, up to O652, for what the reviews find and leave. Update the total count word, the "leaving N" sentence, the closed list, and "What remains" (its count word wraps: grep `^What remains:` and read the next line). Run the sweep greps before and after, and check that every new row has exactly six `|`.
- [ ] **Step 3: counts.** Run `pnpm -C web exec vitest run --project node --reporter=default`, `--project jsdom` and `--project browser`, each `>|` into a log. Read the counts off the logs into "plus N in `web/`'s TypeScript — X in the `node` project and Y in the `jsdom` one — and … in a **browser** project". The WebKit instance's files count once per instance; say how the browser figure counts them. The gate does not check these figures, so they come from the logs.
- [ ] **Step 4: PR title and body file.** The title is in the repo's shape, under 255 characters, ending "(opens and closes O643; opens O644 to O6NN)". The body is one paragraph a line, never hard-wrapped. It says what was built, what each test proves, the watched failures, the WebKit instance, and that CI runs no browser project.
- [ ] **Step 5: the gate.** Run `env -u TAIYAKU_CORPUS scripts/check-all.sh >| <log> 2>&1`, then read its `all green` line (or its NOT MEASURED list) and its exit status. If the browser project goes red with import or connection errors and no assertion, check `coredumpctl list` and `/proc/loadavg` and rerun the whole project before suspecting the branch, and report the red run.
- [ ] **Step 6:** commit with "Two pages: docs, rows O643 onward and counts".

## Finishing (listed; the controller runs them)

1. A whole-branch review over `origin/main..HEAD`, then a review of its fixes.
2. The pre-merge claim check over the rows, notes and PR body, scoped after each correction to the correction commit plus the PR body.
3. The owner's iPad check on a scratch server (recipe below). Cover both directions; the cover alone; the end; turning on and off mid-book; a resize by rotation; **a touch pinch leaving the pages and the place as they were** (§6.10, which needs the zoom fix); and a trackpad pinch on the desktop. *(2026-11-30: the PR did not wait for the zoom fix; the pinch was checked on this branch. See the dated note under **7. Order.**)*
4. The PR through the gitea MCP, with the body from `pr-body.md`.

**Hand-check material** (never write into `/home/davey/temp/manga-test`):

- Build a scratch `botchan.epub` with `python3 -I` and `zipfile` (no `zip` on this machine): `mimetype` stored first, `META-INF/container.xml`, an OPF with `dc:language ja`, `dc:title 坊っちゃん` and `page-progression-direction="rtl"`, a nav, `cover.xhtml` holding one `<img>` and nothing else (a plain PNG written with `zlib`; no SVG `<title>`, per O578), and `text.xhtml` holding `evidence/vertical/index.html`'s `#flow` with its ruby.
- Serve it by the scratch-server recipe (memory: UI work on a live server). `cp -a` the test library's `Books/Literature`, which also gives a horizontal EPUB with a cover, into the scratchpad, and put the EPUB beside its books. Copy `library.db`. Run `library scan --add <copy> --root <copy>`, pause root 1, and serve on a free port.
- Reach it from the iPad with `tailscale serve`, and turn that off afterwards.
- At the end, kill by PID. `find /home/davey/temp/manga-test -newer <marker>` must be empty, and the db digest must be unchanged.

## Settled by the controller (2026-11-28)

- **The zoom fix's order:** two pages builds without waiting; its PR waits for the zoom fix, so the iPad check's pinch line is checked on top of it. *(2026-11-30: the PR did not wait for the zoom fix; the pinch was checked on this branch. See the dated note under **7. Order.**)*
- **Firefox:** O135 records the owner's desktop browser as Firefox, so Task 1 adds a Firefox instance beside the WebKit one, limited to the same two-page test files: it runs the horizontal spreads and checks that a vertical book keeps one page there.

## Left for the owner

1. (settled above)
2. **The words and the key** (settled point 4) are mine, in #320's manner. The iPad check shows them.
3. (settled above)
4. **iPad sizes.** The tests use 1180×820 and 820×1180 as stand-ins. The owner's iPad's real viewport is checked by hand.

## Spec coverage

| § | Task |
|---|---|
| 6.1 choice, key, words, idle | 2 |
| 6.2 horizontal, spine | 3 |
| 6.3 vertical, feature test, axis | 2 (`canSpreadVertically`), 5 |
| 6.4 cover | 2 (`data-cover`), 3, 5 |
| 6.5 end | 3, 5 |
| 6.6 page images | 3 (tests 4, 8), 5 |
| 6.7 readout | 4, 5 |
| 6.8 place, switching, resize, size step | 4, 5 |
| 6.9 taps and keys | 3 and 5 (keys), 6 (taps) |
| 6.10 pinch | Order; the owner's iPad check |
| 6.11 narrow, upright | 3 and 5 (820×1180) |
| 8 WebKit instance, every spread, test material, one page unchanged | 1, 3, 5; every task's end checks |
| 10 rows | 7 |
