# Two-Page Spread Sizing (O892) and RTL Unpartnered Placement (O893) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Fetch joined spreads in two-page mode at the full-viewport `?w=` rung (O892) and draw unpartnered pages in right-to-left two-page mode in the right cell with consistent geometry, overlays, and end observation (O893).

**Architecture:** Extend `pageBoxLongEdge` with a `wide` flag and thread a `spreadLongEdge` rung through `App.tsx`'s `pageAt` and `modules/prefetch.ts`'s `prefetchTargets` so drawn cells and prefetch share exact `?w=` URLs. Extend `pairing.ts`'s `Cells` with `hidden?: 'first' | 'second'` and a pixel-driven `hiddenCell` helper so `GroupView`, `cellOf`, `fit.ts`, `viewport.ts`, `ComicEndProgress`, and `PageAnnotations` all agree on the visible cell for RTL solo pages while preserving two-cell reconciliation.

**Tech Stack:** TypeScript, React 19, Vitest 5 (`node`, `jsdom`, and Playwright `browser` projects), Biome.

**Spec:** `docs/superpowers/specs/2026-12-14-two-page-spread-size-and-rtl-solo-design.md`

## Global Constraints

- Web-only change under `web/` plus `docs/status.md` and `docs/notes.md`; no Rust or schema changes.
- Preserve every closed two-page invariant: `wide` is strictly joined spreads; both `<PageView>`s stay mounted; cell visibility follows drawn pixels (`drawn.first === drawn.second`); prefetch URLs match drawn URLs (O110).
- Say "directory", never "folder". Comments state why, never history (`scripts/check-comments.mjs`).
- Hand-mutate each defect against its new tests and watch them fail before trusting them (`AGENTS.md`).
- Do not push or open a PR when finished; leave the verified branch ready in `.claude/worktrees/o892-o893-two-page`.

## Review Focus

1. **Mid-flick solo ↔ pair transition in RTL two-page mode:** Leaving an RTL solo page onto a pair while both cells still draw the solo URL must keep the left cell hidden (never jumping the solo page left for a frame) — pinned in Task 2 (`pairing.test.ts` + `GroupView.test.tsx`).
2. **Annotations on an RTL solo page (mount and buffered turn):** Both cells share the same mirrored `src`; `PageAnnotations` must skip `[aria-hidden="true"]` and re-target when `drawn` settles so note boxes and margin tabs sit on the visible right cell — pinned in Task 2 (`Annotations.test.tsx` + `App.test.tsx`) and Task 3 (`regroup.browser.test.tsx`).
3. **Final page standing alone in RTL two-page mode (`endCell`):** On an odd-length RTL volume, `data-comic-end-cell` must sit on the visible right `<img>`, not the hidden left mirror, so volume completion records — pinned in Task 2 (`GroupView.test.tsx` + `App.test.tsx`) and Task 3 (`regroup.browser.test.tsx`).
4. **O110 prefetch match on two-page spreads across resize and zoom:** Prefetch must warm the exact full-width `?w=` rung that a joined spread draws at in two-page mode, and re-warm it when resize or zoom moves the rung — pinned in Task 1 (`prefetch.test.ts` + `App.test.tsx`).
5. **Compare mode with a joined spread:** In `layout === 'compare'`, each edition occupies half the viewport beside its companion, so a joined spread must keep the half-width rung — pinned in Task 1 (`App.test.tsx`).

---

### Task 1: Size joined spreads in two-page mode by the full viewport (O892)

**Files:**
- Modify: `web/src/pageSize.ts:56-73`
- Modify: `web/src/modules/prefetch.ts:93-209`
- Modify: `web/src/App.tsx:1926-2032,2780-2795`
- Test: `web/tests/pageSize.test.ts`
- Test: `web/tests/modules/prefetch.test.ts`
- Test: `web/tests/App.test.tsx`

**Interfaces:**
- Produces:
  - `pageBoxLongEdge(windowWidth: number, windowHeight: number, mode: 'single' | 'two' | 'scroll', wide?: boolean): number` in `web/src/pageSize.ts`
  - `SlotGroup` with optional `spread?: true` and `PrefetchTarget` with optional `spread?: true` in `web/src/modules/prefetch.ts`

- [ ] **Step 1: Write failing tests for `pageBoxLongEdge(..., true)` and spread `prefetchTargets`**

In `web/tests/pageSize.test.ts`, add cases under `describe('pageBoxLongEdge', ...)` verifying:
- `pageBoxLongEdge(1440, 900, 'two', false)` is `900` (`requestedLongEdge(..., 1, 1)` is `1024`), while `pageBoxLongEdge(1440, 900, 'two', true)` is `1440` (`requestedLongEdge(..., 1, 1)` is `1536`).
- `pageBoxLongEdge(1385, 512, 'two', true)` is `1385`.
- Portrait `pageBoxLongEdge(390, 844, 'two', true)` is `844` (same as `wide = false`).

In `web/tests/modules/prefetch.test.ts`, add a case under `describe('prefetchTargets', ...)` verifying that when `grouping` contains `{ slots: [2, 3], spread: true }` beside ordinary pairs `{ slots: [0, 1] }` and `{ slots: [4, 5] }`, targets from the spread group include `spread: true` while ordinary pairs omit `spread`.

- [ ] **Step 2: Run the new unit tests and verify they fail**

Run: `pnpm -C web exec vitest run tests/pageSize.test.ts tests/modules/prefetch.test.ts`
Expected: FAIL on the new `wide = true` and `spread: true` assertions.

- [ ] **Step 3: Implement `wide` in `web/src/pageSize.ts` and `spread` in `web/src/modules/prefetch.ts`**

- In `web/src/pageSize.ts`, extend `pageBoxLongEdge(windowWidth, windowHeight, mode, wide = false)` so width is halved only when `mode === 'two' && !wide`.
- In `web/src/modules/prefetch.ts`, add `spread?: true` to `SlotGroup` and `PrefetchTarget`, collect slots belonging to `group.spread === true` groups inside `prefetchTargets`, and include `spread: true` on matching targets (omitting the property otherwise).

- [ ] **Step 4: Run unit tests to verify they pass**

Run: `pnpm -C web exec vitest run tests/pageSize.test.ts tests/modules/prefetch.test.ts`
Expected: PASS.

- [ ] **Step 5: Write failing `App.test.tsx` tests for two-page spread drawing, O110 prefetch, resize/zoom re-warming, and compare mode**

In `web/tests/App.test.tsx` (under `describe('prefetch', ...)` and compare tests), add tests that open an edition containing ordinary pairs and a joined spread (`{ page: 2, half: 'R' }, { page: 2, half: 'L' }`):
- In `two` mode at `1440 × 900` (`dpr = 1`), an ordinary pair draws at `?w=1024`, a joined spread draws at `?w=1536`, and prefetch before turning onto the spread warmed the exact `?w=1536` URL (O110).
- Resizing `innerWidth` (or pressing `=` to zoom) in `two` mode moves the spread's rung and re-warms the new spread URL before the turn.
- In `compare` mode (`layout: 'compare'`) at `1440 × 900`, the joined spread stays at `?w=1024` (half-width cell beside the companion edition).

- [ ] **Step 6: Run the new `App.test.tsx` tests and verify they fail**

Run: `pnpm -C web exec vitest run tests/App.test.tsx -t "spread"`
Expected: FAIL (spread draws and prefetches at `?w=1024` instead of `?w=1536`).

- [ ] **Step 7: Wire `spreadLongEdge` in `web/src/App.tsx`**

- Beside `pageLongEdge` (`App.tsx:1926`), compute:
  `spreadLongEdge = mode === 'two' ? requestedLongEdge(pageBoxLongEdge(viewportWidth, window.innerHeight, 'two', true), window.devicePixelRatio, 1 / view.w) : pageLongEdge`.
- In the prefetch effect (`App.tsx:1996-2032`), pass `target.spread ? spreadLongEdge : pageLongEdge` to `pageUrl` and include `spreadLongEdge` in the effect's dependency array.
- Above `pageAt` (`App.tsx:2782`), collect `spreadSlots` from `grouped` (`group.spread === true`) and pass `spreadSlots.has(slot) ? spreadLongEdge : pageLongEdge` to `pageUrl`.

- [ ] **Step 8: Run tests, typecheck, biome, and hand-mutation check**

Run: `pnpm -C web exec vitest run tests/pageSize.test.ts tests/modules/prefetch.test.ts tests/App.test.tsx && pnpm -C web typecheck && pnpm -C web lint`
Expected: PASS. Verify by hand-reverting `spreadSlots.has(slot)` in `pageAt` and `target.spread` in prefetch (one at a time) that the new tests fail, then restore.

- [ ] **Step 9: Commit Task 1**

```bash
git add web/src/pageSize.ts web/src/modules/prefetch.ts web/src/App.tsx web/tests/pageSize.test.ts web/tests/modules/prefetch.test.ts web/tests/App.test.tsx
git commit -m "Fetch joined spreads at full width in two-page mode"
```

---

### Task 2: Place RTL unpartnered pages in the right cell (O893)

**Files:**
- Modify: `web/src/pairing.ts:185-346`
- Modify: `web/src/GroupView.tsx:1-200`
- Modify: `web/src/Annotations.tsx:520-635`
- Modify: `web/src/App.tsx:3604-3646`
- Test: `web/tests/pairing.test.ts`
- Test: `web/tests/modules/fit.test.ts`
- Test: `web/tests/GroupView.test.tsx`
- Test: `web/tests/Annotations.test.tsx`
- Test: `web/tests/App.test.tsx`

**Interfaces:**
- Produces:
  - `Cells` with `hidden?: 'first' | 'second'` in `web/src/pairing.ts` (`'first'` for RTL solo, `'second'` for LTR solo and joined spreads, omitted for ordinary pairs)
  - `hiddenCell(target: Cells, drawn: { first?: string; second?: string }, reading: 'rtl' | 'ltr'): 'first' | 'second' | undefined` in `web/src/pairing.ts`
  - `cellOf(group: Group, reading: 'rtl' | 'ltr', slot: number): Cell` returning `'second'` for RTL solo, `'first'` for LTR solo, `'only'` for spreads
  - `PageAnnotations` accepting optional `drawn?: unknown` and skipping `[aria-hidden="true"]` candidate images in `web/src/Annotations.tsx`

- [ ] **Step 1: Write/update failing unit tests in `pairing.test.ts`, `fit.test.ts`, `GroupView.test.tsx`, and `Annotations.test.tsx`**

- `web/tests/pairing.test.ts`:
  - Update `cellsFor` expectations to include `hidden: 'second'` on joined spreads and LTR solo, `hidden: 'first'` on RTL solo, and no `hidden` on pairs.
  - Update `cellOf({ slots: [7] }, 'rtl', 7)` to expect `'second'` (keeping `'ltr'` as `'first'` and spreads as `'only'`).
  - Add `describe('hiddenCell', ...)`: initial mount (`drawn: {}`) returns `'first'` for RTL solo, `'second'` for LTR solo and spreads, `undefined` for pairs; mid-flick `target = pair` with `drawn = { first: 'a', second: 'a' }` returns `'first'` in `rtl` and `'second'` in `ltr`; `target = solo` with `drawn = { first: 'a', second: 'b' }` returns `undefined` in both directions.
- `web/tests/modules/fit.test.ts`:
  - Update `hugForCell(cellOf({ slots: [7] }, 'rtl', 7))` to `'left-edge'` and assert `hugForCell(cellOf({ slots: [7] }, 'ltr', 7))` is `'right-edge'`.
- `web/tests/GroupView.test.tsx`:
  - Update the `reading: 'rtl'` solo tests (`GroupView.test.tsx:119,129,144,158,192`) to assert `firstCell` (left) is `visibility: 'hidden'` + `aria-hidden="true"` and `secondCell` (right) is visible for RTL solo, and add matching `reading: 'ltr'` solo cases verifying `secondCell` is hidden and `firstCell` is visible.
  - Add an RTL mid-flick test (`group: paired, reading: 'rtl', drawn: { first: 'a.png', second: 'a.png' }`) verifying `firstCell` stays hidden and `secondCell` stays visible.
  - Add `observeEnd` tests verifying `data-comic-end-cell` sits only on `secondCell`'s `<img>` for RTL solo, only on `firstCell`'s `<img>` for LTR solo and spreads, and on both `<img>`s for pairs.
  - Keep node identity test passing across `paired → solo (rtl) → spread → paired`.
- `web/tests/Annotations.test.tsx`:
  - Add a test with two `<img src="page.jpg">` elements where the first sits inside `<div aria-hidden="true">` and the second is visible at `left: 500`, asserting `PageAnnotations` positions its layer over the second (`left: 500`), not the first.
  - Add a test where `drawn` updates from a previous pair to a mirrored solo (`aria-hidden="true"` newly set on the first cell), asserting `PageAnnotations` re-targets and measures the visible second cell.

- [ ] **Step 2: Run the unit/jsdom tests and verify they fail**

Run: `pnpm -C web exec vitest run tests/pairing.test.ts tests/modules/fit.test.ts tests/GroupView.test.tsx tests/Annotations.test.tsx`
Expected: FAIL on the new RTL solo placement, `hiddenCell`, `endCell`, and `PageAnnotations` hidden-mirror assertions.

- [ ] **Step 3: Implement changes in `pairing.ts`, `GroupView.tsx`, `Annotations.tsx`, and `App.tsx`**

- `web/src/pairing.ts`:
  - Add `hidden?: 'first' | 'second'` to `Cells`; in `cellsFor`, set `hidden: !spread && reading === 'rtl' ? 'first' : 'second'` when `alone` is true.
  - Export `hiddenCell(target, drawn, reading)`: compute `alone = secondCellAlone(target, drawn)`; if `!alone` return `undefined`; otherwise return `target.hidden ?? (reading === 'rtl' ? 'first' : 'second')`.
  - In `cellOf`, when `!cells.wide && cells.alone`, return `cells.hidden === 'first' ? 'second' : 'first'`.
- `web/src/GroupView.tsx`:
  - Call `const hidden = hiddenCell(cells, drawn, reading)` and derive `alone = hidden !== undefined`, `firstHidden = !wide && hidden === 'first'`, `secondHidden = !wide && hidden === 'second'`.
  - Apply `visibility: 'hidden'` and `aria-hidden="true"` to the left cell when `firstHidden`, and to the right cell when `secondHidden` (keeping `wide` collapsing the right cell to `width: 0` with `aria-hidden={alone || undefined}`, and omitting `seamStyle` on both cells whenever `alone`).
  - Pass `endCell={observeEnd && cells.hidden !== 'first'}` to the left `PageView` and `endCell={observeEnd && cells.hidden !== 'second'}` to the right `PageView`.
- `web/src/Annotations.tsx` & `web/src/App.tsx`:
  - In `PageAnnotations`, accept optional `drawn?: unknown`, include `drawn` in the subscribing `useLayoutEffect`'s dependency array `[match, hug, drawn]`, and filter `images` to `!candidate.closest('[aria-hidden="true"]')` (falling back to `images` if empty) before calling `find`.
  - In `App.tsx:3605`, pass `drawn={drawnSrcs}` to the non-scroll `<PageAnnotations>`.

- [ ] **Step 4: Run unit/jsdom tests and check existing `App.test.tsx`**

Run: `pnpm -C web exec vitest run tests/pairing.test.ts tests/modules/fit.test.ts tests/GroupView.test.tsx tests/Annotations.test.tsx tests/App.test.tsx`
Expected: PASS (if any existing `App.test.tsx` test assumed RTL solo hid the second cell, inspect and verify whether it pinned the old O893 bug before updating).

- [ ] **Step 5: Write failing `App.test.tsx` tests for RTL solo cell, `endCell`, and annotation margin side**

In `web/tests/App.test.tsx`, add tests in `two` mode on an `rtl` edition:
- Turning onto an odd last page (or a `b`-split solo page) marks the left cell `aria-hidden="true"` and keeps the right cell visible (`[true, false]`).
- When that RTL solo page is the final group, `data-comic-end-cell` sits on the right `<img>` and not the left `<img>`.
- Opening a note on that RTL solo page places the margin tab on the right (`tabSide === 'right'`, matching `hug === 'left-edge'`).

- [ ] **Step 6: Verify tests pass, run typecheck/lint, and hand-mutate**

Run: `pnpm -C web exec vitest run tests/pairing.test.ts tests/modules/fit.test.ts tests/GroupView.test.tsx tests/Annotations.test.tsx tests/App.test.tsx && pnpm -C web typecheck && pnpm -C web lint`
Expected: PASS. Hand-mutate (1) `cellsFor` back to `hidden: 'second'` for RTL solo, (2) `PageAnnotations`'s `[aria-hidden="true"]` filter removed, (3) `endCell` back to `observeEnd` on `first` — confirm each mutation turns its new test red, then restore.

- [ ] **Step 7: Commit Task 2**

```bash
git add web/src/pairing.ts web/src/GroupView.tsx web/src/Annotations.tsx web/src/App.tsx web/tests/pairing.test.ts web/tests/modules/fit.test.ts web/tests/GroupView.test.tsx web/tests/Annotations.test.tsx web/tests/App.test.tsx
git commit -m "Place right-to-left unpartnered pages in the right cell"
```

---

### Task 3: Browser-project tests for O892 and O893 in real Chromium layout

**Files:**
- Modify: `web/tests/regroup.browser.test.tsx`

**Interfaces:**
- Consumes: Task 1's spread sizing in `App.tsx`, Task 2's RTL solo placement in `GroupView.tsx` / `Annotations.tsx`.

- [ ] **Step 1: Update existing RTL `b` test and add browser tests for O892 and O893 in `web/tests/regroup.browser.test.tsx`**

- Update lines 385 and 390 of `web/tests/regroup.browser.test.tsx` so pressing `b` on RTL `page 6 | page 5` produces `'(page 5) | page 5'` (page 5 stays on the right instead of jumping left).
- Add a browser test for **O893 (odd-length RTL volume)**: open a 3-page RTL edition in `two` mode at `1440 × 900`, verify `page 2 | page 1`, press `ArrowLeft`, verify `'(page 3) | page 3'` with the visible `<img>` in the right half (`rect.left >= 700`) and the left cell `visibility: hidden` / `aria-hidden="true"`, and verify completion saves slot 2 (`data-comic-end-cell` on the visible right image).
- Add a browser test for **O893 (annotation overlay on RTL solo page)**: on that RTL solo page (after turning from `page 2 | page 1`), verify a note region / margin tab renders inside the right half (`left >= 700`), not over the blank left half.
- Add a browser test for **O892 (spread `?w=` in two-page mode)**: open an edition with an ordinary pair followed by a joined spread in `two` mode at `1440 × 900`, verify ordinary pair `<img>` URLs carry `?w=1024` and the joined spread `<img>` carries `?w=1536` and spans full width (`rect.width >= 1400`).

- [ ] **Step 2: Run the browser test file and hand-mutate**

Run: `pnpm -C web exec vitest run --project browser tests/regroup.browser.test.tsx`
Expected: PASS in Chromium, Firefox, and WebKit (matching `vite.config.ts` browser instances).
Hand-mutate `pageBoxLongEdge` (O892) and `cellsFor` (O893) one at a time and watch the new browser tests fail, then restore.

- [ ] **Step 3: Commit Task 3**

```bash
git add web/tests/regroup.browser.test.tsx
git commit -m "Add browser tests for two-page spread size and RTL solo placement"
```

---

### Task 4: Real-material verification, docs closeout (`status.md` + `notes.md`), local gate, review, and claim check

**Files:**
- Modify: `docs/status.md` (close O892 and O893 rows, update closed list and open/closed counts, update recounted web test counts)
- Modify: `docs/notes.md` (add measurement section for O892 + O893)
- Evidence: `/home/davey/.local/state/agents/taiyaku/web-two-page-o892-o893/evidence/`
- Handoff: `/home/davey/.local/state/agents/taiyaku/web-two-page-o892-o893/handoff.md`

- [ ] **Step 1: Real-material check on a scratch server (`127.0.0.1:4399`)**

- Copy `/home/davey/temp/manga-test/library.db` to `/home/davey/.local/state/agents/taiyaku/web-two-page-o892-o893/scratch/server/library.db` (record `sha256sum` and marker first; never write into `manga-test/`), pause root 1 (`scan_interval_secs = 0`), scan only `/home/davey/.local/state/agents/taiyaku/pdf-reading-pr2/scratch/pr2-library` with `--root` pointing strictly at that directory.
- Build the web bundle from the worktree (`pnpm -C web build --outDir .../scratch/server/dist`), serve on `127.0.0.1:4399` (check port free first), and verify with headless Playwright at `1440 × 900` and `390 × 844`:
  - `Dinomania` page 4 spread and `spreads.pdf` blue/cyan spreads request `?w=1536` in two-page mode at `1440 × 900` (served `1536×1035` and `1536×1024`), while paired pages request `?w=1024`; at `390 × 844`, both request `?w=1024`.
  - `r2l.pdf` page 3 (and a CBZ manga volume from `manga-test` with `b` / odd page) renders solo in the right cell (`x = 720`, visible) with the left cell hidden (`visibility: hidden`, `aria-hidden="true"`).
  - Save screenshots and request summary in `/home/davey/.local/state/agents/taiyaku/web-two-page-o892-o893/evidence/`.
  - Offer Davey the live server if he wants to inspect before stopping it (or stop cleanly by PID and verify `manga-test/` untouched).

- [ ] **Step 2: Update `docs/status.md` and `docs/notes.md`**

- Close O892 and O893 in `docs/status.md` (checkboxes `[x]`, rewritten rows stating what was done and what remains, add `O892` and `O893` to the "are now closed ... leaving" sentence, update closed/open counts there and in "What remains: the N open items" under "What comes next", update web node/jsdom/browser test counts after recounting).
- Add a concise section in `docs/notes.md` recording the real-material before/after measurements and hand-mutation checks.
- Run `scripts/check-comments.mjs` and doc checks.

- [ ] **Step 3: Run full local gate `scripts/check-all.sh` (checking load < 32 and no other taiyaku heavy job first)**

- Send output to `/home/davey/.local/state/agents/taiyaku/web-two-page-o892-o893/scratch/gate.log` and inspect summary lines + exit status + `all green` line.

- [ ] **Step 4: Whole-branch review and pre-merge claim check**

- Dispatch a fresh review subagent over the full diff `origin/main...HEAD`. Fix any findings, re-verify, and run a claim check verifying every figure, test name, and prose claim in `docs/status.md` and `docs/notes.md` against code and measured logs.
- Update `/home/davey/.local/state/agents/taiyaku/web-two-page-o892-o893/handoff.md` with the final verified head, gate line, review findings, and draft PR title/body — **without pushing or opening the PR**.
