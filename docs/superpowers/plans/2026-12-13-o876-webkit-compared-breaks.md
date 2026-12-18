# Compared Rows at a Page Break (O876) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** In compared view WebKit sets each cell's opening line, and a picture that opens a cell, whole on one page, and starts a side-by-side row's lines level, while Chromium and Firefox draw compared pages as they do today.

**Architecture:** Candidate R from the investigation. Side by side, each cell gets a zero-height `display: flow-root` box before its content (`.book-cell::before`). The box is not self-collapsing, so in WebKit the cell moves its own content past a break instead of passing the move to the grid, which ignores it. On a phone (`max-width: 40rem`) rows are blocks and cells are flow-roots, so the flow moves a row, or a later cell, whole with its rule, and the box is off. The PR removes the `break-inside: avoid` rule on `.book-cell [data-line]::before` that #411 added. Task 1 measures pinned rows first and leaves them out if R draws a bare rule at a page's foot.

**Tech Stack:** plain CSS (`web/src/styles/book.css`); Vitest 5.0.5's `browser` project on Playwright 1.62.1 (Chromium 151, WebKit 26.5, Firefox 153); ImageMagick 7 and Pillow for the parity diffs (the #411 lane's `compare.py`).

**Spec:** `S/reports/investigation.md` (§2 the WebKit chain, §4 candidates, §5 R and its risks), `S/reports/candidate-R.diff`, and the owner's rulings `S/rulings.md`, where **`S` = `~/.local/state/agents/taiyaku/o876-webkit-compared-break`** throughout. The defect as filed is `docs/status.md` row O876.

## Global Constraints

- **Branch** `o876-webkit-compared-break` in `.claude/worktrees/o876-webkit-compared-break`, from origin/main 0033cc03 (#413). To catch up with main, run `git rebase origin/main`, never a merge; then range-diff, a tree check and the gate. Name code by selector or symbol, never by line number.
- **node_modules:** this worktree's `web/node_modules` is a copy of a clean Vitest 5.0.5 install. The main checkout's is stale (4.1.10), so never run a test there. A tree built for a run gets `cp -a` of this worktree's `web/node_modules`, never a symlink. This worktree has no root `node_modules`.
- **Scope:** only `web/src/styles/book.css`, tests and docs change. No dependency change, no `/book` change, no cache version bump: `git diff origin/main...HEAD -- Cargo.lock web/pnpm-lock.yaml web/package.json crates/` stays empty.
- **What runs where.** A test's project follows from its file name: `tests/**/*.test.ts` runs in `node`, `*.test.tsx` in `jsdom` and `*.browser.test.tsx` in `browser`, which is Chromium. `*.engines.browser.test.tsx` and `*.spread.browser.test.tsx` files also run in `browser (webkit)` and `browser (firefox)`. CI runs lint, typecheck and `test:coverage` (`node` and `jsdom`), never `browser`; only `scripts/check-all.sh`'s `test:browser` runs that. From `web/`, use:
  - `./node_modules/.bin/vitest run --project browser tests/<file> --reporter=default`, which runs every instance that takes the file;
  - `./node_modules/.bin/vitest run --project node tests/styles/bookLayers.css.test.ts --reporter=default`;
  - `./node_modules/.bin/tsc -b` and `./node_modules/.bin/biome check`.
- **Load and turns.**
  - Run one browser file at a time, and only while the first figure of `/proc/loadavg` is under 24. Read it before each run and write it on the run log's first line.
  - Never run the whole browser project or `check-all.sh` until the controller has a turn from the coordinator session `taiyaku-pr-coordinator`.
  - Some reds come from load alone; the memory "Browser gate: Chromium crash" lists them. Before calling a red the branch's, read `/proc/loadavg` and rerun the file alone.
- **Watched failing.** Watch every new test fail in WebKit on main's CSS, which is the worktree's `book.css` before Task 4.
  - Then watch it fail against each hand defect its table names. Put the defects in one at a time, report each failure message, revert, and show the revert with `git diff --stat`. Each defect is shown both ways: with it the test fails, and after the revert it passes.
  - A case that passes on main must be reported as passing, together with the defect that does fail it. A named defect that fails nothing is a finding.
- **Per element.** Every assertion's message names the engine (`server.browser`), the page, the row's `data-block` and the cell's `data-column`. A count may appear only as a guard against a pass that checked nothing ("> 0").
- **Shell.** The shell is zsh with noclobber, so start a log with `>|`. Use `rg`, not `grep`; `find` is bfs; `cd` is zoxide, so use absolute paths and `git -C`. Long runs go into a log under `S/logs/`, and are never piped through `tail`. **A delete is a Bash call of its own** that names each target by its full absolute path, with no variable, loop or `cd`; for example, removing a rig file that was copied into `web/tests/` after its run. Stop processes by PID, never by pattern.
- **Agents:** every Agent call names `model: "opus"`. Each task writes its report to `.superpowers/sdd/o876/task-N-report.md` in the worktree (git-ignored): a few lines and the evidence paths.
- **Comments say why:** the invariant and what breaks without it. No history (no "#411", no "used to"), no measurements. A comment may point at the notes section by its title.
- **Files.**
  - Evidence the notes cite lives in `S/pinned/`, `S/parity/`, `S/tall-rows/` and `S/evidence/investigation/`, never under `S/scratch/`, which is disposable. Logs go in `S/logs/`.
  - The notes cite no branch SHAs. Dates are 2026-12-13.
  - Commit by path. No `--amend`, no push.
- **No new O-row, migration or change to another row's status** (O849 included) without the coordinator's number and the owner's yes. A task that finds a reason for one stops and reports.

## Review Focus

1. **A row whose cells open with different things**, such as a picture in one and a line in the other. Under R each cell's content moves alone, so the picture can go whole to the next page while the other cell's first line stays on the page before (investigation §5, risk 2). Expected: the picture is whole; the row splits across that break. The owner accepted the risk in the ruling for R. Task 3's test asserts the picture whole; the notes and the PR body say the row splits.
2. **An empty cell** (an edition with no block for the row). `:empty` ignores pseudo-elements, so the box does not stop the phone's `.book-cell:not(:first-child):not(:empty)` rule from skipping an empty cell. Task 4 adds "keeps an empty cell empty with its box".
3. **Scrolled compared view.** R's rules are not limited to paged view. Task 5's scrolled shots must be identical to main's in every engine.
4. **A word wider than a phone's column.**
   - In a grid row, the `1fr` track grows to fit the word, and the row's other lines grow with it.
   - In a block row, the cell keeps the column's width and only the word runs over.
   - Task 5's `long-word-phone-40` case reports the difference, which is expected in that row only.
5. **Three editions side by side.** Every cell gets its own box. Task 2 has a three-column case.

## Pre-flight (done by the planner; tasks rely on it)

**Selectors at 0033cc03** (`book.css` is unchanged since b56b0125; #412 and #413 touch neither it nor the tests below). `git -C <worktree> apply --check S/reports/candidate-R.diff` passes.
- `.book-cell [data-line]::before { break-inside: avoid }` and its seven-line comment sit after `.book-text [data-line]::before` and before the vertical-scrolled `flow-root` rule. R deletes them.
- `@media (max-width: 40rem)` contains, in order:
  1. `.book-flow > .book-row, .book-columns { grid-template-columns: 1fr; gap: 0 }`;
  2. `.book-row > .book-cell:not(:first-child):not(:empty)` (the rule and the colour dimming);
  3. `.book-row > .book-cell:not(:first-child) img { opacity: 0.8 }`.

  R's phone rules go right after the first.
- `.book-flow > .book-row[data-pinned] > :first-child { border-inline-start: 2px solid currentColor; padding-inline-start: 0.6em }` sits outside any media block, so it applies side by side and on a phone. `BookReader.tsx`'s compared rows set `data-pinned` when the first column's first block is pinned (`pinnedBlocks`, from `alignments[].pins`, `[hubBlock, block]`).
- `.book-text[data-paged] .book-figure { break-inside: avoid }`: the stylesheet already promises a figure is never split. R is what makes WebKit keep that promise in a cell.
- Of `web/src`'s scripts, only `BookReader.tsx` names `.book-row` and `.book-cell`, and only to render them. No script reads a row's or cell's geometry by class.

**Closed decisions and open items** (status.md rows and notes.md searched for compared, pinned, book-row, book-cell, stacked and page break):

| Item | What it settled | Under R |
| --- | --- | --- |
| O838 (closed 2026-12-12), and the owner's ruling recorded in the notes' O838 "Rulings" | WebKit sets a numbered compared line whole on the next page, by the `break-inside: avoid` float. The rule is kept to cells because a line that moves on its own leaves an interlinear translation behind. | The outcome is kept: the box moves a line whole, numbered or not. Only the means changes. R adds no line-level rule, so interlinear is untouched, and `bookComparedNumbers`' interlinear test stays as the guard. Nothing is reversed, except for pinned rows if they are left out (Decisions). |
| O838, owner's ruling 1 | A picture in a phone's later cell keeps `opacity: 0.8` | Selector unchanged; `bookStyles.browser.test.tsx` holds it |
| O831 (closed) | Flows are cut from data, each a box of whole pages | Page counts move only where WebKit's straddling lines now take room. At 28 px with no numbers the book goes from 9 to 10 pages (`summary-final-css.json`). `bookFlows.engines` must stay green. |
| O571 (closed) | Compared, a page image is a figure like any other | A picture that opens a cell is one of the cases R fixes |
| O555, O559, O562, O566 (closed) | Compared paged rows are found and stepped through by geometry | Chromium and Firefox draw identically; in WebKit rows move only at breaks |
| O849 (open) | Firefox cuts a stacked compared row taller than a page | R replaces the phone's grid with blocks, so Task 6 measures it. O849's row is not touched. |
| O850, O568, O570 (open) | — | Not touched |

The other hits use "pinned" for versions (O47, O65, O844 …) or "stacked" for other UI (O67, O150, O219). In notes.md only "No per-block layers: O838 (2026-12-12)" discusses compared cells at a break. `tests/support/chapters.ts`'s `long` says "Firefox breaks no row across pages": Task 7 checks that claim against Task 6.

**What runs where:**
- In CI (`node`): the guard `tests/styles/bookLayers.css.test.ts`.
- Only in the local gate:
  - `bookComparedBreaks.engines` (new), `bookComparedNumbers.engines`, `bookLineNumbers.engines` and `bookFlows.engines`, in all three engines;
  - `bookLayers.browser`, `bookStyles.browser`, `bookPlace.browser` and `bookPages.browser`, in Chromium.
- `scripts/status-test-count.mjs` checks only the Rust count.

**The fixtures draw right and wrong differently.** These figures come from WebKit in the mounted reader, on `long({ length: 1200, paired: true, short: true })`, whose rows are one line each. The rig is `S/scratch/o876Probe.engines.browser.test.tsx`; its figures are in `S/scratch/summary-rig-webkit.json` (main) and `S/scratch/summary-final-css.json` (main against R).

| Case | Main | R |
| --- | --- | --- |
| 1440×900, 24 px, en numbered | the fr opening line cut on pages 2–8; rows 6.203 px apart | no cut; level |
| 1440×900, 24 px, fr numbered | the en line cut on pages 2–8; rows 6.203 px apart the other way | no cut; level |
| 1440×900, 28 px, en numbered | cut on pages 2–10; rows 16.172 px apart | no cut; level |
| 1440×900, 28 px, neither numbered | 12 lines cut, on pages 2, 5 and 8 | no cut |
| 390×844, 40 px, en numbered | the later (fr) cell's line cut on pages 2, 4, 6, 8 and 10 | no cut |
| 390×844, 40 px, fr numbered | no cut, but a bare rule at the foot of pages 1, 3, 5, 7 and 9 (`S/scratch/zoom/webkit-rc-vs-keep-phone-40-fr-p*.png`; main's page 1 is identical to them) | no rule (up to 440 px differ, `pixdiff-final-webkit.json`) |
| 390×844, 18 px, en numbered | no cut | identical on all 10 shots: **no difference shown** |

Not measured in the reader on main: the phone at 18 px with fr numbered, three columns, pinned rows and pictures. The hand-built probe cut 89–112 of 4,600 lines at 18 px with fr numbered (`summary-reader3-webkit.json`). A picture opening a cell was drawn across the page's foot in the minimal probe (`summary-probe-fig-pixels.json`). Chromium and Firefox cut nothing and keep rows level in every case, on main and under R (`summary-rig-chromium.json`, `summary-rig-firefox.json`, `pixdiff-final-*.json`).

## Decisions

**The rule** is `S/reports/candidate-R.diff`, with comments written to the requirements below (not pasted here).

**How Task 1's pinned-row result sets the selectors:**

| Under R, Task 1 finds a bare rule at a page's foot on a pinned row… | Then |
| --- | --- |
| in no engine, in either layout | R as in the diff. Task 2's tests gain a pinned case. |
| side by side, in any engine | The box's selector becomes `.book-flow > .book-row:not([data-pinned]) > .book-cell::before`. The phone's `content: none` reset takes the same selector, or it loses on specificity. Pinned rows keep `.book-flow > .book-row[data-pinned] > .book-cell [data-line]::before { break-inside: avoid }`, set outside the media block and reset to `break-inside: auto` inside it with the same selector, since on block rows that rule leaves a bare rule (investigation §4). Side by side, a pinned row is then drawn as on main. |
| on a phone, in any engine | The phone's two rules take `:not([data-pinned])`: rows become `.book-flow > .book-row:not([data-pinned])` and cells `.book-row:not([data-pinned]) > .book-cell`. Pinned rows keep the pinned number rule on the phone too, with no reset, so on a phone a pinned row is also drawn as on main. |

"Left out" means a pinned row is drawn exactly as on main. That is the ruling's "keep WebKit's cut": an unnumbered line is cut and a numbered line goes whole. The check is that Task 5's pinned shots are identical to main's in every engine in each layout left out.

If Task 1 finds that **main** already draws a bare rule on pinned numbered rows in WebKit (the chain predicts it, as on the phone: investigation §4, "main draws that stub too"), leaving pinned rows out keeps that rule. The controller then tells the owner before Task 4, offering one alternative: drop the number rule for pinned rows as well, so every opening line is cut, the number with it, and no rule is left bare.

**What the comments say:**
- **The box:**
  - A cell whose first box is not self-collapsing moves its own content past a page break in WebKit. Without the box, WebKit passes the move to the grid, which ignores it, and draws the line or picture across the break.
  - The box is a `flow-root` because a zero-height plain block collapses and does nothing, while a `flow-root` of no height moves nothing in any engine.
  - If pinned rows are left out, say why: the cell's rule would be left at the page's foot.
- **On a phone:**
  - Rows are blocks, so the flow moves a row, or a later cell, whole with its rule.
  - Cells are `flow-root`s so that each keeps its paragraphs' margins and floats inside it, as a grid item did.
  - The box is off, because a cell that moved its content alone would leave its rule behind.

Point at `docs/notes.md`, "Compared rows at a page break". Replace the old comment on `.book-cell [data-line]::before`; keep none of its history.

**Names fixed here:**
- Test file `web/tests/bookComparedBreaks.engines.browser.test.tsx`.
- Support module `web/tests/support/pageBreaks.ts`, exporting:
  - `still(text: HTMLElement): Promise<void>` and `firstLine(block: Element): DOMRect`, moved from `bookComparedNumbers.engines.browser.test.tsx` with their bodies unchanged;
  - `lineRects(block: Element): DOMRect[]`, the probe's `rectsOf`;
  - `pageOf(text: HTMLElement): { top: number; foot: number; left: number; right: number }`: `left` and `right` are `.book-text`'s rect's; `top` is the first `.book-flow`'s rect top plus its `padding-top`; `foot` is `top` plus the flow's `clientHeight` less both block paddings. These are the probe's `pageTop` and `pageHeight`.
  - `onPage(rect: DOMRect, page): boolean`, true when the rect's horizontal centre lies strictly between `left` and `right`.
- Notes section `## Compared rows at a page break: O876 (2026-12-13)`.
- A suggested PR title: "Keep compared lines whole at a page break (closes O876)".

**The fixture** is `pair({ numbered, columns, figures, pinned })` in the new file, built on `long({ length: 1200, paired: true, short: true })` as the rig was:
- `numbered` (`'en' | 'fr' | 'none'`) sets `line: 1000 + i` on every block of that edition.
- `columns: 3` adds an edition `de`: the fr blocks with `language: 'de'`, given its own one-to-one alignment from `en`. It also sets `localStorage['taiyaku.book-columns.w']` to the other two editions; check the value's shape against `columnsKey` in `BookReader.tsx`, and remove the key in `afterAll`.
- `figures: { every, height }` (Task 3) gives fr one figure before each block `every × k` (k ≥ 1): `{ before, image: k, alt, width: 300, height, document: 0 }`. Mock `bookImageUrl` to `png(300, height)`, as `bookFlows.engines.browser.test.tsx` mocks it.
- `pinned` sets `alignments[0].pins` to `[i, i]` for every block.

**The walk** follows `bookComparedNumbers`:
1. `opened(view, book, { mode: 'compare', paged: true }, { textSize, page: 'dark' })`, then `document.fonts.ready`, then `still`.
2. On each page: check, `pressed('PageDown')`, `still`.
3. Stop when `scrollLeft` holds still, or after 12 pages.

Check `matchMedia('(max-width: 40rem)')` against the case's layout once, at the start.

---

### Task 1: Pinned rows under R, measured (~60 calls)

Nothing here is committed. Its result sets Task 4's selectors.

**Files:** Create `S/pinned/o876Pinned.engines.browser.test.tsx` from the investigator's rig `S/scratch/o876Probe.engines.browser.test.tsx`, keeping its mount, walk, JSON and screenshot shape. Copy it into `web/tests/` for a run and delete it there afterwards.

**Interfaces:** Produces `S/pinned/summary.json` and, for each engine, arm and case, a JSON file and one PNG per page under `S/pinned/<engine>/<arm>/`.

- [ ] **Step 1: Fixture and cases.** Use `long({ length: 1200, paired: true, short: true })` with `alignments[0].pins` set to `[i, i]` for every block, so every row carries `data-pinned`. Assert at the open that the number of `.book-row[data-pinned]` equals the number of `.book-row`. Cases:
  - 1440×900 at 24 and 28 px, en numbered and none;
  - 390×844 at 18 and 40 px, en numbered and fr numbered.
- [ ] **Step 2: Two arms.**
  - "main": the worktree's `book.css` as it is.
  - "R": `git -C <worktree> apply S/reports/candidate-R.diff` before the run, and `git -C <worktree> checkout -- web/src/styles/book.css` after it.

  After both arms, `git status --short` shows only the rig file.
- [ ] **Step 3: What each page records.**
  - **A bare rule**: some point on a pinned first cell's rule hits that cell (`elementFromPoint`) on a page where none of the cell's `lineRects` is on the page. On a phone, check each later cell's rule the same way.
    - Find the rule's x once, on a page holding the cell's first line: that line's left less the cell's `padding-inline-start` and half its `border-inline-start-width`. Each page is shown at the same place, so the x holds on every page.
    - Walk down at that x from the page's `top` to its `foot` in 0.5 px steps.
  - **Cut opening lines**, counted as the rig counts them.
  - **A screenshot** of every page.
- [ ] **Step 4: Run** each arm as one file run (all three engines) at a load under 24, into `S/logs/pinned-<arm>.log`. Move the rig's output from `web/tests/__o876__/` to `S/pinned/`, then delete the rig file and `web/tests/__o876__` by absolute path.
- [ ] **Step 5: Look** at a crop of each page foot where a bare rule was recorded, and confirm it by eye.
- [ ] **Step 6: Report** a table of engine × arm × case: pages with a bare rule, and pages with a cut. Say which row of the Decisions table applies, and whether main draws a bare rule on pinned numbered rows in WebKit. The controller settles the selectors before Task 2's pinned cases are written.

### Task 2: Tests: opening lines and rows at a break (~110 calls)

**Files:**
- Create: `web/tests/support/pageBreaks.ts` (as Decisions says).
- Modify: `web/tests/bookComparedNumbers.engines.browser.test.tsx`: import `still` and `firstLine` from the support module and delete the local copies. No other change.
- Create: `web/tests/bookComparedBreaks.engines.browser.test.tsx`, with the `vi.mock('../src/Account', …)` and the `afterAll` clean-up as in `bookComparedNumbers`.

**Interfaces:**
- Consumes: `opened`, `pressed`, `DESKTOP` and `View` from `support/spreadReader.tsx`; `long` from `support/chapters.ts`.
- Produces: `pair(...)` and the walk, which Task 3 reuses in the same file.

- [ ] **Step 1: Move the helpers.** Run `bookComparedNumbers` before and after the move: the same 5 tests pass in each engine.
- [ ] **Step 2: Write the tests.** An opening line is the `firstLine` of a cell's first element child that is a `p` or `h2`.
  - `describe.each(SIDE)` 'side by side at 1440 by 900, $size px, $label'. SIDE is: 24 px en numbered; 24 px fr; 28 px en; 28 px none; 28 px en with three columns; and, if Task 1 gives no exclusion, 28 px en pinned.
    - "sets every cell's opening line whole on one page": on every page walked, every opening line `onPage` has `top >= page.top - 0.5` and `bottom <= page.foot + 0.5`. Vacuity guard: more than 0 opening lines start within one line height of `page.top` on pages after the first.
    - "starts a row's lines level": in every row whose cells all open with text and whose opening lines are all on the page, the tops differ by at most 0.5 px. Guard: more than 0 such rows open a page after the first.
  - `describe.each(PHONE)` 'stacked at 390 by 844, $size px, $label'. PHONE is: 18 px en; 18 px fr; 40 px en; 40 px fr; and, if Task 1 gives no exclusion, 40 px fr pinned.
    - "sets every cell's opening line whole on one page": the same assertion as side by side.
    - "draws a later cell's rule only beside its own lines": walk the rule's x down each page, found as in Task 1 Step 3 from a later cell on page 1 (check its computed `border-left-width` is `2px`). No later cell may be hit on a page where none of its `lineRects` is on the page. Guard: more than 0 later cells have their first line opening a page after the first. In the pinned case, check the pinned first cell's rule too.
- [ ] **Step 3: Watch them fail** on main's CSS: run the file in all three engines into `S/logs/breaks-main.log`.
  - Expected in WebKit (Pre-flight table):
    - side by side: both tests fail at 24 px (en and fr) and at 28 px en; only the cut test fails at 28 px none;
    - the phone: the cut test fails at 40 px en, and the rule test at 40 px fr;
    - report the three-column case, the pinned cases and both 18 px phone cases.
  - Expected in Chromium and Firefox: everything passes. A red there is a finding.
  - If neither 18 px phone case fails on main, keep both as guards and say so.
- [ ] **Step 4: Run** `tsc -b` and `biome check`.
- [ ] **Step 5: Commit** the three files: "Test compared lines at a page break in every engine (O876)". They are red in WebKit until Task 4; CI does not run them.

| Test | Watched failing against |
| --- | --- |
| side by side, whole on one page | main's CSS (WebKit); Task 4's defects |
| side by side, level | main's CSS at 24 and 28 px, one edition numbered (WebKit); Task 4's defects |
| stacked, whole on one page | main's CSS at 40 px en (WebKit); Task 4's defects |
| stacked, rule beside its lines | main's CSS at 40 px fr (WebKit); Task 4's defects |

### Task 3: Tests: a picture opening a cell (~60 calls)

**Files:** Modify `web/tests/bookComparedBreaks.engines.browser.test.tsx`.

**Interfaces:** Consumes `pair({ figures })` and the walk from Task 2.

- [ ] **Step 1: Write the test.** `describe.each(FIGURES)` 'a picture opening a cell, side by side at 1440 by 900, $size px', at 28 and 18 px, with `numbered: 'en'`. The test is "sets the picture whole on one page": every `.book-cell > .book-figure:first-child img` that is `onPage` has `top >= page.top - 0.5` and `bottom <= page.foot + 0.5`. Guard: more than 0 pictures seen on pages after the first. Do not assert the row level here: Review Focus 1 says why.
- [ ] **Step 2: Find a fixture main draws wrong.** On main's CSS in WebKit, start with `every: 9` and try `height` 120, 200 and 280 px; if none fails, try `every: 7`. Stop at the first setting that fails at both sizes, and record the setting and the failure messages. If none fails, keep the test as a guard, report that main draws no picture across a break in the reader, and the controller decides whether it stays.
- [ ] **Step 3: Run** the whole file in all three engines on main's CSS. Chromium and Firefox pass. Then run `tsc -b` and `biome check`.
- [ ] **Step 4: Commit**: "Test a picture opening a compared cell at a page break (O876)".

### Task 4: The rule (~100 calls)

**Files:**
- Modify: `web/src/styles/book.css`: R as the Decisions and Task 1's outcome give it, with its comments.
- Modify: `web/tests/bookStyles.browser.test.tsx`: two cases in its compared-on-a-phone `describe`, built by hand as that block builds its rows.

**Interfaces:** Produces the selectors the docs name: `.book-cell::before` (or its `:not([data-pinned])` form), and the phone's `.book-flow > .book-row` and `.book-row > .book-cell`.

- [ ] **Step 1: Write the `bookStyles` cases.** Both pass on main, because a grid item is a formatting context of its own; say so.
  - "keeps an empty cell empty with its box": at 1024 and at 390 wide, an empty `.book-cell` still matches `:empty`. At 390 wide, an empty later cell's `border-left-width` is `0px`.
  - "keeps a stacked cell's last end margin inside it": at 390 wide, the later cell's border-box bottom less its last `p`'s rect bottom equals 0.9 × the `p`'s font size, within 0.5 px.
- [ ] **Step 2: Implement** R. Then `bookComparedBreaks` passes in all three engines.
- [ ] **Step 3: Hand defects** in WebKit (and in the engine named), one at a time. Show each both ways: with the defect the test fails, and after the revert it passes.

| Defect | Must fail |
| --- | --- |
| side-by-side box deleted | both side-by-side tests at 24 and 28 px; the picture test, if Task 3 found a failing fixture |
| box made `display: block` | the same as above: a zero-height block collapses |
| phone's `.book-flow > .book-row { display: block }` deleted | the stacked cut test at 40 px en |
| phone's `.book-cell::before { content: none }` deleted | the stacked rule test at 40 px (investigation: a bare rule on pages 3 and 5) |
| the `.book-cell [data-line]::before { break-inside: avoid }` rule restored for every cell | the stacked rule test at 40 px fr |
| phone's cells made `display: block` | "keeps a stacked cell's last end margin inside it" (Chromium) |
| if pinned rows are left out: `:not([data-pinned])` dropped | no test; Task 5's pinned shots (say so) |

- [ ] **Step 4: Guards and neighbours**, one file at a time:
  - the `node` guard `tests/styles/bookLayers.css.test.ts`;
  - `bookLayers.browser`, `bookStyles.browser`, `bookPlace.browser` and `bookPages.browser` (Chromium);
  - `bookComparedNumbers.engines`, `bookLineNumbers.engines` and `bookFlows.engines` (all three engines);
  - then `tsc -b` and `biome check`.
- [ ] **Step 5: Commit** `book.css` and `bookStyles.browser.test.tsx`: "Move a compared cell's opening whole past a page break (O876)".

### Task 5: Parity, main against the branch (~90 calls)

Nothing here is committed. Use the #411 lane's method, not a new one.

- [ ] **Step 1: A main tree.** `git -C <worktree> archive <merge-base> | tar -x -m -C S/scratch/parity-main`, where the merge base is 0033cc03 until a rebase. Then `cp -a <worktree>/web/node_modules S/scratch/parity-main/web/`. Check with `cmp` that the main tree's `book.css` equals `git show <merge-base>:web/src/styles/book.css`.
- [ ] **Step 2: The rig.**
  - Copy `~/.local/state/agents/taiyaku/webkit-paged-paint-limit/pr2/parity.spread.browser.test.tsx` to `S/parity/o876Parity.engines.browser.test.tsx`, and its `compare.py` beside it.
  - Keep the arm detection (`/parity-main/`), `still`, `within`, the JSON per shot and `page.screenshot`. Use only `opened`, `settled` and `pressed` from the support code, so the same file runs in both trees.
  - Replace the cases with compared ones only:
    - paged, at 390×844 and 1440×900, at 18 and 40 px, with no edition numbered, en numbered and both numbered: pages 1–4 each;
    - scrolled (`{ mode: 'compare' }`), at both views at 18 px: the opening;
    - every row pinned, en numbered, at both views at 18 and 40 px: pages 1–4 each;
    - `long-word-phone-40`: en's block 2 holds a 45-letter word: pages 1–2.
- [ ] **Step 3: Run** the rig in each tree, one run at a time with the load under 24, into `S/logs/parity-<arm>.log`. Move each tree's `web/tests/__screenshots__/parity/<engine>/<arm>/` to `S/parity/shots/<engine>/<arm>/`. Then run `python3 -I S/parity/compare.py S/parity`, which writes `S/parity/json/parity.json` and `S/parity/diffs/`.
- [ ] **Step 4: Judge** against what is expected:
  - **Chromium:** every pair identical (AE 0). The investigation found 66 of 66.
  - **Firefox:** identical, or at most 2 levels on a few phone shots. The investigation found 1 level on 2 px, in 5 shots.
  - **WebKit:** a pair differs only where main cut a line, set a row's lines apart or left a bare rule, plus what follows on that page.
  - **Pinned shots:** identical to main's in every engine, in each layout Task 1 left out.
  - **Scrolled shots:** identical in every engine.
  - **`long-word-phone-40`:** the difference is described and stays in that row.

  Look at every diff sheet with a nonzero count and name what differs. Anything outside the expectations above is a finding: stop and report.
- [ ] **Step 5: Clean up.** Delete the rig file and `web/tests/__screenshots__/parity` from the worktree by absolute path; `git status --short` is clean. The main tree stays in `S/scratch/` (disposable).

### Task 6: Firefox's tall rows, in the reader (~60 calls)

Nothing here is committed. **If the side-by-side case reproduces, the task stops and reports.** The controller then gets an O-number from the coordinator and asks the owner.

- [ ] **Step 1: The rig.** Write `S/tall-rows/o876Tall.engines.browser.test.tsx` in the Task 1 rig's shape and run it in both trees: Task 5's main tree, and the worktree with R. Cases:
  - (i) side by side at 1440×900, at 18 and 28 px, on `long({ length: 12000, paired: true })`, whose paragraphs repeat 8 times, so many rows are taller than the room left on their page;
  - (ii) the same, with blocks 10–12 of both editions made at least 4,000 characters long, so those rows are taller than a page;
  - (iii) (ii)'s book stacked at 390×844 at 18 px, the shape O849 records.
- [ ] **Step 2: What each page records** (at most 20 pages), and what each run sums up:
  - Each page: for each row, its line rects that are `onPage` with `bottom > page.foot + 0.5` (drawn past the page's foot), and a screenshot of every page with such a line.
  - Each run, after the walk: each row's lines never shown, where a line is shown if on some page it is `onPage` and inside `[page.top - 0.5, page.foot + 0.5]`.
  - Write a JSON file per engine, arm and case to `S/tall-rows/<engine>/<arm>/`.
- [ ] **Step 3: Run** in Firefox for (i) and (ii), and in all three engines for (iii); one run at a time, with the load under 24.
- [ ] **Step 4: Outcome.**
  - (i) and (ii) in Firefox on the branch: if any line is drawn past a page's foot or never shown, the case reproduces. **Stop**, and report it with main's figures beside it and whether O849's wording covers it. Otherwise record "not reproduced in the reader".
  - (iii): report main against the branch for each engine. If R changes what O849 records, report it for the owner; O849's row is not edited.

### Task 7: Docs (~60 calls)

**Files:**
- Modify: `docs/notes.md`. Append `## Compared rows at a page break: O876 (2026-12-13)` after the last section, with:
  - what R is and why, in its two halves;
  - the WebKit chain in brief, from WebKit's source at `343e13bf22dca9d0ec227801419aab0f9001a32f` (the `BASE_REVISION` in Playwright 1.62.1's `browser_patches/webkit/UPSTREAM_CONFIG.sh`; the build tested is r2336, "26.5"):
    1. the first line asks its block to move (`computeLineAdjustmentForPagination`);
    2. the cell passes the request up (`adjustBlockChildForPagination`);
    3. `RenderGrid` never reads `paginationStrut`;
    4. the second defect: grid items are laid out before they are placed;
  - why a numbered line moved and an unnumbered one did not;
  - the candidates as a short table (investigation §4);
  - Task 1's pinned result and the selector it set;
  - what each new test holds;
  - Task 5's parity and Task 6's tall rows;
  - what looks different: in WebKit, lines move whole, rows start level, the phone's bare rule is gone, and a picture goes whole while its row may split (Review Focus 1); at 28 px with no numbers the book is 10 pages where main's was 9;
  - what is not measured: right-to-left text, and three or more columns outside the tests;
  - the owner's ruling of 2026-12-13.

  Every figure names its evidence path under `S/`. In the section "No per-block layers: O838 (2026-12-12)", after each of its two O876 sentences, add the repo's marker: *O876 has since closed — see "Compared rows at a page break: O876 (2026-12-13)".* Change nothing else in that section.
- Modify: `docs/status.md`, the five-part close:
  1. **The row:** O876 becomes `[x]`, in the form of O857's row (closed by a later PR of its own): "**Closed 2026-12-13 by its own PR: …**", what was done, the tests that hold it by file name, then "*As filed:* **…**" holding the old bold sentence. Where: `book.css`'s `.book-cell::before`, and the phone's `.book-flow > .book-row` and `.book-row > .book-cell`; `bookComparedBreaks.engines.browser.test.tsx`. The row has exactly six `|` characters.
  2. **The prose bullet** under "The PR that opens and closes O838, and opens O876" is rewritten in place, in O857's closed form: "- **O876 — … Closed.**", and what changed.
  3. **Test counts.** The Rust figures, 6302 and "of the 6302", are unchanged. The `node` and `jsdom` figures and their sum are read off the gate's runs. The browser count's words ("three thousand six hundred and seventy-three" at 0033cc03) are read off the gate's browser summary under the clause's own counting rule, after Task 8.
  4. **Closed count:** "Four hundred and two are now closed — …, O864 and O872 — leaving two hundred and fifty-eight" becomes four hundred and three, ending "…, O864, O872 and O876 — leaving two hundred and fifty-seven".
  5. **"What remains":** the open count becomes two hundred and fifty-seven. The count's words wrap across a line break.

  Recount after any rebase. At 0033cc03, `rg -c '^\| O[0-9]' docs/status.md` gives 660 and the closed rows number 402, so they become 403.
- Modify: `web/tests/support/chapters.ts`' `long` doc comment, only if Task 6 showed Firefox now breaks stacked rows across pages.

- [ ] **Step 1: Copy the evidence.** Copy (`cp -a`, deleting nothing) the investigator files the notes cite into `S/evidence/investigation/`: `summary-*.json`, `pixdiff-final-*.json`, the cited `zoom/*.png` and the rig file.
- [ ] **Step 2: Write** the docs.
- [ ] **Step 3: Sweep and grep.**
  1. The row count; the closed-row count; `rg -n -A1 '^What remains:' docs/status.md`; every row has six `|`.
  2. Grep the bare `O876` across `docs/` and `web/src/`, and read every hit.
  3. Grep `web/src` and `web/tests/support` for claims R makes untrue: "grid item", "breaks no row", "break-inside".
- [ ] **Step 4: Commit** `docs/` (and `chapters.ts` if changed): "Close O876: compared lines whole at a page break".

### Task 8: The gate (~25 calls)

- [ ] **Step 1: Get a turn.** The controller asks `taiyaku-pr-coordinator` for a turn, giving the head, the base, the gate's exit file and the title. If main has moved, rebase onto it first (Global Constraints), then range-diff and the tree check.
- [ ] **Step 2: Run the gate.** With the turn granted and the load under 24, from the worktree root:

  `env -u TAIYAKU_CORPUS NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8 scripts/check-all.sh >| S/logs/gate-<sha8>.log 2>&1; echo $? >| S/logs/gate-<sha8>.exit`

  Quote the exit file and the `all green` line. Judge a red browser run by load and the crash list before reading it as the branch's.
- [ ] **Step 3: Write the counts.** Write the browser count read from the gate log into `status.md`, and check the `node` and `jsdom` figures against the log too. A changed word goes in a docs-only commit; tell the controller the gated head differs only by it. `status-test-count` reads the Rust figure alone.
- [ ] **Step 4: Hand over.** Give the controller the PR body's facts:
  - the WebKit change, and that Chromium and Firefox are unchanged (parity);
  - the pinned-row outcome;
  - the Firefox tall-row result;
  - no cache bump and nothing fetched again.

## What the owner may be asked (none before Task 1)

1. **After Task 1, only if main itself draws a bare rule on pinned numbered rows.** Leaving pinned rows out keeps that rule, as on main. The other choice is to drop the number rule for pinned rows: every opening line is cut, the number with it, and no rule is left bare.
2. **After Task 6, only if Firefox's side-by-side tall rows reproduce in the reader, or R changes O849's case.** The choice is between an O-number from the coordinator and a note in O849, and it is the owner's.

## Self-review notes

- The brief's items, mapped to tasks:

  | Brief item | Where |
  | --- | --- |
  | 1. pinned rows | Task 1 |
  | 2. tests | Tasks 2–3; per element, failing first; the fixtures cited from the investigator's JSON or found by the task |
  | 3. the CSS | Task 4: the defects in both directions, both guards |
  | 4. parity | Task 5: the #411 lane's rig and `compare.py` |
  | 5. Firefox's tall rows | Task 6 |
  | 6. docs | Task 7: the five parts, the marker, the evidence copied out of `scratch/` |
  | 7. the gate | Task 8 |

- What can still be open after the tasks: the 18 px phone cases and the picture test may pass on main. Tasks 2 and 3 say so and keep them as guards. The phone cells' `flow-root` is held by a `bookStyles` margin case, not by a break test.
- Not in this PR: O849's fix, O850, interlinear, and any change to the pinned rule's look.
