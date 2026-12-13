# No Per-Block Layers, PR 2 (O838) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** No block of a book is a positioned box, a stacking context or a layer, except a block that draws a note's dot, so hit tests and Firefox's layout stop paying for thousands of layers, with every dot and number drawn where it is today.

**Architecture:** `BookBlock` sets `data-note-mark` on a block exactly while it draws a `.book-note-mark`, and only that attribute makes a block `position: relative`. A verse number's `::before` becomes a zero-width float pulled into the margin by negative inline margins, its glyphs end-aligned, so it sits exactly where the absolute box did. Each dimming by `opacity` on a per-block or per-line box becomes a dimming of the colour (`color-mix(in srgb, currentColor N%, transparent)`). A node guard (CI) and a Chromium guard refuse the shapes coming back. The rig measures main against the branch on *Bleak House* and compares screenshots.

**Tech Stack:** plain CSS, React/TypeScript in `web/`, vitest 4.1.10 (`node`, `jsdom`, `browser` projects), Playwright 1.62.1 (Chromium 151, WebKit 26.5, Firefox 153) for the rig, ImageMagick 7 and Pillow 13 for screenshot diffs.

**Spec:** [docs/superpowers/specs/2026-12-09-paged-chapter-flows-design.md](../specs/2026-12-09-paged-chapter-flows-design.md), section "PR 2: no per-block layers (opens and closes O838)"; its Goals, Non-goals, Anti-goals and Constraints bind this PR too. Measurement behind it: `~/.local/state/agents/taiyaku/webkit-paged-paint-limit/report.md` §6. PR 1's plan (`2026-12-09-paged-chapter-flows-pr1.md`) is the model for the rig.

## Global Constraints

- **Branch** `o838-no-block-layers` in `.claude/worktrees/o838-no-block-layers`, from origin/main 5b61c5ba (#402). **Rebase, never merge main**: `git rebase origin/main`, then range-diff, tree check and gate. Line numbers below are at 5b61c5ba; after a rebase find code by name.
- **node_modules:** copied in at setup from the lint-warnings worktree (its installed lockfile matches 5b61c5ba; the main checkout's copy predates #381 and lacks `@resvg/resvg-js`). A tree built for a run gets `cp -a` of this worktree's two `node_modules`, never a symlink.
- **No dependency changes, no `/book` change, no `BOOK_CACHE_VERSION` bump.** `git diff origin/main...HEAD -- Cargo.lock web/pnpm-lock.yaml web/package.json crates/` stays empty.
- **One code path in every browser**, logical properties throughout (vertical text), no `:has()` (O812; the spec names it).
- **Names fixed here:** the attribute is `data-note-mark` (present or absent, no value); the test helper is `numberBox` in `web/tests/support/lineNumber.ts`; the notes section is titled exactly `## No per-block layers: O838 (2026-12-11)` and a comment may point at it.
- **Test projects** go by file name: `tests/**/*.test.ts` node, `*.test.tsx` jsdom, `*.browser.test.tsx` browser (Chromium); `*.spread.browser.test.tsx` and `*.engines.browser.test.tsx` also run in `browser (webkit)` and `browser (firefox)`. CI never runs the browser project; only a local run covers it. From `web/` call `./node_modules/.bin/vitest run --project browser tests/<file> --reporter=default` (all instances that take the file), `./node_modules/.bin/tsc -b` and `./node_modules/.bin/biome check`. A test that presses real keys focuses the page first (`focusFrame()` in `support/spreadReader.tsx`).
- **Every new or changed test is watched failing** against main or against the defect named in its task's table, put in by hand, one at a time: report the failure message, revert, show the revert with `git diff`. A parity test is *meant* to pass on main (it holds today's geometry): run it against main's `book.css` and say so, and let the named hand defect be what fails it. A named defect that does not fail its test is a finding to report.
- **Load:** machine load is often 15–25 from other lanes. Run single files, never the whole gate before Task 8. Read `/proc/loadavg` before treating a browser red as a defect; the known load-only reds are in the memory "Browser gate: Chromium crash".
- **Shell:** zsh with noclobber (start a log with `>|`), long runs into a log file, never the gate piped through `tail`. A server you start is stopped by its PID, never by pattern.
- **Comments say why.** No history, no measurements in comments.
- **Files:** rig scratch in `~/.local/state/agents/taiyaku/webkit-paged-paint-limit/pr2/scratch/` (disposable), evidence in `pr2/`. Commits by path, no amend, no push. Notes cite no branch SHAs. Dates follow the Pacific day: 2026-12-11 unless the PR merges later.

## Review Focus

1. **A note added, deleted, undone or carried in while its block is on screen:** the attribute comes and goes with the dot, so no block stays positioned without one and no dot loses its block. Task 1's undo/redo test.
2. **A verse line whose first line is taller than the text** (an inline image, a raised note reference): the number stays beside the first line, its top at the block's top, as the absolute box was. Task 2's "beside a first line taller than the text".
3. **A five-digit number:** its glyphs overflow the zero-width float into the margin, never into the line. Task 2's numbers include 12345.
4. **A dimmed compared cell holding a link, a search hit and the reading light:** their `currentColor` tints come out at the alpha opacity gave them (a search hit's wash 0.22 × 0.8). Task 3.
5. **A verse number inside a dimmed compared cell:** the alphas multiply (0.55 × 0.8 = 0.44), as nested opacity did. Task 3 (the planner read 0.44 in all three engines).

## Pre-flight (done by the planner; tasks rely on it)

**What makes a book item positioned, a stacking context or a layer on main (5b61c5ba):**

| Rule | What it does | Why it is there | This PR |
| --- | --- | --- | --- |
| `book.css:868` `.book-text [data-block] { position: relative }` | every block of the edition read **and every compared row** (`.book-row` carries `data-block={row[0][0]}`, `BookReader.tsx:1264`) positioned: 8,268 in *Bleak House* | the containing block for `.book-note-mark` (`book.css:877`, absolute, drawn by `BookBlock` at `BookReader.tsx:3701-3711`) | Task 1: only `[data-note-mark]` |
| `book.css:252` `.book-text [data-line] { position: relative }` | every verse line, in the edition read and in compared cells (whose paragraphs carry `data-pick`, not `data-block`) | the containing block for the number | Task 2: removed |
| `book.css:256-263` `[data-line]::before` absolute, `opacity: 0.55` | the number; its opacity is a stacking context and, in WebKit, a layer per numbered line | the printed number in the margin | Task 2: float, colour |
| `book.css:854-859` (`max-width: 40rem`) `.book-row > .book-cell:not(:first-child):not(:empty)` `opacity: 0.8` | every compared row's later cells on a phone, scrolled or paged | sets later editions off "as a peek is" (`book.css:805-808`) | Task 3: colour |
| `book.css:549-558` `.book-interlinear` `opacity: 0.65` | one per sentence in interlinear (21,387 in PR 1's synthetic book) | the translation quieter than the text | Task 4 (owner's ruling 2) |
| `book.css:532-543` `.book-peek` `opacity: 0.8` | one peek, drawn on demand | — | kept: not per block |

Nothing else in `book.css`, `reader.css`, `annotations.css`, `base.css` or an inline style sets `position`, `z-index`, `opacity`, `transform`, `will-change`, `contain`, `isolation` or `filter` on a block, a line, a row or a cell; the only inline style inside a block is the dot's `background`. The only absolutely positioned children of a block are the dot and the number: search hits (`mark.book-found`), the reading light, peeks, interlinear translations and the look-up word (`::highlight`) are in flow or painted, not placed. `.book-flow` keeps `container-type: size` (one per flow, not per block).

**JS that could change meaning when blocks stop being containing blocks:** none. `web/src` reads no `offsetTop`, `offsetLeft` or `offsetParent`. Every geometry read in the reader (`bookPages.ts`' `topChild`, `sizeFlows`, `rectPage`, `show`, `placeBookEnd`; `bookLookupSeat.ts`; `BookFootnote.tsx`; `BookNotes.tsx`) is `getBoundingClientRect`/`getClientRects` in viewport terms, which a `position: relative` with no offsets never moved. `bookNotes.ts:429` reads a block's `lineHeight` and writing mode; `bookNotes.ts:628-633`' caret-from-point and every `closest('[data-block]')` (`BookReader.tsx:3403`, `bookNotes.ts:359,428,460`, `bookMentions.ts`) are DOM walks; `BookReader.tsx:2565`' `closest('.book-note-mark')` (O579) still finds the dot. `scrollerSwap.ts:96`' `IN_FLOW` holds `static` and `relative` alike. `BookProgress`, Contents and Search jumps work by block index. Layout is unchanged: a relative box with no offsets and a float whose margin box is zero wide move no line, so PR 1's flow budget and its tests stand.

**Rulings a task must keep:**

| Ruling | Source | Kept by |
| --- | --- | --- |
| No `:has()` restyle in the reader; the spec forbids one for the dot | O812 (closed) | Task 1 marks the block in React; Task 5's node guard sits beside `hasRestyle.css.test.ts` |
| A spread's gutter is two flows' side paddings, the half gutter `max(var(--space-6), 1em)`, the spine a gradient across it | O643 (closed) | untouched; Task 7 measures against it |
| A verse number may cross the spine; a fix is a design call (wider gutter or numbers placed differently) | O645 (open) | Task 7 measures; the gutter is not changed; O645 closes only if every number fits at every size |
| A press on a note's dot is not a page turn | O579 (closed) | Task 1 keeps `.book-note-mark` and its block's hit area |
| Flows cut from data; no flow near 2^20 px | O831 (closed) | layout unchanged (above); `bookFlows.engines.browser.test.tsx` stays green |
| The dot sits "out by the text's size, not the block's" (`book.css:880-883`) | the dot's own comment | Task 1 changes the containing block's selector only |
| WebKit draws an interlinear translation after a break over its sentence; how interlinear is set is the owner's | O850 (open) | not touched; Task 7's WebKit interlinear shots are compared and any change is reported |
| Firefox cuts a compared row taller than a page | O849 (open) | not touched |

No closed ruling is reversed. Colour cannot dim the pictures in a phone's later compared cells (owner's ruling 1 keeps their opacity), nor the accent of a selection or the look-up word inside them, which opacity dims today: those two draw at full strength on the branch, a visible change the PR body names.

**Where the spec and the code differ:** the spec cites O812 and O813 for the `:has()` restyle (O813 is the comic fetch-ahead; only O812 is a `:has()`); it says *blocks* are positioned, but compared rows are too; it names the number's absolute position but not its `opacity: 0.55`, nor interlinear's `opacity: 0.65`, each a layer per line or sentence in WebKit; and "a negative inline margin" on an inline box moves the number with the paragraph's indent (on by default, `book.css:275-278`), which the float below does not.

## Decisions

**The dot's attribute.** In `BookBlock` (`BookReader.tsx:3643` on), the notes drawn as dots are `notes.filter(({ note, own }) => !own || !note.text)`; compute that list once, draw the dots from it, and set `data-note-mark={dots.length > 0 || undefined}` on the `Block` element. Compared cells draw no dots, so no row or cell is ever positioned.

**The number's rule** (replaces `book.css:250-263`; the plan is the first place it exists):

```css
/* A verse line's printed number, in the margin as a book sets it: a float
 * of no width at the line's start, pulled out by its margins, its digits
 * run back from its end, so the line's own words keep their place and the
 * line's indent moves nothing. Not positioned, and dimmed by colour, so no
 * numbered line is a layer of its own (notes: "No per-block layers"). */
.book-text [data-line]::before {
  content: attr(data-line);
  float: inline-start;
  display: flex;
  justify-content: flex-end;
  inline-size: 0;
  margin-inline: -0.8em 0.8em;
  white-space: nowrap;
  font-size: 0.7em;
  line-height: inherit;
  color: color-mix(in srgb, currentColor 55%, transparent);
}
```

The planner's probe (`pr2/planner-probe/`: `numprobe3.mjs` and its JSON) set main's rule and this one on numbers 7, 120 and 1189 and found every `elementFromPoint` run along the first line identical, in Chromium, WebKit and Firefox, across and down, at 18 and 40 px, indent on and off (at 18 px the digits run from 10.5 px out from the block to 17–18, 29.5–32 and 35.5–39 px). An `inline-flex` number was moved in by the paragraph's 1.5 em indent, its digits reaching only 0.5–12 px past the block's edge; a `text-indent: 0` on the float kept the glyphs but narrowed the box (`numprobe2`), so it is left off and the box is main's to the pixel.

**Colour for opacity.** `color: color-mix(in srgb, currentColor N%, transparent)` is the inherited ink at alpha N, in every theme and on either page (`--text`'s `light-dark()`, `[data-page="paper"]`'s `--book-paper-ink`), and everything in a cell coloured from `currentColor` (a link's underline, a search hit's wash and outline, the reading light, a verse number, the rule) scales with it as under opacity; all three engines serialise the result as `color(srgb r g b / a)`. The planner's pixel probe (`pr2/planner-probe/dim/`) found opacity and colour differ by at most 12 levels on a channel, on glyph and underline edges: opacity composites a cell once, colour each mark on its own. What colour cannot dim: pictures, and the accent of a selection or of the look-up word.
- Compared (Task 3): `opacity: 0.8` becomes `color: color-mix(in srgb, currentColor 80%, transparent)`, then `opacity: 0.8` on those pictures' `img` alone, so they look as today (owner's ruling 1; a few layers a book, not one a row).
- Interlinear (Task 4, owner's ruling 2): `opacity: 0.65` becomes `color-mix(… 65% …)`, and the hidden translation's bar, `color-mix(in srgb, var(--book-paper-ink) 12%, transparent)` under 0.65, becomes `7.8%` so it looks as today.

**How a test reads where a number is.** A pseudo-element has no box to ask for, and once it is not positioned its computed `left` is `auto`, so today's reads (`bookTwoPages.spread.browser.test.tsx:443-458`, `bookVertical.browser.test.tsx:216-228` `pseudoBox`) stop working. `numberBox(block: HTMLElement): { near: number; width: number; line: DOMRect }` measures it the same way on main and on the branch: `line` is the first client rect of the block's text (a `Range` over `[data-text]`, or the block); walking out from the block's inline-start edge (left, or in `vertical-rl` up) along `line`'s middle in 0.5 px steps up to six text sizes, `near` is the distance of the first point whose `document.elementFromPoint` is the block; `width` is the advance of `block.dataset.line` in the `::before`'s computed font family, size, weight and style (a hidden probe span set beside the block, removed at once). The glyphs are `[near, near + width]` out from the block, the rest of the box being the indent, which draws nothing. It throws when the first point's topmost element is outside `.book-text` (a bar or panel over the line), and when no point is the block (no number drawn).

**O645, by arithmetic.** On a spread's second page the number's reach from its block is `0.56 s + d × a × 0.7 s` (s the text size, d its digits, a a digit's advance in ems: 0.50 Chromium, 0.57 WebKit, 0.55 Firefox from the probe), against a half gutter of `max(32, s)` px. One digit fits at every size, by about a pixel at 40 px; two digits fit up to about 24–25 px; three up to about 18–20 px; four up to about 15–16 px, so a four-digit number crosses at the default 18 px. Derived, not measured on a spread: Task 7 measures it, and the expectation is that O645 stays open.

**The rig.** What survives under `~/.local/state/agents/taiyaku/webkit-paged-paint-limit/`: `pr1/`' `build.sh`, `serve.sh`, `prepare-rig.py`, `run.sh`, `speed.mjs` (self-contained) and its `speed-*.cfg.json`; `pr1/rig-report.md` (method); `evidence/json/layers-*.json` (§6's figures). Gone: `scratch/` (`lib.mjs`, `layers/layers.mjs` with §6's hit-test step, the synthetic-book scripts, so `paint.mjs`, `overlap.mjs` and `flowfrag.mjs` cannot run), the PR 1 arms and fixtures, and the o831 worktree (every `pr1/` path into it is stale). Rebuilt here: two arms, two fixtures, the hit-test step, a Firefox config. *Bleak House*: `/mnt/nasshare/nfs/media 1/Books/Literature/Charles Dickens/Bleak House (Oxford World's Classics)/Bleak House (Oxford World's Classics).epub` (5,288,475 B; NAS, read only; `prepare-rig.py` checks its SHA-256 `a391f421…`); the database is the spike's `~/.local/state/agents/taiyaku/paged-figure-lazy-load/temp-evidence/spike-d1da5eff.VCubsZ/fixture/benchmark.db`, present.

---

### Task 1: Only a block that draws a note's dot is positioned (~60 calls)

**Files:**
- Modify: `web/src/BookReader.tsx` (`BookBlock`: the dots list and the attribute, as Decisions says)
- Modify: `web/src/styles/book.css` (`:866-870`: selector `.book-text [data-note-mark]`; the comment adds why only those: the dot's containing block, and any other positioned block costs every hit test and, in WebKit, is a layer)
- Test: `web/tests/BookReader.test.tsx`, `web/tests/bookTwoPages.spread.browser.test.tsx`, `web/tests/bookVertical.browser.test.tsx`

**Interfaces:**
- Produces: `data-note-mark` on a `[data-block]` element of the edition read, present exactly while it holds a `.book-note-mark` child; the CSS rule `.book-text [data-note-mark] { position: relative }`.

- [ ] **Step 1: Write the failing tests**
  - jsdom, "undoes the last note edit on z, and redoes it on Z" (`BookReader.test.tsx:2703`): after each of its three steps, `[data-note-mark]` counts as `.book-note-mark` does (1, 0, 1), and each mark's parent `[data-block]` is the marked element.
  - jsdom, new beside it: "marks no block for a highlight, which draws no dot": a book with `highlightOn(…)` on block 1 and a whole-paragraph `note(…)` on block 2 (the file's own fixtures): block 2 alone carries the attribute.
  - Browser, spread, "keeps a note's mark and a verse line's number beside the second page…" (`:425`): add the dot's place, within 0.5 px: its inline-start edge at the block's left less 0.9 × the text's font size (`.book-text`'s computed `fontSize`), its top at the block's top plus 0.55 × the block's font size. Add a fourth view to the loop: `LANDSCAPE` at `{ textSize: 40 }`, asserting the dot only (a two-digit number crosses the spine there: O645).
  - Browser, vertical, "sets a line's number and a note's mark beside the block, off its first line" (`bookVertical.browser.test.tsx:190`): the hand-built `<p data-block={0} data-line={12}>` gains `data-note-mark`; add the mark's top at the paragraph's top less 0.9 × the text size, within 0.5 px.
- [ ] **Step 2: Watch them fail.** jsdom on main (no attribute): both fail. The browser additions pass on main (parity: say so); with the new rule deleted from `book.css` (no block positioned), both fail on the dot's place.
- [ ] **Step 3: Implement** as Decisions says.
- [ ] **Step 4: Run to pass**: `--project jsdom` whole; the two browser files in every engine that takes them; `tsc -b`; `biome check`.
- [ ] **Step 5: Commit**: "Position only a block that draws a note's mark (O838)".

| Test | Watched failing against |
| --- | --- |
| undo/redo counts | main (no attribute) |
| a highlight marks no block | the attribute set for every note (`notes.length > 0`) |
| the dot's place, spread and vertical | the `[data-note-mark]` rule deleted |

### Task 2: A verse number stands in the margin by a float, dimmed by colour (~100 calls)

**Files:**
- Modify: `web/src/styles/book.css` (`:250-263`: drop `.book-text [data-line] { position: relative }`; the `::before` rule as Decisions gives it)
- Create: `web/tests/support/lineNumber.ts` (`numberBox`)
- Modify: `web/tests/support/colour.ts` (`channels` also reads `color(srgb r g b / a)`, channels 0–1 scaled to 0–255; its callers' `rgb()` reads unchanged)
- Create: `web/tests/bookLineNumbers.engines.browser.test.tsx` (runs in all three engines; hand-built `.book-text` DOM with `index.css`, as `bookVertical.browser.test.tsx`' `vertical()` and `bookFlows.engines.browser.test.tsx`' `book()` build theirs)
- Modify: `web/tests/bookTwoPages.spread.browser.test.tsx` (the number half of `:425`'s test reads `numberBox`), `web/tests/bookVertical.browser.test.tsx` (`pseudoBox` replaced by `numberBox` and deleted)

**Interfaces:**
- Produces: `numberBox(block: HTMLElement): { near: number; width: number; line: DOMRect }` (Decisions); `channels` reading both forms.

- [ ] **Step 1: Write the failing tests** (engines file; numbers 7, 120, 1189 and 12345 on four verse lines after a plain paragraph; each case at 18 and 40 px, indent on and off, `.book-text` across and `[data-vertical]` down, on the dark page):
  - "sets each number where it stood, its digits ending 0.8 of its own size out from the line": `near` within 0.75 px of 0.8 × the `::before`'s font size; `width` > 0; the point at `near + width / 2` on `line`'s middle is the block.
  - "leaves the line's words and the block's size as they were": the first text rect starts at the block's inline-start plus the paragraph's `text-indent` (0 or 1.5 em) within 0.5 px, and the block's block-size equals that of the same paragraph without `data-line` within 0.5 px.
  - "beside a first line taller than the text": indent off, a verse line opening with an inline `img.book-inline-image` 2 em tall: the number is found on `line`'s middle and `near` holds as above (Review Focus 2).
  - "dims a number by its colour, not by opacity": the `::before`'s `opacity` is `1` and `channels` of its `color` are the block's at alpha 0.55 (±0.01), on the dark page and on `[data-page="paper"]`.
  - "sets a compared cell's number in the cell's margin": a hand-built paged compared row (two cells, verse lines in the second), `near` as above.
  - Spread file: the number half of `:425`'s test computes the glyphs' left as `box.left − near − width` and right as `box.left − near`, then asserts as today (left of the glyphs past the spine, right before `second.left`); 18 px only.
  - Vertical file: the number's assertions as today, from `numberBox` (top of glyphs `p.top − near − width`, bottom `p.top − near`).
- [ ] **Step 2: Watch them fail.** On main's `book.css`: the colour test fails; every geometry test passes (say so: it reads main's number where the branch must keep it). Then on the branch, one hand defect at a time (table).
- [ ] **Step 3: Implement** the rule.
- [ ] **Step 4: Run to pass**: the engines file, the spread file and the vertical file in every engine that takes them; `bookFlows.engines.browser.test.tsx` unchanged and green; `--project node` (`colour.ts`' other callers); `tsc -b`; `biome check`.
- [ ] **Step 5: Commit**: "Set a verse number in the margin by a float (O838)".

| Test | Watched failing against |
| --- | --- |
| where it stood | `float: inline-start` replaced by `display: inline-flex` (indent-on cases: the number moves into the line); `0.8em` margins made `1em`; `float: inline-end`; `justify-content` dropped (120, 1189 and 12345 run into the line) |
| words and size as they were | `inline-size: 0` dropped (the float takes room and the line moves) |
| taller first line | main's absolute rule kept with the line's `position: relative` removed (the change half made: the number leaves its block) |
| dims by colour | main (`opacity: 0.55`); 55% made 65% |
| compared cell | the `::before` rule scoped to `[data-block]` (cells' paragraphs carry `data-pick`) |
| spread and vertical rewrites | pass on main (parity); fail with the margins made `1em` |

### Task 3: Compared's later editions on a phone dim by colour (~50 calls)

**Files:**
- Modify: `web/src/styles/book.css` (`:854-859`: `opacity: 0.8` becomes the colour rule; the pictures per the owner's ruling, default in Decisions)
- Test: `web/tests/bookStyles.browser.test.tsx` (new `describe('book.css on editions compared on a phone')`; hand-built `.book-text[data-compared] > .book-flow > .book-row > .book-cell × 2`, as `:229-238` builds one; `page.viewport(390, 844)`, and `1024, 768` for the wide case)

- [ ] **Step 1: Write the failing tests**:
  - "dims the later cell by its colour on a phone, on either page and in either scheme": at 390 wide, for the dark page and `[data-page="paper"]`, under `document.documentElement.dataset.theme` `ink` and `paper`: the second cell's `opacity` is `1`; `channels` of its `color` and of its `borderLeftColor` are the first cell's at alpha 0.8 (±0.01). Restore the theme attribute after.
  - "keeps what the cell tints from its ink at opacity's strength": a `mark.book-found` in the second cell has a background alpha of 0.176 (0.22 × 0.8, ±0.01), and a `p[data-line]` there a number at 0.44 (±0.01) (Review Focus 4, 5).
  - "leaves every cell its full ink on a wide screen": at 1024 wide, the second cell's colour is the first's.
  - Pictures (owner's ruling 1): "dims a picture in the later cell as before" (`img` opacity `0.8`).
- [ ] **Step 2: Watch them fail** (table).
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run to pass**: `bookStyles.browser.test.tsx`, `biome check`.
- [ ] **Step 5: Commit**: "Dim compared's later editions by colour (O838)".

| Test | Watched failing against |
| --- | --- |
| dims by colour on a phone | main (opacity 0.8, full colour); 80% made 70% |
| tints at opacity's strength | the cell's colour left full with `opacity` kept (main) |
| full ink when wide | the rule moved out of the `@media` block |
| pictures | the picture rule dropped (or, ruled full strength, added) |

### Task 4: Interlinear translations dim by colour (owner's ruling 2) (~40 calls)

**Files:**
- Modify: `web/src/styles/book.css` (`:549-564`: `.book-interlinear` and its `[data-hidden]` bar, as Decisions says)
- Test: `web/tests/bookStyles.browser.test.tsx` (new `describe('book.css on a translation set under its sentence')`)

- [ ] **Step 1: Write the failing tests**: "dims a translation by its colour": `opacity` `1`, colour the paragraph's at alpha 0.65 (±0.01), dark page and paper. "keeps a hidden translation's bar as faint as it was": its background's alpha is 0.078 (±0.002) and its colour transparent.
- [ ] **Step 2: Watch them fail**: main fails both; 7.8% made 12% fails the bar.
- [ ] **Step 3: Implement.** **Step 4: Run to pass** (the file; `bookTwoPages.spread.browser.test.tsx`' interlinear case in every engine). **Step 5: Commit**: "Dim interlinear translations by colour (O838)".

### Task 5: Guards: no layer per book item, in CI and in Chromium (~60 calls)

**Files:**
- Create: `web/tests/styles/bookLayers.css.test.ts` (node project, which CI runs; reads every stylesheet under `web/src` with `support/css`' `rules`, `selectors`, `subject`, `valuesOf`, as `hasRestyle.css.test.ts` does)
- Create: `web/tests/bookLayers.browser.test.tsx` (Chromium)

- [ ] **Step 1: Write the guards.**
  - Node, "no rule makes a book item, or its number, positioned or a layer": a rule's subject is a book item when its compound names `[data-block`, `[data-line`, `[data-pick`, `[data-sentence`, `.book-row`, `.book-cell` or `.book-interlinear`, with or without a pseudo-element, or is `*`, `p` or `h2` with `.book-text`, `.book-flow` or `.book-cell` earlier in the selector (`rules()` reaches the rules inside `@media` and `@supports`). Such a rule sets none of `opacity`, `transform`, `filter`, `will-change`, `isolation`, `z-index`, `mix-blend-mode`, `contain`, `backdrop-filter`, and `position` only as `static` unless its subject names `[data-note-mark]`. The failure names the file, selector and property. The allowed exceptions are listed by selector, each with its reason: the picture rule of Task 3 if the owner rules it, and `.book-interlinear` if Task 4 was declined.
  - Browser, "an open paged book positions no item but a block with a dot, and makes none a layer": `opened()` from `support/spreadReader.tsx` with a small book (a heading, paragraphs, verse lines with `line`, a figure; `long({ paired: true })`-shaped pairs from `support/chapters.ts` for compared and interlinear), a whole-paragraph note on block 1 and a highlight on block 2, in: one page at 390×844, two pages at 1180×820, one vertical page (`vertical: true`) at 568×320, compared at 390×844 and interlinear at 390×844. Over every element under `.book-text` and its `::before` and `::after`: `position` is `static` except the one `[data-note-mark]` block (`relative`) and its `.book-note-mark` (`absolute`); `opacity` `1`, `transform` and `filter` `none`, `will-change` and `isolation` `auto`, `mix-blend-mode` `normal`; the only allowed exception is the node guard's own list (the picture rule of Task 3 if the owner rules it, checked by the same selector). Preconditions first, so an empty case cannot pass: the case holds at least one `[data-line]`, one `.book-note-mark`, and in compared one non-empty second cell (at 390 the stacked, dimmed layout).
- [ ] **Step 2: Watch them fail**: with main's `book.css` (`git show 5b61c5ba:web/src/styles/book.css` in place, then restored) both fail; then put back each of main's rules alone on the branch (`[data-block]` relative; `[data-line]` relative; the number's `opacity`; the cell's `opacity`; the translation's `opacity` if Task 4 ran): each fails both guards, naming its rule.
- [ ] **Step 3: Run to pass**: `--project node` whole, the browser file, `tsc -b`, `biome check`.
- [ ] **Step 4: Commit**: "Guard book items against layers (O838)".

### Task 6: Rig: open, relayout, turns and hit tests, main against the branch, on *Bleak House* (~120 calls)

Nothing here is committed. `P = ~/.local/state/agents/taiyaku/webkit-paged-paint-limit/pr2`. Arms are the merge base (`git merge-base HEAD origin/main`) and the branch's HEAD after Task 5.

- [ ] **Step 1: Copy and adapt the rig** from `pr1/` into `P/`: `build.sh` (arms under `P/scratch/arm-<arm>`, the worktree path this one's, logs in `P/logs`), `serve.sh` (fixtures `P/scratch/fixture-<arm>`, unit `taiyaku-o838-pr2-<arm>`), `prepare-rig.py` (unchanged; rig dir `P/scratch`), `run.sh` (its quiet-machine wait capped at 60 minutes, after which the batch runs and is marked "under load" with `/proc/loadavg`), `speed.mjs` (marks `o838-*`; the hit-test step below; a count of positioned `[data-block]` per run: 8,268 on main, and on the branch only the blocks drawing a dot (none unless the fixture holds notes on the book), else the run is an error), and `speed-{chromium,webkit,firefox}.cfg.json` (Chromium traced; `playwrightModule` from `P/scratch/arm-branch/src/web/node_modules/playwright/index.mjs`; ports 8571 main and 8572 branch, checked free with `ss`).
- [ ] **Step 2: The hit-test step** (§6's, rebuilt): after the relayouts, 50 `document.elementFromPoint` calls cycling the four points at 25% and 75% of `.book-text`'s width and height, timed in the page (µs per call), between `console.timeStamp` marks `o838-hits-begin` and `-end`; Chromium's trace gives `HitTest` ms in that window.
- [ ] **Step 3: Material and arms.** Copy the EPUB (Decisions) into `P/scratch/`; run `prepare-rig.py` over the spike's database; build both arms with `build.sh`; serve both; check `/api/about` gives each arm's commit with `dirty: false`; record each MainPID.
- [ ] **Step 4: Run**: a pilot (one run per arm per engine), then `run.sh speed chromium webkit firefox`: one warm-up per arm, discarded, then 8 runs per arm interleaved, each in a fresh browser, iPhone 15 size, Page turning, raw slot 4143, as `pr1/rig-report.md` Step 2 describes. Stop both servers by `kill <MainPID>`; confirm the units inactive and the ports free.
- [ ] **Step 5: Report** in `P/rig-report.md`: per engine, medians and ranges of open, landed, text-size and width relayout, wall per turn, hit µs per call, and for Chromium the traced open (Layout, PrePaint, HitTest) and hits (HitTest); "beyond spread" as PR 1 defines it (every run of one arm outside the other's range); the load at each batch. §6's figures are what to expect, not targets: Firefox open and relayout faster, WebKit and Chromium hit tests about halved, **Firefox hit tests possibly slower** (§6: 50 µs positioned, 88 static). Anything slower beyond spread on the branch goes to the controller for the PR body (the spec's anti-goal), not hidden.

### Task 7: Rig: the look, main against the branch, and O645 measured (~90 calls)

Nothing here is committed; probe files live in `P/` and are copied into a tree only for a run, then removed (the worktree's `git status` clean after).

- [ ] **Step 1: A main tree for vitest**: `git archive <merge-base> | tar -x -m -C P/scratch/parity-main`, then `cp -a` the worktree's two `node_modules` into it.
- [ ] **Step 2: Screenshots**: `P/parity.spread.browser.test.tsx` (the name puts it in all three engines), using only main's test support (`opened`, `settled`, `pressed`, `canSpreadVertically`), so the same file runs in both trees. Book: a paragraph with a whole-paragraph note (a dot), verse lines numbered 7, 42, 120 and 1189, one with a highlight; a pair from `long({ paired: true, short: true })` with `line` on some blocks of both editions for compared and interlinear. Cases, each at 18 and 40 px on the dark page: one page 390×844; two pages 1180×820; one vertical page 568×320; a vertical spread 1024×768 where `canSpreadVertically()`; compared at 390×844 (stacked, dimmed) and 1440×900; interlinear 390×844; plus one page and compared at 390×844, 18 px, on `page: paper` and under `data-theme="paper"`; plus a prose-only case with the dot and no number. Each turns to the page holding the first verse line and saves `.book-text` by `page.screenshot({ element, path })` to `P/shots/<engine>/<arm>/<case>.png`. Run with `--project browser` in each tree.
- [ ] **Step 3: Compare** each pair: `magick compare -metric AE` and the largest channel difference (Pillow, `python3 -I`), into `P/json/parity.json`. Expected: the prose-only case identical (AE 0); cases with a number or a dimmed cell differ by at most 12–16 levels on glyph edges only (the planner's probe). Look at every diff image with a nonzero count and say what differs; a glyph or dot that moved is a finding for the controller. The WebKit interlinear pair is O850's ground: report any change in where translations sit.
- [ ] **Step 4: O645**: `P/o645.spread.browser.test.tsx` on the branch only, using `numberBox` and `pageBoxes`: two pages at 1180×820, the spread test's `verse()` shape with lines numbered 7, 42, 120 and 1189 opening the second spread's second page, every text size from 12 to 40 px (the field's range, `bookText.ts:36-37`); first assert the line is inside the second page (else record the size as not measured); record each number's reach (`near + width`) and the half gutter (the spine to the second page's left), and whether its glyphs start past the spine. Output `P/json/o645.json` and, per engine and digit count, the largest size that fits.
- [ ] **Step 5: The rule.** O645 closes only if every number fits at every size in every engine; otherwise it stays open and the gutter is not changed here. Hand the table to the controller for Task 8.

### Task 8: Docs and the full gate (~70 calls)

Rebase onto origin/main first (Global Constraints).

**Files:**
- Modify: `docs/notes.md` — append `## No per-block layers: O838 (2026-12-11)`: what was positioned or a layer and why (the Pre-flight table), what replaced each (the attribute, the number's float with the planner's probe, colour for opacity with the dim probe and what colour cannot dim, the owner's rulings), the guards, Task 6's tables with load, Task 7's parity result and O645 table.
- Modify: `docs/status.md`:
  - **Open and close O838** in one row, between O837 and O840, in O812's form: "**Closed 2026-12-11 by the PR that opened it: …**", what was done and the tests that hold it (Tasks 1–5's files by name), the rig's headline figures with "(`docs/notes.md`, "No per-block layers: O838 (2026-12-11)")", then "*As filed:* **…**" (every block and compared row of a paged book a positioned box, the verse numbers, compared cells and translations dimmed by opacity: §6's cost); Where: `book.css`' `.book-text [data-note-mark]` and `[data-line]::before`, the compared phone rule (and interlinear's), `BookReader.tsx`' `BookBlock`, the two guards; Opened by: "the O831 investigation's measurement of the per-block layers (report §6) and the spec's PR 2; opened and closed 2026-12-11". Exactly six `|` in the row.
  - Counts: the section's head word "Six hundred and forty-one" becomes forty-two; "Three hundred and ninety-four are now closed — …" becomes ninety-five with O838 in order after O837; "leaving two hundred and forty-seven" and "What remains: the two hundred and forty-seven open items" unchanged (O838 opens and closes), unless O645 closes (then each count one less and O645 in the list).
  - Prose: a paragraph after the one for "**The PR that closes O831 and opens …**": "**The PR that opens and closes O838**, on 2026-12-11, …" with one bullet "**O838 — … Closed by its own PR.**", and what Task 7 found about O645.
  - O645: if it stays open, its row gains "*Measured on 2026-12-11 by the PR that opens and closes O838, and left open: …*" (the largest size each digit count fits, per engine; the gutter unchanged), and its prose bullet (status.md, "O645 — a verse number on a spread's second page can cross the spine") a sentence saying the same; if it closes, the five-part close, and only after the controller has asked the coordinator (O645 may belong to another lane's scope).
  - Test counts (`status.md:185-191`): the `node` and `jsdom` figures and their sum read off `--project node` and `--project jsdom` runs; the browser count word from the gate log's browser summary, counted by the clause's own rule.

- [ ] **Step 1:** Write the docs. Sweep: `grep -c '^| O[0-9]' docs/status.md` (642), `grep -c '^| O[0-9]* | \[x\]' docs/status.md` (395, or 396 if O645 closed), `grep -n -A1 '^What remains:' docs/status.md`; every row has six `|`. Grep the bare `O838` and `O645` across `docs/` and `web/src/` and read every hit; grep `web/src` comments for `position: relative`, "layer" and `data-block` claims this PR made untrue.
- [ ] **Step 2:** `env -u TAIYAKU_CORPUS scripts/check-all.sh >| <log> 2>&1; echo $? >| <exitfile>` with the gate's thread throttles (`NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8`); quote the exit file and the `all green` line. A red browser project is judged by load and crash rules before it is read as the branch's.
- [ ] **Step 3: Commit**: "Open and close O838: no per-block layers".
- [ ] **Step 4:** Hand the controller the PR body's facts: no cache bump and no re-fetch; the rig's result (Firefox hit tests named if slower); the parity result; O645's fate; the owner's rulings taken.

## Owner's rulings (2026-12-12 ~03:22Z: "take your recs")

1. **Pictures in a phone's later compared cells** stay dimmed by `opacity: 0.8` on the picture alone, so they look as today. Task 3 writes "dims a picture in the later cell as before"; Task 5's guards list that rule as their one allowed exception.
2. **Interlinear translations** dim by colour here: Task 4 runs.
3. **The verse numbers' own `opacity: 0.55`** becomes colour in Task 2.
4. **Firefox hit tests:** if the branch is slower there, ship it and say so in the PR body.
5. **Execution:** subagent-driven.

## Self-review notes

- Spec coverage: the dot by an attribute set where it is drawn (Task 1); numbers by a negative inline margin, not absolute (Task 2); compared on a phone by colour (Task 3); dots and numbers as today in one page, two pages, vertical and compared at 18 and 40 px (Tasks 1–2 in the gate, Task 7 as evidence); O645's rule (Task 7, Task 8); Firefox open and relayout and hit tests, main against the branch (Task 6). The guard (Task 5) is the plan's, so the layers cannot come back silently.
- Not in this PR: O645's fix, O850, O849, the peek's opacity, any gutter change, `/book` or cache changes.
