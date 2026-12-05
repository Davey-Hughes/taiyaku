# Books with no series, PR 1: the library page — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The library page draws works in no series (standalone books) as cover tiles beside series, draws each series as a stack, in one grid (Together, the default) or in two sections (Apart) by a View choice, and lets the chips, the sort and search reach books; a book's cover opens the reader and its `i` opens the panel a volume has on a series page.

**Architecture:** The server gains one bit on every work it sends, `unread` (this reader has no position on it), so the Unread chip can ask it of a book; nothing else on the server changes: `/api/library/series` already answers `{ series, unfiled }`, and search already finds a work in no series by its own title (`browse::matching_unfiled_works`). The web client turns an answer into one list of tiles (`library.ts`'s `Tile`), filters and sorts that list for the chips and the sort, and `SeriesGrid` draws it as one grid or two sections from a new browse preference. A book's tile is the series page's volume tile, moved into `VolumeTile.tsx` so both screens draw one component with one panel. The owner settles the look on a live prototype; tests then hold it.

**Tech Stack:** Rust (`taiyaku-library`'s `browse`, `taiyaku-serve`'s `library_api`); React 19 and TypeScript, Vitest's `node`, `jsdom` and `browser` projects, biome.

**Spec:** `docs/superpowers/specs/2026-12-02-books-with-no-series-design.md`, approved 2026-12-02: its "The library page" section and PR 1 of "Order and size". Every executor reads both before its task. PR 2 (the scan rule) and PR 3 (overrides) have plans of their own; nothing here changes what a scan writes.

**Worktree:** `/home/davey/projects/taiyaku/.claude/worktrees/books-no-series` (below `$W`), branch `books-no-series`. `CLAUDE.md` is not in the worktree: read `/home/davey/projects/taiyaku/CLAUDE.md`. **Evidence:** `/home/davey/projects/taiyaku/.superpowers/sdd/books-no-series-1-evidence/` (below `$EV`), in the main checkout and gitignored; every log, mutation note and report a task names goes there, written by Bash (`>|`), never inside `$W`. **Before the first dispatch the controller** makes `$EV` (`mkdir -p`), puts a real `web/node_modules` in the worktree (`pnpm -C $W/web install --frozen-lockfile`, or a `cp -a` of the main checkout's; never a symlink, which loses the fonts and the licence texts) and copies `crates/taiyaku-wasm/pkg` from the main checkout when the worktree has none.

## Decisions the design left to the builder

- **D1, the Unread chip over a book needs a bit the server does not send.** `WorkCard` gains `unread`, read from the positions `works_of` already fetches (`opens_by_work`), with `SeriesCard.unread`'s rule: no `progress` row for this reader, in any edition. Sent on every work answer, so the web type holds it as required.
- **D2, Added over both kinds:** a series' recency is its newest work (`SeriesCard.added`, as today), a book's its own work id; newest first. Title ties keep the given order, which puts a series before a book of the same title.
- **D3, Multi-edition and "N editions" count the editions this caller sees** (`w.editions.length > 1`), as a series' chip counts them.
- **D4, a book tile's cover and its ↓ are the edition its reader opens** (`w.opens`), as a Continue card's cover is; the series page keeps its hub-or-chosen-edition rule.
- **D5, search hits follow the arrangement**, in title order, since a search takes no sort.
- **D6, Apart draws no section for a kind with no tile**, heading included; with no tile at all the page's empty state stands, as today.
- **D7, one tile component:** the series page's grid tile moves to `VolumeTile.tsx` unchanged and the library grid draws books with it, so a book's `i`, its panel and ↓ are a volume's in every panel mode, and an unreadable book keeps its `i` and panel as an unreadable volume does.
- **D8, the preference:** `seriesAndBooks: 'together' | 'apart'`, default `'together'`, after Cover size in the Library page's View panel. The generated panel words it "Series and books", "Together", "Apart" (`settingsFields.tsx` sentence-cases `humanize`); a stored value that is neither reads as Together, as `putsSeriesUnder` reads a stray value as its default.
- **D9, words left as they are until PR 2:** the scan line's "More series appear as they are read." and the empty states; until PR 2 only hand-imported works are in no series.
- **D10, `SeriesGrid` keeps its name** and takes tiles; a rename would touch every test that mounts it for no behaviour.

## Global Constraints

- The product's word is "directory", never "folder", in UI text, docs and comments.
- UI words, exactly: the View choice "Series and books", its options "Together" and "Apart"; Apart's headings "Series" and "Books"; a book's line "Book", or "N editions" (`2 editions`); a series' line stays "N volumes" / "1 volume".
- The Continue strip is unchanged, and so is every route but for the one key: each work any route sends carries `unread`. No migration; no change to what a scan or a derive writes.
- Every new test is watched failing against the defect its step names, by a hand-applied mutation or with the code absent; the report quotes the failing line, and `git -C $W diff` shows the mutation gone afterwards. A test that asserts several things has each assertion broken by a mutation the earlier ones tolerate.
- Comments say why only, never history (`/home/davey/projects/taiyaku/CLAUDE.md`); `env -C $W node scripts/check-comments.mjs --base origin/main` passes.
- Rust runs are throttled and build into the worktree's own target: `env -C $W CARGO_TARGET_DIR=$W/target NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8 cargo nextest run -p taiyaku-library -p taiyaku-serve >| $EV/<name>.log 2>&1; echo "exit=$?" >> $EV/<name>.log`, the summary read from the log; nothing piped through `tail`. Clippy and fmt as the gate runs them.
- Web: tests live in `web/tests/` (`*.test.ts` node, `*.test.tsx` jsdom, `*.browser.test.tsx` browser), mounted with `mount()` from `web/tests/support/mount.ts`, `act()` from `react` and `land()` from `web/tests/support/async.ts`, never `@testing-library`. Whole projects run, never named files: `env -C $W/web ./node_modules/.bin/vitest run --project <node|jsdom|browser> --reporter=default >| $EV/<name>.log 2>&1; echo "exit=$?" >> $EV/<name>.log`; then `pnpm -C $W/web typecheck` and `env -C $W node scripts/coverage-floor.mjs` (`VolumeTile.tsx` is a new file with its own floor). CI never runs the browser project, so every task that touches layout runs it here, one lane at a time on the machine.
- `web/tests/classNames.test.ts` (O158): every class a component writes is named by some rule's selector.
- Shell: no `cd`; `git -C`, `env -C` and absolute paths; zsh noclobber (`>|`); `grep` is a shell function here, so `command grep` or `rg`.
- Tasks commit locally, never push, never `--amend`, and add no attribution line. Docs name no branch commit; dates are the owner's Pacific day. Open-items rows: this PR uses O701 to O708; anything found on the way takes the next free number from O709 to O715 after checking main's table and the PR 2 plan in this worktree.

## Review Focus

1. **A book whose opening edition has lost its files.** It keeps its cover and title, offers no reader link, says "files missing — cannot be opened", and keeps its `i` and panel, as an unreadable volume does. Task 4, `an unreadable book keeps its cover, its words and its i, and no link`.
2. **Added across both kinds.** A book newer than a series' newest volume sorts before that series, and a series whose newest volume is newer than a book sorts before the book. Task 2, `sorts series and books together by the newest work each holds`.
3. **Apart under a chip that empties one kind.** That section and its heading are not drawn; with both empty the no-match state stands, never two bare headings. Task 5, `apart leaves out a section a chip empties, and draws the no-match state when both are empty`.
4. **A Continue card's panel open, then a book's `i` pressed.** One panel is drawn, the book's. Task 5, `a book's panel and a Continue card's are never drawn together`.
5. **A stored arrangement that is neither choice** (a later build's, or a hand edit). The grid draws as Together. Task 2, `reads any stored arrangement but apart as together`.

## File Structure

| File | Change |
| --- | --- |
| `crates/taiyaku-library/src/browse.rs`, `browse/tests.rs` | `WorkCard.unread`, filled in `works_of` (Task 1) |
| `crates/taiyaku-serve/src/library_api.rs`, `library_api/tests.rs` | `"unread"` in `work_json` (Task 1) |
| `web/src/library.ts` | `WorkCard.unread` (Task 1); `Tile`, `tilesOf`, `tileMatchesChip`, `sortedTiles` in place of `matchesChip` and `sorted` (Task 2) |
| `web/src/browseModule.ts` | `seriesAndBooks`, `keepsApart` (Task 2) |
| `web/src/VolumeTile.tsx` (new) | the series page's grid tile, its follow and its focus target, moved (Task 3) |
| `web/src/Series.tsx` | draws its grid with `VolumeTile` (Task 3) |
| `web/src/SeriesGrid.tsx` | tiles: books with their panel, series as stacks, together or apart (Task 4) |
| `web/src/Library.tsx` | tiles for the grid and the hits; chips and sort over both kinds; `LIBRARY_VIEW` (Tasks 2, 4, 5) |
| `web/src/styles/library.css` | the volume tile and panel rules reach the grid's books; the stack; Apart's sections (Task 4, then the prototype) |
| `web/tests/library.test.ts`, `browseModule.test.ts`, `Routes.test.tsx`, `SeriesGrid.test.tsx` (new), `SeriesGrid.browser.test.tsx` (new), `Library.test.tsx`, `reseat.browser.test.tsx`, `index.css.test.ts`, and every fixture that builds a `WorkCard` | the tests |
| `docs/status.md`, `docs/notes.md`, `docs/mutants-baseline.md` | Task 8 and Finishing |

---

### Task 1: Every work says whether this reader has started it

**Files:**
- Modify: `crates/taiyaku-library/src/browse.rs` (`WorkCard`, `works_of`), `crates/taiyaku-serve/src/library_api.rs` (`work_json`), `web/src/library.ts` (`WorkCard`)
- Test: `crates/taiyaku-library/src/browse/tests.rs`, `crates/taiyaku-serve/src/library_api/tests.rs` (and its `WorkCard { … }` literal); every web test fixture `pnpm typecheck` names

**Interfaces:**
- Produces: `browse::WorkCard { …, pub unread: bool }`: true where `user_id` has no `progress` row on the work, read from the map `opens_by_work` already returns (no new query). JSON `"unread": bool` on every work `work_json` writes. TS `WorkCard.unread: boolean`, documented as the Unread chip's question for a work.

- [ ] **Step 1: Write the failing tests.** Unfiled works are made as the existing tests make them: `browse/tests.rs`'s `import_a_work` (as `an_imported_work_is_unfiled_rather_than_a_series_of_its_own` calls it), and `library_api/tests.rs`' setup in `the_grid_carries_an_imported_work_in_the_unfiled_bucket`; positions with `state::put_progress` as `browse/tests.rs` calls it.

  | Test | Asserts | Watched failing against |
  | --- | --- | --- |
  | `a_work_in_no_series_is_unread_until_its_reader_has_a_position` (`browse/tests.rs`) | `unfiled(&conn, &Access::Every, 1, None)`'s one work has `unread == true`; after a position for user 1 on it, `false` for user 1 and still `true` for user 2 | `unread: true` always; `unread: false` always; the positions read for user 1 whatever `user_id` is |
  | `every_work_answer_says_whether_it_is_unread` (`library_api/tests.rs`) | the grid's `unfiled[0]["unread"] == true`; a series page's works (`GET /api/library/series/{id}`) each carry a boolean `unread`; after a position on the unfiled work, put as that file's other tests put one, the grid's reads `false` | the key left out of `work_json`; the key written as a constant |

- [ ] **Step 2: Red,** both crates, into `$EV/t1-red.log`.
- [ ] **Step 3: Implement** the field, its fill in `works_of` and the JSON key; the test literal gains the field.
- [ ] **Step 4: The web type.** Add `unread: boolean` to `WorkCard`; `pnpm -C $W/web typecheck` names every fixture that builds one; each gains `unread` (`false` in a fixture that stands for a started work, such as a Continue card; `true` elsewhere). No test's meaning changes.
- [ ] **Step 5: Green:** both crates; web typecheck, `node` and `jsdom`; each mutation watched red (`$EV/t1-mutations.md`) and reverted.
- [ ] **Step 6: Commit.** "browse: every work says whether this reader has started it"

### Task 2: Tiles, their chips and sort, and the Series and books choice

**Files:**
- Modify: `web/src/library.ts`, `web/src/browseModule.ts`, `web/src/Library.tsx` (its `visible` only: still the series alone, filtered and sorted through the tile functions, so the page draws as today until Task 5)
- Test: `web/tests/library.test.ts` (its chip and sort cases move to the tile functions with their values), `web/tests/browseModule.test.ts`, `web/tests/Routes.test.tsx` (its `matchesChip` mock follows the rename)

**Interfaces:**
- Consumes: Task 1's `WorkCard.unread`.
- Produces, in `library.ts`:
  - `type Tile = { kind: 'series'; series: SeriesCard } | { kind: 'book'; work: WorkCard }`
  - `tilesOf(grid: Grid): Tile[]`: the series in the answer's order, then its unfiled works in theirs.
  - `tileMatchesChip(tile: Tile, chip: Chip): boolean`: a series by today's `matchesChip` rule; a book: `multi` keeps `editions.length > 1`, `unread` keeps `unread`, `all` keeps it.
  - `sortedTiles(tiles: readonly Tile[], sort: Sort): Tile[]`: a copy; `title` by `localeCompare` of the series' or the work's title; `added` newest first by `series.added` or `work.id` (D2); ties keep the given order.
  - `matchesChip` and `sorted` are removed (no other caller); the doc comments that name them name the new functions.
- Produces, in `browseModule.ts`: `BrowsePrefs.seriesAndBooks: 'together' | 'apart'` (doc: one grid in the page's order, or Series then Books, each in it); `defaults.seriesAndBooks = 'together'`; `options.seriesAndBooks = ['together', 'apart']`; `keepsApart(prefs: BrowsePrefs): boolean`, true for `'apart'` alone.

- [ ] **Step 1: Write the failing tests** (`node`).

  | Test | Asserts | Watched failing against |
  | --- | --- | --- |
  | `tilesOf lists the series in the answer's order, then its works in no series in theirs` | kinds and ids in that order | books first |
  | `the multi-edition chip keeps a series with more editions than works and a book with more than one` | series 3 works / 3 editions dropped, 3 / 4 kept; book of 1 edition dropped, of 2 kept | a book kept at one edition |
  | `the unread chip keeps a series nothing of which is started and a book not started` | series 3 / unread 3 kept, 3 / 2 dropped; book `unread: true` kept, `false` dropped | the book's arm negated |
  | `all keeps every tile` | both kinds kept | a book dropped under `all` |
  | `sorts series and books together by title, a series before a book of the same title` | from `tilesOf` of series "Mushishi", "Bone" and books "Akira", "Mushishi": Akira, Bone, Mushishi (series), Mushishi (book) | books left after series; an unstable comparator that puts the book first |
  | `sorts series and books together by the newest work each holds` | series added 40 and 30, books of id 50 and 35: book 50, series 40, book 35, series 30 | the books' ids ascending; the books left out of the comparison |
  | `returns a sorted copy, leaving the caller's list as it was` | the input's order unchanged | an in-place sort |
  | `reads any stored arrangement but apart as together` (`browseModule.test.ts`) | `keepsApart` true for `'apart'`; false for `'together'`, for `'sideways'` cast in, and with the key absent | true for anything but `'together'` |

  Update `browseModule.test.ts`' defaults and values cases for the new key and its two values.
- [ ] **Step 2: Red** (whole `node` project) into `$EV/t2-red.log`.
- [ ] **Step 3: Implement;** `Library.tsx`'s `visible` keeps today's output through the new functions.
- [ ] **Step 4: Green;** each mutation watched red (`$EV/t2-mutations.md`); typecheck; `jsdom` whole (`Library.test.tsx`' chip and sort tests unchanged and green).
- [ ] **Step 5: Commit.** "web: tiles for series and books, their chips and sort, and the Series and books choice"

### Task 3: The series page's volume tile, in a file of its own

A move with no change in behaviour: the series page's tests are its proof, and none of them is edited.

**Files:**
- Create: `web/src/VolumeTile.tsx`
- Modify: `web/src/Series.tsx` (the grid's `<li>` and the `download` it builds, `VolumeCover`, `follow`, `backTo` move out; `Table` stays)

**Interfaces:**
- Produces:
  - `VolumeTile({ w, shown, eager, state, meta }: { w: WorkCard; shown: EditionCard | undefined; eager: boolean; state: PanelState; meta?: string })`: the `li` the series page's grid draws today: its ref for the open tile, `without` where `shown` is undefined, the `on-select` handlers, `.tile-body` with the link (or `.tile-unreadable`) holding the cover and the title, the `i` in `button` mode and the corner ↓ in the others, and the nested `VolumePanel` with ↓ Download as its foot in `button` mode. `meta`, where given, is a `span.meta` after the title inside the link or the unreadable box, as a series tile's is; the series page passes none. Reads `panel` from `useBrowsePrefs()` and may-download from `useGate()`, as `Series` does.
  - `followTile(panel: HTMLElement, tile: HTMLElement): (() => void) | undefined`: `Series`' `follow`.
  - `tileFocusTarget(mode: BrowsePrefs['panel'], tile: HTMLElement): HTMLElement | null`: `Series`' `backTo`.

- [ ] **Step 1: Baseline:** `jsdom` and `browser` whole into `$EV/t3-before-jsdom.log` and `$EV/t3-before-browser.log`.
- [ ] **Step 2: Move.** Comments move with their code; any that names `Series.tsx` as the tile's home is reworded.
- [ ] **Step 3: The same runs after,** with the same counts passing; `git -C $W diff --stat -- web/tests` is empty.
- [ ] **Step 4: The series page's tests reach the moved code.** Hand-apply in `VolumeTile.tsx`, one at a time: the `i` left out; `without` never set; `followTile` laying nothing; `tileFocusTarget` answering the link in `button` mode. Each turns a named series-page test red (quoted in `$EV/t3-mutations.md`); reverted.
- [ ] **Step 5:** typecheck; the coverage floor (`VolumeTile.tsx` is new); `classNames.test.ts` green.
- [ ] **Step 6: Commit.** "web: the series page's volume tile in a file of its own"

### Task 4: The grid draws books as covers with a volume's panel, and series as stacks, together or apart

**Files:**
- Modify: `web/src/SeriesGrid.tsx`; `web/src/Library.tsx` (its two `SeriesGrid` call sites pass tiles: the grid's as Task 2's `visible` series tiles followed by `tilesOf(gridData)`'s books, the hits' as `tilesOf(hits)`; what the chips and the sort reach is Task 5's); `web/src/styles/library.css`
- Create: `web/tests/SeriesGrid.test.tsx` (jsdom), `web/tests/SeriesGrid.browser.test.tsx` (browser)
- Modify: `web/tests/reseat.browser.test.tsx` (its two `SeriesGrid` mounts pass `tiles`); `web/tests/index.css.test.ts` where it pins a `.volumes` selector list that now names the grid too

**Interfaces:**
- Consumes: Task 2's `Tile` and `keepsApart`; Task 3's `VolumeTile`, `followTile`, `tileFocusTarget`.
- Produces: `SeriesGrid({ tiles, library }: { tiles: readonly Tile[]; library?: number })`, drawing the tiles in the order given:
  - **Together** (`keepsApart` false): one `ul.grid`.
  - **Apart:** a `section` per kind that has a tile, Series first, each named by its `h2` ("Series", "Books") through `aria-labelledby`, holding its own `ul.grid`; a kind with no tile draws nothing (D6).
  - Each `ul` has its own `useReseat` (a small list component). The first `firstScreenCovers(…).grid` covers in the drawn order, across both sections, load eagerly.
  - **A series tile:** as today, its `span.cover-box` also `cover-stack`.
  - **A book tile:** `VolumeTile` with `shown` the edition `w.opens` names, else `w.editions[0]` (D4), and `meta` "Book" for one edition, `${n} editions` for more. The grid's books share one `useVolumePanel({ mode: panel, works: books, follow: followTile, laidFor: tiles, backTo: (tile) => tileFocusTarget(panel, tile) })`.
  - **CSS:** each rule in `library.css` that draws the series page's `> li > .tile-body`, its `i` and ↓, or `> li > .tile-panel` under `.volumes` names `.grid` too (`:is(.volumes, .grid)`), so a book and its panel draw as a volume's; the edition selector's `.without` rules stay `.volumes`' alone. `.cover-stack` draws a plain stack that changes no tile's laid box (no margin, padding or size: a shadow or pseudo-elements), so the columns, `firstScreenCovers` and `layPanel` stay right; the prototype settles its look. Apart's sections and headings get rules of their own.

- [ ] **Step 1: Write the failing tests.** jsdom cases mount `SeriesGrid` in a router, inside `BrowsePrefsContext` with the preferences each case names and a `GateContext` as `Library.test.tsx` builds one; `library.work` mocked as that file's Continue-panel cases mock it. Book fixtures carry the title "A Lamp Alone".

  | Test | Asserts | Watched failing against |
  | --- | --- | --- |
  | `draws a book as its cover and title, saying Book, its link opening the reader` | one edition with a cover: the image is that cover, `.title` "A Lamp Alone", `.meta` "Book", the link's address `readerPath(w)` | no cover drawn; "1 volume" |
  | `says how many editions a book has where it has more than one` | two editions: "2 editions" | "Book" always |
  | `draws the cover of the edition the reader opens` | editions A (hub) and B, `opens: 'B'`: B's cover | `editions[0]`' cover |
  | `draws a series as a stack and a book as one cover` | `.cover-stack` on the series tile's box and on no book's | the class on both; on neither |
  | `draws series and books in one list in the order given, together` | tiles book X, series Y, book Z: one `ul.grid`, titles X, Y, Z, no `h2` | series drawn first |
  | `draws Series then Books, each in the order given, apart` | same tiles, `seriesAndBooks: 'apart'`: two sections named "Series" and "Books" in that order, holding Y, and X then Z | the sections swapped; Books reordered |
  | `draws no section for a kind with no tile, apart` | books only: one section, "Books"; no "Series" heading | an empty Series section drawn |
  | `loads covers at once by the order drawn, across both sections, apart` | with as many series as the first screen holds, the first book's image is lazy; with one series, eager | the count restarted per section |
  | `an unreadable book keeps its cover, its words and its i, and no link` | the opening edition with a file missing: no reader link, "files missing — cannot be opened", the cover, `i` named "details for A Lamp Alone" | a link kept; the `i` dropped |
  | `opens a book's panel on its i, inside its tile, from one read of its work` | `button` mode: `.tile-panel` inside the book's `li`, `library.work` called once with its slug | no panel; the read repeated on a second press |
  | `opens a book's panel on select, for focus and for the pointer, and draws no i` | `on-select` mode | the `i` drawn; the panel only on focus |
  | `draws no i and opens no panel with the panel off` | `off` mode, the corner ↓ drawn for an account that may download | a panel on select |

  Browser (`SeriesGrid.browser.test.tsx`, on a library page's grid in real layout, shaped like `Series.panel.browser.test.tsx`' cases of the same names): `a book's panel opens over the rows below, under its tile, and moves no tile`; `a book's panel lies back from its tile's right edge in the row's last column at 1280 px`. Watched failing against `.grid` left out of the panel's rules.
- [ ] **Step 2: Red** (whole `jsdom`, then `browser`) into `$EV/t4-red-*.log`.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Green:** `node`, `jsdom`, `browser` whole (`Library.test.tsx`' unfiled-work cases, `back.browser.test.tsx`' unfiled volume opened from the grid and the `keptPage` tests green unchanged); each mutation watched red (`$EV/t4-mutations.md`); typecheck; coverage floor; `classNames.test.ts`.
- [ ] **Step 5: Commit.** "web: the library grid draws books as covers with a volume's panel, and series as stacks, together or apart"

### Task 5: The library page: chips, sort and search over books, and the choice in View

**Files:**
- Modify: `web/src/Library.tsx`
- Test: `web/tests/Library.test.tsx` (beside the chip tests, the Added test, the View panel's, and the Continue panel's)

**Interfaces:**
- Consumes: Task 2's `tilesOf`, `tileMatchesChip`, `sortedTiles`; Task 4's `SeriesGrid`.
- Produces: the grid's tiles `sortedTiles(tilesOf(gridData).filter((t) => tileMatchesChip(t, chip)), sort)`, memoized on the answer, the chip and the sort (it is `SeriesGrid`' `laidFor`); the empty state drawn when no tile is left, `filtered` as today. The hits' tiles `sortedTiles(tilesOf(hits), 'title')`, memoized on the hits (D5). `LIBRARY_VIEW` ends `'coverSize', 'seriesAndBooks'`.

- [ ] **Step 1: Write the failing tests.**

  | Test | Asserts | Watched failing against |
  | --- | --- | --- |
  | `the multi-edition chip keeps a book with a second edition and drops one with one` | titles drawn under Multi-edition | today's series-only filter, books always drawn |
  | `the unread chip keeps a book not started and drops one started` | titles drawn under Unread | the same |
  | `Added puts a book among the series by the newest work each holds` | titles in D2's order | books left after the series |
  | `title order puts books among the series, together` | default preferences: one list in title order | books left after the series |
  | `apart, the grid draws Series then Books, each in the page's sort` | under Added: each section's titles newest first | a section left in the answer's order |
  | `apart leaves out a section a chip empties, and draws the no-match state when both are empty` | Unread with every book started: no "Books" section; with every tile started: the no-match empty state, no `h2` of either | the empty state asked of the series alone |
  | `a search draws its hits in title order, books among series, together, and in two sections apart` | hits series "Bone" and book "Akira": Akira, Bone; apart: Bone under Series, Akira under Books | the hits left in the answer's order |
  | `a book's panel and a Continue card's are never drawn together` | `button` mode: a Continue card's panel open, then a book's `i` pressed: one `.tile-panel` in the page, inside the book's tile | (pin; watched red with the Continue panel's close on focus outside disabled) |
  | `reads the grid again after a title saved in a book's panel, and the tile draws the new title` | as the Continue panel's case of that shape does for home | the grid not read again |
  | `holds Continue strip, Back from reading, Panel, Cover size, Series and books and Reset, in sentence case` (the existing View case, renamed) | that order; Series and books offers Together and Apart, Together chosen | the key left out of `LIBRARY_VIEW` |
  | `choosing Apart in View draws the grid in two sections and keeps the choice` | after the change: the two sections; the stored browse preferences (`web/tests/support/homePage.tsx`'s `storedBrowse`) hold `seriesAndBooks: 'apart'` | the choice not read by the grid |

- [ ] **Step 2: Red** (whole `jsdom`) into `$EV/t5-red.log`.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Green:** `node`, `jsdom`, `browser` whole; each mutation watched red (`$EV/t5-mutations.md`); typecheck; coverage floor.
- [ ] **Step 5: Commit.** "web: the library page's chips, sort and search reach books, and View offers Series and books"

### Task 6: The prototype, with the owner (controller)

Not an implementer task. Built and reviewed before it: Tasks 1 to 5. `$SP` is the controller session's scratchpad; `$EB` is `/home/davey/temp/ebook-check/scratch-dbs`. The recipe is the project's (memory `taiyaku-ui-work-prototype-on-a-live-server`), adapted. Until PR 2 the scan makes no book standalone, so the controller makes some by hand in a copy.

- [ ] **Step 1: Copies, never the originals.** `ss -lptn 'sport = :4399'` and `fuser` on `$EB/clean.db` and on `/home/davey/temp/manga-test/library.db`: no process holds either. `touch $SP/proto-books/marker`. The ebook copy: `sqlite3 $EB/clean.db ".backup '$SP/proto-books/books.db'"`. The manga copy: `sha256sum` and `stat` `/home/davey/temp/manga-test/library.db` and its `-wal` and `-shm`, then `cp` the three to `$SP/proto-books/manga.db*` (never open the original).
- [ ] **Step 2: Pause every directory** in each copy before the branch's server opens it: `UPDATE root SET paused_at = datetime('now')`, so no scan or watch probe touches `/home/davey/temp/manga-test` or `/home/davey/temp/ebook-check/Books`.
- [ ] **Step 3: Standalone books in the ebook copy.** Set `series_id = NULL` on each work the design's shape rule makes standalone: no volume, and each of its members' files in a directory that holds exactly one book file the scan admitted (its `scan_entry` rows of a readable book format directly in that directory). Record the count, and compare it with a `find` over `/home/davey/temp/ebook-check/Books` for directories holding exactly one `.epub`; name each difference in `$SP/proto-books/rounds.md`. Per-series work counts before and after: only series whose directory held one unnumbered book lose works.
- [ ] **Step 4: The branch's build.** `cargo build --release -p taiyaku-cli` in `$W` (its own target), the binary copied to `$SP/proto-books/bin/`; `pnpm -C $W/web exec vite build --outDir $SP/proto-books/dist --emptyOutDir`; `printf 'pw\npw\n' | … library user password local --db …` on each copy.
- [ ] **Step 5: Serve,** the controller and never a subagent, one copy at a time on 127.0.0.1:4399 (another port if taken), the flags from `serve`'s usage line: `--db`, `--cache $SP/proto-books/cache-<copy>`, `--web $SP/proto-books/dist`, the address, `--insecure-cookies`. The ebook copy shows books beside series; the manga copy, a real grid of series as stacks.
- [ ] **Step 6: The rounds.** Tell the owner the URL and what to look at: Together and Apart (View → Series and books), the stack, a book's line, a book's cover opening the reader and its `i`, the chips and Added over books, a search for a book's title, phone size; and what will not change in this PR (which works are books: the scan's, PR 2). One thing a round, rebuilt into the same `dist`, which the owner reloads. To settle: the stack's drawing, Apart's headings, the book's line, anything else the owner asks within this PR's scope; an ask outside it becomes an open row from O709 on. Each round's ask and change in `rounds.md`.
- [ ] **Step 7: The approved look lands as its own commit,** "web: the library page's tiles as the owner approved them on the prototype", holding the prototype's changes alone. Then Task 7.
- [ ] **Step 8: Clean up.** Kill the server by its PID (`ss -lptn`, `/proc/<pid>/exe`) and check the port again. `find /home/davey/temp/manga-test /home/davey/temp/ebook-check/Books -newer $SP/proto-books/marker` prints nothing, and the manga library's three files' digests are unchanged. Copy `rounds.md` to `$EV/prototype/`, then delete `$SP/proto-books` by its literal path in a call of its own.

### Task 7: Tests that hold the approved look

**Files:**
- Modify: `web/tests/SeriesGrid.browser.test.tsx`; `SeriesGrid.test.tsx` where the approved commit moved an anchor; any `web/src` fix the tests force

**Interfaces:**
- Consumes: the approved commit, whose diff is the list of what to hold.

- [ ] **Step 1: List what the approved commit adds,** each declaration and behaviour, in `$EV/t7-held.md`.
- [ ] **Step 2: Write the browser tests,** in real layout:
  - `a series tile draws its stack and a book tile none`: the stack's computed drawing as approved, on the series' box only.
  - `the stack moves nothing: a series and a book in one row share the cover's box and the title's top`, at the default cover size and at both ends of the slider.
  - `apart, each heading sits above its section's first row, and Books starts below Series' last row`.
  - `at phone size the tiles, the stack and the headings stay inside the column`: the page area has no sideways overflow.
  - One case per entry of Step 1, each watched red against that declaration deleted or set to its nearest wrong value.
- [ ] **Step 3: The built app.** A `vite build`, and one browser check that the built CSS draws the stack as the dev build does (O218: the production CSS differs).
- [ ] **Step 4: Run** the browser project alone (no other lane running it), then `node` and `jsdom` with coverage, typecheck and the coverage floor.
- [ ] **Step 5: Commit.** "web: tests hold the library page's approved tiles". Report what the tests corrected in the prototype, for the owner.

### Task 8: The docs

**Files:** `docs/status.md`, `docs/notes.md`

**Inputs from the controller:** `$EV/prototype/rounds.md`, the approved commit, and the open-items numbers (O701 to O708, and any from O709 on that Tasks 1 to 7 found).

- [ ] **Step 1: `docs/notes.md`,** a section "Books with no series, PR 1: the library page", dated by the Pacific day: what the page draws now; D1 to D10 in a line each; the prototype's rounds (each ask and change, what was approved); the copies served and what Task 6 checked on them. Only figures Task 6 recorded.
- [ ] **Step 2: `docs/status.md`, "What is built":** rewrite the passages on the library grid's unfiled works and `SeriesGrid.tsx` (find them with `rg -n 'SeriesGrid|unfiled' docs/status.md` inside that section) for books drawn as covers, series as stacks, Together and Apart, the chips, the sort and search over books, and `unread` on every work. The Rust test count at both of its sites, from the gate's JUnit (`scripts/status-test-count.mjs` checks it); the web `node` and `jsdom` counts from whole-project runs, and the browser count, each measured, never added.
- [ ] **Step 3: Open and close O701** in one row (`[x]`, closed by the PR that opened it): the library page draws works in no series as books beside series, in the Global Constraints' words; the decisions; the tests; the owner's approval on the prototype. Its prose bullet in this PR's paragraph.
- [ ] **Step 4: Open O702 to O708** (`[ ]`, asked for by the owner on 2026-12-02, "Not built."), worded from the "UI follow-ups" list of `/home/davey/.config/.claude/projects/-home-davey-projects-taiyaku/memory/taiyaku-ebook-library.md`, each naming code by symbol:
  - **O702** (item 1): whether a grid shows a whole title is a setting; by default a long title is cut with an ellipsis, as Komga does.
  - **O703** (item 2): where a grid's tiles vary in height, each row's count line ("N volumes", and now a book's line) sits aligned across the row.
  - **O704** (item 3): collections, as Plex has them: a collection gathers several series, and can hide them inside it.
  - **O705** (item 3b): a collection can span libraries, such as a light novel series and the manga of the same story.
  - **O706** (item 4): a checkbox's whole label is its click target, not the box alone: Match editions by page content (`LibraryPage.tsx`'s `MATCH_WORDS`) and Don't scan yet (`libraries.ts`'s `SCAN_OFF_WORDS`, in `NewLibrary.tsx` and `LibraryPage.tsx`). The owner recalls asking before; no earlier record was found.
  - **O707** (item 5): changing a directory's scan schedule radio shifts the settings below it; rework the form so less is hidden and shown and nothing moves (the owner's standing no-shift preference), tried on a live prototype when built.
  - **O708** (item 6): the scan schedule's Every offers days as a unit (`RootRow.tsx`'s `UNIT_SECS` holds minutes and hours; a day is drawn as 24 hours).
  
  Their bullets follow a paragraph "**The PR that opens and closes O701 and opens O702 to O708**", as the paragraph for O678 to O681 introduces its bullets.
- [ ] **Step 5: The open-items ritual,** five edits for each number: the count word at the head of "Open items"; the "are now closed — … — leaving" sentence (O701 joins its list; its closed and leaving words re-derived); the row (exactly six `|`, a `|` inside a code span escaped); the prose bullet; and "What remains" (its count word can wrap: `rg -n -A1 '^What remains:' docs/status.md`). Counts are re-derived from the table, never by adding: `command grep -c '^| O[0-9]' docs/status.md` against the head's word, `command grep -c '^| O[0-9]* | \[x\]' docs/status.md` against the closed word, before and after. Each new number grepped bare across `docs/` and `web/src`.
- [ ] **Step 6: Every figure written is checked** against its log; the pairs go in `$EV/t8-figures.md`.
- [ ] **Step 7: The gate,** as Finishing runs it, into `$EV/gate-t8.log`; its exit line and its `all green` line quoted.
- [ ] **Step 8: Commit.** "docs: books beside series on the library page; opens and closes O701, opens O702 to O708"

### Finishing (controller)

- [ ] **The whole-branch review** of `origin/main..HEAD`, on the most capable model, with the design and this plan in hand: mutations of its own, different from the implementers', and a section "where I disagree with a per-task review or the ledger". Fixes go back to the implementer that wrote the task; a substantial fix round gets a review of the fixes. The owner is told what it found before the PR opens.
- [ ] **The full gate,** from a detached REPL shell command, never from an agent: `env -C $W env -u TAIYAKU_CORPUS NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8 CARGO_TARGET_DIR=$W/target scripts/check-all.sh >| $EV/gate-final.log 2>&1; echo "exit=$?" >> $EV/gate-final.log`. Read the exit line, the `all green` line and any `NOT MEASURED`; never through `tail`. Where its log shows no browser-project run, run that project whole into `$EV/browser-final.log`.
- [ ] **The mutation sweep,** one at a time on the machine: `env -C $W flock /run/user/1000/taiyaku-mutants.lock sh -c 'while pgrep -x cargo-mutants >/dev/null; do sleep 30; done; exec scripts/mutants.sh --since main' >| $EV/mutants.log 2>&1`. Then no `ERROR` or `Worker thread failed` in it and a `mutants tested` line; `outcomes.json` read for `works_of` and `work_json`, `unviable.txt` against them. The plumbing defects the tool cannot make (the key renamed, the key left out) hand-applied and watched red. Each survivor closed with a test, or recorded `accepted` or `UNTRIAGED:`, with a dated row in `docs/mutants-baseline.md`' run log. Afterwards `ps -eo pid,etime,args | rg mutants-scratch`, and kill what is left by PID.
- [ ] **Real libraries before merge** (main's CI deploys to the NAS): if any commit after Task 6 changed what the page draws, the controller serves both copies again by Task 6's recipe and looks at each arrangement.
- [ ] **The claim check** over `docs/notes.md`, `docs/status.md` and the PR body: every figure against its log, the open-items sweep, the bare O-numbers.
- [ ] **The PR, on the owner's word.** Kept current by `git rebase origin/main`, never a merge (range-diff, tree check, gate, push with lease). Opened through the gitea MCP. Title: **Books beside series (opens and closes O701; opens O702–O708)**, sixty characters, inside the sixty-five a title plus ` (#N)` may take; checked with `PR_TITLE=… PR_NUMBER=<n> node scripts/forge-commit-message.mjs title` once the number is known. The body one line per paragraph, no commit list, no attribution: what the library page draws now; what the NAS sees after the merge (series drawn as stacks, the View choice; a book tile only for a work in no series, which until PR 2 is a hand-imported one); O701 to O708.
