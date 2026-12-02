# O673: no double-tap zoom anywhere — plan

**Spec:** none; the owner's ruling below is the authority (2026-11-29, session 27173fce).

## Owner's ruling (verbatim, 2026-11-29 ~13:22Z)

> the way I think I want it to work is that pinch to zoom does the normal iPad zoom which isn't a web page zoom. for a device like an ipad or phone, you will need to go into the reader settings or maybe later an overlay menu button to zoom the text.
>
> I don't want double tap to zoom anywhere

Asked "the whole app (library pages too), or the reader only?", the owner chose **the whole app**.

## Global constraints

- No browser double-tap zoom on any element of any page the app serves (`index.html` and `label.html`), in the reader (text, room, top and bottom bars, docked panels, settings) and outside it (library pages, dialogs, menus).
- Pinch zoom stays the browser's everywhere it is today: nothing may take `pinch-zoom` away except where the code already sets `touch-action: none` (`.book-scrubber`, kept as it is).
- Panning and scrolling stay the browser's: the value is `manipulation` (pan-x pan-y pinch-zoom), never `none`.
- The reader's own double-tap uses (a double tap on book text peeks, O594) keep working: `manipulation` already allows them today.
- Desktop behaviour is unchanged: no desktop browser has double-tap zoom, and the trackpad pinch (ctrl + wheel) handling in `viewport.ts` / `App.tsx` is untouched.

## Why one rule on every element, not one on the root

WebKit computes a used touch-action down the tree but resets it to `auto` at every element whose `overflow-x` or `overflow-y` is `auto` or `scroll` (`computeUsedTouchAction` in WebKit's `Source/WebCore/style/StyleAdjuster.cpp`, read 2026-11-29: "if (hasDefaultTouchBehavior) usedTouchAction = ComputedStyle::initialTouchAction()"). So `html { touch-action: manipulation }` would not reach inside `.book-text`, a docked panel, or any scrolling list, and iPad Safari would zoom there. A universal rule sets `manipulation` on the scroller itself, so its used value is `manipulation` too.

## Task 1: the rule and its tests

**Files:** `web/src/index.css` (the stylesheet both `main.tsx` and `label.tsx` import; find where its element-level base rules sit), `web/src/styles/book.css` (`.book-area`, `.book-text`), `web/src/App.tsx` (the page area's inline `touchAction`, ~2909), tests below.

1. Add one rule in `index.css`: `*, ::before, ::after { touch-action: manipulation; }` with a why-comment (owner ruling: no double-tap zoom anywhere; pinch and panning stay the browser's; on every element because WebKit resets the used value at each scroll container, so a root rule would not reach a scroller's content). Comments say why only, no history (project rule).
2. Remove the per-element rules it makes redundant: `.book-area`'s and `.book-text`'s `touch-action` in `book.css`, and the page area's inline `touchAction` in `App.tsx`. Keep the `.book-area` box itself (`readingArea` measures it). Rewrite or delete every comment those rules carried that becomes false — in particular `.book-area`'s "on the reader's root it would take the zoom from the bars and the panels as well, which keep theirs". Keep `.book-scrubber`'s `touch-action: none`.
3. Grep `web/src` and `web/tests` for `touch-action`, `touchAction`, "double-tap zoom", "double tap" + "zoom" and fix every comment or test name that now says something false.
4. Tests (TDD: write/alter them first and watch them fail on `main`'s web/src):
   - `web/tests/bookTaps.browser.test.tsx` (~1539–1590): the test that holds the bars and the docked panel at `auto` up the tree encodes the reversed choice. Change it to: the text, the room, both bars and a docked panel each compute `touch-action: manipulation` on the element and on every ancestor up to `html` (except none).
   - `web/tests/bookStyles.browser.test.tsx` (~108): paged and scrolled text still compute `manipulation`; keep, adjust wording if it names the old rule's place.
   - `web/tests/App.test.tsx` (~3647, jsdom, reads the inline style): the inline style goes, so this test goes; move its intent to a browser test: the comic reader's page area and its bars compute `manipulation`.
   - A browser test outside the readers: an element on a library page (e.g. a cover link and the page's scroll container), and `html`/`body`, compute `manipulation`. Put it where the neighbouring browser tests of shared styles live; shape it like them.
   - `.book-scrubber` still computes `none`.
5. Watched mutations (record each red run in the report): (a) remove the universal rule → the new and changed tests fail; (b) narrow it to `html` only → tests on inner elements fail; (c) add `touch-action: auto` to `.docked-panel` → the panel case fails; (d) restore → green.
6. Run the touched projects in full, not single files: `./node_modules/.bin/vitest run --project browser` and `--project jsdom` from `web/`, with `--reporter=default`, output to a log file; read its summary lines.

## Device check (controller, between Task 1 and Task 2)

Serve the branch build with the diagnostic logger on the tailnet. The owner double-taps, fast, on: the book's text, the room beside it, the top bar, the bottom bar, a docked panel, the settings panel, a comic page, a library page. They also pinch in the reader and on a library page. Pass: no scale change outside a pinch (diag log), and pinch still zooms.

## Task 2: docs

**Files:** `docs/status.md`, `docs/notes.md`. Rows are named by symbol, never line numbers.

- Open and close **O673** in the same PR (opens and closes O673): the owner's ruling; the universal rule and why (WebKit's reset at scroll containers); the tests; the device evidence (from the device check: give only figures the controller hands over).
- Close **O599**: the room beside the paged column was checked on the owner's iPad on 2026-11-29 (no zoom on double taps there); the band beside a docked panel is now covered by the universal rule and by the branch's device check. Its "bars and panels keep the zoom" choice is reversed by O673.
- O594 (closed): add an italic note that the text's rule is now the universal one (O673) and that the device check came on 2026-11-29.
- The open-items ritual: opening and closing are five-part edits — the table row, the prose bullet, the count word at the head of the section, the "leaving N" sentence, the "What remains … M open items" line (its count word wraps across a line break). Re-derive the counts with `grep -c '^| O[0-9]' docs/status.md` and `grep -c '^| O[0-9]* | \[x\]' docs/status.md`. Web test counts in status.md: measure them with `--project node` and `--project jsdom` runs, never by adding.
- After the edits, grep the bare O-numbers (O594, O599, O673) across `docs/` and `web/src/` and read every hit.
