# Web Reader Fullscreen Toggle Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a browser `Fullscreen API` toggle button and `f` keyboard shortcut to both the web page reader and book reader, moving book Two pages from `f` to `F`.

**Architecture:** A shared `web/src/fullscreen.ts` module encapsulates `Fullscreen API` capability detection, Safari `webkit*` fallbacks, safe promise handling, and a `useFullscreen()` hook that syncs with `fullscreenchange`, handles Escape in capture, and exits on unmount or when a pending entry completes after unmount. A shared `web/src/modules/fullscreen.ts` `ReaderModule` (`defaults: {}`, `TOGGLE_KEY = 'f'`) registers in both readers so `buildRegistry` enforces collision checks and Help stays generated from live modules. `TopBar.tsx` renders an optional `.reader-icon-button.reader-fullscreen` before Settings, hidden in `PHONE_LAYOUT` when inactive.

**Tech Stack:** TypeScript, React 19, Vitest (`node`, `jsdom`, and Playwright `browser` projects), CSS.

**Spec:** `docs/superpowers/specs/2026-12-15-reader-fullscreen-design.md`

## Global Constraints

- Fullscreen targets `document.documentElement` so `data-theme` tokens (`web/src/theme.ts`), modal `<dialog>` elements, and fixed overlays stay intact.
- Support standard `Fullscreen API` (`fullscreenEnabled`, `fullscreenElement`, `requestFullscreen`, `exitFullscreen`, `fullscreenchange`) with Safari `webkit*` fallbacks.
- Keep `modules/fullscreen.ts` at `defaults: {}` so `Settings.tsx` generates no empty section.
- Use `f` for fullscreen in both readers and `F` for book Two pages (`TWO_PAGES_KEY` in `web/src/modules/bookLayout.ts`).
- Follow `AGENTS.md`: work in a clean git worktree from `origin/main` (copying `web/node_modules`, never symlinking); no history markers in added comments (`scripts/check-comments.mjs`); hand-mutate each new test to watch it fail; report `scripts/check-all.sh`'s last line verbatim.

## Review Focus

1. **Rejected fullscreen promise:** `requestFullscreen()` or `exitFullscreen()` rejecting (e.g. non-gesture or policy block) must swallow the rejection cleanly without unhandled promise errors. (Pinned in Task 1.)
2. **Safari `webkit*`-prefixed API:** A document exposing only `webkitFullscreenEnabled`, `webkitFullscreenElement`, `webkitRequestFullscreen`, `webkitExitFullscreen`, and `webkitfullscreenchange` must work identically to the standard API. (Pinned in Task 1.)
3. **Unsupported browser (e.g. iPhone Safari):** When `canFullscreen()` is false, `TopBar` draws no fullscreen button, `Help` omits the Fullscreen row, and pressing `f` is unclaimed (`defaultPrevented === false`). (Pinned in Tasks 2, 3, and 4.)
4. **`Escape` keydown arriving while fullscreen is active:** Both readers must exit fullscreen rather than closing panels or navigating out of the reader. (Pinned in Tasks 3 and 4.)
5. **Phone layout (`width < 900px` or `height < 500px`) in a fullscreen-capable browser:** `.reader-fullscreen` hides via CSS when inactive so phone Tab-ring stops remain unchanged. It remains visible outside `PHONE_LAYOUT` and when active (`aria-pressed="true"`). If the focused Exit button disappears, focus moves to Settings. (Pinned in Tasks 2 and 3.)

---

### Task 1: Fullscreen API helper, `useFullscreen` hook, and `fullscreenModule`

**Files:**
- Create: `web/src/fullscreen.ts`
- Create: `web/src/modules/fullscreen.ts`
- Create: `web/tests/fullscreen.test.ts`
- Create: `web/tests/fullscreen.test.tsx`

**Interfaces:**
- Produces in `web/src/modules/fullscreen.ts`:
  - `export const TOGGLE_KEY = 'f'`
  - `export const TOGGLE_INTENT = 'fullscreen:toggle'`
  - `export const fullscreenModule: ReaderModule<Record<string, never>>` (`id: 'fullscreen'`, `label: 'Fullscreen'`, `defaults: {}`, `keys: [{ key: TOGGLE_KEY, intent: TOGGLE_INTENT, label: 'enter or leave fullscreen' }]`)
- Produces in `web/src/fullscreen.ts`:
  - `export interface FullscreenState { supported: boolean; active: boolean; toggle: () => void }`
  - `export function canFullscreen(doc?: FullscreenDoc): boolean`
  - `export function isFullscreen(doc?: FullscreenDoc): boolean`
  - `export function exitFullscreen(doc?: FullscreenDoc): void`
  - `export function toggleFullscreen(doc?: FullscreenDoc): void`
  - `export function useFullscreen(): FullscreenState`

- [ ] **Step 1: Write failing unit tests in `web/tests/fullscreen.test.ts`**

Test `canFullscreen`, `isFullscreen`, `toggleFullscreen`, `exitFullscreen`, and `fullscreenModule`:
- `canFullscreen` returns `true` for standard `fullscreenEnabled` + `documentElement.requestFullscreen`, `true` for Safari `webkitFullscreenEnabled` + `documentElement.webkitRequestFullscreen`, and `false` when disabled or missing.
- `isFullscreen` reads `fullscreenElement ?? webkitFullscreenElement`.
- `toggleFullscreen` calls `documentElement.requestFullscreen()` when inactive, `doc.exitFullscreen()` when active, falls back to `webkit*` methods, is a no-op when unsupported, and catches rejected promises without unhandled rejections.
- `exitFullscreen` calls `exitFullscreen` / `webkitExitFullscreen` only when active and catches rejections.
- `fullscreenModule` has `id: 'fullscreen'`, `defaults: {}`, and key `'f'` mapped to `'fullscreen:toggle'`.

- [ ] **Step 2: Write failing hook tests in `web/tests/fullscreen.test.tsx`**

Test `useFullscreen()` in jsdom using stubbed `document` fullscreen properties:
- Reports `{ supported: false, active: false }` when `fullscreenEnabled` is falsy.
- Reports `{ supported: true, active: false }` when supported, updates `active` to `true` on `fullscreenchange` (and `webkitfullscreenchange`), and back to `false` when exited.
- Calling `toggle()` enters fullscreen when inactive and exits when active.
- Unmounting the component calls `exitFullscreen()` when `isFullscreen(document)` is `true`, and does not call it when `false`.

- [ ] **Step 3: Run tests to verify they fail**

Run: `pnpm -C web exec vitest run tests/fullscreen.test.ts tests/fullscreen.test.tsx`
Expected: FAIL (modules not found).

- [ ] **Step 4: Implement `web/src/modules/fullscreen.ts` and `web/src/fullscreen.ts`**

- Implement `fullscreenModule` following `web/src/modules/settings.ts` (`defaults: {}`, no settings fields).
- Implement `web/src/fullscreen.ts` with a narrow `FullscreenDoc` structural type (so node tests pass plain objects without a DOM), safe `Promise.resolve(...).catch(() => {})` wrapping, `fullscreenchange` + `webkitfullscreenchange` listeners in `useFullscreen()`, and unmount cleanup calling `exitFullscreen()`.

- [ ] **Step 5: Run tests and verify they pass**

Run: `pnpm -C web exec vitest run tests/fullscreen.test.ts tests/fullscreen.test.tsx`
Expected: PASS (all assertions green).

- [ ] **Step 6: Commit**

```bash
git add web/src/fullscreen.ts web/src/modules/fullscreen.ts web/tests/fullscreen.test.ts web/tests/fullscreen.test.tsx
git commit -m "Add fullscreen helper hook and reader module"
```

---

### Task 2: `TopBar` and `Chrome` fullscreen button and responsive CSS

**Files:**
- Modify: `web/src/TopBar.tsx`
- Modify: `web/src/Chrome.tsx`
- Modify: `web/src/styles/reader.css`
- Modify: `web/tests/TopBar.test.tsx`
- Modify: `web/tests/Chrome.test.tsx`

**Interfaces:**
- Consumes: `TOGGLE_KEY as FULLSCREEN_KEY` from `./modules/fullscreen`.
- Produces:
  - `TopBarProps['fullscreen']?: { active: boolean; onToggle: () => void }`
  - `ChromeProps['fullscreen']?: { active: boolean; onToggle: () => void }`

- [ ] **Step 1: Write failing tests in `web/tests/TopBar.test.tsx` and `web/tests/Chrome.test.tsx`**

In `web/tests/TopBar.test.tsx`:
- Renders no fullscreen button when `fullscreen` prop is omitted.
- When `fullscreen={{ active: false, onToggle }}` is passed, renders a `.reader-icon-button.reader-fullscreen` before Settings with visually hidden text `Enter fullscreen`, `title="Enter fullscreen (f)"`, `aria-pressed="false"`, `aria-hidden="true"` SVG, and clicking calls `onToggle`.
- When `fullscreen={{ active: true, onToggle }}` is passed, updates label to `Exit fullscreen`, `title="Exit fullscreen (f)"`, `aria-pressed="true"`, and draws the exit-corners SVG path.

In `web/tests/Chrome.test.tsx`:
- Threads `fullscreen` through to `TopBar` when given, and omits it when not given.

- [ ] **Step 2: Run tests to verify they fail**

Run: `pnpm -C web exec vitest run tests/TopBar.test.tsx tests/Chrome.test.tsx`
Expected: FAIL on the new fullscreen cases.

- [ ] **Step 3: Implement `TopBar.tsx`, `Chrome.tsx`, and `styles/reader.css`**

- In `web/src/TopBar.tsx`: add optional `fullscreen?: { active: boolean; onToggle: () => void }` to `TopBarProps`; render the `.reader-icon-button.reader-fullscreen` button immediately before the Settings button when `fullscreen` is defined, with corner-outward paths when inactive and corner-inward paths when active (`viewBox="0 0 24 24"`, `aria-hidden="true"`).
- In `web/src/Chrome.tsx`: accept `fullscreen?: { active: boolean; onToggle: () => void }` on `ChromeProps` and pass it to `<TopBar />`.
- In `web/src/styles/reader.css`: under `@media (width < 900px) or (height < 500px)` (`PHONE_LAYOUT`), hide `.reader-fullscreen:not([aria-pressed="true"])` with `display: none`, keeping Exit visible while active.

- [ ] **Step 4: Run tests and verify they pass**

Run: `pnpm -C web exec vitest run tests/TopBar.test.tsx tests/Chrome.test.tsx`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add web/src/TopBar.tsx web/src/Chrome.tsx web/src/styles/reader.css web/tests/TopBar.test.tsx web/tests/Chrome.test.tsx
git commit -m "Add fullscreen toggle button to reader TopBar and Chrome"
```

---

### Task 3: Page reader wiring (`registry.ts`, `keyplan.ts`, `App.tsx`)

**Files:**
- Modify: `web/src/modules/registry.ts`
- Modify: `web/src/keyplan.ts`
- Modify: `web/src/App.tsx`
- Modify: `web/tests/keyplan.test.ts`
- Modify: `web/tests/App.test.tsx`
- Modify: `web/tests/App.browser.test.tsx`

**Interfaces:**
- Consumes: `fullscreenModule`, `TOGGLE_INTENT as FULLSCREEN_TOGGLE_INTENT` from `./modules/fullscreen`; `useFullscreen` from `./fullscreen`.
- Produces:
  - `Guards['fullscreenSupported']: boolean` in `web/src/keyplan.ts`.

- [ ] **Step 1: Write failing tests in `web/tests/keyplan.test.ts` and `web/tests/App.test.tsx`**

In `web/tests/keyplan.test.ts`:
- Update `CALM` with `fullscreenSupported: true`.
- `f` (`FULLSCREEN_TOGGLE_INTENT`) dispatches `{ kind: 'module', intent: FULLSCREEN_TOGGLE_INTENT }` when `fullscreenSupported: true`, and returns `undefined` (unclaimed) when `fullscreenSupported: false`.

In `web/tests/App.test.tsx`:
- When `Fullscreen API` is supported, `f` calls `requestFullscreen` / `exitFullscreen`, the `Enter fullscreen` / `Exit fullscreen` button appears in `TopBar` and toggles fullscreen, `Help` lists `f` under `Fullscreen`, `Settings` adds no empty `Fullscreen` section, and `Escape` while fullscreen exits fullscreen instead of leaving the reader.
- When `Fullscreen API` is unsupported (jsdom default), no fullscreen button is drawn, `Help` omits `Fullscreen`, and pressing `f` is unclaimed (`defaultPrevented === false`).

- [ ] **Step 2: Run tests to verify they fail**

Run: `pnpm -C web exec vitest run tests/keyplan.test.ts tests/App.test.tsx`
Expected: FAIL on the new fullscreen tests.

- [ ] **Step 3: Implement `registry.ts`, `keyplan.ts`, and `App.tsx`**

- Register `fullscreenModule` in `web/src/modules/registry.ts`.
- In `web/src/keyplan.ts`: add `fullscreenSupported` to `Guards`; when `intent.kind === 'module' && intent.intent === FULLSCREEN_TOGGLE_INTENT && !guards.fullscreenSupported`, return `undefined`.
- In `web/src/App.tsx`: call `const fullscreen = useFullscreen()`, pass `fullscreenSupported: fullscreen.supported` into `keyPlan`, handle `FULLSCREEN_TOGGLE_INTENT` via the ref to `fullscreen.toggle`, pass the supported control to `<Chrome />`, and filter `fullscreenModule` out of `<Help modules={...} />` when unsupported. The hook handles Escape in capture, before the reader's key plan and focused controls.

- [ ] **Step 4: Update `web/tests/App.browser.test.tsx` for desktop vs phone TopBar stops**

- At `1440×900`, `Enter fullscreen` is visible in `TopBar` and sits in the Tab ring between `Compare editions` and `Settings`; at `390×844` and `768×1024` (`PHONE_LAYOUT`), `.reader-fullscreen` is hidden when inactive so the phone Tab ring and button overlap checks stay unchanged.
- Add a browser test verifying `Enter fullscreen` is visible and clickable at `1440×900` and hidden at `390×844`.

- [ ] **Step 5: Run unit, jsdom, and browser tests for the page reader**

Run:
- `pnpm -C web exec vitest run tests/keyplan.test.ts tests/modules/help.test.ts tests/Settings.test.tsx tests/App.test.tsx`
- `pnpm -C web exec vitest run --project browser tests/App.browser.test.tsx`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add web/src/modules/registry.ts web/src/keyplan.ts web/src/App.tsx web/tests/keyplan.test.ts web/tests/App.test.tsx web/tests/App.browser.test.tsx
git commit -m "Wire fullscreen toggle and shortcut into page reader"
```

---

### Task 4: Book reader wiring & move Two pages key from `f` to `F`

**Files:**
- Modify: `web/src/modules/bookLayout.ts`
- Modify: `web/src/BookReader.tsx`
- Modify: `web/tests/BookReader.test.tsx`
- Modify: `web/tests/TopBar.test.tsx` (update `twoPagesKey` example fixtures from `'f'` to `'F'`)
- Modify: `web/tests/bookLayoutPasses.browser.test.tsx`
- Modify: `web/tests/bookVerticalTwoPages.spread.browser.test.tsx`

**Interfaces:**
- Consumes: `fullscreenModule`, `TOGGLE_INTENT as FULLSCREEN_TOGGLE_INTENT` from `./modules/fullscreen`; `useFullscreen` from `./fullscreen`.
- Produces: `TWO_PAGES_KEY = 'F'` in `web/src/modules/bookLayout.ts`.

- [ ] **Step 1: Update Two pages shortcut assertions and add failing fullscreen tests in `web/tests/BookReader.test.tsx`**

- Update existing Two pages tests in `web/tests/BookReader.test.tsx`, `web/tests/bookLayoutPasses.browser.test.tsx`, `web/tests/bookVerticalTwoPages.spread.browser.test.tsx`, and `web/tests/TopBar.test.tsx` from `f` to `F`.
- Add tests in `web/tests/BookReader.test.tsx`:
  - When supported: `f` toggles fullscreen, TopBar renders `Enter fullscreen` / `Exit fullscreen` and calls `requestFullscreen` / `exitFullscreen`, `Help` lists `f` under `Fullscreen` and `F` under `Layout`, `Escape` while fullscreen exits fullscreen without closing panels or leaving, and `F` still toggles Two pages while paged.
  - When unsupported: no fullscreen button in TopBar, `Help` omits `Fullscreen`, and pressing `f` does not call `preventDefault`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `pnpm -C web exec vitest run tests/BookReader.test.tsx`
Expected: FAIL on the `F` Two-pages assertions and new fullscreen assertions.

- [ ] **Step 3: Implement `web/src/modules/bookLayout.ts` and `web/src/BookReader.tsx`**

- In `web/src/modules/bookLayout.ts`: change `export const TWO_PAGES_KEY = 'F'` (update doc comment to `F, for facing pages.`).
- In `web/src/BookReader.tsx`:
  - Add `fullscreenModule` to `BookReader`'s `registry` array.
  - Call `const fullscreen = useFullscreen()`.
  - The shared hook takes Escape while fullscreen is still active, before the focused control or reader can close a panel or leave.
  - When `own?.intent === FULLSCREEN_TOGGLE_INTENT`: only act when `fullscreen.supported` (call `event.preventDefault()` and `fullscreen.toggle()`; leave unclaimed when unsupported).
  - Pass `fullscreen={fullscreen.supported ? { active: fullscreen.active, onToggle: fullscreen.toggle } : undefined}` to `<TopBar />`.
  - Pass `modules={fullscreen.supported ? registry.all() : registry.all().filter((m) => m.id !== fullscreenModule.id)}` (or equivalent filtering on `enabledModules`) to `<Help />`.

- [ ] **Step 4: Run jsdom and browser tests for the book reader**

Run:
- `pnpm -C web exec vitest run tests/BookReader.test.tsx tests/TopBar.test.tsx`
- `pnpm -C web exec vitest run --project browser tests/bookTaps.browser.test.tsx tests/bookLayoutPasses.browser.test.tsx tests/bookVerticalTwoPages.spread.browser.test.tsx`
Expected: PASS (including `bookTaps.browser.test.tsx`'s 375×667 and 390×844 phone top-bar fit checks).

- [ ] **Step 5: Commit**

```bash
git add web/src/modules/bookLayout.ts web/src/BookReader.tsx web/tests/BookReader.test.tsx web/tests/TopBar.test.tsx web/tests/bookLayoutPasses.browser.test.tsx web/tests/bookVerticalTwoPages.spread.browser.test.tsx
git commit -m "Wire fullscreen toggle into book reader and move Two pages to F"
```

---

### Task 5: Update `docs/status.md`, hand-mutate new tests, and run full gate

**Files:**
- Modify: `docs/status.md`

- [ ] **Step 1: Hand-mutate each new behavior to verify the new tests catch it**

Per `AGENTS.md` ("Before trusting a new test, apply the defect it names by hand and watch it fail"):
- Temporarily break one assertion path in `fullscreen.ts` (e.g. skip `webkit*` fallback or unmount cleanup), `keyplan.ts` (skip the `fullscreenSupported` gate), `TopBar.tsx` (omit `aria-pressed`), and `BookReader.tsx` (leave `f` active when unsupported), run the targeted test each time to confirm it fails, then revert the mutation.

- [ ] **Step 2: Run web test suites to get exact test counts and update `docs/status.md`**

- Update the "Fullscreen mode in the reader" entry in `docs/status.md` to record that it shipped (`f` toggles fullscreen in both readers via `Fullscreen API`, button in `TopBar` hidden when inactive in `PHONE_LAYOUT` and omitted when unsupported, book Two pages moved from `f` to `F`).
- Update the web `node`, `jsdom`, and `browser` test counts in `docs/status.md` to match the verified run.

- [ ] **Step 3: Run `scripts/check-all.sh` and `scripts/check-comments.mjs`**

Run: `scripts/check-all.sh`
Expected: `all green` (or `all green, except NOT MEASURED: ...` — report the exact last line verbatim).

- [ ] **Step 4: Commit**

```bash
git add docs/status.md
git commit -m "Document reader fullscreen toggle in status.md"
```
