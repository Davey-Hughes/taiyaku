# Book Reader Settings Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the book reader's generated settings panel with a hand-built "Aa" panel, move the edition views into a labelled top-bar menu, give read aloud a bar button, and drop Motion and Keyboard help as settings.

**Architecture:** A new `BookSettings` component (two pages: main and More text options) replaces `<Settings>` in `BookReader.tsx` only; the page reader keeps the generated `Settings`. Pure helpers live in `bookSettings.ts` so they test in node. Stored preference slices keep their keys; `book-text` gains one key, `margins`, and two `page` values.

**Tech Stack:** React 19 + TypeScript, Vitest (node, jsdom and browser projects), Biome, plain CSS in `web/src/styles/`.

**Spec:** `docs/superpowers/specs/2026-12-13-book-reader-settings-design.md`

## Global Constraints

- Existing storage keys and value types do not change; `sepia` and `gray` are new values of `book-text.page`, `margins` is the one new key.
- The page (manga) reader's settings, top bar icon group and motion behaviour do not change.
- A change that lays the text out afresh keeps the reader's place, through the same path `change` and `onReset` use today (`laysOutAfresh`, `kept`).
- The panel stays a modal dialog with today's dismissal (scrim press down and up, Escape, `s`, Close), `usePanelFocus`, and the Account… button in its head row (O229).
- Every control is reachable by keyboard and named; sliders are native `<input type="range">` with their value shown.
- Code comments carry a why, never a restatement (`scripts/check-comments.mjs` gates this).
- Commands run from `web/`: `pnpm typecheck`, `pnpm lint`, `pnpm test`, `pnpm test:jsdom`, `pnpm test:browser`. The full gate is `scripts/check-all.sh`, run once after the last task.

## Review Focus

1. **A stored `page` or `margins` value the reader does not know** (an older or hand-edited preference): the reader draws Dark or Normal and the panel shows that choice selected — Task 1 tests `drawnText` with `page: 'blue'`, `margins: 'huge'`.
2. **Paged text at Narrow and Wide margins, one page, two pages and vertical:** a page turn moves exactly one page and no line is cut at a page edge — Task 2 browser tests.
3. **A comparison or interlinear view of a Japanese edition with an English one:** Furigana is shown, Vertical text is shown disabled with its reason — Task 3 test.
4. **Reset with Compare editions on and the translation hidden:** both stay as they were — Task 3 test of `shownReset`.
5. **Changing speed while reading aloud, and closing the read-aloud panel while reading:** reading continues from the current sentence at the new speed; closing the panel does not stop reading — Task 6 tests.

---

## File Structure

- Create `web/src/bookSettings.ts` — pure: the fields the Aa pages show, which apply to the book, margin and theme words, the reset of shown fields, book motion.
- Create `web/src/BookSettings.tsx` — the two-page dialog.
- Create `web/src/ReadAloudPanel.tsx` — play/stop and speed.
- Modify `web/src/modules/bookText.ts` — `margins` key, `page` and margin options.
- Modify `web/src/BookReader.tsx` — wiring; drop `motionModule` from the registry; help always on; new panel kind.
- Modify `web/src/TopBar.tsx` — an optional labelled layout menu.
- Modify `web/src/BookLookup.tsx` — the Include earlier books switch.
- Modify `web/src/styles/book.css`, `web/src/styles/tokens.css`, `web/src/styles/reader.css` — themes, margins, panel looks.
- Tests: `web/tests/bookSettings.test.ts`, `web/tests/BookSettings.test.tsx`, `web/tests/ReadAloudPanel.test.tsx`, and updates to `BookReader.test.tsx`, `TopBar.test.tsx`, `BookLookup.test.tsx`, `bookPages.browser.test.tsx`, `bookStyles.browser.test.tsx`.

---

### Task 1: Themes and margins in the stored text settings, and motion and help leave the settings

**Files:**
- Modify: `web/src/modules/bookText.ts`, `web/src/BookReader.tsx` (registry at ~423, `drawnText` near 463, slices at ~836–851, `helpOn` at 840/3114/3164)
- Create: `web/src/bookSettings.ts`
- Test: `web/tests/bookSettings.test.ts`, `web/tests/BookReader.test.tsx`

**Interfaces:**
- Produces: `BookTextPrefs.margins: string`; `bookTextModule.defaults.margins === 'normal'`; `bookTextModule.options.page === ['paper', 'sepia', 'gray', 'dark']`; `MARGINS = ['narrow', 'normal', 'wide'] as const`; `type Margins = (typeof MARGINS)[number]`; `PAGES = ['paper', 'sepia', 'gray', 'dark'] as const`; `bookMotion(reduced: boolean): MotionPrefs` and `drawnText(prefs: BookTextPrefs): BookTextPrefs` in `bookSettings.ts`.

- [ ] **Step 1: Write failing tests** in `web/tests/bookSettings.test.ts`:
  - `bookMotion(false)` equals `{ animate: true, ms: motionModule.defaults.ms }`; `bookMotion(true)` has `animate: false`.
  - `drawnText`, moved from `BookReader.tsx:462` to `bookSettings.ts` and exported, still caps `textSize` at `LARGEST`, and maps `page: 'blue'` to `'dark'` and `margins: 'huge'` to `'normal'`, and keeps `'sepia'`, `'gray'`, `'narrow'`, `'wide'`.

  In `BookReader.test.tsx`: with a stored `{ help: { enabled: false } }`, the bottom bar still draws the Help button; with `prefers-reduced-motion: reduce` matched (stub `matchMedia`), the bars carry no transition style.
- [ ] **Step 2: Run** `pnpm test -- bookSettings` and `pnpm test:jsdom -- BookReader` — expect FAIL.
- [ ] **Step 3: Implement.** Add `margins: 'normal'` to `bookTextModule.defaults`, the `page` and `margins` options. `bookMotion` reads no preference; `BookReader` calls it with `window.matchMedia?.('(prefers-reduced-motion: reduce)').matches === true` (as `Filmstrip.tsx:1179` does) in place of `sliceFor(prefs, motionModule)`. Remove `motionModule` from the book registry. Replace `helpOn` with always-true in both places it gates.
- [ ] **Step 4: Run** the same commands — expect PASS. Fix existing `BookReader.test.tsx` cases that relied on the Motion section or a hidden Help button.
- [ ] **Step 5: Commit** — `Book reader: themes and margins stored, motion follows the device, help always shown`.

### Task 2: Sepia, Gray and margins drawn, paged layout included

**Files:**
- Modify: `web/src/styles/tokens.css` (beside `--book-paper` at 209), `web/src/styles/book.css` (`.book-text` padding at ~23, paged flow padding and `column-gap` at ~110–120, vertical and spread widths at ~126–166, spine `background-size`, footnote card at ~540), `web/src/BookReader.tsx` (`data-page`, new `data-margins` on `.book-text` at ~2990)
- Test: `web/tests/bookStyles.browser.test.tsx`, `web/tests/bookPages.browser.test.tsx`, `web/tests/bookVertical.browser.test.tsx`, `web/tests/bookTwoPages.spread.browser.test.tsx`

**Interfaces:**
- Consumes: `typeset.page`, `typeset.margins` from Task 1.
- Produces: CSS custom properties `--book-margin-scroll` and `--book-margin-page`, set per `data-margins`; every place that reads `max(var(--space-4), 1em)` or `max(var(--space-6), 1em)` for the text's inline padding, the paged `column-gap` (twice the page margin), the paged widths and the spine reads these instead.

Values: Normal is today's (`--space-4` scrolled, `--space-6` paged). Narrow halves them (8 px, 16 px); Wide doubles them (32 px, 64 px). The `1em` floor stays, since a note's mark sits 0.9em out. Sepia: background `#efe4cc`, ink `#3b2f1e`. Gray: background `#4a4a4f`, ink `#e6e3dc`.

- [ ] **Step 1: Write failing browser tests:**
  - `bookStyles`: `data-page="sepia"` and `"gray"` give the text and a footnote card those backgrounds and inks; `data-margins="wide"` gives `.book-text` a computed `padding-inline` of 32 px at a 390 px wide viewport and 18 px text, `"narrow"` 18 px (the 1em floor).
  - `bookPages`: for each of `narrow`, `normal`, `wide`, paged one-page, a turn forward advances the first shown line by exactly one page and the last line of a page is wholly inside the page box.
  - `bookTwoPages.spread` and `bookVertical`: the same turn check at `wide`.
- [ ] **Step 2: Run** `pnpm test:browser -- bookStyles bookPages bookVertical bookTwoPages` — expect FAIL.
- [ ] **Step 3: Implement** the tokens, the `[data-margins]` rules and the replacements in `book.css`, and `data-margins={typeset.margins}` on the text. `pitchOf` in `bookPages.ts` reads the screen, not the padding, so it needs no change as long as `column-gap` stays twice the page margin; check `bookPages.ts:761`'s padding comment still holds.
- [ ] **Step 4: Run** the same command — expect PASS, then `pnpm test:browser` whole.
- [ ] **Step 5: Commit** — `Book reader: Sepia and Gray pages, and margins that pad the text on every screen`.

### Task 3: Pure rules for the Aa pages

**Files:**
- Modify: `web/src/bookSettings.ts`
- Test: `web/tests/bookSettings.test.ts`

**Interfaces:**
- Produces:
  - `showsJapanese(languages: readonly (string | null)[]): boolean` — true when any is `ja` or starts `ja-`.
  - `verticalIdle(comparing: boolean, interlinear: boolean): string | undefined` — `'not while editions are compared'` when comparing, `'not while each sentence is over its translation'` when interlinear, else `undefined`.
  - `shownReset(prefs: Record<string, object>): Record<string, object>` — `prefs` with every field the Aa pages show (`book-text`: all its keys; `book-layout`: `paged`, `twoPages`, `chapterBreaks`) at its default, and `book-layout.mode` and `hideTranslation` kept.
  - `LINE_SPACING = [1.2, 2.2] as const`, `LINE_SPACING_STEP = 0.1`, `MARGIN_WORDS: Record<Margins, string>` (`Narrow`, `Normal`, `Wide`), `PAGE_WORDS: Record<(typeof PAGES)[number], string>` (`Paper`, `Sepia`, `Gray`, `Dark`).

- [ ] **Step 1: Write failing tests:** `showsJapanese(['en', 'ja'])` true, `(['ja-JP'])` true, `(['en', null])` false, `(['jav'])` false; `verticalIdle` for each of the three cases; `shownReset` of a map with `book-layout: { mode: 'compare', hideTranslation: true, paged: true, twoPages: true, chapterBreaks: false }` and `book-text: { textSize: 30, page: 'sepia' }` returns `mode: 'compare'`, `hideTranslation: true`, `paged: false`, `twoPages: false`, `chapterBreaks: true`, and `book-text` equal to `bookTextModule.defaults`; other modules' slices untouched.
- [ ] **Step 2: Run** `pnpm test -- bookSettings` — expect FAIL.
- [ ] **Step 3: Implement** the helpers.
- [ ] **Step 4: Run** — expect PASS.
- [ ] **Step 5: Commit** — `Book settings: which settings apply, and a reset that leaves the edition view`.

### Task 4: The `BookSettings` dialog

**Files:**
- Create: `web/src/BookSettings.tsx`
- Modify: `web/src/styles/reader.css` (panel looks: swatches, segmented controls, sliders, the page switch)
- Test: `web/tests/BookSettings.test.tsx`

**Interfaces:**
- Consumes: Task 3's helpers and words; `usePanelFocus` from `./focus`.
- Produces:
  ```ts
  interface BookSettingsProps {
    visible: boolean
    text: BookTextPrefs
    layout: BookLayoutPrefs
    japanese: boolean          // showsJapanese of the shown editions
    twoPagesIdle?: string      // as TopBar's
    verticalIdle?: string      // Task 3's
    onChange: (id: string, key: string, raw: unknown) => void
    onReset: () => void
    onClose: () => void
    onAccount: () => void
  }
  export function BookSettings(props: BookSettingsProps): JSX.Element | null
  ```

Main page, in order: Size slider (12–40, step 1, value shown as `18 px`), Line spacing slider (`LINE_SPACING`, `LINE_SPACING_STEP`), Theme (four swatch radio buttons named by `PAGE_WORDS`), Font (Serif / Sans radio group), Reading (Scroll / Pages radio group on `book-layout.paged`), then a "More text options" button. More text options page: a back button ("‹ Settings"), Margins (radio group, `MARGIN_WORDS`), switches Justify text, Indent paragraphs, Chapters start on a new page, Two pages side by side (disabled with `twoPagesIdle` shown beneath), and, only when `japanese`, Furigana and Vertical text (disabled with `verticalIdle` beneath), then Reset to defaults. The scrim dismissal block moves from `Settings.tsx` as is; opening the panel always shows the main page.

- [ ] **Step 1: Write failing jsdom tests:**
  - Renders nothing while not visible.
  - The main page shows exactly the five rows' names and no "Motion", "Keyboard help", "Furigana", "Margins".
  - Moving the Size slider to 24 calls `onChange('book-text', 'textSize', 24)`; choosing Sepia calls `onChange('book-text', 'page', 'sepia')`; choosing Pages calls `onChange('book-layout', 'paged', true)`.
  - More text options opens the second page; the back button returns; closing and reopening shows the main page.
  - `japanese: false` hides Furigana and Vertical text; `japanese: true, verticalIdle: 'not while editions are compared'` shows Vertical text disabled with that sentence.
  - A stored `page: 'blue'` passed through `drawnText` shows Dark selected.
  - Reset to defaults calls `onReset` once; Account… calls `onAccount`; Escape is not handled here (the reader's key handling closes it, as today).
- [ ] **Step 2: Run** `pnpm test:jsdom -- BookSettings` — expect FAIL.
- [ ] **Step 3: Implement** the component and its CSS.
- [ ] **Step 4: Run** — expect PASS.
- [ ] **Step 5: Commit** — `Book settings: an Aa panel with a More text options page`.

### Task 5: The book reader uses `BookSettings`, and the top bar's edition menu

**Files:**
- Modify: `web/src/BookReader.tsx` (`<Settings>` at ~3326, `<TopBar>` props at ~2940, the `vertical` computation at ~955)
- Modify: `web/src/TopBar.tsx`
- Test: `web/tests/BookReader.test.tsx`, `web/tests/TopBar.test.tsx`

**Interfaces:**
- Consumes: Tasks 3 and 4.
- Produces: `TopBarProps.layoutMenu?: boolean` — when true, the layouts draw as one button named by the current `layoutWords[mode]` with `aria-haspopup="menu"`, opening a `role="menu"` of `menuitemradio` items in `layouts` order; `TopBarProps.hideTranslation?: { on: boolean; onToggle: () => void }` — a `menuitemcheckbox` "Hide translation" drawn in that menu while `mode === 'interlinear'`. Without `layoutMenu` the icon group draws as today.

- [ ] **Step 1: Write failing tests:**
  - `TopBar.test.tsx`: with `layoutMenu`, the button reads "One edition"; opening it lists the three words; choosing "Compare editions" calls `onMode('compare')` and closes the menu; Escape closes it and returns focus to the button; with `mode: 'interlinear'` and `hideTranslation` given, "Hide translation" is listed and toggles. Without `layoutMenu`, the existing icon-group tests pass unchanged.
  - `BookReader.test.tsx`: opening Settings shows the `BookSettings` dialog (its Size slider present, no "Motion" heading); its Reset with compare on keeps compare; the top bar shows the menu button where a second edition exists and none where it does not; changing Size keeps the reader's place (adapt the existing place-kept test for the old Text section).
- [ ] **Step 2: Run** `pnpm test:jsdom -- TopBar BookReader` — expect FAIL.
- [ ] **Step 3: Implement.** In `BookReader`, render `<BookSettings>` with `japanese={showsJapanese(shown editions' languages)}`, `verticalIdle={verticalIdle(comparing, interlinear)}` and `onReset` applying `shownReset` through the same place-keeping path today's `onReset` uses. Pass `layoutMenu` and `hideTranslation` to `TopBar`. `Settings.tsx` is no longer imported by `BookReader`; leave it for the page reader.
- [ ] **Step 4: Run** the same — expect PASS.
- [ ] **Step 5: Commit** — `Book reader: the Aa panel in, and the editions as a labelled top-bar menu`.

### Task 6: Read aloud button and panel

**Files:**
- Create: `web/src/ReadAloudPanel.tsx`
- Modify: `web/src/BookReader.tsx` (`Panel` union at 286, bottom-bar buttons at ~3120, `readFromTop` at ~2140, the `READ_INTENT` handler at ~2295)
- Test: `web/tests/ReadAloudPanel.test.tsx`, `web/tests/BookReader.test.tsx`

**Interfaces:**
- Produces:
  ```ts
  interface ReadAloudPanelProps {
    reading: boolean
    rate: number               // clamped to RATES for display
    onPlay: () => void
    onStop: () => void
    onRate: (rate: number) => void
    onClose: () => void
  }
  export function ReadAloudPanel(props: ReadAloudPanelProps): JSX.Element
  ```
  `Panel` gains `'read-aloud'`, docked like `'search'` (add to `DOCKED`).

Speed slider: `RATES[0]`–`RATES[1]`, step 0.25, value shown as `1×`, `1.25×`. Play reads from the top as `r` does; Stop stops. A rate change while reading stops and restarts `readFromTop` at the sentence being spoken (`speaking`). Closing the panel does not stop reading.

- [ ] **Step 1: Write failing tests:**
  - `ReadAloudPanel`: shows Play when not reading and Stop when reading, each calling its handler; the slider at 1.5 calls `onRate(1.5)` and shows `1.5×`.
  - `BookReader`: the bottom bar has a "Read aloud" button opening the panel; Play with a stubbed `speak` starts at the top sentence; a rate change while speaking sentence 7 calls `speak` again from sentence 7 with the new rate; closing the panel leaves the stub's stop uncalled.
- [ ] **Step 2: Run** `pnpm test:jsdom -- ReadAloudPanel BookReader` — expect FAIL.
- [ ] **Step 3: Implement**; the rate is stored through `change('read-aloud', 'rate', r)`.
- [ ] **Step 4: Run** — expect PASS.
- [ ] **Step 5: Commit** — `Book reader: a Read aloud button with play, stop and speed`.

### Task 7: Include earlier books in the Look up panel

**Files:**
- Modify: `web/src/BookLookup.tsx` (`LookupPanel` props at 20–40), `web/src/BookReader.tsx` (the `LookupPanel` call; `earlier` at 2540)
- Test: `web/tests/BookLookup.test.tsx`

**Interfaces:**
- Produces: `LookupPanel` props `earlier: boolean` and `onEarlier: (on: boolean) => void`, drawn as a switch "Include earlier books" at the panel's foot.

- [ ] **Step 1: Write failing test:** the switch reflects `earlier` and toggling calls `onEarlier(false)`.
- [ ] **Step 2: Run** `pnpm test:jsdom -- BookLookup` — expect FAIL.
- [ ] **Step 3: Implement**; `BookReader` passes `change('lookup', 'includeEarlierBooks', on)`.
- [ ] **Step 4: Run** — expect PASS.
- [ ] **Step 5: Commit** — `Look up: Include earlier books in the panel itself`.

### Task 8: Gate and status

- [ ] **Step 1:** Run `scripts/check-all.sh` from the repo root, logging to a file and watching it (the gate is long). Expect every stage to pass; fix what fails within the task that owns it.
- [ ] **Step 2:** Update `docs/status.md`: a line under the book reader for the new settings panel, and the test count from `scripts/status-test-count.mjs`.
- [ ] **Step 3: Commit** — `Status: book reader settings`.
