# Reader Streaming, Part 1 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A reader's first open gets faster with nothing visible changed: no whole-document restyle from `:has()`, a comic's first view requested ahead of fetch-ahead, and new figures, main against the branch, that decide part 2.

**Architecture:** Seven CSS rules whose `:has()` makes Chromium restyle the whole document on every DOM insertion are rewritten on data attributes the drawing component already knows (one, the settings focus rule, keeps its `:has()` with a typed subject). Two guards keep the costly shape out: a static selector check in the `node` project (CI runs it) and a Chromium trace check in the `browser` project (only a local run covers it). The comic reader's fetch-ahead effect waits for a once-per-mount signal that the images of the first view have loaded or failed. No Rust changes, so the recon's release server serves both builds in the A/B.

**Tech Stack:** TypeScript/React client in `web/`, plain CSS, vitest 4.1.10 (`node`, `jsdom`, `browser` projects), biome, Playwright 1.62.1 with HeadlessChrome 151.0.7922.34 (the recon's driver).

**Spec:** [docs/superpowers/specs/2026-12-06-reader-streaming-part-1-design.md](../specs/2026-12-06-reader-streaming-part-1-design.md). Recon (main checkout, git-ignored): `/home/davey/projects/taiyaku/.superpowers/sdd/2026-12-06-reader-streaming/recon-measure.md` and `recon-book-map.md`. Ledger: `progress.md` beside them.

## Global Constraints

- **Nothing visible changes** (spec, anti-goals): no style, layout, page number or kept place moves. Every CSS replacement below keeps the original's specificity: an attribute selector (0,1,0) stands where a `:has(<one class>)` (0,1,0) stood, and `:where()` adds none.
- **No slower page turns:** `prefetchModule.defaults` stays `{ enabled: true, ahead: 1, behind: 1, maxConcurrent: 3 }`; fetch-ahead stays a plain `new Image()` with `fetchPriority = 'low'` on `prefetchQueue`, at the cells' exact URL (O110; `docs/notes.md` "Why page turns were slow", ~8010–8090).
- **No hold before a reader draws:** nothing added may delay the first page's request or a book's draw. `onDrawn` keeps its meaning (the first page image loaded), and Task 5 adds a separate signal rather than changing it.
- **No Rust changes:** `git diff --stat main...HEAD -- crates` stays empty.
- **Worktree:** `/home/davey/projects/taiyaku/.claude/worktrees/reader-streaming`, branch `reader-streaming`. `web/node_modules` is copied (`cp -a`) from the main checkout, never symlinked. `crates/taiyaku-wasm/pkg` (git-ignored) is copied from `/home/davey/temp/reader-streaming/wasm-pkg-recon/`, whose `taiyaku_wasm_bg.wasm` has sha256 `f93c337f…`, the same file as the recon's built `dist`. From `web/`, call `./node_modules/.bin/vitest`, `./node_modules/.bin/tsc -b`, `./node_modules/.bin/biome` and `./node_modules/.bin/vite` directly, never `pnpm exec`.
- **Test projects** are chosen by file name (`web/vite.config.ts`): `tests/**/*.test.ts` is `node`, `tests/**/*.test.tsx` is `jsdom`, `tests/**/*.browser.test.tsx` is `browser` (Chromium; WebKit and Firefox take only `*.spread.browser.test.tsx`). Component tests use `mount()` and `act()` from `tests/support`, with plain `async`/`await` and never a `.then()` off `act`. Run vitest with `--reporter=default`. A browser-project probe throws its JSON, because a passing test's console output is dropped.
- **Every new or changed test is watched failing** with its defect hand-applied, one defect at a time. Report the failure message, revert, and show the revert with `git diff`. A rule removed two at a time proves nothing about either rule.
- **Shell:** the Bash tool runs zsh with noclobber, so start a log with `>|`. Kill by PID only, and check a server by its port (`curl -s -m 2 -o /dev/null -w '%{http_code}' …`), since `pgrep -f` matches its own shell. Long runs go into a log file, and you read the summary lines from it.
- **Load:** other sessions run cargo and vitest on this machine. Read `/proc/loadavg` before you treat a browser failure as a defect. The known load-only reds are listed in the memory "Browser gate: Chromium crash" (Filmstrip's Tab cases, reseat's chip-filter snap, bookCharacters' touch card, bookPlace timeouts, a renderer crash, App's `vi.mock` not taken). Rerun the whole project at lower load, and judge the result against main.
- **Files:** scratch goes in the session scratchpad, large evidence in `/home/davey/temp/reader-streaming/`. Nothing goes in `$HOME`, and no scratch is left in the tree. Screenshots and probe patches are never committed.
- **Comments say why** (project CLAUDE.md). A comment may point at the notes section this branch adds, titled exactly `## Reader streaming, part 1 (2026-12-06)`. Task 6 writes that section.
- **Commits** are made by path, with no amend and no push. Notes cite no branch SHAs.

## Pre-flight (done by the planner; tasks rely on it)

**Rulings a task must keep** (`docs/status.md` open and closed rows, `docs/notes.md`, specs):

| Ruling | Source | Kept by |
| --- | --- | --- |
| Fetch-ahead warms the cell's exact URL, `?w=` and `?v=` included. Three `App.test.tsx` tests (turn, resize, zoom) and a version test require the drawn URL to be warmed before the keypress | O110 (closed) | Task 5: the URL code is untouched, and those tests only gain a "first view drawn" step |
| Window `ahead: 1, behind: 1, maxConcurrent: 3`, plain `new Image()`. A wider window evicts decoded bitmaps | notes ~8010–8090 | Task 5 (defaults untouched) |
| Prefetch `fetchPriority` is `low`, and a turn's decode is `high` | Track #1 (#366); `App.test.tsx` "warms at low priority…" | Task 5 |
| Help ends both readers' readout rows under `(any-pointer: fine)`, and a touch screen alone draws none. The book's row buttons keep to one line, and the row scrolls sideways where they do not fit. The row's text gives way to Help | O425 (closed). Its *Where* names `.reader-readout:has(> .reader-button)` | Task 1; Task 7 renames the site |
| A readout that fits is whole and centred, and a long one ends in "…" inside the padding | O141 (closed) | Task 1 (screenshots, `Chrome.browser.test.tsx` "O141") |
| Help takes a press on its whole box (`position: relative`, no `z-index`) | O432 (closed) | Task 1 (`.reader-help` rules untouched) |
| A control under a callout keeps focus. Its ring is drawn on the callout, and the control's own ring is hidden | config-grouping spec 2026-10-20 (line 346); the owner's rulings of 2026-10-26 quoted in `settings.css` | Task 2 |
| "Reading directories…" is said after 400 ms (`slow`, not `aria-busy`'s `reading`), and only then is the listing being left muted | config-grouping spec (line 393); `admin.css` comment; `admin-config.css.test.ts` "dims the listing being left once the read is slow" | Task 2 |
| "Look up words" wraps at phone width | O368 (open) | Not touched |
| Single-flight trigger: "a client issuing concurrent requests for one key (… prefetch)" | O9 (open) | The hold adds no same-key concurrency (the window excludes the group on screen), so there is nothing to do |

No row or note was found on the order or timing of fetch-ahead at open. The pattern `prefetch.{0,80}(first page|at open|opens|first view|drawn)` over status, notes and specs matched only O110. O111 (closed) is the server's generation permit and does not constrain the client.

**What the planner ran** (2026-12-06 ~05:53–06:08Z; the 1-minute load was 13.5–22.5 where it was read, and it was not read for the trace run; scripts and outputs are in `/home/davey/temp/reader-streaming/evidence/has-spike{4,5,6}.mjs` and `*-out.json`):

- A synthetic open used the recon's built stylesheet (`dist/assets/theme-DWpN0OWV.css`, 41 `:has()` rules) with 12,000 `<p>` × 4 `<span>` (60,012 elements) in `.reader-route .book-text`, timed as the median of 5 forced changes. With the sheet as at eab6fdee, a `div` appended to `body` took 138–154 ms. With the seven removed it took 1.3–1.8 ms. With each one of the seven kept alone (the other six removed) it took 138–175 ms. With all of the replacements below in place of the seven it took 1.7 ms. With every other `:has()` removed, four of the seven (reader.css 470, 874, 880, 886) cost nothing alone, so their cost depends on the rest of the sheet. That is why the guard holds the shape whatever else is in the sheet.
- A CDP trace of the same page, taking the largest `UpdateLayoutTree` `args.elementCount` per change, read 60,020 for a `p`, a `div` and a title write with the sheet as at eab6fdee and with reader.css 880 kept alone. With the seven removed it read 11–20, and with every `:has()` removed it read 0–1.
- A prototype of the guard's shape, run over the 10 `.css` files under `web/src` at the worktree's HEAD, flagged exactly the seven selectors in the table below and nothing else.
- In the recon's `traces/wp-prof-1.json` (War and Peace, main), three `UpdateLayoutTree` events cover the whole document: 62,957, 63,014 and 63,015 elements at −845, −267 and +109 ms from `tk:drawn`. The third is scheduled at +108.5 ms, right after seven `slotchange` events (+107.8) and three image `load`s (+77.8 to +78.1). No invalidation trace of that window exists, so its cause is a lead, not a finding.

## Decisions

**Goal 1: the seven rules.** All seven put a universal-only compound after a `:has()` compound.

| Rule at eab6fdee | What it styles | Replacement selector | What sets the state |
| --- | --- | --- | --- |
| `settings.css:452` `section:has(.callout[data-over-focus], .linked[data-over-focus]) :focus-visible` | It hides a focused control's own ring where a callout or link line lies over the focus | `section:has(.callout[data-over-focus], .linked[data-over-focus]) :where(a, button, input, select, textarea, summary, [tabindex]):focus-visible` | Nothing new. The state lives in a descendant (`Callout.tsx`, `LibraryPage.tsx`'s `.linked`) and the ring on any focused control in any ancestor `section`, so a typed subject is used rather than writing to an ancestor from a child. The list names every focusable kind `web/src` renders: `rg` finds `details`/`summary` and no `iframe`, `audio`, `video`, `area` or `contenteditable` |
| `admin.css:1564` `.dir-browser:has(> .reading) > :not(.reading)` | It mutes the listing being left during a slow read | `.dir-browser[data-slow] > :not(.reading)` | `DirPicker.tsx`'s `browserEl` sets `data-slow` exactly when it draws `<p className="reading">` (`slow`) |
| `reader.css:470` (in `@media (any-pointer: fine)`) `.reader-readout:has(> .reader-help) > :first-child` | The first item's start margin is `auto` | `.reader-readout[data-help] > :first-child` | `data-help` is set exactly when the row draws `.reader-help`: by `Chrome.tsx` when `onHelp`, and by `BookReader.tsx` when `helpOn` |
| `reader.css:874` `.reader-readout:has(> .reader-button) > :first-child` | The book row's first button's start margin is `auto` | `.reader-readout[data-buttons] > :first-child` | `BookReader.tsx`'s row sets `data-buttons` always, because its row always holds Contents, Search and Look up words. `Chrome.tsx`'s row never sets it |
| `reader.css:880` `… > :nth-last-child(1 of :not(.reader-help))` | The last item but Help closes the centring | `.reader-readout[data-buttons] > :nth-last-child(1 of :not(.reader-help))` | as above |
| `reader.css:886` (fine) `… > :nth-last-child(1 of :not(.reader-help)):has(+ .reader-help)` | That item's end margin is 0 when Help follows | `.reader-readout[data-buttons] > :nth-last-child(1 of :not(.reader-help)):has(+ .reader-help)` | As above. Its remaining `:has()` is in the subject compound, a shape the guard allows and the spike measured as cheap |
| `reader.css:896` `.reader-readout:has(> .reader-button) :focus-visible` | The ring is drawn inside the book row | `.reader-readout[data-buttons] :focus-visible` | as above |

`reader.css:868` and `:892` (`.reader-readout:has(> .reader-button)` as the subject, and its `::-webkit-scrollbar`) are not costly. They move to `[data-buttons]` too, so the state has one name.

**The guard's shape** (Task 3): a selector is costly when a compound before its subject contains `:has(` and its subject compound names no type, class, id or attribute outside `:not()`, `:has()` and the `:nth-*()` pseudo-classes. An `:is()` or `:where()` counts as naming one only if every one of its arguments' subjects does.

**The recalc about 90 ms after the draw** (Task 4) is traced on the branch. If it is gone, that is recorded. If it remains and its invalidation names `:has()`, it is fixed the way Task 1 fixes the seven, and the guard's shape grows to cover it. If it remains for another cause (a font arriving, an image load, a `slotchange`), it is not fixed in part 1, because the fix could be visible. It is recorded and gets a row.

**Goal 2: where fetch-ahead starts and what releases it.** It starts in `App.tsx`'s prefetch effect (~1502–1592). On a cold open that effect runs in the same commit that first draws the page cells, so the window's pages are requested together with the first view (recon: 20, 21, 18, 19 and 22 all at 410 ms). The release is a new signal, `whenViewSettled`, which fires once every `<img>` in `.page-area` has loaded or failed. It fires at once where there is none, or where each is already `complete`. `App` keeps a once-per-mount `viewSettled` state, set from an effect beside `toldDrawn`'s (~1739–1764). In `scroll` mode `viewSettled` is set at once, because `prefetchTargets` warms nothing there, and lazy pages would never all load. The prefetch effect returns early until `viewSettled`, and lists it in its dependencies. A failed first page releases the hold too, so a broken page does not stop fetch-ahead for good.

**Goal 3: no, it is not a task.** The first page's address cannot be known without the wasm module, cheaply:
- `pageUrl` takes a page index, not a slot (`App.tsx` ~2321: "they diverge from the first joined spread onward"). The index comes from `resolver.slotAt`, a wasm call.
- Its `?v=` is the core's `memberPage` (`assetVersion.ts`: "never worked out here from page counts: a version spelt differently names no bytes"). `getProgress` answers the slot alone (`api.ts`'s `StoredProgress.at`: "Sent, never read back").
- `restore` checks the slot against `resolver.slotCount`.
- The facing page comes from `groups` over `allSlots`, `alignedBreaksCached` (a wasm call per hub slot), `resolver.credits` and the reader's regroup breaks.
- An address built any other way is a different cache entry, so the page would be fetched twice.
- What it could save on the phone-like link lies between the wasm's lag behind the sidecar and progress and the time from them to the page request: done at 386 against 353 ms (recon §3), against a page request sent at 410. Task 6 writes this into the notes.

**Rows** (Task 7; the controller picks the O-numbers). Two rows open and close in this PR: the whole-document restyle from the seven `:has()` rules, and a comic's first view sharing the link with fetch-ahead. A third row opens only if Task 4 finds a cause other than `:has()`. Goal 3 gets no row (its reason goes in the notes). No existing row closes. O425's *Where* cell is renamed.

## Review Focus

1. **A comic opened in scroll mode, then switched to one or two pages:** fetch-ahead must start, even though scroll's lazy pages never all load. Task 5's test "opened in scroll mode, then two pages, warms around the page".
2. **A first page that fails to load** (a 404, a broken entry): fetch-ahead still starts once the view has settled. Task 5's `whenViewSettled` test "an error counts as settled".
3. **A turn made before the first view has drawn** (the spec's accepted trade-off): fetch-ahead must start once what is then on screen has drawn, and must not hang. Task 5's test "a turn before the first view draws warms once the view on screen has drawn".
4. **A reopened comic whose pages come from the memory cache:** the images are `complete` before the effect subscribes, so there is no wait. Task 5's `whenViewSettled` test "settles at once where every image is complete".
5. **The book's readout row under a coarse pointer, with Help on** (the button in the DOM but `display: none`) **and with Help off, at a phone's width:** margins and sideways scroll exactly as before. Task 1's screenshot states R3–R6 and the existing O425 tests.

---

## File Structure

| File | Responsibility |
| --- | --- |
| `web/src/styles/reader.css`, `settings.css`, `admin.css` | The seven rules (and reader.css 868/892) on attributes or a typed subject |
| `web/src/Chrome.tsx`, `BookReader.tsx`, `DirPicker.tsx` | Set `data-help`, `data-buttons` and `data-slow` on the element whose state the old `:has()` read |
| `web/tests/styles/hasRestyle.css.test.ts` (new, `node`) | Static guard: no stylesheet under `src/` holds the costly shape |
| `web/tests/restyle.browser.test.tsx` (new, `browser`) | Chromium guard: an insertion into a 60,000-element open restyles a handful of elements, not the document |
| `web/src/firstView.ts` (new) | `whenViewSettled`: the once-only "every image of this view has loaded or failed" signal |
| `web/src/App.tsx` | The prefetch effect waits for `viewSettled` |
| `docs/notes.md`, `docs/status.md` | The section `## Reader streaming, part 1 (2026-12-06)`, the rows and counts |

---

### Task 1: The readout rules on `data-help` and `data-buttons`, pixels unchanged

**Files:**
- Modify: `web/src/styles/reader.css:466-472` (the `@media (any-pointer: fine)` block holding 470) and `:856-898` (868–896 and their comments)
- Modify: `web/src/Chrome.tsx:670` (the readout row `div`), `web/src/BookReader.tsx:2681` (the readout row `div`)
- Test: `web/tests/Chrome.test.tsx`, `web/tests/BookReader.test.tsx` (new cases)
- Throwaway, never committed: `/home/davey/temp/reader-streaming/shots/shots.patch` and the PNGs under `/home/davey/temp/reader-streaming/shots/{before,control,after}/`

**Interfaces:**
- Produces: `data-help` (present, value `''`) on both readers' `.reader-readout` exactly when it holds `.reader-help`; `data-buttons` on `BookReader`'s `.reader-readout` always and on `Chrome`'s never. Task 3's table uses the four reader.css replacement selectors from the Decisions table, character for character.

- [ ] **Step 0: Set up the worktree.** Copy `web/node_modules` (`cp -a`) and `crates/taiyaku-wasm/pkg` (from `wasm-pkg-recon`). Check that `git status --porcelain` is empty. Then run `./node_modules/.bin/vitest run --project node --project jsdom --reporter=default` once from `web/` and record its pass counts in the ledger as the baseline.
- [ ] **Step 1: Screenshot every affected state, before any change.** Write one throwaway patch that adds `page.screenshot({ element, path })` (from `vitest/browser`) inside existing browser tests, at the moment each one draws a state. Cover these states:
  - Comic row (`Chrome.browser.test.tsx`): **R1** Help drawn beside a short readout (the "stands at the row's end…" case), **R2** a touch screen alone, Help not drawn (the case under `any-pointer: coarse`).
  - Book row (`bookRow.scrollbars.browser.test.tsx`, `bookTaps.browser.test.tsx` or `App.browser.test.tsx`, whichever draws it): **R3** fine pointer with Help on at 1280 px, **R4** with Help off, **R5** overflowing at 390 px, **R6** coarse pointer with Help on at 390 px, **R7** a row button with keyboard focus.
  - **S1** a held button under `PasswordsDiffer`'s callout with keyboard focus (`heldFocus.browser.test.tsx`, ~648). **S2** the link line over focus (`Config.browser.test.tsx`, ~5330–5384). **S3** a focused control in a section with no callout. **D1** the directory browser in "a slow read" (`Config.browser.test.tsx`, ~1746). **D2** a read that is not yet slow.

  Where no existing test draws a state (R7 is likely to be one), the patch adds the step that does. Save the patch (`git diff -- web/tests >| …/shots.patch`), run the files, and move the PNGs to `before/`. Run them again into `control/`. Then `compare -metric AE before/X.png control/X.png null:` must print `0` for every X; until it does, make the shot stable (a caret, an animation) and redo both. Revert with `git apply -R`.
- [ ] **Step 2: Write the failing jsdom tests.** In `Chrome.test.tsx`: with `onHelp` the row has `data-help`, without it the row has none, and in both cases the row has no `data-buttons`. In `BookReader.test.tsx`: the row has `data-buttons`, and has `data-help` with the help module on and none with it off. Assert per row together with whether `.reader-help` is drawn, for example `expect([row.hasAttribute('data-help'), !!row.querySelector('.reader-help')]).toEqual([true, true])`. Run `./node_modules/.bin/vitest run --project jsdom tests/Chrome.test.tsx tests/BookReader.test.tsx --reporter=default`. Expected: the new cases FAIL.
- [ ] **Step 3: Set the attributes.** Write `data-help={… ? '' : undefined}` and `data-buttons=""`, in the shape `Callout.tsx` uses for `data-over-focus`, with one comment saying why the row carries them (reader.css keys on them, because a `:has()` there restyles the whole document on every insertion; point at the notes section). Run the Step 2 command again. Expected: PASS.
- [ ] **Step 4: Rewrite reader.css 470, 868, 874, 880, 886, 892 and 896** to the Decisions table's selectors. Keep every declaration, every `@media` wrapper and the order. Rewrite the comments so they say why.
- [ ] **Step 5: Watch an existing test catch each rule's loss, one rule at a time.** For each of reader.css 470, 868, 874, 880, 886, 892 and 896, point that one rule's selector at an attribute nothing sets (`[data-help-off]`, `[data-buttons-off]`). Run `Chrome.browser.test.tsx`, `bookRow.scrollbars.browser.test.tsx` (the scrollbars-shown instance, which is the only one that sees 892), `bookTaps.browser.test.tsx` and `App.browser.test.tsx`, record which case fails, and revert. A rule whose loss turns nothing red gets one browser assertion, in the file that already draws its state. For example, the focused row button's `getComputedStyle(…).outlineOffset` is `'-2px'`, or the first child's `marginInlineStart` is non-zero only with Help drawn. Watch the new assertion fail with that rule's loss.
- [ ] **Step 6: Screenshots after.** Apply `shots.patch`, run the same files into `after/`, and revert the patch. `compare -metric AE before/X.png after/X.png null:` must print `0` for R1–R7, and S1–S3 and D1–D2 must still match too (this task does not touch them). Record each result in the ledger.
- [ ] **Step 7: Run the checks.** `./node_modules/.bin/tsc -b`, `./node_modules/.bin/biome check ./src ./tests`, `vitest run --project node --project jsdom --reporter=default`, and `vitest run --project browser` over the browser files named above. Expected: all pass, and `git status` shows only this task's files.
- [ ] **Step 8: Commit.** `git add web/src/styles/reader.css web/src/Chrome.tsx web/src/BookReader.tsx web/tests/Chrome.test.tsx web/tests/BookReader.test.tsx` plus any browser file Step 5 changed, then `git commit -m "Reader readout rows: key reader.css on data-help and data-buttons, not :has()"`.

### Task 2: The callout focus rule typed, and the slow read on `data-slow`

**Files:**
- Modify: `web/src/styles/settings.css:445-455` (the comment and rule)
- Modify: `web/src/styles/admin.css:1561-1566`
- Modify: `web/src/DirPicker.tsx:301-307` (`browserEl`'s `div.dir-browser`)
- Modify: `web/tests/styles/admin-config.css.test.ts:319-323` (the selector it reads)
- Test: `web/tests/DirPicker.test.tsx` (new cases)

**Interfaces:**
- Consumes: Task 1's `shots.patch` and its `before/` PNGs (S1–S3, D1–D2).
- Produces: `data-slow` on `.dir-browser` exactly when it holds `p.reading`, and the two replacement selectors from the Decisions table, character for character.

- [ ] **Step 1: Write the failing jsdom test** in `DirPicker.test.tsx`, beside its slow-read cases. Through one read, take three points: out but not yet slow, slow (the line drawn), and the listing landed. At each, assert `[browser.hasAttribute('data-slow'), !!browser.querySelector('p.reading')]`, expecting `[false,false]`, `[true,true]` and `[false,false]`. Run it. Expected: FAIL at the second point.
- [ ] **Step 2: Set `data-slow={slow ? '' : undefined}`** on `browserEl`'s `div`, not `reading`, because `aria-busy={reading}` is set from the first moment of the read. Run Step 1's test. Expected: PASS.
- [ ] **Step 3: Rewrite both rules** to the Decisions table's selectors, update `admin-config.css.test.ts`'s selector string, and make the comments say why. Run `vitest run --project node tests/styles/admin-config.css.test.ts --reporter=default`. Expected: PASS.
- [ ] **Step 4: Watch the existing tests catch each defect.**
  - (a) `data-slow` set from `reading` instead of `slow`: Step 1's test must fail.
  - (b) `data-slow` removed: find which browser case in `Config.browser.test.tsx` fails. If none does, add an assertion to the slow-read case that the listing's colour equals the `--muted` colour only once the line is drawn, and watch it fail.
  - (c) `button` dropped from the `:where()` list: `heldFocus.browser.test.tsx` or `Config.browser.test.tsx` should fail. If neither does, add an assertion that the held button under the callout has `outline-style: none` while the callout's text has the ring, and watch it fail.
  - Revert each defect after watching it.
- [ ] **Step 5: Screenshots after,** as in Task 1 Step 6: S1–S3 and D1–D2 `AE 0` against `before/`, R1–R7 still `0`. Record the results in the ledger.
- [ ] **Step 6: Run the checks** as in Task 1 Step 7, with `DirPicker.test.tsx`, `heldFocus.browser.test.tsx` and `Config.browser.test.tsx`.
- [ ] **Step 7: Commit** by path: `git commit -m "Callout focus and slow-read rules without a costly :has(): a typed subject and data-slow"`.

### Task 3: Two guards against the costly `:has()` shape

**Files:**
- Create: `web/tests/styles/hasRestyle.css.test.ts` (`node`)
- Create: `web/tests/restyle.browser.test.tsx` (`browser`, Chromium only by its name)

**Interfaces:**
- Consumes: `rules` and `selectors` from `web/tests/support/css.ts`, and the replacement selectors from Tasks 1 and 2.

- [ ] **Step 1: Write the static guard.**
  - Read every `.css` under `src/` with `import.meta.glob`, as `colourLiterals.test.ts` does (`{ base: '../../src', query: '?raw', import: 'default', eager: true }` from `tests/styles/`), and refuse an empty stylesheet.
  - A local `costlyHas(selector: string): boolean` implements the Decisions shape. Split compounds at top-level combinators, keeping parentheses together.
  - `it.each` table, flagged: the seven eab6fdee selectors verbatim, `section:has(.c) :where(a, :hover):focus-visible`, and `.a:has(.b) .c :focus-visible`.
  - `it.each` table, not flagged: `:root:has(.reader-route, .reader) body`, `.continue > ul > li:has(:focus-visible) > .panel-open`, `:has(> .callout)`, and the nine replacement selectors.
  - The sweep: `expect(costly).toEqual([])`, listing each offender as `file: selector`.
- [ ] **Step 2: Run it** (`vitest run --project node tests/styles/hasRestyle.css.test.ts --reporter=default`). Expected: PASS. Then put each of the seven old selectors back in its source file, one at a time. Expected: the sweep fails naming that file and selector. Revert each and confirm `git diff` is empty.
- [ ] **Step 3: Probe the trace route.** A throwaway case in `restyle.browser.test.tsx`:
  1. Start `cdp().send('Tracing.start', { transferMode: 'ReportEvents', traceConfig: { includedCategories: ['devtools.timeline'], excludedCategories: ['*'] } })`, with `cdp().on('Tracing.dataCollected', …)` collecting `value`.
  2. Make one change, forced by `document.body.offsetHeight`.
  3. Send `Tracing.end` and await `Tracing.tracingComplete`.
  4. Throw the `UpdateLayoutTree` events' `args.elementCount`s as JSON.

  The vitest 4.1.10 client relays CDP events to `cdp().emit` (`@vitest/browser/dist/client.js`'s `cdpEvent`); confirm that events arrive. If they do not, the fallback is a ratio in the same page: the change's forced style time against a forced whole-document restyle, made by a test-only class on `<html>` matched by `.probe-all * { --probe: 1 }`, required under 10%. Record which route was taken in the ledger.
- [ ] **Step 4: Write the browser guard** `it('restyles a handful of elements, not the document, when a 60,000-element open takes an insertion or a title')`.
  - Import `../src/index.css` and build `<div class="reader-route"><div class="book-text">` holding 12,000 `<p data-block>` × 4 `<span data-sentence>`.
  - For a `<p>` appended to `.book-text`, a `<div>` appended to `body` and a `document.title` write, the largest `elementCount` must be under 1% of `document.getElementsByTagName('*').length`.
  - Remove what it built.

  Run it alone with `-t` and with its file. Expected: PASS. The planner's spike read 11–20 against 60,012.
- [ ] **Step 5: Put each of the seven old rules back,** one at a time, in its source file. Run the browser guard each time. Expected: FAIL with a count near the DOM's size (the spike read 60,020). Record the seven counts in the ledger, revert, and confirm `git diff` is empty.
- [ ] **Step 6: Run the checks** (`tsc -b`, biome, `vitest run --project node --reporter=default`), then commit both files: `git commit -m "Guard the stylesheets against a :has() that restyles the whole document"`.

### Task 4: The whole-document recalc about 90 ms after a book's draw

**Files:** No product change is expected. If the cause is `:has()`, this task changes the rule's stylesheet, its component, and Task 3's table and shape.

- [ ] **Step 1: Build the branch's client:** from `web/`, run `./node_modules/.bin/vite build --sourcemap hidden --outDir /home/davey/temp/reader-streaming/dist-branch --emptyOutDir`. Check that `sha256sum dist-branch/assets/*.wasm` equals the recon dist's (`f93c337f…`). Main is the recon's `/home/davey/temp/reader-streaming/dist` (eab6fdee).
- [ ] **Step 2: Isolate.** Take a marker (`touch` a file in the scratchpad) and the sha256 and `stat` of `/home/davey/temp/manga-test/library.db`, `-shm` and `-wal`. Start `/home/davey/temp/reader-streaming/target/release/taiyaku serve --db /home/davey/temp/reader-streaming/serve.db --cache /home/davey/temp/reader-streaming/cache-1 --web <dist> --addr 127.0.0.1:4431 --insecure-cookies --log-requests /home/davey/temp/reader-streaming/logs/req-<n>.log` (the flags as `taiyaku serve`'s usage line spells them; the recon's warm cache, so the server is warm and the browser cold, as in the recon), and record the PID. Write the exact command in the ledger for Task 6.
- [ ] **Step 3: Trace War and Peace** with `/home/davey/temp/reader-streaming/evidence/drive.mjs`, using the config of `res/inval-wp.json`'s `cfg` (invalidation-tracking categories), work `war-and-peace` at `{"edition":"raw","slot":0}`. Do two runs each on main's dist and the branch's, restarting the server with the other `--web` between them.
- [ ] **Step 4: Classify.**
  - List each `UpdateLayoutTree` whose `args.elementCount` exceeds half of `dom.all`, in ms from `tk:drawn`. Main should show three, as in the pre-flight.
  - For any on the branch after `tk:drawn`, run `evidence/inv.mjs` over the 30 ms before it to name what scheduled it.
  - Decide by the Decisions rule. If the cause is (ii), `:has()`: rewrite the rule as Task 1 did, add its shape to Task 3's table (watched red), and commit by path.
- [ ] **Step 5: Clean up.** Stop the server by PID and check that port 4431 answers nothing. `find /home/davey/temp/manga-test -newer <marker>` must print nothing, and the digests must match Step 2's. Record the counts, times and verdict in the ledger.

### Task 5: A comic's first view goes out before fetch-ahead

**Files:**
- Create: `web/src/firstView.ts`
- Test: `web/tests/firstView.test.tsx` (`jsdom`)
- Modify: `web/src/App.tsx`: the prefetch effect (~1502–1592) and its comment, and a new state and effect beside `toldDrawn`'s (~1739–1764)
- Modify: `web/tests/App.test.tsx`: `describe('prefetch')` (~3980–4105)

**Interfaces:**
- Produces: `export function whenViewSettled(area: HTMLElement, settle: () => void): () => void`. It calls `settle` once, when every `img` in `area` has fired `load` or `error` for its current `src` or is `complete` when checked. It checks at once, and again on each `load`/`error` heard on the way down (capture). It returns the unsubscribe.

- [ ] **Step 1: Write the failing helper tests** in `firstView.test.tsx`:
  - "settles at once with no image"
  - "settles at once where every image is complete" (spy on `complete`, as `App.test.tsx`'s `cached()` does)
  - "does not settle while one of two images has loaded, then settles once, when the second has"
  - "an error counts as settled"
  - "a load heard for an image's earlier src does not count once its src has changed"
  - "settles nothing after it is unsubscribed"

  Run them. Expected: FAIL (no module).
- [ ] **Step 2: Implement `whenViewSettled`.** Keep a `WeakMap<HTMLImageElement, string>` of the `src` each event was heard for. Run Step 1's tests. Expected: PASS.
- [ ] **Step 3: Write the failing App tests** in `describe('prefetch')`, with `recordImages()` stubbing `Image`:
  - (1) "warms nothing until the page opened on has drawn" (single): `requested` is `[]` after open, and holds the next page's URL after `load` on the drawn image.
  - (2) "in two pages, asks for both pages at once and warms nothing until both have drawn": set `taiyaku.prefs.layout` to `{ mode: 'two' }` and open on a slot whose group has two pages (stored progress; check `pages(host).length === 2`). Both cells have their `src` before any `load`. `requested` is `[]` after `load` on one, and non-empty after `load` on the other.
  - (3) "opened in scroll mode, then two pages, warms around the page": no `load` is fired after the switch, because a scroll-mode open has already released the hold.
  - (4) "a turn before the first view draws warms once the view on screen has drawn": press `ArrowLeft` before any `load`. Nothing is warmed until `load` fires on the images then in the page area, and then the new position's window is.
  - The five existing cases gain one step after `open()`: a helper `drawFirstView(host)` that fires `load` on every `img` in `pageArea(host)`. Their assertions stay as they are.

  Run them. Expected: (1), (2) and (4) FAIL. (3) and the five pass.
- [ ] **Step 4: Wire it.** Add `const [viewSettled, setViewSettled] = useState(false)` and an effect on `[hasSession, mode, viewSettled]`: in `scroll`, settle at once; otherwise `return whenViewSettled(pageAreaRef.current, () => setViewSettled(true))`. The prefetch effect returns early until `viewSettled`, and `viewSettled` joins its dependency list. Its biome-ignore reason must still be true, so edit it if not. The effect's comment says why it waits: the first view's pages go out alone on a shared link, which is what the release is for. Run `vitest run --project jsdom tests/App.test.tsx tests/firstView.test.tsx --reporter=default`. Expected: PASS.
- [ ] **Step 5: Hand-apply each defect,** one at a time, and name the test that fails:
  - (a) the early return deleted
  - (b) `viewSettled` dropped from the effect's dependencies
  - (c) settle at the first `load` heard
  - (d) the facing page held: the second cell's `src` empty until `viewSettled`
  - (e) `error` not counted
  - (f) `complete` not checked when subscribing
  - (g) the `scroll` branch removed
  - (h) an event counted for an old `src`

  Expected: (a) fails (1), (2) and (4), (b) fails (1), (c) fails (2), (d) fails (2)'s first assertion, (e), (f) and (h) fail their helper tests, and (g) fails (3). Any that passes gets a sharper test. Revert each defect.
- [ ] **Step 6: Run the checks:** `tsc -b`, biome, `vitest run --project node --project jsdom --reporter=default`, then `vitest run --project browser tests/App.browser.test.tsx --reporter=default`.
- [ ] **Step 7: Commit** by path: `git commit -m "Comic reader: fetch ahead once the first view has drawn"`.

### Task 6: Measure main against the branch, and write the notes

**Files:**
- Modify: `docs/notes.md`: append `## Reader streaming, part 1 (2026-12-06)` at the end
- Ledger: `/home/davey/projects/taiyaku/.superpowers/sdd/2026-12-06-reader-streaming/progress.md` (main checkout)

- [ ] **Step 1: Rebuild `dist-branch` at the branch's head,** as in Task 4 Step 1, and check the wasm sha. Then isolate as in Task 4 Step 2, with the server command from the ledger.
- [ ] **Step 2: Run the recon's recipe** with `drive.mjs`. Alternate main and branch run by run, wait each time for the 1-minute load to fall below 16 (up to 5 min), and record the load with each run:
  - `war-and-peace` scrolled: plain ×5, profile ×5 (the breakdown rows, by the recon's `ana*.mjs`), and `probe: true` ×3 (title write, `p` append)
  - `harry-potter-and-the-sorcerer-s-stone`: plain ×3
  - `war-and-peace` paged: profile ×3, with the `ls` of `res/wpP-prof-0.json`'s `cfg`
  - `one-piece-v14` at `{"edition":"raw","slot":20}`, two-page: local ×3
  - the same comic throttled (`{"latency":40,"down":2500000,"up":625000}`): ×5, and with prefetch off ×3 (the `ls` of `res/coNoPf-thr-0.json`'s `cfg`)
  - `war-and-peace` throttled: ×3
- [ ] **Step 3: Tabulate, main against branch** (medians, with ranges where n ≥ 3):
  - text or page drawn from navigation
  - `/book` done to text drawn
  - the count of whole-document `UpdateLayoutTree` events per open (from the profiled traces)
  - the probe's change costs
  - for the throttled comic, pages 20 and 21 sent and done, and the first fetch-ahead request's send time. On the branch it must come after both are done; if it does not, stop and report.
- [ ] **Step 4: Clean up** as in Task 4 Step 5. Write the table, the loads and the isolation checks into the ledger.
- [ ] **Step 5: Write the notes section,** covering:
  - the defect and its mechanism (recon figures, the planner's spike, the guard's shape)
  - the seven replacements and why the settings rule keeps a typed `:has()`
  - Task 4's finding
  - the fetch-ahead release and the trade-off
  - goal 3's "no" with the Decisions reasons
  - Task 3's table, with what was not measured (WebKit, Firefox, a phone's CPU, TLS and HTTP/2, a real radio link)

  State each figure with its n, its load and where it came from. Do not cite a branch SHA.
- [ ] **Step 6: Commit** `docs/notes.md` by path.

### Task 7: The status rows, and the whole-branch gate

**Files:**
- Modify: `docs/status.md`: the rows named in Decisions, O425's *Where* cell, the open and closed counts, and the web test counts (~183)

- [ ] **Step 1: Write the rows.**
  - Two rows open and close in this PR (the controller supplies the numbers), each with its *Where* named by symbol: `settings.css`'s focus rule under a callout, `admin.css`'s slow-read rule, `reader.css`'s `.reader-readout[data-buttons]`, `DirPicker.tsx`, `Chrome.tsx`, `BookReader.tsx`, the two guards, `App.tsx`'s prefetch effect and `firstView.ts::whenViewSettled`.
  - A third row opens only if Task 4 found another cause.
  - Do the five-part edits for opening and closing (memory "Open items ritual"): the count word at the head, "leaving N", the closed list sentence and the "What remains" line, which wraps (grep its opener and read the next line).
  - Rename O425's *Where* from `.reader-readout:has(> .reader-button)` to `.reader-readout[data-buttons]`.
  - Grep `docs/` and `web/src/` for `reader-readout:has`, `dir-browser:has` and `section:has(.callout` and fix every site that names a deleted selector. Closed rows' prose stays as written.
  - Each row has exactly six `|`, with any `|` in code escaped.
- [ ] **Step 2: Update the web test counts.** Run `vitest run --project node --reporter=default` and `--project jsdom`, and copy the two counts and their sum into the line at ~183. These counts are not gated. The Rust count does not move.
- [ ] **Step 3: Run the gate.** From the worktree: `env -u TAIYAKU_CORPUS NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8 ./scripts/check-all.sh >| /home/davey/temp/reader-streaming/logs/gate-1.log 2>&1; echo "exit=$?" >> /home/davey/temp/reader-streaming/logs/gate-1.log`. Expected: `exit=0` and an `all green` line, quoted. The browser project is its last step, so quote its `Test Files` and `Tests` lines too. A red browser project goes through the load rule in Global Constraints. Report the first red, the crash log (`coredumpctl list --since …`) and `/proc/loadavg` before any rerun. Note that `check-all.sh` rebuilds `crates/taiyaku-wasm/pkg`, which is expected.
- [ ] **Step 4: Commit** `docs/status.md` by path, and report the gate lines and the status sweep (`grep -c '^| O[0-9]'`, the closed count and the head word).
