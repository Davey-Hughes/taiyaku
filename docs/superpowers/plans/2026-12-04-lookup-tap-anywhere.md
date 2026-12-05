# A tap on a word looks it up anywhere (O682) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** With the look-up mode on, a tap or a click on a word looks it up wherever on the text it lands, an outer third of a paged book included; a tap on no word, and every tap with the mode off, does what it does on `main`.

**Architecture:** One term leaves `onPointerUp`'s look-up condition in `web/src/BookReader.tsx`: `pageTurnedBy(text.current, event.clientX) === 0`. Everything else the tap handler does stays, and in the same order: a page image's rule, figures, pins and links before the look-up; the double tap, the outer third's turn at once and the wait after it. The rest of the work is tests that hold the new rule in `jsdom` and in real browsers, the tests and comments the old rule made true, and the docs.

**Tech Stack:** React 19, TypeScript, Vitest 4.1 (`node`, `jsdom`, and the `browser` project: Chromium for every `*.browser.test.tsx`, plus WebKit and Firefox for `*.spread.browser.test.tsx`), biome.

**Spec:** `docs/superpowers/specs/2026-12-04-lookup-tap-anywhere-design.md` (approved by the owner 2026-12-04 ~13:34Z). Its rule and its "Decided by the owner" are rulings: no task reopens them.

## Global Constraints

- **The rule**, from the design: with the look-up mode on (`lookupOn`), a tap (a finger or a pen) or a click (a mouse) that lands on a word looks it up, wherever on the text it lands: either outer third, the middle, either page of a spread, one page or two, horizontal or vertical. It does what a tap in the middle third does on `main` (the light, the panel, the double-tap handling), only without the middle-third limit.
- A tap or a click on no word acts as on `main`: paged, an outer third turns the page at once and the middle shows or hides the bars. With the mode off nothing changes. The mode stays off until turned on.
- A tap is `main`'s: within `TAP_SLOP` (10 px) on each axis and no longer than `TAP_HOLD` (500 ms). A slow click is not a tap and looks nothing up. No long press. No new constant; `TAP_SLOP`, `TAP_HOLD`, `TAP_MS`, `DOUBLE_TAP_MS` and `DOUBLE_TAP_REACH` unchanged.
- **The only production change** is that condition and the comments it makes false. `lookUpTapped`, `pageTurnedBy`, `onPageLink`, `onPage`, `readingArea`, the turn at once and its guards (`!comparing && !panel && !noted && !hiddenLine`), Help's `l` label (`look up a word with a tap on it, until l again`, `web/src/modules/lookup.ts`) and the mode's default stay as they are. A task that finds it needs another production change stops and reports.
- Unchanged everywhere (the design's list): links, pictures, figures, page images (a linked one keeps `onPageLink`'s middle-third rule), note marks (`.book-note-mark`), hidden interlinear lines, peeks, compared columns, scrolled books, the selection bar, a selection looked up with the mode on.
- Nothing from `long-press-lookup`'s `web/src` comes over. A test helper from it (`git -C WN show long-press-lookup:<path>`) comes over only where a test here uses it.
- Code comments say why: no history, no measurements, no ISO date except after "ruling", a block at most 8 lines (`scripts/check-comments.mjs`; `docs/ci.md`, "The comment guard"). Comment budgets (`scripts/comment-budget.json`): `web/src` 0.4018, `web/tests` 0.1242. New tests carry few comments; a rewritten comment is no longer than the one it replaces where it can be.
- Component tests use `mount()` and `act()`; `@testing-library` is not a dependency. Browser tests find controls by role, never by text.
- Shell: zsh with noclobber, so a log starts with `>|`; `grep` is a function, use `rg`; never `cd` (`env -C`, `git -C`, `pnpm -C`); vitest as `./node_modules/.bin/vitest` from `web/` (`env -C WN/web`) with `--reporter=default`. Long runs go into a log under EV and the summary lines are read from it; never pipe a gate or a test run through `tail`.
- CI runs the `node` and `jsdom` projects only. The browser project is held by the local gate alone, and real touches and the real mouse (`support/touch.ts`, `support/mouse.ts`) need Chromium's CDP.
- Rows: O682 opens and closes here, O361 closes, O683 opens (swipe to turn pages in the book reader, the owner's ask of 2026-12-04). Rows a review opens take O684, then O685 (claimed); a third needs the controller to claim it first.

## Review Focus

1. **A word in the outer third on the side a look-up docks, at a window wide enough to dock it.** The text sets in beside the panel and the word can move to another page or spread. Expected: the word lit and in sight, the least turn bringing it back unsaved, as for a word in the middle today; no turn at the tap's `pointerup`. Task 3, test 1 (`showing`, `screensAtUp`).
2. **A second word tapped in an outer third while a look-up, or another panel, is open.** Expected (the owner question below; the plan builds the recommendation): that word looked up, replacing the panel, no turn; a tap on no word there still closes the panel (O641's other half). Task 1, test 4; Task 3, test 2.
3. **A tap on no word in an outer third with the mode on**: a space, a full stop, the page's margin, the room beside the column. Expected: a turn at once, as on `main`. Task 1, tests 2 and 3; Task 2, tests 1 and 2; Task 3, test 1.
4. **A quick double tap on a word in an outer third.** Expected: the first looks it up, the second closes the look-up and peeks, turning nothing, as in the middle. Task 1, test 5; Task 3, test 1.
5. **A highlighted word in an outer third with the mode on.** Expected: looked up, as in the middle on `main`; its note still opens from `.book-note-mark`. Task 1, test 6.

## Pre-flight (2026-12-04, on the design commit, before the rebase onto #348)

### The code: what changes, what must not

- `onPointerUp`'s look-up branch (`BookReader.tsx` ~2360-2392) is entered on `!double && lookupOn && pageTurnedBy(text.current, event.clientX) === 0 && lookUpTapped(target, event.clientX, event.clientY)`, under a comment ending "In pages the outer thirds turn them, so only the middle looks up." (~2364). **The change:** drop the `pageTurnedBy` term and rewrite that line. `pageTurnedBy` answers 0 for unpaged text, so scrolled books are unchanged; compared columns draw no `[data-text]` (O360), so `lookUpTapped` finds no word there and a compared tap still waits.
- **Above it, unchanged and still first:** a page image's own rule (`pagesOwn`, `onPageLink`, ~2293), a picture or figure (~2312), a pin (~2329), a link (~2337). None of them can reach the look-up any more than on `main`.
- **Below it, unchanged:** the double tap's branch (`last && double`, ~2397), the outer third's turn at once (~2410-2432) and the wait (~2434-2450). Every tap `lookUpTapped` answers false for (no word, a space, punctuation, `.book-note-mark`, an aside, a peek, a hidden interlinear line, a page image) reaches them as on `main`.
- **The double tap:** `onPointerUpCapture` (~2204-2252) takes any tap on the page after a look-up (`lastTap.lookedUp`) within `DOUBLE_TAP_MS` as the second of a double, so a double tap on a word in an outer third becomes the middle's with no change there. `tapsPass` (~628) follows the look-up branch.
- **With a panel open:** on `main` a tap on an outer third does not turn (`!panel`) and its wait closes the panel. The look-up branch comes first, so with the term gone a tap on a word there looks it up, replacing the panel, as in the middle. That reverses O641 (the owner question).
- **A highlighted word:** the text's `mark` carries `data-note` (`BookRuns.tsx`), so on `main` a tap on one in an outer third, mode on, opens its note after the wait. With the term gone it is looked up, as in the middle on `main`, since `lookUpTapped` refuses only `.book-note-mark` (Ruling 1).
- **Comments made false in `web/src`:** `BookReader.tsx` ~2362-2364 (the look-up's), ~2411-2417 ("a peek is a double tap in the middle third"), ~2283-2290 (a page image's tap is the page's "as it would be over words: its outer thirds turn the page"). `onPageLink`'s doc in `bookPages.ts` stays true.
- **PR #348** (`o331-o352-book-reader`, holding the merge slot) changes `BookReader.tsx` far from the tap handler (`helpKeys`, `follow`'s `leaving`) and adds tests to `BookReader.test.tsx` and `bookTaps.browser.test.tsx`; it moves `status.md`'s counts. Rebase when it lands (Before Task 1, and before Task 4).

### Closed decisions this touches

Grepped `docs/status.md` (rows, closed ones included, and prose), `docs/notes.md` and `docs/superpowers/specs/` for "middle third", "outer third(s)", O361, O598, O641, "looks up only", "only the middle". Each that needs an edit, and the edit (Task 4):

- **O361** (open): closes.
- **O641** [x], the owner's "keep" of 2026-11-27: a press on a marked name in an outer third with the look-up open closes it and looks nothing up; its four browser tests name "the look-up taken from any third" as their defect. Under the recommended answer: a dated note ("since 2026-12-04, O682 ...") and the tests rewritten (Task 3). Under the other answer: no note, tests unchanged, one guard (the owner question).
- **O598** [x]: "the look-up, which looks up only from the area's middle third (O361)": a dated note (the thirds now decide only a tap on no word).
- **O579** [x]: "so a peek is a double tap in the middle third": a dated note (with the mode on, a word anywhere claims the tap, so a double tap on one in an outer third peeks).
- **2026-11-17 tap look-up design:** approach 2, a long press (~40); approach 3, every tap on a word looks it up (~41); the O579 note under "A double tap still peeks" (~83-95, "A peek is a double tap in the middle third"); "Built differently"'s "Paged text" bullet (~136, the limit and O361). A dated note each, in the shape of the italic notes already there.
- **2026-11-28 two-pages design:** §3's ~10:12Z ruling, taps in a spread keep the screen's thirds (~62-64): a note that the thirds still decide a tap on no word and the look-up leaves them; §4's long-press non-goal (~89-91): built on a branch and dropped by the owner, replaced by O682; §6.9 (~211-216, "it alone shows or hides the bars, looks a word up and takes the double-tap peek"): a dated note.
- **`status.md` prose:** the look-up narrative under "Later" (~9697-9717: "only its middle third looks up (O598)" and "What it leaves undone is O358 to O361 ..."), and the reader's tap sentence (~9579-9584: an outer third "turns the page at once instead, unless a panel is open or it is on a note's mark or a hidden translation (O579)"): kept as written, with a since-note each.
- Unchanged, no edit: O572, O591, O593, O594, O599 (page images, compared waits, focus, `touch-action`); the page reader's thirds (`App.tsx`, `gestures.ts`, `TurnButtons.tsx`, and the accessibility-pass and style-pass specs, which are the comic reader's); `notes.md` ~21979 and ~23548 (other readers' history). Open O595 and O596 stay as they are: they are about a tap on no word or with the mode off.

### Tests that change meaning

- `web/tests/BookReader.test.tsx`, 'the look-up mode' › 'turns the page on a tap in a paged text’s outer thirds, looking up only from the middle' (~2873): goes red; rewritten (Task 1).
- `web/tests/bookLookup.browser.test.tsx`: 'a paged text with the look-up mode on' › 'turns the page from its outer thirds, over the words there, and looks up only from the middle' (~870) and 'a paged vertical text with the look-up mode on' › 'turns on from its left third and back from its right, over the words there, and looks up only from the middle' (~1121): go red; rewritten (Task 2). 'a paged book at a wide window' › 'with the look-up docked at 1920×1080, looks up from the reading area’s middle third, in the window’s and the column’s left thirds, and not from beside the panel' (~1224): stays green, but the state it names no longer tells anything apart; retitled and recommented (Task 2).
- `web/tests/bookCharacters.browser.test.tsx`: 'goes with the look-up at a press on a marked name in the reading area’s %s third, drawing no card for it and turning no page' (~814, four cases, mouse and finger): goes red at the characters route asked a second time; rewritten under the recommended answer (Task 3).
- Comments made false, helpers unchanged (Ruling 2): `bookLookup.browser.test.tsx`'s `glossedInMiddle` (~1025), `spotsInSight` (~1603), `inMiddle` (~2342), `pointOnPanel` (~2375), `letterInMiddle` (~2960) (Task 2); `bookPlace.browser.test.tsx`'s `wordsInSight` (~3522), `runsInSight` (~3930); `bookTaps.browser.test.tsx`'s doc of 'a finger’s tap on two pages side by side' (~1677-1686); `bookCharacters.browser.test.tsx`'s "A name in the middle third, where a press on a paged text looks up." (~834, ~986) (Task 3).

### The new rule simulated over today's tests

- `jsdom`: every other test with the mode on is scrolled, where `pageTurnedBy` answers 0; paged tests run with the mode off. Only ~2873 goes red, as intended.
- `browser`: the three `bookLookup` and `bookCharacters` tests above go red, as intended. `bookTaps`' spread tests stay green (~1819 mode off, ~1872 in the middle, ~1924 compared with the mode off); its outer-third and cover describes run with the mode off; no WebKit or Firefox file turns the mode on.
- Any other red is a regression.

## The owner question, and rulings

**Owner question (O641).** On 2026-11-27 the owner ruled to keep this: with a look-up open, a press on a marked name in a paged book's outer third closes the look-up and looks nothing up (O641; any word there does the same). Read as the design says ("what a tap in the middle third does"), the new rule makes that press look the name up instead, replacing the look-up; a press on no word there still closes it. **Recommended, and built by this plan:** look it up, so a word acts the same wherever it is and whatever is open. The other answer adds one guard (the look-up in an outer third only with no panel open: `!panel || pageTurnedBy(text.current, event.clientX) === 0`), flips Task 1's test 4 to "closes, looks nothing up", keeps O641's four tests as they are, and drops Task 3's test 2.

- **Ruling 1: a highlighted word in an outer third is looked up**, as one in the middle is on `main`; its note opens from `.book-note-mark`. Cost if wrong: an outer-third exception for `noted` and Task 1's test 6 flipped.
- **Ruling 2: helpers that pick a point in the middle third keep doing so;** only their comments' reasons change. Moving their points would re-measure unrelated tests. Cost if wrong: none to behaviour.
- **Ruling 3: WebKit and Firefox are reached by pointer events made in the page** (Task 3, test 3), since a real touch needs the CDP only Chromium has. Such events do not reach the browser's own selection or callout; the owner's iPad (Task 6) is what holds those. Cost if wrong: none to behaviour.
- **Ruling 4: no new tests of links, figures, peeks or hidden lines in outer thirds.** The change edits one term of a condition those branches run before, or that `lookUpTapped` already refuses; a page image's outer thirds (Task 1, test 9; Task 2, test 5) stand for them. Cost if wrong: a review asks for one.

## File structure

| File | Change |
|---|---|
| `web/src/BookReader.tsx` | `onPointerUp`: the look-up's condition and comment (~2360-2370); the turn at once's comment (~2411-2417); the page image's comment (~2283-2290) |
| `web/tests/BookReader.test.tsx` | 'the look-up mode' (~2514): ~2873 rewritten; Task 1's cases |
| `web/tests/bookLookup.browser.test.tsx` | ~870, ~1121 rewritten; ~1224 retitled; five helper comments |
| `web/tests/bookTaps.browser.test.tsx` | `nearestCharacter` and `reached` at module scope; a mouse case in 'a tap or click on a paged book’s outer third' (~1023); the cover's at-once case (~1982) over the mode; a spread case in 'a finger’s tap on two pages side by side' (~1688) and its doc |
| `web/tests/bookCharacters.browser.test.tsx` | ~814 rewritten (owner answer); comments ~834, ~986 |
| `web/tests/bookTwoPages.spread.browser.test.tsx` | a describe at the end (Chromium, WebKit, Firefox) |
| `web/tests/bookPlace.browser.test.tsx` | two helper comments |
| `docs/status.md`, `docs/notes.md`, the 2026-11-17 and 2026-11-28 specs | Task 4 |

## Before Task 1

WN is `/home/davey/projects/taiyaku/.claude/worktrees/lookup-tap-anywhere`; EV is `/home/davey/projects/taiyaku/.superpowers/sdd/lookup-tap-anywhere-evidence` (git-ignored, outlives the worktree; create it). Reports go to EV as `task-N-report.md`. Touch no other worktree.

- [ ] `git -C WN fetch origin`. If `origin/main` has moved past 34e15950, `git -C WN rebase origin/main` and check with `git -C WN range-diff` that the design and plan commits are unchanged. Re-find each site this plan cites by its symbol or test name, not its line number.
- [ ] `cp -a /home/davey/projects/taiyaku/web/node_modules WN/web/` and `cp -a /home/davey/projects/taiyaku/crates/taiyaku-wasm/pkg WN/crates/taiyaku-wasm/`. Copy, never symlink: a link loses the fonts and the licence texts, and `pnpm exec` over one can remove the real modules. Neither is in WN yet.
- [ ] `ls ~/.cache/ms-playwright` shows a chromium, a webkit and a firefox.
- [ ] Baseline, each into its own log: `env -C WN/web ./node_modules/.bin/vitest run --project node --project jsdom --reporter=default >| EV/baseline-web.log 2>&1`, and `--project browser` into `EV/baseline-browser.log`. Record the pass counts read from the logs in the Task 1 report.

**Every task ends the same way:**

1. **Watched defects.** For each test step's named defect: apply it by hand, run the test, quote the failure in the report, restore. A defect that does not fail its test is reported as such, never reasoned away. Mutate a comparison both ways where the step says so. `git -C WN status --porcelain` after restoring.
2. **Whole projects, never named files:** `node`, `jsdom` and `browser`, each into a log in EV, plus `pnpm -C WN/web run typecheck`, `pnpm -C WN/web run lint` and `node WN/scripts/check-comments.mjs`. If the browser project goes red with import or connection errors and no assertion, read `coredumpctl list` and `/proc/loadavg` and rerun the whole project before suspecting the branch; report the red run.
3. **Comments made false:** `rg -n "middle third|outer third|only the middle|looks up only|where a paged text looks up|a paged text looks up|where a press on a paged text looks up" WN/web/src WN/web/tests`. Rewrite each comment this task made false, why only (Ruling 2 for helpers).
4. **Commit** with the message given; never `--amend`.

---

### Task 1: The rule, held in jsdom (~90 calls)

**Files:**
- Modify: `web/src/BookReader.tsx` (`onPointerUp`: the look-up condition and its comment ~2360-2370; comments ~2411-2417 and ~2283-2290)
- Test: `web/tests/BookReader.test.tsx`, 'the look-up mode' (~2514)

**Interfaces:**
- Consumes, all on `main`: in 'the look-up mode', `on()`, `reader(sent, dictionary?, notes?)` (`{ host, asked }`, `asked` as `lang:word` or `lang:at:text`), `tapOn(host, block, at, x = 100)`, `caretOn(host, block, at)`, `panel()`, `bars(host)`, `selectedText()`, `lookUpTitle()`, `who`, the `japanese` fixture; at module scope, `touch(host, opts, waited = true)` (`waited` false: no `TAP_MS` run after the lift), `later()`, `paging(pages)` (a 600 px text, thirds at 200 and 400; answers `left / 600`), `paged()`, `peeked(host)`, `press(key)`, `highlightOn`, `note`, `land()`, `sentenced`, `opened` (`{ host, fetch }`), and `linkedCover`, `drawnInto` and `clickAfter` (~6218-6261).
- Produces: the rule. Nothing later tasks call.

- [ ] **Step 1: Write the tests.** `sentence` below is `host.querySelector('[data-block="1"] [data-sentence]')`; `sentenced`'s block 1 is "Who asked. Nobody knew." (Who 0–3, a space at 10, Nobody 11–17).
  1. Rewrite ~2873 as `it.each` over `['one page', {}]` and `['two pages', { twoPages: true }]`: 'looks a word up from either outer third and the middle of a paged text on %s, turning no page'. `on()`; `taiyaku.prefs.book-layout` `{ mode: 'scroll', paged: true, ...extra }`; `page = paging([0, 0, 1])`; `reader(sentenced, () => Response.json([who]))`; the two-pages row first asserts `.book-text`'s `dataset.spread` is `'true'` (if stored prefs do not set it, press `f` as 'turns two pages on and off with f while paged' does). `tapOn(host, 1, 13, 500)`: `page()` 0, `asked` `['en:Nobody']`, `lookUpTitle()` `'Nobody'`, `selectedText()` `'Nobody'`, `bars(host)` false. `press('Escape')`; `tapOn(host, 1, 0, 100)`: `page()` 0, `asked` `['en:Nobody', 'en:Who']`, title `'Who'`. `press('Escape')`; `tapOn(host, 1, 13, 300)`: `asked` length 3, `page()` 0. Defects: (a) the term put back; (b) put back as `>= 0` (the left third turns) and (c) as `<= 0` (the right third turns); (d) put back only where `flowOf(text.current).spread` is set (only the two-pages row fails).
  2. 'turns the page at once from a tap on no word in either outer third with the mode on, and shows the bars from the middle'. `on()`, `paged()`, `page = paging([0, 0, 1])`, `reader(sentenced)`, `caretOn(host, 1, 10)` (the space). `touch(host, { on: sentence, x: 500 }, false)`: `page()` 1; `touch(host, { on: sentence, x: 100 }, false)`: `page()` 0, `bars(host)` false; `touch(host, { on: sentence, x: 300 })`: `bars(host)` true, `page()` 0; `asked` `[]` throughout. Defects: (a) the turn at once guarded by `!lookupOn` (fails at `page()` 1, before any wait); (b) the look-up branch entered for every mode-on tap, returning whether or not `lookUpTapped` found a word.
  3. 'looks a word up from either outer third of a paged vertical text, turning no page, and turns on from a tap on no word in its left third'. `on()`; `taiyaku.prefs.book-text` `{ vertical: true }`; `paged()`; `page = paging([0, [0, 1]])`; `reader(japanese, () => Response.json({ length: 2, entries: [who] }))`; assert `.book-text`'s `dataset.vertical` `'true'`. Vertical text scrolls leftward, so read the page as `Math.abs(page())` (a page on is `left` -600, and `toBe` tells -0 from 0). `tapOn(host, 1, 3, 100)`: `asked` `['ja:at:猫である。名前はまだ無い。']`, title `'猫で'`, page 0. `press('Escape')`; `tapOn(host, 1, 0, 500)`: `asked` ends `'ja:at:吾輩は猫である。名前はまだ無い。'`, title `'吾輩'`, page 0. `press('Escape')`; `caretOn(host, 1, 7)` (`。`), `touch(host, { on: sentence, x: 100 }, false)`: page 1, `asked` length 2. Defects: the term put back; `>= 0` and `<= 0` as in test 1 (vertical's left third answers +1, so each fails at the other tap).
  4. 'looks up a word tapped in an outer third with a look-up open, replacing it, and closes it from a tap on no word there, turning no page' (Review Focus 2; the recommended answer). `on()`, `paged()`, `page = paging([0, 0, 1])`, `reader(sentenced, () => Response.json([who]))`. `tapOn(host, 1, 13, 300)`; `tapOn(host, 1, 0, 500)`: `asked` `['en:Nobody', 'en:Who']`, title `'Who'`, `selectedText()` `'Who'`, `page()` 0. `caretOn(host, 1, 10)`; `touch(host, { on: sentence, x: 500 })`: `panel()` null, `page()` 0, `asked` length 2. Defects: (a) the other answer's guard (`!panel ||` before the term) (fails at title `'Who'`); (b) `!panel` dropped from the turn at once (fails at the last `page()`).
  5. 'closes the look-up and peeks on a double tap on a word in an outer third of a paged text, turning no page' (Review Focus 4), shaped like 'closes the look-up and its selection on a double tap, and peeks' (~3014). `on()`, `paged()`, `page = paging([0, 0, 1])`, `reader(sentenced, () => Response.json([who]))`, `caretOn(host, 1, 13)`, `at = later()`; `touch(host, { on: sentence, x: 500, at }, false)`, `land()`: panel open, `page()` 0; `touch(host, { on: sentence, x: 500, at: at + 150 })`, `land()`: `panel()` null, the selection collapsed, `peeked(host)?.[0]` `'1'`, `bars(host)` false, `page()` 0. Defect: the term put back (the first tap turns and no panel opens).
  6. 'looks up a highlighted word in an outer third of a paged text, and opens its note from the mark beside it' (Review Focus 5; Ruling 1), set up as 'looks up a highlighted word, and opens a note from its mark' (~2972) plus `paged()` and `page = paging([0, 0, 1])`. `caretOn(host, 1, 1)`; `touch(host, { on: <block 1's mark>, x: 500 }, false)`, `land()`: `asked` `['en:Who']`, `page()` 0. `touch(host, { on: host.querySelector('.book-note-mark'), x: 500 })`: the `[role="dialog"][aria-label="Note"]` open, `asked` `['en:Who']`, `page()` 0. Defects: (a) the term put back (fails at `asked`); (b) `.book-note-mark` dropped from `lookUpTapped`'s refusals (fails at `asked` length 2).
  7. 'turns the page from a tap on a word in an outer third with the mode off, looking nothing up'. `reader(sentenced, () => Response.json([who]))` without `on()`, `paged()`, `page = paging([0, 0, 1])`, `caretOn(host, 1, 13)`, `touch(host, { on: sentence, x: 500 }, false)`: `page()` 1, `asked` `[]`, `panel()` null. Defect: `lookupOn` dropped from the look-up's condition.
  8. 'still waits on a tap on an outer third compared and paged with the mode on, turning after the wait and looking nothing up', shaped like ~1709: `on()`, `book-layout` `{ mode: 'compare', paged: true }`, `page = paging([0, 0, 0])`, `reader(sentenced)`, the clock faked as there; `touch(host, { on: <[data-pick="left:1"] [data-sentence="2"]>, x: 500 }, false)`: `page()` 0; the clock run 200 ms in `act`: `page()` 1; `asked` `[]`. Defect: the look-up branch entered for every mode-on tap, as in test 2.
  9. In 'a book’s images between blocks' (~6277), beside 'takes the click of a tap that turns the page from a page image set in a web link, …' (~6443) and set up as it is, with `taiyaku.prefs.lookup` `{ on: true }`: 'with the look-up mode on, turns the page at once from a tap on a linked page image’s outer thirds and leaves one on its middle to the link, looking nothing up'. `touch(host, { on: cover, x: 500 }, false)`: `page()` 1, the click taken; `touch(host, { on: cover, x: 100 }, false)`: `page()` 0; `touch(host, { on: cover, x: 300, by: 'mouse' })`: the click followed, `page()` 0; no `/api/dictionary/` among `fetch`'s calls. Defects: the turn at once guarded by `!lookupOn`; the look-up branch entered for every mode-on tap.
- [ ] **Step 2:** run them (`--project jsdom`, `-t` with each describe's name, into a log): tests 1, 3, 4, 5 and 6 fail at the assertions named, not at setup; 2, 7, 8 and 9 pass on `main`'s code, and their watched defects are their proof.
- [ ] **Step 3: Implement.** Drop `pageTurnedBy(text.current, event.clientX) === 0 &&` from the look-up's condition. Rewrite the comment's last line to say why a word is looked up in any third and what a tap on no word still does. Rewrite the turn at once's "a peek is a double tap in the middle third" to include a double tap on a word with the mode on, and the page image's "as it would be over words" so it no longer says words in outer thirds turn. Nothing else in `web/src`.
- [ ] **Step 4:** the tests pass; the end-of-task checks; commit "Look up words: a tap on a word looks it up in any third".

### Task 2: One page in Chromium: real taps, a real mouse, a cover (~110 calls)

**Files:**
- Modify (tests only): `web/tests/bookLookup.browser.test.tsx` (~870, ~1121, ~1224, the five helper comments), `web/tests/bookTaps.browser.test.tsx` (module scope after `botchanInEnglish`; 'a tap or click on a paged book’s outer third' ~1023; 'a tap on a paged book’s cover, as on a page of words' ~1955)

**Interfaces:**
- Consumes: Task 1's rule. In `bookLookup.browser`: `openReader(drawn, { lookUp, prefs })` (`{ host, asked }`), `windowOf`, `tapThenWait`, `closeLookUp`, `lookUpTitle`, `characterIn`, `offsetAtPoint` (imported), `kanjiBook` (all `猫`, so a point on a line is on a word, and the title is the character), `verticalPrefs`. In `bookTaps.browser`: `reader`, `settled`, `textOf`, `pageOf`, `pagesAtUp`, `clicks`, `mouse`, `tapAt`, `wordsIn`, `meets`, `inside`, `Spot`.
- Produces, in `bookTaps.browser.test.tsx` at module scope: `nearestCharacter(text: HTMLElement, region: DOMRect, x: number, passCovered = true): { spot: Spot; character: string; x: number; y: number }` and `reached(text: HTMLElement, x: number, y: number): boolean`, taken from `long-press-lookup:web/tests/bookTaps.browser.test.tsx` (the character of a block's words inside `region` nearest `x` across that a look-up starts a word from and a press reaches). `besideTheSpine` may become a call of it, as there. Task 3 uses both.

- [ ] **Step 1: Write the tests.**
  1. Rewrite ~870 as 'looks a word up from either outer third and the middle, turning no page, and turns from a tap on no word at the reading area’s edge'. As now to `third(f)`; for `f` of `0.8`, `0.1`, `0.45`: `tapThenWait(...third(f))`: `asked` grows by one, `lookUpTitle()` `'猫'`, `text.scrollLeft` 0; `closeLookUp()`. Then, at `y` the text's middle, `x` 4 px inside the `.book-area` box's right edge, then its left: `elementFromPoint` is `text` or `.book-area`, `offsetAtPoint(text, x, y)` is undefined; the right tap: `text.scrollLeft` polls to `text.clientWidth`, the left back to 0; `asked` unchanged. Defects: the term put back; `>= 0` and `<= 0`.
  2. Rewrite ~1121 the same way for `verticalPrefs(true)` ('looks a word up from either outer third and the middle of a vertical page, turning no page, and turns on from a tap on no word at its left edge and back at its right'): each word tap leaves `text.scrollTop` 0; the left edge's tap turns on (`scrollTop` > 0), the right's back to 0. Defects as test 1.
  3. Retitle ~1224 'with the look-up docked at 1920×1080, looks up a word in the column’s left third, and nothing from beside the panel', and rewrite its "THE STATE THIS TEST NAMES" comment to that. Assertions unchanged. Defect: `onPage`'s area check dropped (the tap beside the panel then closes the look-up).
  4. In 'a tap or click on a paged book’s outer third': 'with the look-up mode on, looks a word up from a mouse’s click on it in the right third, turning no page, and a drag there still selects'. `taiyaku.prefs.lookup` `{ on: true }` for this test alone (`onTestFinished`); `reader()`'s `fetch` answers `/api/dictionary/` already, and the requests are read from `vi.mocked(fetch).mock.calls`. A character from `nearestCharacter` in the text's right third on the first page's lines; `mouse.moveTo`, `press`, `release`, `settled()`: one `/api/dictionary/en/` request, `pageOf(text)` 0, the selection's text is that request's word, no `[role="toolbar"][aria-label="Selection"]`. Then a press on another word's first character there, `mouse.along` 60 px across, release, `settled()`: a selection, the toolbar shown, no new request. Defects: the term put back (the click turns); `TAP_SLOP`'s two comparisons taken out of `onPointerUp`'s non-tap line (the drag looks up).
  5. The cover's 'turns the page from a finger’s tap on an outer third of a cover %s at once, …' (~1982) runs over the mode too: its rows become unlinked and linked, each with the mode off and on, the title saying which; the mode-on rows also assert no `/api/dictionary/` request. Defects: the turn at once guarded by `!lookupOn` (the on rows fail at `ups`); the look-up branch entered for every mode-on tap.
  6. The five `bookLookup.browser` helper comments (Ruling 2).
- [ ] **Step 2:** run each file in the `browser` project (`--project browser`, the file's path, into a log), then watch each defect. Tests 1 and 2 hold what `main` did not (their defect (a) is `main`'s term); 3, 4 and 5 hold what `main` already does, and their defects are their proof.
- [ ] **Step 3:** the end-of-task checks; commit "Look up words: one page in Chromium, by finger and by mouse".

### Task 3: Two pages, the characters, and each engine (~130 calls)

**Files:**
- Modify (tests only): `web/tests/bookTaps.browser.test.tsx` ('a finger’s tap on two pages side by side' ~1688 and its doc), `web/tests/bookCharacters.browser.test.tsx` (~813-875, comments ~834, ~986), `web/tests/bookTwoPages.spread.browser.test.tsx` (a describe at the end), `web/tests/bookPlace.browser.test.tsx` (comments ~3522, ~3930)

**Interfaces:**
- Consumes: Task 1's rule; Task 2's `nearestCharacter` and `reached`; in the spread describe, `landscape(layout, typeset, lookUp)` (`{ text, reader, area }`, the `ja/at` dictionary stubbed), `screenOf`, `screensAtUp`, `waited`, `barsUp`, `lookUpTitle`, `lookUpsAsked`, `pageBoxes`, `showing`, `pressed`, `tapAt` (with its `at` stamp), `SPREAD`; in `bookCharacters`, `openBook`, `press(pointer, at)`, `cardsDrawn`, `ranges`, `readingArea`, `scrolledTo`, `panelEl`; in `bookTwoPages.spread`, `opened`, `LANDSCAPE`, `SPREAD`, `settled`, `pressed`, `pageBoxes`, `meets`, `inside`, `botchan`.

- [ ] **Step 1: Write the tests.**
  1. In the spread `describe.each` (horizontal, vertical): 'on a spread with the look-up mode on, looks a word up from a finger’s tap in either outer third and peeks on a double tap there, turning no spread, and turns from a tap on no word at the area’s edge'. `landscape(SPREAD, typeset, true)`, `dataset.spread` `'true'`. For each outer third of `area`: `word = nearestCharacter(text, <that third across, the middle half of the pages' height>, <the third's middle>)`; `ups = screensAtUp(text)`; `tapAt(word.x, word.y)`, `waited()`: `ups` the screen before, `lookUpsAsked()` one longer and its last from `word.character`, `lookUpTitle()` `word.character`, `reader.dataset.panel` `'lookup'`, `barsUp` false, `showing(text, word.spot)` true (Review Focus 1); `pressed('Escape')`, `waited()`. Then a word in the forward third found again and a double tap stamped 150 ms apart and sent 700 ms apart, as ~1872 does: one more look-up asked, `lookUpTitle()` undefined, the `.book-peek` in that block reading `Paragraph <block>.`, no screen change at either `pointerup`. Then taps 4 px inside `area`'s forward and back edges, at the pages' middle height, where `elementFromPoint` is `text` or `.book-area` and no character: a spread on, then back, at each `pointerup`; no look-up asked. If the look-up's own bringing-into-sight moves the screen for a word, assert what a tap on a word in the middle third on the same side leaves, and report it. Defects: the term put back; put back only where `flowOf(text.current).spread` is set; the turn at once guarded by `!lookupOn` (the edge taps fail at `ups`).
  2. Under the recommended answer, rewrite ~814 as 'looks up a marked name pressed in the reading area’s %s third with the look-up open, drawing its card and turning no page': the same setup to `press(pointer, at)`, then `cardsDrawn()`: `asked` length 2, `scrolledTo(text)` equal to `place`, `panelEl()` not null. Defect: the other answer's guard (fails at `asked` length 1). Rewrite the two "where a press on a paged text looks up" comments.
  3. In `bookTwoPages.spread.browser.test.tsx`, a describe 'a tap on a word with the look-up mode on' and 'looks a word up from a tap in either outer third of a spread, turning no spread, in this engine' (Ruling 3). `taiyaku.prefs.lookup` `{ on: true }` (`onTestFinished`); `text = await opened(LANDSCAPE, botchan(), SPREAD, {})` (horizontal, so Firefox sets a spread too); the `/api/dictionary/ja/at/` stub `bookTaps`' `landscape` uses. For each outer third of `.book-area`'s box: a block's own character (not in an `rt`) in that third, at the pages' middle height, that a press reaches and a word can begin on (`long-press-lookup`'s `heldOn` in this file, given a region rather than a page, is the shape); on `document.elementFromPoint` there, `pointerdown` then `pointerup` made as `new PointerEvent(type, { pointerType: 'touch', isPrimary: true, clientX, clientY, bubbles: true })`, each in `act`; `settled()`: one more `ja/at` request, starting from that character; `Math.abs(text.scrollLeft)` as it was at the `pointerup` (read in a `window` `pointerup` listener); `pressed('Escape')`, `settled()`. The log names all three instances. Defect: the term put back; record which engines fail.
  4. The doc of 'a finger’s tap on two pages side by side' and the two `bookPlace.browser` helper comments (Ruling 2).
- [ ] **Step 2:** run `bookTaps.browser`, `bookCharacters.browser` and `bookTwoPages.spread.browser` in the `browser` project, each into a log; watch each defect.
- [ ] **Step 3:** the end-of-task checks; commit "Look up words: two pages, a marked name, and each engine".

### Task 4: Docs and counts (~70 calls)

**Files:** `docs/status.md`, `docs/notes.md`, `docs/superpowers/specs/2026-11-17-book-tap-lookup-design.md`, `docs/superpowers/specs/2026-11-28-book-two-pages-design.md`. Rows name sites by symbol, never line numbers.

- [ ] **Step 0:** `git -C WN fetch origin`; if `origin/main` moved (#348 and others merge ahead of this), rebase, `range-diff`, and rerun `jsdom` into a log before writing counts.
- [ ] **Step 1: `docs/status.md` by the open-items ritual.** Run the sweep greps first (`rg -c '^\| O[0-9]' WN/docs/status.md`, `rg -c '^\| O[0-9]* \| \[x\]' WN/docs/status.md`, `rg -n -A1 '^What remains:' WN/docs/status.md`).
  - **O682**, a new `[x]` row in number order: "Closed 2026-12-04 by the PR that opened it, on the owner's rulings of 2026-12-04", then the rule as the design states it, the double tap, a word tapped with a panel open (as the owner answered), a highlighted word, and that the mode off and a tap on no word are unchanged; that a long press was built on a branch and dropped (the notes section says why); sites (`BookReader.tsx`'s `onPointerUp`); the tests by file and project, saying only `node` and `jsdom` run in CI; then "*As filed:*" and the ask: with the mode on, a tap on a word in a paged book's outer third turned the page, so a word there was looked up only by selecting it (O361), and the owner asked on 2026-11-28 for a way to look a word up anywhere. Opened by: the owner's ask of 2026-11-28 and rulings of 2026-12-04; opened and closed 2026-12-04. Task 6 adds the device check.
  - **O361**: `[x]`, closed 2026-12-04 by the PR that opens and closes O682, its text kept after "*As filed:*".
  - **O683**, a new open row: swipe to turn pages in the book reader is not built; the owner asked for it on 2026-12-04, after O682, since with the mode on a full page leaves only its margins and line ends to tap for a turn on a touch device. Sites: `BookReader.tsx`'s root pointer handlers. Opened by: the owner's ruling of 2026-12-04. Say nothing of what a swipe does today unless checked in the code.
  - Dated notes on **O641** (as the owner answered), **O598** and **O579**, and the since-notes on the two prose passages, as the pre-flight lists them.
  - A paragraph "The PR that opens and closes O682" with a bullet each for O682, O361 and O683, after the last such paragraph and before "## What comes next", shaped like O686's.
  - The total count word, the closed list and its "leaving N", and "What remains" (its count word wraps to the next line): re-derived from the table, never by arithmetic on the old words. Every new or changed row has exactly six `|`.
  - The web counts in "What is built"'s first sentence (the `node`, `jsdom` and browser figures): read off `--project node`, `--project jsdom` and `--project browser` runs, each into a log. No gate checks them.
  - Then `rg -n 'O361|O682|O683' WN/docs WN/web/src` and read every hit.
- [ ] **Step 2: `docs/notes.md`:** a section "## O682: a tap on a word looks it up anywhere (2026-12-04)" at the end, after O673's: what was built (one condition); why the long press was dropped, pointing at the design's "Why" and at the device log `.superpowers/sdd/longpress-lookup-evidence/device.jsonl` (git-ignored, on this machine only) rather than copying figures; O641 as the owner answered; what holds the rule, by project, and that CI runs only `node` and `jsdom`; Task 3's per-engine result. Task 6 adds the device check. Fewer figures, each checkable.
- [ ] **Step 3: dated notes** in the two specs, at the places the pre-flight lists: each an italic line in the shape of the notes already there ("*Note, 2026-12-04: ... (O682) ...*"), with a pointer to `2026-12-04-lookup-tap-anywhere-design.md`.
- [ ] **Step 4:** the sweep greps again; commit "Look up words: docs, O682, O361 and O683, and counts".

### Task 5: The gate (~15 calls)

- [ ] **Step 1:** in one Bash call with a 2 h timeout (past it the command moves to the background: then read the log, never run it again):

  ```sh
  NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8 flock -w 7200 /run/user/1000/taiyaku-duet5-gate.lock env -C /home/davey/projects/taiyaku/.claude/worktrees/lookup-tap-anywhere -u TAIYAKU_CORPUS scripts/check-all.sh >| /home/davey/projects/taiyaku/.superpowers/sdd/lookup-tap-anywhere-evidence/gate-1.log 2>&1
  echo "exit=$?" >> /home/davey/projects/taiyaku/.superpowers/sdd/lookup-tap-anywhere-evidence/gate-1.log
  ```

  Never piped, never `; echo` on the gate's own line.
- [ ] **Step 2:** `rg -n '^all green|NOT MEASURED|^  - |^exit=' EV/gate-1.log`. Pass: `exit=0` and "all green, except NOT MEASURED:" naming only the standing corpus checks. Quote those lines in the report. A red browser project: the crash checks of "Every task ends the same way", then a rerun as `gate-2.log`.
- [ ] **Step 3:** if the gate's runs moved a count Task 4 wrote, correct it and commit "Look up words: counts after the gate".

### Task 6: Checks before the PR (the controller runs this, not an implementer)

The design's "Checks before the PR". The branch changes no Rust, so the rig's `taiyaku` binary serves it.

- [ ] **The rig:** `/home/davey/temp/longpress-device-check` holds a scanned copy (`library.db`, `Literature` with botchan, the `taiyaku` binary, `sink.py`, `longpress-diag.js`, `build-dist.zsh`, `serve.txt`, login `local`/`pw`). `build-dist.zsh` builds from `W=…/long-press-lookup`: set `W` to WN in the rig's copy (it refuses a dirty tree), then run it to rebuild `dist` with the touch logger. Start the server and the sink by `serve.txt`'s commands, the sink writing to `EV/device.jsonl`, not the long-press log. First `ss -ltnp` for ports 4395 and 4396 and `tailscale serve status`; the tailnet (`/` to 4396, `/diag` to 4395) only after the owner's yes. Before starting, touch a marker and take `sha256sum` of `/home/davey/temp/manga-test`'s `library.db`. Never write through the copy. Start the server from the controller, never a subagent.
- [ ] **The owner's iPad, mode on:** a tap on a word in each third, on one page and on two, and in vertical text (botchan), looks it up; a tap on a margin in an outer third turns; whether a tap's look-up leaves Safari's selection handles (if it does, open a row under O684, or O685 if a review took O684). **Mode off:** as today.
- [ ] **Firefox on a computer** (the owner's desktop browser): a click on a word in each third looks it up; a drag still selects; mode off unchanged. Chromium through the browser MCP on the same build first, then the owner in Firefox.
- [ ] **Read the log before writing anything down:** the UA (Safari's real iOS is in `Version/`), and for each answer the trace of its act (the `pointerdown`, the `pointerup`, the look-up dialog appearing, no turn). Add the result, with only the figures the log holds, to the O682 row and the notes section; commit "Look up words: the owner's iPad and Firefox check".
- [ ] **Clean up:** kill the server and the sink by PID (`ss -lptn`, `/proc/<pid>/exe`), `tailscale serve --https=443 off`, and check the test library untouched (`find /home/davey/temp/manga-test -newer <marker>` empty, the db's digest unchanged). The rig directory stays until the owner says otherwise.

## Finishing (listed; the controller runs them)

1. A whole-branch review over `origin/main..HEAD`, then a review of its fixes.
2. The pre-merge claim check over the rows, the notes and the PR body; after each correction, scoped to the correction commit plus the PR body.
3. The PR through the gitea MCP, a merge slot from taiyaku-pr-coordinator. Title (64 characters): "A tap on any word looks it up (closes O361 and O682; opens O683)". The body one line a paragraph: the rule, O641 as answered, the watched defects, the engines Task 3 ran, the gate's quoted lines, the device check, and that CI runs no browser project.
4. After the merge, ask the owner before deleting `long-press-lookup` and its tags `long-press-prerebase-1` and `-2`.

## Questions for the owner

- **O641** (above). The plan builds the recommendation; the other answer changes Task 1's code by one guard and test 4, and drops Task 3's test 2.

## Spec coverage

| Design | Task |
|---|---|
| The rule: a word in any third, one page or two, horizontal or vertical | 1 (tests 1, 3), 2 (tests 1, 2, 4), 3 (tests 1, 3) |
| A tap or click on no word as on `main` | 1 (tests 2, 3, 4), 2 (tests 1, 2), 3 (test 1) |
| Mode off unchanged | 1 (test 7), 2 (test 5's off rows) |
| A double tap as the middle's | 1 (test 5), 3 (test 1) |
| Unchanged: page images, note marks, compared, scrolled, the selection bar | 1 (tests 6, 8, 9), 2 (tests 4, 5); scrolled by `pageTurnedBy`; the rest by branch order (Ruling 4) |
| A click on a computer (owner ~13:27Z) | 2 (test 4), 6 (Firefox) |
| No long press; a slow click is `main`'s | Global Constraints; no code |
| Rows O682, O361, O683; notes; the 2026-11-17 spec's note | 4 |
| Checks before the PR | 6 |
