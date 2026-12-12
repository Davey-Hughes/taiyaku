# Paged Chapter Flows, PR 1 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every page of a paged book paints in WebKit, because the book is laid out as several multicolumn flows, each far under 2^20 px, one per EPUB file by default, with a setting that runs chapters on.

**Architecture:** The server marks where each spine document starts (`document_starts` per edition, `document` per figure). A pure module cuts an edition into flow spans from that data alone. The reader draws each span as a `.book-flow` inside the one scroll container `.book-text`: scrolled, one flow with `display: contents`; paged, each flow is a one-page multicolumn box laid along the paging axis and given a measured end margin so the next flow starts on the page after its last line. Every paged helper finds its items across flows; the position arithmetic (`along`, page = offset / pitch) is unchanged because flows are page-aligned.

**Tech Stack:** Rust (`taiyaku-read`, `taiyaku-serve`), TypeScript/React in `web/`, plain CSS, vitest 4.1.10 (`node`, `jsdom`, `browser` projects; the browser project's WebKit and Firefox instances run only the files they list), Playwright 1.62.1 (WebKit 26.5, Chromium 151, Firefox 153) for the rig.

**Spec:** [docs/superpowers/specs/2026-12-09-paged-chapter-flows-design.md](../specs/2026-12-09-paged-chapter-flows-design.md), "PR 1" only (PR 2 is O838, its own plan). Investigation: `~/.local/state/agents/taiyaku/webkit-paged-paint-limit/report.md` (§2 the repro whose JS-widened flows painted, §3 the matrix, §5 the code map, §6 the layer and turn costs).

## Global Constraints

- **No dependency changes and no `cargo update`** until the haiyaku 0.2.3 lock move lands (after about 2026-12-10 13:00Z). `git diff main...HEAD -- Cargo.lock web/pnpm-lock.yaml web/package.json` stays empty.
- **Rebase, never merge main** (`git rebase origin/main`, then range-diff, tree check and gate). The branch sits on origin/main f2a34566, where O332 (#393) merged: it changed `bookImageLoading.ts` and `Figures` in `BookReader.tsx`, named the WebKit and Firefox instances `browser (webkit)` and `browser (firefox)`, and filed the O831 row. Line numbers given at 5abc4bdf still hold in `book.css` and `bookPages.ts`; in `BookReader.tsx` and `vite.config.ts` find code by name. Rebase again before Task 11.
- **One code path in every browser.** No user-agent test decides anything. Engine differences stay where they are today: `canSpreadVertically()` and `book.css`'s two `@supports` blocks.
- **Logical properties throughout** (`margin-inline-end`, `block-size`, `padding-block`…), so vertical text keeps working.
- **Names fixed here:**
  - `/book`: each edition gains `document_starts: number[]`; each figure gains `document: number`, an index into it.
  - `taiyaku_read::Figure` gains `document: String`, the spine document's path as `BlockId.document` spells it.
  - Pref: `book-layout`'s `chapterBreaks: boolean`, default `true`, labelled exactly **Start chapters on a new page**. The reader reads it as `chapterBreaks !== false`.
  - DOM: each flow is `div.book-flow[data-flow=k]`, a child of `.book-text`; `sizeFlows` writes its page count to `data-pages`. `Flow` and `flowOf` in `bookPages.ts` stay the layout (vertical, paged, spread) and keep their names.
- **Budget constants** (`web/src/bookFlows.ts`, derived in Decisions below): `FLOW_UNITS = 50_000`, `FIGURE_UNITS = 350`, `BLOCK_UNITS = 14`; a wide character (CJK, kana, Hangul, fullwidth, CJK punctuation) counts 2, every other UTF-16 unit 1; the budget is `FLOW_UNITS × 1.6 / max(1.6, lineSpacing)`, 1.6 being `bookTextModule.defaults.lineSpacing` (import it), and half that on a spread (two pages, horizontal or vertical: the reader's `spread`, which reads the setting and the layout, never the window). The tests' bound is `2 ** 19` px of flow per flow in every case, spreads included; WebKit's limit is `2 ** 20`.
- **Cuts come from the book's data, the setting, the layout kind and the line spacing only**, never from layout, so they do not move when the text size or the window changes.
- **`BOOK_CACHE_VERSION` 4 → 5** (with `book/tests.rs`'s `KEPT_OUTPUT`) and **`BOOK_RESPONSE_VERSION` 6 → 7**. The PR body says every browser fetches every book's images once more, the server reads each book again on its first open (O781), and every edition pair is aligned again on its first request (the alignment cache's file name carries the same version: `-align-v{BOOK_CACHE_VERSION}` in `taiyaku-serve/src/book.rs`).
- **Test projects** go by file name: `tests/**/*.test.ts` node, `tests/**/*.test.tsx` jsdom, `tests/**/*.browser.test.tsx` browser (Chromium). `--project browser` runs all four browser instances; the `browser (webkit)` and `browser (firefox)` instances run only `vite.config.ts`'s `[TWO_PAGES, LAZY_FIGURES]` (`*.spread.browser.test.tsx`, `bookLazyFigures.browser.test.tsx`) and, from Task 5, `IN_EVERY_ENGINE` (`*.engines.browser.test.tsx`); run one engine alone with `--project 'browser (webkit)'` or `--project 'browser (firefox)'`. CI never runs the browser project; only a local run covers it. Use `mount()` and `act()` from `tests/support` with plain `async`/`await`, never `.then()` off `act`. From `web/` call `./node_modules/.bin/vitest … --reporter=default` and `./node_modules/.bin/tsc -b` directly; `tsc --noEmit -p .` checks nothing here. A browser probe throws its JSON.
- **Every new or changed test is watched failing** against main or against the named defect put in by hand, one defect at a time: report the failure message, revert, and show the revert with `git diff`. Each task's table names the defect; a test the named defect does not fail is a finding to report, not to paper over. Mutate each assertion with something the earlier ones tolerate.
- **Rust runs** use the worktree's own `CARGO_TARGET_DIR` and `--test-threads=8` (nextest: `NEXTEST_TEST_THREADS=8`). A task's closing check runs whole projects, never named files; judge "pre-existing" against main.
- **Load:** read `/proc/loadavg` before treating a browser red as a defect; the known load-only reds are in the memory "Browser gate: Chromium crash". Rerun the whole project at lower load and judge against main.
- **Shell:** zsh with noclobber (start a log with `>|`); kill by PID only; long runs into a log file, never the gate piped through `tail`.
- **Comments say why.** A comment may point at the notes section Task 11 writes, titled exactly `## Paged books in chapter flows: O831 (2026-12-11)`. No history, no measurements in comments.
- **Files:** scratch in the session scratchpad; rig output in `~/.local/state/agents/taiyaku/webkit-paged-paint-limit/pr1/`. Commits by path, no amend, no push. Notes cite no branch SHAs.

## Pre-flight (done by the planner; tasks rely on it)

**Rulings a task must keep:**

| Ruling | Source | Kept by |
| --- | --- | --- |
| Two pages: a spread is the box's width and a page half of it; a cover alone on its front side (`::before`); an end room (`::after`) so the last spread scrolls whole and a turn clamps at the last spread holding a page; the readout reads a spread as its two pages and blank pages get no number; the place is the first block whose first line is on the spread's first page | O643 (closed) | Tasks 5–7: `::before` and `::after` become one-page flex items; `turn`, `pageCount`, `pageShown`, `blankBefore` keep their arithmetic; flows add no blank page |
| Vertical spreads by WebKit's `-webkit-column-axis: horizontal` and Chromium's `column-wrap` + `column-height`, chosen by `@supports`; Firefox keeps one vertical page | O643, O644 (open) | Task 6 keeps both paths, per flow |
| The paged checkbox is labelled by `fieldLabels`, the rest from their keys | O603 (closed) | Task 8 declares the new label in `fieldLabels`, and adds `fieldRanges` beside it, one more optional field of the same kind |
| A tap's thirds are the reading area's (`readingArea` = parent box less side margins) | O598 (closed) | Untouched: `.book-text` stays the text's box and the child of `.book-area` |
| A page of figures alone before a heading is that heading's chapter's; a figure ending a document may share the previous chapter's last page | O558 (closed) | Task 3 keeps the walk across flows: back from a heading over figures, through flows that hold figures only (a cover or frontispiece in its own file), stopping at a flow that holds a block; Task 7 tests both halves (the cover's page is chapter one's page 1; a closing figure on a page of its own stays chapter one's) |
| A fresh open lands on the first figure before block 0 (`Place.figure`), a cover say | O573 (closed) | Task 3 (`figureOf` across flows); Task 7 tests the cover as its own flow |
| A verse number may cross the spine on a spread | O645 (open) | Not touched; PR 2's business |
| An aligner-only cache bump re-sends every image | O781 (open) | Task 1's bump is a reading change, so it is due anyway; PR body says so |

The O831 row exists: O332's PR (#393) filed it, and the branch is rebased onto that merge; Task 11 closes it. O838 and O839 are claimed by this lane; PR 1 opens O839 only if Task 10 finds the turn delay survives, and leaves O838 to PR 2.

**What the planner ran** (2026-12-09 ~22:00Z; scripts, samples and output in `~/.local/state/agents/taiyaku/webkit-paged-paint-limit/budget/`: `measure.mjs`, `measure2.mjs`, `out.json`; Playwright 1.62.1, a standalone page with the reader's paged geometry: box, padding `32px` block and `max(32px, 1em)` inline, gap twice that, `ui-serif, Georgia, serif`, line spacing 1.6, justified, indented; Latin is Bleak House's own paragraphs, CJK a seeded kana/kanji mix):

| Case (text size, window) | Chromium px of flow per char | WebKit |
| --- | --- | --- |
| Latin, one page, 18 px, 393 wide (calibration: report §1 reads 1,879,605 px over 2,079,577 chars = 0.90) | 0.76 | 0.90 |
| Latin, one page, 40 px, 320 wide | 5.95 | **7.32** |
| Latin, one page, 40 px, 320 wide, line spacing 2.0 | 7.16 | 8.78 |
| Latin, two pages, 40 px, 768 wide | 4.04 | 4.99 |
| Latin set vertically, one page, 40 px, 568×320 | 5.96 | 7.25 |
| CJK, one page, 40 px, 320 wide | 12.92 | 12.67 |
| CJK vertical, one page, 40 px, 568×320 | 12.72 | 12.54 |
| CJK, two pages, 40 px, 768 wide | 9.58 | 9.53 |
| Latin, two pages, 40 px, 320 wide (80 px pages) | 14.29 | 12.63 |
| CJK, two pages, 40 px, 320 wide (80 px pages) | 37.72 | 37.54 |

Counted in units (wide chars twice, `BLOCK_UNITS` per block), `measure2.mjs` at 40 px, 320 wide: one-sentence blocks with indent off 5.49 / 6.65 px per unit, interlinear-shaped blocks 4.92 / 5.98, compared rows stacked as on a phone 5.22 / 6.43 (Chromium / WebKit). Bleak House (`book.json` in the report's scratch): 2,079,577 chars, 8,268 blocks, 84 headings, 64 figures; the stretch between two headings has a median of 26,510 chars and a largest of 67,797.

## Decisions

**The flow budget.** The worst supported case is WebKit, Latin, one page, 40 px (`LARGEST` in `modules/bookText.ts`), on a 320 px window (the narrowest phone), at line spacing 1.6: 7.32 px of flow per unit; CJK counted twice is 6.34, vertical CJK on a 320 px tall window 6.27, two pages on a 768 px tablet 4.99. `FLOW_UNITS = 50_000` is 366,000 px there: 2.86x under 2^20 and under the tests' 2^19. `FIGURE_UNITS = 350` is a page at 2,560 px tall (a 1440p monitor upright) at 7.32 px per unit; a figure costs at most about two pages with the break before it, which the margin covers. `BLOCK_UNITS = 14` is a line plus the 0.9 em block margin at 40 px (100 px), rounded up. An inline image mark costs `FIGURE_UNITS` too. Two pages on a phone (80 px pages) is a supported page (`spreadable` has no width test) at 18.77 px a unit (CJK counted twice, WebKit), so a spread's budget is half: 25,000 units is about 469,000 px, 2.2x under 2^20 and under 2^19. The halving reads the two-pages setting and the layout (`spread`), never the window, so a spread's cuts do not move with the window either; it costs more cuts inside long files on every spread, and with chapters off more breaks between files. Line spacing above 1.6 shrinks the budget in proportion; below it does not grow it. A text size typed into the settings field above 40 px was outside the measured case; the owner ruled on 2026-12-09 to cap it at 40 px (Task 8): the reader clamps the size it applies to `LARGEST` where it reads `typeset`, and the field declares 12–40 as a plain number range (a new optional `fieldRanges` in `module.ts`, drawn as the box's `min` and `max`; not `sliders`, whose default must sit at its scale's middle).

**How a flow is cut** (`cuts` over pieces, each a figure or a block, or compared a row):
- Chapters on: a new flow before every piece that opens a document; then each document longer than the budget is cut inside.
- Chapters off: whole documents run together; a flow closes before the document that would take it past the budget (never leaving a flow empty); a document longer than the budget starts a flow and is cut inside, and the documents after its tail may join that tail's flow.
- Inside a document: walk pieces adding units; at the first piece that would pass the budget, cut before the last heading piece whose offset in the current flow is at least half the budget, else before that piece. A piece longer than the budget alone is a flow of its own (a block is never split).
- A piece opens a document where its document differs from the piece before it. A block's document is the `k` with `document_starts[k] ≤ i < document_starts[k+1]` (an empty range holds no block); a figure's is its `document`, or with none sent, its `before` block's. With no `document_starts` (an older server, a test fixture) the edition is one document, so only the budget cuts it.

**How flows are built per layout.**

| Layout | `.book-text` | `.book-flow` | End margin `sizeFlows` writes |
| --- | --- | --- | --- |
| Scrolled (all) | as today | `display: contents`, exactly one | none |
| Paged, one page, horizontal, plain/interlinear/compared | `display: flex` (row), padding 0, no columns; width as today | `flex: none`; `inline-size: 100%`, `block-size: 100%`; today's paged padding, `column-count: 1`, `column-fill: auto`, `column-gap`; `container-type: size` | `margin-inline-end` |
| Paged, two pages, horizontal | as one page, two pages wide (today's width); the spine gradient stays here | `inline-size: 50%`, else as one page | `margin-inline-end` |
| Paged, vertical, one page | `vertical-rl`, `display: flex` (row is downward) | as one page (inline is height) | `margin-inline-end` |
| Paged, vertical, two pages, WebKit (`@supports (-webkit-column-axis: horizontal)`) | `display: flex; flex-direction: column` (leftward); no padding hack | `block-size: 50%`, `-webkit-column-axis: horizontal`, `padding-block: var(--spread-pad)`, gap twice that | `margin-block-end` |
| Paged, vertical, two pages, Chromium (`@supports (column-wrap: wrap)…`) | as WebKit's | `block-size: 50%`, `column-wrap: wrap`, `column-height` one page's content width, `row-gap` twice the pad | `margin-block-end` |

The cover's blank page and the end room are `.book-text[data-spread]`'s `::before` and `::after` as today, now flex items one page along the paging axis (`inline-size: 50%`, or `block-size: 50%` on a vertical spread), the first before the first flow and the second after the last. A figure's `max-block-size` is the flow's `100cqb`, so `--page-block` goes wherever `100cqb` of the flow says the same.

**`sizeFlows(text)`** (paged only; no-op otherwise): for each flow read its box's start along the reading axis and the end of its last item's last client rect; `n = max(1, floor((end − 1 − start) / pitch) + 1)`; margin = `n × pitch − (the flow box's own extent along the axis)`, so a box that grows with its rows (if Chromium's path does) still lands right. All reads first, then the writes; write only what changed; return whether anything changed. Called first in the placing layout effect (before `placeBookEnd` or `show`), first in the image `load`/`error` capture handler (before `movesAnchor`), and in the `document.fonts` `loadingdone` handler (which keeps re-placing only for `restoreEnd`, as today). Style writes, never React state, so `bookLayoutPasses` still counts one nested update.

**Compared and interlinear.** Interlinear cuts as the plain layout does, each block's units adding those of the translation drawn under its sentences. Compared cuts between rows: a row's units are the sum over its cells' blocks and figures; a flow starts at the row holding the first block of a document of the edition read (the rows' first column). Figures there stay in the row that draws them, so a closing figure of the edition read opens the next flow rather than ending its chapter's (a row is the unit compared; splitting a row's figures across flows is not attempted).

**Why the item helpers cross flows rather than the arithmetic changing.** Flows are page-aligned in one scroller, so `along`, `pageHolding`, `show`, `bringIntoSight`, `placeBookEnd`, `turn`, `pageShown` keep their formulas. Only what walks `text.children` or siblings changes: `topChild`, `topBlock`/`nearBlock`, `figureAnchor`/`figureOf` (the figure offset counts items across flows), `bookEnd`, `show`'s scrolled first box, `pageCount`'s last item, `pagesOf`'s figure walk (back through flows that hold figures only, stopping at a flow that holds a block), `holding`, `bookMentions.ts`'s `blocksNear`, `BookReader.tsx`'s `topRowOf`. `resumeBlock`'s and `readOnPage`'s sibling walks stay within their flow: between page-box flows no page holds two flows' lines, so a block carried over a flow's end cannot arise.

**The setting's default for a saved slice.** On main `sliceFor` returns a stored slice whole, unmerged, and `Settings.tsx` reads `prefs[mod.id] ?? mod.defaults` itself and draws `checked={value === true}`: a browser that saved `book-layout` before this PR has no `chapterBreaks`. One rule serves both: `sliceFor` fills a stored slice's missing keys from the module's defaults, and `Settings.tsx` reads each module's values through `sliceFor`. The reader still reads `chapterBreaks !== false`. The fill reaches every module, so an old slice that lacks another default-true key changes too; Task 8 lists those keys before it commits.

## Review Focus

1. **A `book-layout` slice saved before the key existed:** chapters start pages and the checkbox shows checked. Task 8's "a slice saved before the setting shows it on".
2. **A `/book` with no `document_starts`** (a server before this PR, a cached body during the deploy): one document, cut by the budget only, nothing thrown. Task 2's "an edition with no document starts is one document" and Task 7's "a book sent without document starts reads as one flow".
3. **An image in a later flow loading after the open:** every flow still starts on a page boundary and the reader stays on its page. Task 7's "an image loading in a later chapter keeps every chapter on its own pages".
4. **A docked panel opened beside the text, or the window resized, while reading a later flow:** flows are sized again and the place holds. Task 7's "a search panel set in beside the text keeps the chapters on their pages".
5. **A paragraph longer than the budget** (a whole chapter set as one `<p>`): it is a flow alone, cut nowhere inside. Task 2's "a piece longer than the budget is a flow of its own".

---

### Task 1: `/book` marks where each file starts (~70 calls)

**Files:**
- Modify: `crates/taiyaku-read/src/book.rs` (`Figure`; `read_book`'s `figures.extend`; the walk's `self.figures.push` in `document_blocks`)
- Modify: `crates/taiyaku-serve/src/book.rs` (`document`'s edition JSON; `BOOK_RESPONSE_VERSION`; `BOOK_CACHE_VERSION`)
- Modify: `web/src/book.ts` (`Edition`, `Figure`)
- Test: `crates/taiyaku-read/src/book/tests.rs` (its helpers `figure`, `page`, `linked` build `Figure` and gain `document`), `crates/taiyaku-serve/src/book/tests.rs` (helpers `epub_of`, `one_book`, `png`; `KEPT_OUTPUT`; every exact `figures` JSON gains `document`)

**Interfaces:**
- Produces: `taiyaku_read::Figure { document: String, .. }`; `/book` edition `document_starts: [usize]` numbered over the blocks and the *sent* figures in reading order (figures before block `i` come before it), a new index wherever an item's document path differs from the item before, each entry the block index the document's first item is or is set before; each sent figure `document`. TS: `Edition.document_starts?: number[]`, `Figure.document?: number` (optional: older bodies lack them).

- [ ] **Step 1: Write the failing tests**
  - `taiyaku-read`: `a_figure_keeps_the_document_it_was_read_from` — an EPUB with `one.xhtml` (a paragraph, then an image) and `two.xhtml` (an image, then a paragraph): both figures have `before == 1`; assert `figures[0].document == blocks[0].id.document` and `figures[1].document == blocks[1].id.document`, and that the two differ.
  - `taiyaku-serve`: `the_book_marks_where_each_document_starts` — `epub_of` with `cover.xhtml` (image only), `one.xhtml` (two paragraphs, then an image), `gone.xhtml` (an image the archive lacks), `two.xhtml` (an image, then a paragraph). Assert `edition["document_starts"] == json!([0, 0, 2])` and the figures' `(before, document)` pairs are `[(0,0), (2,1), (2,2)]`.
  - Add `"document": 0` to the exact `figures` JSON in the existing tests that compare it whole (`a_books_marks_and_figures_are_sent_in_utf16`, `an_image_set_in_a_link_is_sent_with_the_link`, `a_figure_that_is_its_documents_whole_content_is_sent_as_a_page` and any other `rg 'en\["figures"\],' -A3` finds), and to a single-document test assert `document_starts == [0]`.
  - `taiyaku-read`'s test helpers `figure`, `page` and `linked` set `document`, so the tests that build a `Figure` by hand compile and name each figure's file.
- [ ] **Step 2: Run them to see them fail** — `cargo nextest run -p taiyaku-read -p taiyaku-serve` with the worktree's `CARGO_TARGET_DIR`: compile error on `document`, then once it compiles, the assertions.
- [ ] **Step 3: Implement.** The walk sets `document` where it pushes a figure (`document_blocks` already takes the document's path; carry it into the walk's state). Number documents in `document()` from `b.id.document` and `f.document` over the items it sends. Bump `BOOK_RESPONSE_VERSION` to 7 and `BOOK_CACHE_VERSION` to 5; set `KEPT_OUTPUT` to `(5, <the new digest the test prints>)`. Add the two optional fields to `book.ts` with one-line docs.
- [ ] **Step 4: Run to pass** — the two crates whole, then `cargo clippy --workspace --all-targets -- -D warnings`, `cargo fmt --all -- --check`, and `./node_modules/.bin/tsc -b` in `web/`.
- [ ] **Step 5: Commit** — "Mark where each EPUB file starts in /book (O831)".

| Test | Watched failing against |
| --- | --- |
| `a_figure_keeps_the_document_it_was_read_from` | `document` taken from the block the figure is set before (both read as two's) |
| `the_book_marks_where_each_document_starts` | numbering over all figures, the unsent one included (`[0, 0, 2, 2]`); numbering by `before`'s block (figure 1 gets document 2) |
| `a_change_to_the_output_kept_on_disk_bumps_book_cache_version` | the version left at 4 (it fails on the new digest first, by design) |
| the exact `figures` JSON tests (`"document": 0`) | `document` left out of the figure JSON |
| a single document's `document_starts == [0]` | the first document's start left out (`[]`, only the changes numbered) |

No test pins `BOOK_RESPONSE_VERSION`'s number; the task reviewer checks the diff.

### Task 2: Cutting an edition into flows (~70 calls)

**Files:**
- Create: `web/src/bookFlows.ts`
- Test: `web/tests/bookFlows.test.ts` (node project)

**Interfaces:**
- Consumes: `Edition`, `Block`, `Figure` from `book.ts` (Task 1's optional fields); `bookTextModule.defaults.lineSpacing`.
- Produces:
  - `export const FLOW_UNITS = 50_000`, `FIGURE_UNITS = 350`, `BLOCK_UNITS = 14`
  - `export function textUnits(text: string): number`
  - `export function budget(lineSpacing: number, spread: boolean): number` (floored; half on a spread)
  - `export interface Piece { units: number; opens: boolean; heading: boolean }`
  - `export function cuts(pieces: readonly Piece[], chapters: boolean, budget: number): number[]` — the piece indexes where flows start, ascending, always starting `[0, …]` (`[]` for no pieces)
  - `export interface FlowSpan { from: number; to: number; figuresFrom: number; figuresTo: number }` — blocks `[from, to)` and figures `[figuresFrom, figuresTo)` of `edition.figures`
  - `export function flowSpans(edition: Edition, chapters: boolean, budget: number, extra?: (block: number) => number): FlowSpan[]` — pieces in reading order (figures before block `i`, then `i`; trailing figures last); a block's units are `textUnits(text) + BLOCK_UNITS + FIGURE_UNITS × (its image marks) + (extra?.(i) ?? 0)`
  - `export function rowStarts(rows: readonly [number, number][][], read: Edition, units: (row: number) => number, chapters: boolean, budget: number): number[]` — compared: the row indexes where flows start; a row opens a document when a `read.document_starts` entry other than the first lies in its first column's range

- [ ] **Step 1: Write the failing tests** (a `p(units, {opens, heading})` helper):
  - "cuts before every file's first piece when chapters start a page": `cuts([p(100,o), p(200), p(300,o), p(50), p(10,o)], true, 1000)` is `[0, 2, 4]`.
  - "runs whole files together, closing a flow before the file that would pass the budget": `cuts([p(600,o), p(300,o), p(200), p(100,o)], false, 1000)` is `[0, 1]` (a piece-level greedy cut gives `[0, 2]`; chapters on gives `[0, 1, 3]`).
  - "cuts a long file before its last heading in the budget's back half": `cuts([p(300,o), p(300), p(200,h), p(300), p(300)], true, 1000)` is `[0, 2]`; "but not before one in its front half": `cuts([p(100,o), p(300,h), p(400), p(400)], true, 1000)` is `[0, 3]`.
  - "a piece longer than the budget is a flow of its own": `cuts([p(100,o), p(1500), p(100)], false, 1000)` is `[0, 1, 2]`.
  - "a file longer than the budget, chapters off, starts a flow and its tail takes the next file": `cuts([p(200,o), p(700,o), p(700), p(100,o)], false, 1000)` is `[0, 1, 2]`.
  - "counts a wide character twice": `textUnits('abc') === 3`, `textUnits('日本') === 4`, `textUnits('かな、') === 6`, `textUnits('Ａ') === 2`, `textUnits('한') === 2`, `textUnits('𠮷') === 2`.
  - "the budget shrinks with line spacing above the default and only then": `budget(1.6, false) === 50000`, `budget(2.4, false) === 33333`, `budget(1.2, false) === 50000`.
  - "a spread halves the budget": `budget(1.6, true) === 25000`, `budget(2.4, true) === 16666`.
  - "a closing figure ends its file's flow and an opening one starts the next": blocks 0–5, `document_starts: [0, 0, 3]`, figures `[{before:0, document:0, page:true}, {before:3, document:1}, {before:3, document:2}]`; `flowSpans(e, true, budget(1.6, false))` equals `[{from:0,to:0,figuresFrom:0,figuresTo:1}, {from:0,to:3,figuresFrom:1,figuresTo:2}, {from:3,to:6,figuresFrom:2,figuresTo:3}]`; with `chapters` false it is one span `{0,6,0,3}`.
  - "an edition with no document starts is one document": the same edition without `document_starts` and figures without `document` gives one span with chapters on.
  - "a figure sent without its document goes with the block it is set before": starts present, the closing figure lacking `document` lands in the third span.
  - "the interlinear translation counts toward the budget": four blocks of 200 chars, `budget` 1000: without `extra` one span, with `extra = () => 200` two spans (`[0,2)`, `[2,4)`).
  - "a compared flow starts at the row holding a file's first block": rows with read ranges `[0,2] [2,3] [3,5] [5,6]`, `document_starts: [0, 4]`, units 1 each: `rowStarts(...)` is `[0, 2]` (not `[0, 3]`).
- [ ] **Step 2: Run to fail** — `./node_modules/.bin/vitest run --project node tests/bookFlows.test.ts --reporter=default`: module not found.
- [ ] **Step 3: Implement** to the Decisions' cut rules. A comment above the constants says what they guard and points at the notes section; no figures in it.
- [ ] **Step 4: Run to pass**, then the node and jsdom projects whole (`./node_modules/.bin/vitest run --project node --project jsdom --reporter=default` into a log) and `tsc -b`; `biome check`.
- [ ] **Step 5: Commit** — "Cut an edition into flows from its files (O831)".

| Test | Watched failing against |
| --- | --- |
| chapters start a page | `opens` ignored |
| whole files together | the cut made at the piece that passes the budget |
| back-half heading / front-half heading | heading preference removed; then the half test removed (any heading preferred) |
| piece longer than the budget | the long piece merged with its neighbour (no cut after it) |
| tail takes the next file | a cut forced before every file once one was cut inside |
| wide characters | weight 1 for all; the CJK punctuation range dropped (`'かな、'` reads 5) |
| line spacing | the `max(1.6, …)` dropped (1.2 grows it) |
| spread halves | `spread` ignored |
| closing/opening figures | figures grouped by `before` |
| no document starts | the starts read as `[]` meaning a cut at every block |
| figure without document | it inherits the previous block's document |
| interlinear | `extra` ignored |
| compared rows | the flow started at the first row whose range *starts* at or after the file's first block |

### Task 3: The paged helpers find their items across flows (~110 calls)

**Files:**
- Modify: `web/src/bookPages.ts` (`topChild`, `topBlock`, `nearBlock`, `bookEnd`, `figureAnchor`, `figureOf`, `show`'s scrolled branch, `pageCount`, `pagesOf`, `holding`)
- Modify: `web/src/bookMentions.ts` (`blocksNear`), `web/src/BookReader.tsx` (`topRowOf`)
- Test: `web/tests/bookPages.browser.test.tsx` ("bookPages, in each of the four flows" and a new describe)

**Interfaces:**
- Produces (exported from `bookPages.ts`):
  - `flowsIn(text: HTMLElement): HTMLElement[]` — `.book-flow` children in order; **a text with no `.book-flow` child is one flow, itself** (the reader draws none until Task 4; Task 4 removes this fallback)
  - `itemsIn(text: HTMLElement): Element[]` — every flow's children, in order
  - `itemAfter(item: Element): Element | undefined` / `itemBefore(item: Element): Element | undefined` — the next (previous) sibling, or at a flow's end (start) the next flow's first (previous flow's last) child
  - `topChild` and `holding` keep their signatures and find by halving over flows (by each flow's last item's end; by the first block each flow names, flows naming none passed over), then within the flow as today
  - `Anchor.figure` keeps its meaning, counted in items across flows
  - `resumeBlock` and `readOnPage` keep walking siblings, within their flow: between page-box flows (Task 5) no page holds two flows' lines

- [ ] **Step 1: Write the failing tests.** Give `flowing(flow, blocks)` an option `{ flows: number[] }` that wraps the blocks in that many `<div className="book-flow" style={{display: 'contents'}}>` (sizes `[13, 14, 13]` for `forty`; Task 5 redraws them as page boxes), and run every case of "in each of the four flows" over one and three flows. New cases, three flows, each of the four flows:
  - "finds the block at the top in a later flow": `show(el, 14)` then `topBlock(el) === 14`; `show(el, 27)` then 27.
  - "shows a block of the last flow": `show(el, 39, 5)`; `shows(el, {block: 39, at: 5}) === true`.
  - "names a page of a figure-only flow by that figure": a fixture of three flows `[blocks 0–9] [one figure] [blocks 10–19]`; the figure a page tall so that paged it starts a page; with the screen starting in it, `anchorOf(el)` matches `{block: 10, at: 0, figure: -1}` (scrolled adds `into`), and `show` of that anchor after `turn(el, 2)` brings the figure back on screen.
  - "the book's end is the last flow's last item": a last flow holding only a figure; `placeBookEnd` puts that figure's page on screen.
  - "the mentions near the screen run across a flow's end": at the boundary of flows 1 and 2, `blocksNear(el)` holds 12 and 13 in order.
  - pagesOf's walk: implement it now: back from a heading over figures, crossing into earlier flows while they hold figures only, and stopping at a flow that holds a block (O558: a cover or frontispiece in its own file is the next chapter's, as on main); its witnesses are Task 7's cover and closing-figure tests, since only page-box flows show the difference.
- [ ] **Step 2: Run to fail** — the three-flow runs of the existing cases and the new ones fail on main's helpers (`./node_modules/.bin/vitest run --project browser tests/bookPages.browser.test.tsx --reporter=default`).
- [ ] **Step 3: Implement** the item functions and move each listed helper onto them; `topRowOf`'s index is the row's place in `itemsIn`; `blocksNear` finds the top block with `:scope > .book-flow > [data-block=…]` or the fallback, and runs with `itemAfter`/`itemBefore`.
- [ ] **Step 4: Run to pass**, then the browser project whole (all instances) and jsdom, into logs.
- [ ] **Step 5: Commit** — "Find a paged book's items across flows (O831)".

| Test | Watched failing against |
| --- | --- |
| top block in a later flow | `topChild` halving `text.children` (the flows) only |
| block of the last flow | `holding` searching the first flow only |
| figure-only flow | `nearBlock` walking siblings only (the anchor loses its figure) |
| book's end | `bookEnd` starting from `root.lastElementChild` |
| mentions across a flow's end | `:scope > [data-block]` kept; then runs on siblings only |

### Task 4: The reader draws its text in a flow (~90 calls)

**Files:**
- Modify: `web/src/BookReader.tsx` (`paragraphs` and `compared` return their content inside one `<div className="book-flow" data-flow={0}>`)
- Modify: `web/src/styles/book.css` — `.book-flow { display: contents }`; every `.book-text > …` rule becomes `.book-flow > …` (lines 38, 271, 275, 798, 837, 919 at 5abc4bdf) and `.book-text[data-indent] > p:first-child` becomes `.book-text[data-indent] > .book-flow:first-child > p:first-child`
- Modify: `web/src/bookPages.ts` (drop `flowsIn`'s no-flow fallback); `web/src/bookMentions.ts` (selector)
- Modify tests: every hand-built `className="book-text"` fixture (`rg -n 'className="book-text"' web/tests`: `bookPages`, `bookStyles`, `bookVertical`) wraps its blocks in a `.book-flow`; `tests/support/spreads.ts`'s `on` and the two spread tests' `[...text.children]` read items across flows; `BookReader.test.tsx`'s `.book-text > [data-block="2"]`
- Modify tests: every test that injects a `.book-text[data-paged] > [data-block…]` rule reaches its blocks through the flow (`bookTaps.browser.test.tsx` 1108 and 1507, `bookPages.browser.test.tsx` 923, `bookPlace.browser.test.tsx` 3841's `apart`), else the rule matches nothing and the test loses its one-block-a-page premise without failing; `bookPages.test.tsx`'s jsdom `createElement` fixtures (`laid` at 961 and the others that call `bookPages` helpers on a bare div) wrap their items in a `.book-flow`, since this task drops `flowsIn`'s fallback. Find them by `rg -n 'book-text' web/tests` (selectors as well as class names) and `rg -ln 'bookPages' web/tests` (imports), not by the JSX class alone
- Test: `web/tests/BookReader.test.tsx` (jsdom)

**Interfaces:**
- Consumes: Task 3's helpers. Produces: the reader's DOM `.book-text > .book-flow > (blocks | rows | figures)`, one flow, which Task 7 multiplies.

- [ ] **Step 1: Write the failing test** — jsdom "draws a book's text inside one flow, scrolled and paged": `.book-text`'s only child is one `.book-flow`, and every `[data-block]` and `[data-figure]` is inside it, in plain, compared and interlinear.
- [ ] **Step 2: Run to fail** (main draws no flow).
- [ ] **Step 3: Implement**; restage the fixtures and support readers.
- [ ] **Step 4: Run to pass** — jsdom, the browser project whole (all four instances), `tsc -b`, `biome check`. Nothing laid out moves: the existing paged, spread, vertical, taps, look-up, characters, overlays and styles suites pass unchanged in assertion.
- [ ] **Step 5: Commit** — "Draw the book's text inside a flow (O831)".

| Test | Watched failing against |
| --- | --- |
| one flow, three layouts | main |
| (restaged) the four injected-rule tests | the old `.book-text[data-paged] > …` selector kept (a test it does not fail is reported: its premise goes unchecked) |
| (existing) `bookStyles` indent and lit cases | `.book-flow > *` put back as `.book-text > *`, one rule at a time (each must fail a case; one that fails none is reported) |

### Task 5: Flows as page boxes, horizontal and one vertical page (~120 calls)

**Files:**
- Modify: `web/src/styles/book.css` (`.book-text[data-paged]` 87–118, the horizontal spread rules 119–171 with `::before` (154–159) and `::after` (166–171), `container-type` 323, the figure rules after it) per the Decisions' table, for every paged layout but `[data-spread][data-vertical]`, whose rules, `display: contents` flows and `::before`/`::after` form stay as they are until Task 6. This task owns `::before` and `::after` on a horizontal spread (one-page flex items, `inline-size: 50%`); Task 6 owns their vertical-spread form
- Modify: `web/src/bookPages.ts` — `export function sizeFlows(text: HTMLElement): boolean` (returns `false` at once on a vertical spread until Task 6)
- Modify: `web/src/BookReader.tsx` — call `sizeFlows` in the placing layout effect, the image `load`/`error` capture handler and the fonts `loadingdone` handler (Decisions)
- Modify: `web/vite.config.ts` — `const IN_EVERY_ENGINE = 'tests/**/*.engines.browser.test.tsx'`, with a comment on why, appended to the `browser (webkit)` and `browser (firefox)` instances' `include`, which becomes `[TWO_PAGES, LAZY_FIGURES, IN_EVERY_ENGINE]`
- Modify tests: `tests/support/spreads.ts`'s `pageBoxes` reads the page padding from the first `.book-flow` (from the text on a vertical spread until Task 6, which drops that exception); `spreads.ts` also gains `rectPage(text: HTMLElement, rect: DOMRect): number`, the one rect page counter Tasks 5, 7 and 9 use: the 0-based page a rect starts on, from the text's box, its scroll offset along the paging axis and the page pitch (half the box on a spread), never from `bookPages.ts`; hand-built paged fixtures that set columns inline on `.book-text` set them on their flow; `bookPages.browser.test.tsx`'s `flowing` draws its three flows as the reader does (no inline `display`, `sizeFlows` after mount), and Task 3's three-flow cases run on them
- Create: `web/tests/bookFlows.engines.browser.test.tsx`

**Interfaces:**
- Consumes: Task 3's `flowsIn`, `itemsIn`; `pitchOf`, `blockStart`, `blockEnd`.
- Produces: `sizeFlows` (Decisions); `data-pages` on each paged flow.

- [ ] **Step 1: Write the failing tests** (engines file; a fixture builds `.book-area > .book-text` with the reader's data attributes and the real `index.css`, three flows of about 2.4, 1.2 and 3.5 pages of text, then calls `sizeFlows`; pages are counted with `rectPage`, never from `bookPages.ts`):
  - "each flow starts on the page after the last one's last line", in one page, two pages, one vertical page and compared one page: for each k > 0, the page of flow k's first line is the page of flow k−1's last line plus one, and `data-pages` equals the pages its lines cover.
  - "on two pages, a flow that ends on a left page is followed on the right page": the first flow sized to an odd page count; the second's first line is inside the right page's box.
  - "a flow that grows is sized again": append a paragraph to flow 1; `sizeFlows` returns `true`, then `false` on a second call, and the first assertion holds again.
- [ ] **Step 2: Run to fail** — `./node_modules/.bin/vitest run --project browser tests/bookFlows.engines.browser.test.tsx --reporter=default` once `IN_EVERY_ENGINE` is in the config runs it in Chromium, `browser (webkit)` and `browser (firefox)`; one engine alone with `--project 'browser (webkit)'` or `--project 'browser (firefox)'`.
- [ ] **Step 3: Implement** the CSS and `sizeFlows`.
- [ ] **Step 4: Run to pass** — the engines file in all three engines; then the browser project whole, jsdom, `tsc -b`, `biome check`. The spread suites (`bookTwoPages.spread`, `bookVerticalTwoPages.spread`'s one-page case) pass in WebKit and Firefox as well as Chromium; `bookPages.browser.test.tsx`'s three-flow cases pass on page-box flows; `bookLayoutPasses` still counts one nested update.
- [ ] **Step 5: Commit** — "Lay each flow out as page boxes (O831)".

| Test | Watched failing against |
| --- | --- |
| each flow starts after the last | `sizeFlows` writing no margin |
| left page then right page | `n` rounded up to an even count on a spread |
| grows and is sized again | the "write only what changed" check comparing against the new value (never writes) |
| (existing) two-page end and cover suites | `::after` removed; `::before` given `inline-size: 100%` |
| (restaged) Task 3's three-flow cases | Task 3's `topChild` and `holding` defects again, on page-box flows |

### Task 6: Vertical spreads in flows, WebKit's and Chromium's paths (~80 calls)

**Files:**
- Modify: `web/src/styles/book.css` (the vertical spread rules 173–231 at 5abc4bdf: both `@supports` blocks move onto the flow; `.book-text` loses its padding hack; and the vertical-spread form of `::before`/`::after`, which Task 5 left: they become `block-size: 50%` flex items, and WebKit's `--page-block: 100%` on them (207–212) goes)
- Modify: `web/src/bookPages.ts` (`sizeFlows` covers vertical spreads: `margin-block-end`)
- Modify: `web/tests/bookFlows.engines.browser.test.tsx`
- Modify: `web/tests/support/spreads.ts` (`pageBoxes` drops the vertical-spread exception Task 5 left: on a vertical spread too, the page padding comes from the first `.book-flow`)

- [ ] **Step 1: Write the failing tests** — Task 5's first two cases on a vertical spread, skipped where `!canSpreadVertically()` (so they run in WebKit and Chromium, and skip in Firefox, as `bookVerticalTwoPages.spread` does).
- [ ] **Step 2: Run to fail** in WebKit and Chromium.
- [ ] **Step 3: Implement.** If Chromium's `column-wrap` rows do not overflow a one-page box, let the flow's block size be auto there and rely on `sizeFlows`'s generic margin; report which held.
- [ ] **Step 4: Run to pass** — the engines file and `bookVerticalTwoPages.spread` in all three engines, then the browser project whole.
- [ ] **Step 5: Commit** — "Lay vertical spreads out in flows (O831)".

| Test | Watched failing against |
| --- | --- |
| vertical spread, each flow after the last | `margin-inline-end` written instead of `margin-block-end` |
| vertical spread, left then right | WebKit: `-webkit-column-axis` removed from the flow; Chromium: `column-height` set to the spread's width |

### Task 7: The reader cuts the book into flows (~130 calls)

The branch already holds O332 (Global Constraints): find `BookReader.tsx` code by name.

**Files:**
- Modify: `web/src/BookReader.tsx` — a memo of spans (paged: `flowSpans(edition, true, budget(typeset.lineSpacing, spread), extra)`, interlinear's `extra` from `under`; scrolled: one span); `paragraphs` draws one `.book-flow` per span, `key` from its first item, each block handed only the figures of its span before it (memoised per spans, so `BookBlock` props stay stable) and a span's figures set before its `to` drawn at its end; `compared` groups rows by `rowStarts`. `chapters` is `true` until Task 8.
- Create: `web/tests/support/chapters.ts` — `chapters(options)` returning a `Book` with `document_starts` and each figure's `document` (without it Task 2's fallback puts chapter one's closing figure with chapter two, and the closing-figure test fails on the fixture, not the code): a cover page image (its own file), then at least four chapters (heading + paragraphs of differing lengths), chapter one ending with a sized figure in its own file's tail, a later chapter holding an unsized figure, options for language and an edition pair (compared)
- Create: `web/tests/bookFlows.browser.test.tsx` (Chromium); extend `web/tests/bookFlows.engines.browser.test.tsx`

- [ ] **Step 1: Write the failing tests.** Each first asserts its fixture's precondition (named in the test), so a fixture that cannot show the defect fails loudly; tune paragraph counts until it holds at the test's window in every engine that runs it.
  - "each chapter opens a page" (one page, 390×844 and 1180×820): every heading after the first has its first line at the page box's start (within a line) and the page before it holds the previous chapter's last line. Precondition: the same book sent without `document_starts` (one flow) has at least two headings starting below a page's first line.
  - "turns forward and back across a chapter's start": from chapter one's last page, `ArrowRight` shows chapter two's heading at the top and the readout's `at` grows by one; `ArrowLeft` shows chapter one's last line again.
  - "reopens at a saved place in a later chapter": `opened(…, {slot})` at a block of chapter four; that block's first line is on screen and the readout's `at` matches the page counted from rects (`rectPage`); after one turn the saved slot (the `PUT`'s body) is a chapter-four block.
  - "the progress line lands in a later chapter", "a Contents entry lands on its chapter's first page", "a Search match in a later chapter turns to its page": each ends with the target on screen (the heading at the page's start for Contents; the match's rect inside the page box for Search).
  - "a chapter's closing figure stays in its chapter": precondition first, the figure starts a page clear of chapter one's last line (a page of its own, so a walk into chapter one's flow would count that page toward chapter two); then the figure is in chapter one's `.book-flow`, on a page before chapter two's heading, and the readout's chapter count reads `page 1` of chapter two on the heading's page.
  - "a cover in its own file counts toward chapter one" (O558): fresh, one page; the cover's page reads chapter one's `page 1` and the heading's page reads `page 2`, as on main. Precondition: the cover is a flow of its own (a `.book-flow` holding only its figure).
  - "a fresh open lands on the cover, alone on its page": fresh, one page and two pages (cover on the right page with the blank before it).
  - "every page from the first to the last is numbered once": one page, turning from the first page to the last, the readout's `at` grows by exactly one each turn and every page box shows a line or a figure.
  - "a compared flow starts at a chapter's row": compared, the row holding chapter three's first block starts a page; the progress line's step forward from a row in that flow moves on.
  - "a book sent without document starts reads as one flow" (Review Focus 2).
  - "an image loading in a later chapter keeps every chapter on its own pages" (Review Focus 3): reading chapter one, the unsized figure in a later chapter loads (set its `src` to `png(…)` from `spreadReader.tsx`); every heading still opens a page and chapter one's page is still on screen.
  - "a search panel set in beside the text keeps the chapters on their pages" (Review Focus 4): 1440×900, on chapter three, Search opened docked and closed; each heading opens a page throughout and the place holds.
  - Engines file, "a spread whose chapter ends on its left page": two pages (1180×820), a chapter whose last line is on a left page (precondition: the fixture has one) is followed by the next heading on that spread's right page; the readout reads `pages N–N+1` there, and the next turn shows the spread after it.
- [ ] **Step 2: Run to fail** — against main's `web/src` where a test says so, else the named defect.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run to pass** — both new files (the engines file in three engines), then the browser project whole, jsdom, node, `tsc -b`, `biome check`.
- [ ] **Step 5: Commit** — "Lay a paged book out a file to a flow (O831)".

| Test | Watched failing against |
| --- | --- |
| each chapter opens a page | main |
| turns across a chapter's start | `sizeFlows`'s `n` one short (the `+ 1` dropped: chapter two's flow starts on chapter one's last page) |
| saved place in a later chapter | `holding` searching the first flow only |
| progress line / Contents / Search | the same (a panel's set-in reaches `sizeFlows` only through the placing effect, which the search-panel row holds) |
| closing figure stays | figures grouped by `before` in `paragraphs`; then `pagesOf`'s walk allowed into a flow that holds a block |
| cover counts toward chapter one | `pagesOf`'s walk stopping at the heading's flow's first item (the cover's page and the heading's both read page 1) |
| cover on its own page | `figureOf` counting within the flow only |
| every page numbered once | `sizeFlows` sizing each flow one page too many (a blank page between flows) |
| compared row | `rowStarts` bypassed (one flow); `topRowOf` indexing within the flow |
| no document starts | the fallback throwing on a missing field |
| image in a later chapter | `sizeFlows` not called on image `load` |
| search panel set in | `sizeFlows` not called in the placing effect |
| chapter ends on a left page | `n` rounded up to an even count |

### Task 8: Start chapters on a new page (~50 calls)

**Files:**
- Modify: `web/src/modules/bookLayout.ts` — `chapterBreaks: boolean` in `BookLayoutPrefs` after `twoPages`, default `true`, `fieldLabels: { paged: PAGED_WORDS, chapterBreaks: 'Start chapters on a new page' }`; extend the interface's doc by one clause
- Modify: `web/src/module.ts` — `sliceFor` fills a stored slice's missing keys from `mod.defaults` (key level; a module with no entry still gets `mod.defaults`), its doc saying it is the one fill rule for the panel and every reader; and one new optional field beside `fieldLabels`, `fieldRanges?: Partial<Record<keyof P & string, readonly [number, number]>>`, a `number` field's least and greatest value, drawn as its box's `min` and `max` (the box stays a number box: not `sliders`, which draws a slider and refuses a default off its scale's middle)
- Modify: `web/src/Settings.tsx` — read each module's values through `sliceFor`, in place of its own `prefs[mod.id] ?? mod.defaults`; draw a declared `fieldRanges` entry as the number box's `min` and `max`
- Modify: `web/src/modules/bookText.ts` — export `LARGEST`; `fieldRanges: { textSize: [SMALLEST, LARGEST] }` (12–40; owner, 2026-12-09: cap the field at 40 px, as the step keys stop there)
- Modify: `web/src/BookReader.tsx` — where `typeset` is read (`sliceFor(prefs, bookTextModule)`), the applied `textSize` is at most `LARGEST`, so every use of it (the CSS variable, the column width, the line height) stays at or under 40 px whatever the field holds, and the budget's measured worst case holds; read `chapterBreaks !== false` into the spans memo
- Test: `web/tests/module.test.ts`, `web/tests/Settings.test.tsx`, `web/tests/BookReader.test.tsx` (jsdom), `web/tests/bookFlows.browser.test.tsx`

- [ ] **Step 1: Write the failing tests**
  - Settings: update "draws Page turning and two pages in the book's Layout section, unchecked by default", retitled "draws Page turning, two pages and Start chapters on a new page in the book's Layout section, each at its default", to expect `[['Page turning', false], ['two pages', false], ['Start chapters on a new page', true], ['hide translation', false]]` with `prefs={{}}`.
  - Settings: "a slice saved before the setting shows it on" — `prefs={{'book-layout': {mode: 'scroll', paged: true, twoPages: false, hideTranslation: false}}}`: the new box is checked, and a click reports `('book-layout', 'chapterBreaks', false)`.
  - Settings: "draws a declared number range as the box's min and max": `bookTextModule`'s text size box has `min` 12 and `max` 40.
  - `module.test.ts`, in `describe('sliceFor')`: "fills a stored slice's missing keys from the module's defaults": a stored slice lacking one default key comes back with that key at its default and its stored keys as stored.
  - Reader (jsdom, `BookReader.test.tsx`): "applies a stored text size above 40 as 40": a stored `book-text` slice with `textSize: 60` sets the reader's `--book-text-size` to `40px`.
  - Reader: "turning chapters off and on lands on the same block": paged, at a block inside chapter three, the box clicked off (real click in the settings panel) and on; after each, that block's kept character is on screen, and the count of `.book-flow` is smaller off than on.
  - Reader: "with chapters off a chapter runs on in its page": off, a short book is one flow and a heading after the first starts below a page's first line.
  - Reader: "a stored slice without the key starts chapters on a page" (Review Focus 1).
- [ ] **Step 2: Run to fail.**
- [ ] **Step 3: Implement.** The settings panel's `change` already keeps the anchor and marks the place `relaid`; if the layout-switch effect's dependency list (`[place, vertical, mode, pagedPref, setIn, spread, comparedColumns]` at 5abc4bdf) needs the pref for a path other than the panel, add it.
- [ ] **Step 4: Run to pass**; node, jsdom, browser project whole, `tsc -b`, `biome check`.
- [ ] **Step 5: List what the fill changes** — before committing, list every module key `sliceFor` now fills for a stored slice that lacks it (each module's defaults against the keys an older build could have saved; candidates: `book-text`'s `justify`, `indent` and `furigana`, the readouts' switches, zoom's `enabled`) and what its reader did with the missing key before. Report any behaviour change outside `book-layout`'s `chapterBreaks` to the controller as a concern, and wait for its word before committing.
- [ ] **Step 6: Commit** — "Add Start chapters on a new page (O831)".

| Test | Watched failing against |
| --- | --- |
| Layout section | label dropped from `fieldLabels`; default `false` |
| saved slice shows on | `Settings.tsx` reading the stored slice whole (not through `sliceFor`) |
| number range drawn | `Settings.tsx` ignoring `fieldRanges`; then `bookText`'s declaration dropped |
| `sliceFor` fills missing keys | `sliceFor` returning the stored slice whole (main) |
| off and on, same block | `change` skipping `setPlace` for this key; spans memo not depending on the pref |
| chapters off runs on | `chapterBreaks` read but not passed |
| stored slice without the key | `sliceFor`'s fill removed and the reader reading `=== true` (either alone is held by the other) |
| stored text size above 40 applied as 40 | the reader's clamp removed |

### Task 9: The budget and WebKit's last column, held (~60 calls)

**Files:**
- Modify: `web/tests/bookFlows.engines.browser.test.tsx`; a long synthetic one-document book in `tests/support/chapters.ts`, Latin or CJK, of a given length, optionally as an edition pair for the interlinear case

- [ ] **Step 1: Write the tests** (all three engines; the WebKit one is the point):
  - "every flow stays under 2^19 px of flow at 40 px": text size 40; one page Latin at 320×568; interlinear one page at 320×568 (the long book as an edition pair); two pages Latin and CJK at 768×1024; one vertical page CJK at 568×320; a vertical spread CJK at 1024×768 where `canSpreadVertically()`. First, per flow: its page count (`rectPage` of its last item's last rect less that of its first item's first rect, plus one) × the column's block size (the flow's content box along the block axis) `< 2 ** 19`, a text with no `.book-flow` (main) measured as one flow; only then the precondition, the whole book `> 2 ** 20` in that case with at least three flows, so one flow would fail. In that order a budget too large fails on the bound, not on the flow count. By the planner's table, about 300,000 Latin or 150,000 CJK characters pass 2^20 in every case but the vertical spread, whose window is narrowed until the book does.
  - "two pages on a 320 px phone stays under 2^19": the same at 320×568, two pages, Latin and CJK, bound `2 ** 19` (a spread's budget is half).
  - "the last block of a book past 2^20 px is laid out": one page Latin at 320×568, 40 px; the last block's last client rect has width and height above 0, and after turning to the last page it lies inside the page box.
- [ ] **Step 2: Watch them fail** — on main's `web/src` (one flow): the extent case in every engine; the last-block case in WebKit (Chromium and Firefox pass it on main: say so). Then `FLOW_UNITS` × 4: the extent cases fail on the bound. Then `budget` ignoring `spread`: the phone-spread cases fail on the bound (by the planner's table, a whole budget there passes 2^19).
- [ ] **Step 3: Nothing to implement** if they pass; if a case passes the bound by less than its ratio in Decisions, report the measured figure rather than changing a constant.
- [ ] **Step 4: Run** the engines file in all three engines, then the browser project whole.
- [ ] **Step 5: Commit** — "Hold the flow budget in every engine (O831)".

### Task 10: Rig evidence: paint, speed, the Chromium turn (~110 calls)

Uses the report's rig (`~/.local/state/agents/taiyaku/webkit-paged-paint-limit/scratch/`: `build.sh`, `prepare-rig.py`, `lib.mjs`, `matrix.mjs`, `t-vertical.mjs`, `t-compared.mjs`, `layers/`). Output, JSON and shots go to `~/.local/state/agents/taiyaku/webkit-paged-paint-limit/pr1/`; nothing is committed. Two arms, each its own release server, wasm and dist on its own port and cache directory: main (the branch's merge base, exported with `git archive` and extracted with `tar -m`) and the branch.

- [ ] **Step 1: Paint.** The ink check over report §3's matrix (Firefox 393×659 one page; WebKit iPad 1180×820 two pages and one page; WebKit 1440×900 one page and two; WebKit vertical one page iPhone and vertical spread iPad, synthetic; WebKit compared iPhone, synthetic; WebKit interlinear iPhone, synthetic), plus WebKit iPhone at 40 px one page and with the setting off. Probe every page from 1,700 on and the first two and last two pages of every flow. Expected: every probed page drawn on the branch, blanks on main where §3 found them.
- [ ] **Step 2: Speed.** Bleak House, iPhone 15 size, Page turning, slot 4143: open, text-size relayout and width relayout as §6 defines them, 8 interleaved runs per arm, in WebKit and Chromium; record `/proc/loadavg`, medians and ranges; "beyond spread" as §6 defines it.
- [ ] **Step 3: The Chromium turn.** §6's traced 20 turns, main against the branch: PrePaint and wall per turn. The delay is **removed** if the branch's median PrePaint per turn is under a quarter of main's with the ranges apart; otherwise it **survives** and Task 11 files O839.
- [ ] **Step 4: Report** in the lane's handoff and to the controller: a table per step, the load, and which way O839 goes. An open or relayout slower beyond spread is reported in the PR body (anti-goal), not hidden.

### Task 11: Docs and the full gate (~70 calls)

Rebase onto origin/main (Global Constraints). The O831 row exists (O332's PR, #393, filed it); this task closes it.

**Files:**
- Modify: `docs/status.md` — close O831 by the five-part ritual (checkbox; row text "Closed … by the PR that closes O831" with what was done and the tests that hold it; prose bullet; both test counts; the "N are now closed — leaving M" sentence and "What remains"); open O839 only if Task 10 says it survives (count word, "leaving", row, bullet, "What remains"); grep the bare `O831` across `docs/` and `web/src/` and read every hit
- Modify: `docs/notes.md` — `## Paged books in chapter flows: O831 (2026-12-11)`: the budget measurement (the planner's table, rerun by `measure.mjs` if a constant changed), the cut rules, the flow geometry per layout, Task 10's tables
- Modify: web test counts in `status.md`'s clause, read off `--project node` and `--project jsdom` runs

- [ ] **Step 1:** Write the docs; run `grep -c '^| O[0-9]' docs/status.md`, `grep -c '^| O[0-9]* | \[x\]' docs/status.md` and `grep -n -A1 '^What remains:' docs/status.md` and reconcile the counts; every row has exactly six `|`.
- [ ] **Step 2:** `env -u TAIYAKU_CORPUS scripts/check-all.sh >| <log> 2>&1; echo $? >| <exitfile>` with the gate's thread throttles; quote the exit file and the `all green` line. A red browser project is judged by the load and crash rules before it is read as the branch's.
- [ ] **Step 3: Commit** — "Close O831: paged books in chapter flows".
- [ ] **Step 4:** Hand the PR body's facts to the controller: the cache bump's one-time costs (every book's images fetched again, each book read again on its first open, every edition pair aligned again on its first request), the rig's result, O839's fate, and the owner's device check still to do (iPhone and iPad on a scratch server over the tailnet's TLS, Bleak House past 60%, the setting on and off).

## Self-review notes

- Spec coverage: what the reader is sent (Task 1); what a flow is, on and off, data-only cuts, budget, compared and interlinear (Task 2, Decisions); how flows sit, cover and end room (Tasks 5–6); what must keep working (Tasks 3, 7); the setting (Task 8); the two named tests (Task 9); paint, speed and turn evidence (Task 10); docs and close (Task 11). The owner's device check is the controller's, after Task 11.
- Not in this PR: O838's layer removal, O830, scrolled mode, breaks at headings outside the budget's cut, chapters forced onto a right-hand page.
