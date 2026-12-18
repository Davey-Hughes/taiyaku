# Web Flash Prevention (PR 1: Stability Test Toolkit, Cleanup, and CI Guards) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Consolidate `web/tests/` stability plumbing into a shared browser flash/CLS probe (`steady.ts`) and `withoutAct` helper (`act.ts`), remove all raw `IS_REACT_ACT_ENVIRONMENT` toggles across 24 test/support files, migrate 4 bespoke frame-sampling loops onto `steady.ts`, and enforce anti-flash static guards in CI (`node` project).

**Architecture:** Extract `withoutAct` into a zero-browser-dependency module (`web/tests/support/act.ts`) usable by both `jsdom` and `browser` tests, with `byHand.ts` delegating to it. Build `web/tests/support/steady.ts` on top of `act.ts`, `motion.ts`'s `eachFrame`, `wait.ts`'s `watchDrawn`, and Chromium's `PerformanceObserver({ type: 'layout-shift' })`. Pair the browser probe with `web/tests/steadyGuards.test.ts` in the CI-run `node` project (mirroring `styles/hasRestyle.css.test.ts`). PR 2 and PR 3 get their own plans once PR 1 lands.

**Tech Stack:** TypeScript, React 19, Vitest 5 (`node`, `jsdom`, and Playwright `browser` projects), Biome.

**Spec:** [docs/superpowers/specs/2026-12-17-web-flash-prevention-design.md](file:///home/davey/projects/taiyaku/docs/superpowers/specs/2026-12-17-web-flash-prevention-design.md) (§5.1 PR 1, §6).

## Global Constraints

- **Three Vitest projects (`web/vite.config.ts`):** `*.test.ts` runs in `node` (CI), `*.test.tsx` runs in `jsdom` (CI), `*.browser.test.tsx` runs in Playwright `browser` (local `scripts/check-all.sh` only).
- **No `vitest/browser` imports in `jsdom`/`node` modules:** `web/tests/support/act.ts` must have zero browser-only imports so `jsdom` tests can import it cleanly.
- **No history comments (`scripts/check-comments.mjs`):** Comments state invariants and reasons, never PR stories or past defects; cross-references may cite O-numbers, `docs/notes.md` sections, or specs.
- **No flaky timing assertions:** Browser probe tests synchronize on explicit deferred promises, frame counts, and settle predicates rather than arbitrary sleeps.
- **Per-file coverage floors (`scripts/coverage-floor.mjs`):** Must stay green on `pnpm -C web test:coverage` and full `scripts/check-all.sh`.
- **Terminology:** Say "directory", never "folder", in UI text, docs, and new code.
- **Hand-mutation check (`AGENTS.md`):** Before trusting any new guard or probe test, apply the defect it detects by hand and watch the test fail.

## Review Focus

1. **Nested or throwing `withoutAct` corrupting `IS_REACT_ACT_ENVIRONMENT`:** If an inner call or thrown error resets `IS_REACT_ACT_ENVIRONMENT` to `true` unconditionally (or leaves it `false`), subsequent tests silently hide React `act()` warnings. Pinned in Task 1 (`web/tests/support/act.test.tsx`).
2. **`jsdom` breakage from `vitest/browser` leakage:** If `withoutAct` lives inside `byHand.ts` beside `import { mouse } from './mouse'` (`cdp` from `vitest/browser`), every `jsdom` test importing it fails in CI. Pinned in Task 1 (`act.test.tsx` runs in `jsdom`).
3. **False CLS positives on clicks vs false negatives on unsupported engines:** `observeLayoutShifts()` must ignore entries with `hadRecentInput === true` and fail loudly if `layout-shift` is unsupported when required, rather than reporting `total: 0`. Pinned in Task 3 (`web/tests/support/steady.browser.test.tsx`).
4. **Sub-frame flashes escaping `rAF`-only watchers:** A transient state inserted and removed between two `requestAnimationFrame` ticks must still be caught via `MutationObserver` (`watchDrawn`) in `steady.ts`. Pinned in Task 3 (`steady.browser.test.tsx`).
5. **Namespace or aliased imports bypassing static read guards:** `import * as curation from './curation'` or `import { listProposals as fetchInbox }` in a route screen must still fail `steadyGuards.test.ts`. Pinned in Task 5 (`steadyGuards.test.ts` self-tests).

---

## File Structure

- **Create:**
  - `web/tests/support/act.ts` — `withoutAct` helper saving/restoring `globalThis.IS_REACT_ACT_ENVIRONMENT` with zero `vitest/browser` imports.
  - `web/tests/support/act.test.tsx` — `jsdom` unit tests for `withoutAct` (restoration on return, on throw, on nesting, and `jsdom` importability).
  - `web/tests/support/steady.ts` — shared browser stability probe (`observeLayoutShifts`, `watchFrames`, `whileSettling`, `expectNoLayoutShift`, `expectNoIntermediate`, `expectMovesAtMost`).
  - `web/tests/support/steady.browser.test.tsx` — Chromium self-tests proving CLS detection, `hadRecentInput` filtering, sub-frame mutation capture, and frame assertions.
  - `web/tests/steadyGuards.test.ts` — `node`-project CI guards (no direct store-managed reads or raw `fetch(` in route screens; no ungated `Loading…` markup; no raw `IS_REACT_ACT_ENVIRONMENT` assignments outside the 3 authority files).
- **Modify:**
  - `web/tests/support/byHand.ts` — delegate `byHand` to `withoutAct` and re-export `withoutAct`.
  - `web/tests/support/motion.ts` — return a `() => void` stop function from `eachFrame` (backward compatible with existing `void` callers).
  - 3 support modules + 4 `jsdom` test files + 17 `browser` test files — replace raw `IS_REACT_ACT_ENVIRONMENT` toggles with `withoutAct` / `byHand`.
  - 4 `browser` test files (`Account.browser.test.tsx`, `bookCharacters.browser.test.tsx`, `Libraries.shell.browser.test.tsx`, `Library.scanLine.browser.test.tsx`) — replace bespoke frame-sampling / move-counting loops with `steady.ts`.
  - `docs/ci.md` — document `steadyGuards.test.ts` and `steady.ts` in the web checks section.

---

### Task 1: Extract `withoutAct` (`act.ts`) and upgrade `byHand.ts`

**Files:**
- Create: `web/tests/support/act.ts`
- Create: `web/tests/support/act.test.tsx`
- Modify: `web/tests/support/byHand.ts:1-23`

**Interfaces:**
- Consumes: `globalThis.IS_REACT_ACT_ENVIRONMENT` (typed in `web/tests/support/browser-setup.ts`).
- Produces:
  - `web/tests/support/act.ts`: `export async function withoutAct<T>(run: () => T | Promise<T>): Promise<T>`
  - `web/tests/support/byHand.ts`: re-exports `withoutAct`; `export async function byHand<T>(run: () => T | Promise<T>): Promise<T>` (runs `run` inside `withoutAct`, drains 2 animation frames inside the same `withoutAct` block, returns `run`'s result).

- [ ] **Step 1: Write failing `jsdom` tests in `web/tests/support/act.test.tsx`**

Write tests covering:
1. `sets IS_REACT_ACT_ENVIRONMENT to false during run and restores the previous value (true or false) after returning`
2. `restores IS_REACT_ACT_ENVIRONMENT when run throws synchronously or rejects asynchronously`
3. `preserves false across nested withoutAct calls until the outermost call finishes`
4. `returns the resolved value from run`

- [ ] **Step 2: Run the test to confirm it fails**

Run: `pnpm -C web exec vitest run --project jsdom tests/support/act.test.tsx`
Expected: FAIL (`Cannot find module './act'`).

- [ ] **Step 3: Implement `web/tests/support/act.ts` and update `web/tests/support/byHand.ts`**

In `web/tests/support/act.ts`:
- Implement `export async function withoutAct<T>(run: () => T | Promise<T>): Promise<T>`: save `const was = globalThis.IS_REACT_ACT_ENVIRONMENT`, set `globalThis.IS_REACT_ACT_ENVIRONMENT = false`, `try { return await run() } finally { globalThis.IS_REACT_ACT_ENVIRONMENT = was }`.
- Keep zero imports from `vitest/browser` or `./mouse`.

In `web/tests/support/byHand.ts`:
- Import and re-export `withoutAct` from `./act`.
- Rewrite `byHand` to call `withoutAct(async () => { const value = await run(); for (let frame = 0; frame < 2; frame++) await new Promise((resolve) => requestAnimationFrame(resolve)); return value })`.

- [ ] **Step 4: Run `act.test.tsx` and existing `byHand` browser callers**

Run: `pnpm -C web exec vitest run --project jsdom tests/support/act.test.tsx`
Expected: PASS (4/4).

- [ ] **Step 5: Commit**

```bash
git add web/tests/support/act.ts web/tests/support/act.test.tsx web/tests/support/byHand.ts
git commit -m "Extract withoutAct helper and preserve prior act state in byHand"
```

---

### Task 2: Migrate all 24 test/support files off raw `IS_REACT_ACT_ENVIRONMENT`

**Files:**
- Modify (support modules, 3):
  - `web/tests/support/callout.ts` (lines 346–365, 418–428)
  - `web/tests/support/spreadReader.tsx` (lines 144–153)
  - `web/tests/support/touch.ts` (lines 108–114)
- Modify (`jsdom` tests, 4):
  - `web/tests/App.test.tsx` (lines 6310–6318)
  - `web/tests/Libraries.test.tsx` (lines 1980–1997, 4121–4134)
  - `web/tests/Licence.test.tsx` (lines 866–919)
  - `web/tests/Routes.lazy.test.tsx` (lines 486–497)
- Modify (`browser` tests, 17):
  - `web/tests/Account.browser.test.tsx` (lines 720–735 — updated further in Task 4)
  - `web/tests/App.browser.test.tsx` (lines 2125–2159)
  - `web/tests/back.browser.test.tsx` (lines 366–371)
  - `web/tests/bookCharacters.browser.test.tsx` (lines 241–247)
  - `web/tests/Config.browser.test.tsx` (lines 5525–5542)
  - `web/tests/keptPage.browser.test.tsx` (lines 321–606, 6 blocks)
  - `web/tests/Libraries.address.browser.test.tsx` (lines 294–339, 2 blocks)
  - `web/tests/Libraries.shell.browser.test.tsx` (lines 1421–1446)
  - `web/tests/Library.continue.browser.test.tsx` (lines 885–898)
  - `web/tests/phoneBar.browser.test.tsx` (lines 175–178)
  - `web/tests/regroup.browser.test.tsx` (lines 353–358)
  - `web/tests/reseat.browser.test.tsx` (lines 596–601)
  - `web/tests/RuleEditor.browser.test.tsx` (lines 1759–1804)
  - `web/tests/scrollKeeper.browser.test.tsx` (lines 567–2288, 7 blocks)
  - `web/tests/SearchBar.browser.test.tsx` (lines 230–236)
  - `web/tests/Shell.browser.test.tsx` (lines 2676–2896, 2 blocks)
  - `web/tests/SideBySide.scrollbars.browser.test.tsx` (lines 233–244)

**Interfaces:**
- Consumes: `withoutAct` from `web/tests/support/act.ts` (for `jsdom` tests and custom-settle browser helpers), `byHand` from `web/tests/support/byHand.ts` (where a 2-frame drain already happens).
- Produces: Zero remaining `IS_REACT_ACT_ENVIRONMENT` assignments outside `browser-setup.ts`, `act.ts`, and `act.test.tsx`.

- [ ] **Step 1: Migrate the 3 support modules and 4 `jsdom` test files**

Replace every manual `IS_REACT_ACT_ENVIRONMENT = false ... finally { ... = true }` block in those 7 files with `withoutAct(async () => { ... })` imported from `./act` (in `support/`) or `./support/act` (in `tests/`). Preserve exact existing frame waits inside each callback.

- [ ] **Step 2: Run the 4 modified `jsdom` test files**

Run: `pnpm -C web exec vitest run --project jsdom tests/App.test.tsx tests/Libraries.test.tsx tests/Licence.test.tsx tests/Routes.lazy.test.tsx`
Expected: PASS (0 failures).

- [ ] **Step 3: Migrate the 17 `browser` test files**

Replace every manual `IS_REACT_ACT_ENVIRONMENT` toggle in all 17 browser files with `withoutAct(async () => { ... })` (preserving each test's exact settle/frame timing; do not add extra `rAF` waits where a test already has its own loop).

- [ ] **Step 4: Verify zero raw `IS_REACT_ACT_ENVIRONMENT` occurrences remain outside the 3 authority files**

Run: `rg -l "IS_REACT_ACT_ENVIRONMENT" web/tests/`
Expected output (only these 3 files):
- `web/tests/support/act.test.tsx`
- `web/tests/support/act.ts`
- `web/tests/support/browser-setup.ts`

- [ ] **Step 5: Run the modified browser test files (Chromium + scrollbars Chromium)**

Run: `pnpm -C web exec vitest run --project browser tests/Account.browser.test.tsx tests/App.browser.test.tsx tests/back.browser.test.tsx tests/bookCharacters.browser.test.tsx tests/Config.browser.test.tsx tests/keptPage.browser.test.tsx tests/Libraries.address.browser.test.tsx tests/Libraries.shell.browser.test.tsx tests/Library.continue.browser.test.tsx tests/phoneBar.browser.test.tsx tests/regroup.browser.test.tsx tests/reseat.browser.test.tsx tests/RuleEditor.browser.test.tsx tests/scrollKeeper.browser.test.tsx tests/SearchBar.browser.test.tsx tests/Shell.browser.test.tsx tests/SideBySide.scrollbars.browser.test.tsx`
Expected: PASS (0 failures).

- [ ] **Step 6: Commit**

```bash
git add web/tests/
git commit -m "Migrate test suite off raw IS_REACT_ACT_ENVIRONMENT toggles"
```

---

### Task 3: Add stop handle to `motion.ts`'s `eachFrame` and build `web/tests/support/steady.ts`

**Files:**
- Modify: `web/tests/support/motion.ts:117-144`
- Create: `web/tests/support/steady.ts`
- Create: `web/tests/support/steady.browser.test.tsx`

**Interfaces:**
- Consumes: `withoutAct` (`./act`), `eachFrame` (`./motion`), `watchDrawn` (`./wait`), `beforeUnmount` (`./mount`).
- Produces:
  - `web/tests/support/motion.ts`: `export function eachFrame(read: () => void): () => void` (returns an idempotent `stop` function; still registers cleanup with `beforeUnmount`).
  - `web/tests/support/steady.ts`:
    ```ts
    export interface SteadySnapshot<T> {
      readonly frame: number
      readonly value: T
    }

    export interface LayoutShiftEntry {
      readonly value: number
      readonly startTime: number
    }

    export interface LayoutShiftSummary {
      readonly total: number
      readonly entries: readonly LayoutShiftEntry[]
    }

    export interface SteadyRun<T> {
      readonly frames: readonly SteadySnapshot<T>[]
      readonly mutations: readonly string[]
      readonly shifts: LayoutShiftSummary
    }

    export interface LayoutShiftObserver {
      readonly summary: () => LayoutShiftSummary
      readonly stop: () => LayoutShiftSummary
    }

    export interface FrameWatch<T> {
      readonly seen: readonly T[]
      readonly frames: readonly SteadySnapshot<T>[]
      readonly stop: () => void
    }

    export function observeLayoutShifts(options?: {
      readonly allowUnsupported?: boolean
    }): LayoutShiftObserver

    export function watchFrames<T>(
      read: () => T,
      options?: { readonly timing?: 'raf' | 'after-layout' },
    ): FrameWatch<T>

    export async function whileSettling<T>(options: {
      readonly read: () => T
      readonly action: () => unknown | Promise<unknown>
      readonly settled: (latest: T) => boolean
      readonly mutation?: () => string
      readonly quietFrames?: number
      readonly timeoutMs?: number
      readonly label?: string
      readonly timing?: 'raf' | 'after-layout'
      readonly observeShifts?: boolean
    }): Promise<SteadyRun<T>>

    export function expectNoLayoutShift(
      run: Pick<SteadyRun<unknown>, 'shifts'>,
      max?: number,
    ): void

    export function expectNoIntermediate<T>(
      run: Pick<SteadyRun<T>, 'frames' | 'mutations'>,
      forbidden: (frame: T) => boolean,
      label: string,
      forbiddenMutation?: (state: string) => boolean,
    ): void

    export function expectMovesAtMost(
      values: readonly number[],
      max: number,
      label?: string,
    ): void
    ```

- [ ] **Step 1: Write failing Chromium self-tests in `web/tests/support/steady.browser.test.tsx`**

Write tests covering:
1. `detects an unexpected layout shift when a 40px block inserts above tracked content, and passes when no shift occurs` (verifies `observeLayoutShifts` + `expectNoLayoutShift` fail on the shift and pass when geometry is reserved).
2. `ignores layout shifts with hadRecentInput: true triggered by a real click` (clicks a button via `userEvent.click` that inserts a 40px block immediately and verifies `expectNoLayoutShift` passes, while a delayed insertion >500 ms after click fails `expectNoLayoutShift`).
3. `captures every animation frame and stops cleanly when stop() is called` (tests both `timing: 'raf'` and `timing: 'after-layout'`).
4. `captures a sub-frame transient DOM state via mutation watcher even when cleared before the next rAF` (mutates text to `"0 open"` and back to `"3 open"` inside one microtask turn during `whileSettling`, and verifies `expectNoIntermediate` catches `"0 open"` via `run.mutations`).
5. `whileSettling waits for quietFrames consecutive settled frames outside act, and throws naming label on timeout`.
6. `expectMovesAtMost counts distinct value transitions and fails with a clear diff when exceeded`.

- [ ] **Step 2: Run the test to verify it fails**

Run: `pnpm -C web exec vitest run --project browser tests/support/steady.browser.test.tsx`
Expected: FAIL (`Cannot find module './steady'`).

- [ ] **Step 3: Update `eachFrame` in `web/tests/support/motion.ts` and implement `web/tests/support/steady.ts`**

In `web/tests/support/motion.ts`:
- Extract an idempotent `stop` closure inside `eachFrame` (`if (!on) return; on = false; observer.disconnect(); ticker.remove()`), register `beforeUnmount(stop)`, and `return stop`.

In `web/tests/support/steady.ts`:
- `observeLayoutShifts`: checks `PerformanceObserver.supportedEntryTypes?.includes('layout-shift')`. If absent and `!allowUnsupported`, throws `new Error('layout-shift PerformanceObserver is not supported in this browser')`. Observes `{ type: 'layout-shift', buffered: false }`, records every entry with `!entry.hadRecentInput && entry.value > 0` (also calling `observer.takeRecords()` on `summary()`/`stop()` so buffered entries not yet delivered to the callback are never missed!), and registers `onTestFinished` cleanup.
- `watchFrames`: when `timing === 'after-layout'`, wraps `motion.ts`'s `eachFrame`; when `timing === 'raf'` (default), runs an `rAF` loop registered with `beforeUnmount` cleanup and idempotent `stop()`. Records both `seen` (`T[]`) and `frames` (`SteadySnapshot<T>[]`).
- `whileSettling`: runs inside `withoutAct`. Starts `observeLayoutShifts()` (when `observeShifts !== false`), optional `watchDrawn(mutation)` (if `mutation` provided), captures an initial baseline frame (`frame: 0`), awaits `action()`, then advances frame-by-frame (using `rAF` or `after-layout` notification) until `settled(latest)` holds for `quietFrames` (default `5`) consecutive frames or `timeoutMs` (default `3000`) expires (throwing `new Error(\`${label}: did not settle within ${timeoutMs} ms\`)`). Always stops observers in `finally`.
- `expectNoLayoutShift`: formats shift entries in the failure message when `run.shifts.total > max` (default `max = 0.001`).
- `expectNoIntermediate`: checks `run.frames.some(({ value }) => forbidden(value))` and (when `forbiddenMutation` is given) `run.mutations.some(forbiddenMutation)`, failing with the offending frame/mutation detail.
- `expectMovesAtMost`: counts transitions `i > 0 && values[i] !== values[i - 1]` and asserts `<= max`.

- [ ] **Step 4: Run `steady.browser.test.tsx` and `motion.browser.test.tsx`**

Run: `pnpm -C web exec vitest run --project browser tests/support/steady.browser.test.tsx tests/support/motion.browser.test.tsx`
Expected: PASS (all cases green).

- [ ] **Step 5: Hand-mutation check**

Temporarily remove `observer.takeRecords()` or flip `!entry.hadRecentInput` in `steady.ts`, confirm `steady.browser.test.tsx` fails, then restore.

- [ ] **Step 6: Commit**

```bash
git add web/tests/support/motion.ts web/tests/support/steady.ts web/tests/support/steady.browser.test.tsx
git commit -m "Add shared steady browser stability probe with CLS and frame capture"
```

---

### Task 4: Consolidate the 4 duplicated bespoke frame-sampling loops onto `steady.ts`

**Files:**
- Modify: `web/tests/Account.browser.test.tsx:708-765,840-875`
- Modify: `web/tests/bookCharacters.browser.test.tsx:423-510,649-685,986-1035`
- Modify: `web/tests/Libraries.shell.browser.test.tsx:2365-2399`
- Modify: `web/tests/Library.scanLine.browser.test.tsx:112-138`

**Interfaces:**
- Consumes: `whileSettling`, `watchFrames`, `expectMovesAtMost` from `web/tests/support/steady.ts`, `watchDrawn` from `web/tests/support/wait.ts`.
- Produces: Cleaner, non-duplicated browser tests preserving every existing assertion.

- [ ] **Step 1: Migrate `Account.browser.test.tsx`'s `movesOf` to `whileSettling`**

Replace `movesOf` (lines 714–737) with a thin call to `whileSettling({ read: () => contentTop(later), action: press, settled: () => settled(), quietFrames: 20, label: 'settled', observeShifts: false })` and count transitions from `run.frames.map((f) => f.value)` (preserving exact `expect(moves).toBe(1)` assertions on lines 754, 780, 866; keep `observeShifts: false` here because key creation intentionally inserts a new row after a click and this test specifically checks single-step move count rather than zero shift).

- [ ] **Step 2: Migrate `bookCharacters.browser.test.tsx`'s local `eachFrame` to `watchFrames`**

Delete the local `function eachFrame<T>` (lines 427–442) and replace its 3 call sites with `watchFrames(...)` (`timing: 'raf'`). Keep every existing assertion on `frames.seen` intact.

- [ ] **Step 3: Migrate `Libraries.shell.browser.test.tsx` (lines 2370–2398) and `Library.scanLine.browser.test.tsx` (lines 118–137)**

- In `Libraries.shell.browser.test.tsx`: replace the manual `MutationObserver` + `requestAnimationFrame` loop with `watchDrawn(state)` + `watchFrames(state)` (keeping `frames.seen.length > 5` and `[...drawn] === ['Save false false']`).
- In `Library.scanLine.browser.test.tsx`: replace the manual `requestAnimationFrame(sample)` loop inside `framesFrom` with `watchFrames(() => ({ frame: frameOf(host), reading: frameOf(host) !== 'no cards' ? reading(host) : undefined }))` (preserving `framesFrom`'s exact return shape and "from first frame that draws a card" semantics).

- [ ] **Step 4: Run all 4 browser test files**

Run: `pnpm -C web exec vitest run --project browser tests/Account.browser.test.tsx tests/bookCharacters.browser.test.tsx tests/Libraries.shell.browser.test.tsx tests/Library.scanLine.browser.test.tsx`
Expected: PASS (0 failures).

- [ ] **Step 5: Commit**

```bash
git add web/tests/Account.browser.test.tsx web/tests/bookCharacters.browser.test.tsx web/tests/Libraries.shell.browser.test.tsx web/tests/Library.scanLine.browser.test.tsx
git commit -m "Consolidate duplicated frame-sampling loops onto steady.ts"
```

---

### Task 5: Add static CI guards (`steadyGuards.test.ts`), update `docs/ci.md`, and run full gate

**Files:**
- Create: `web/tests/steadyGuards.test.ts`
- Modify: `docs/ci.md` (add a subsection documenting `steadyGuards.test.ts` and `steady.ts` beside the existing browser/CSS guard docs)

**Interfaces:**
- Consumes: Vite `import.meta.glob<string>` over `../src/**/*.tsx` and `./**/*.{ts,tsx}` (same pattern as `web/tests/styles/hasRestyle.css.test.ts`), `web/src/pageReads.ts` (read raw to derive the store-managed client read imports dynamically so adding a new read to `pageReads.ts` automatically guards it!).
- Produces: 3 CI-enforced static guard suites running in the `node` Vitest project.

- [ ] **Step 1: Write `web/tests/steadyGuards.test.ts` with self-tests and real-source assertions**

Include pure helper functions + unit self-tests (covering Review Focus #5: named, aliased, and namespace imports, plus raw `fetch(`) and codebase sweeps:

1. **Non-empty glob sanity check** (same discipline as `hasRestyle.css.test.ts:116-125`): asserts `>= 10` route files and `>= 50` test files were loaded as non-empty text. Strip JS/TS block and line comments (`/* ... */`, `// ...`, preserving string literals) via one shared `stripComments(source)` helper before running Guards 1–3 so JSDoc comments mentioning `"Loading…"` or `IS_REACT_ACT_ENVIRONMENT` never cause false positives.
2. **Guard 1 — Route screens read through `usePage` / `pageReads.ts`, not raw client readers or `fetch(`:**
   - Parse `web/src/pageReads.ts` to extract every `{ module, name }` imported from `./about`, `./api`, `./backup`, `./config`, `./curation`, `./libraries`, `./library`, `./rules`, `./splitEditions`, `./users` (filtering to the read functions wrapped inside `read(...)` calls, e.g., `about`, `listKeys`, `listSessions`, `listBackups`, `listRoots`, `listProposals`, `libraryScanStatus`, `listLibraries`, `grid`, `home`, `oneSeries`, `search`, `status`, `listRules`, `listSplitEditions`, `listUsers`).
   - Sweep the 11 top-level route screens (`About.tsx`, `Account.tsx`, `Backup.tsx`, `Libraries.tsx`, `Library.tsx`, `Licence.tsx`, `Proposals.tsx`, `RuleEditor.tsx`, `Series.tsx`, `SplitEditions.tsx`, `Users.tsx`) plus `Shell.tsx`.
   - Flag any file that (a) imports any store-managed read function from its client module (named, aliased, or via namespace `import * as x` followed by `x.<fn>(`) or (b) calls bare `fetch(`.
   - Explicit allowlist in PR 1 (with comments citing `docs/superpowers/specs/2026-12-17-web-flash-prevention-design.md` §5.2):
     - `Proposals.tsx` (`listProposals` — migrated in PR 2)
     - `Shell.tsx` (`listProposals` — migrated in PR 2)
   - Self-tests verify that named (`import { listUsers } from './users'`), aliased (`import { listUsers as readUsers } from './users'`), namespace (`import * as users from './users'; users.listUsers()`), and raw `fetch('/api/...')` all trigger the guard, while `import type { User } from './users'` and write functions (`createUser`) pass.
3. **Guard 2 — No ungated `Loading…` copy in `web/src/**/*.tsx`:**
   - Flag any `.tsx` file containing a JSX/string literal matching `/\bLoading\b[^"'\n]*…/` outside `settingsLayout.tsx` (`PageLoading`), `WaitWords.tsx`, `VolumeBoundaryBanner.tsx` (which is gated by `ReaderSessionHost`'s timer), or an explicit allowlist entry (`NotePanel.tsx`, with reason citing the spec).
   - Self-test verifies `<p>Loading…</p>` triggers the guard and `<PageLoading drawn={loadingDrawn} />` passes.
4. **Guard 3 — No raw `IS_REACT_ACT_ENVIRONMENT` assignments in `web/tests/`:**
   - Sweep all `web/tests/**/*.{ts,tsx}` (after `stripComments`) and fail if any file outside `web/tests/support/browser-setup.ts`, `web/tests/support/act.ts`, `web/tests/support/act.test.tsx`, and `web/tests/steadyGuards.test.ts` matches `/\bIS_REACT_ACT_ENVIRONMENT\b\s*=/`.

- [ ] **Step 2: Run `steadyGuards.test.ts` in the `node` project**

Run: `pnpm -C web exec vitest run --project node tests/steadyGuards.test.ts`
Expected: PASS (0 violations; all self-tests green).

- [ ] **Step 3: Hand-mutation checks (per `AGENTS.md`)**

1. Temporarily add `import { listUsers } from './users'` to `web/src/About.tsx` → run `steadyGuards.test.ts` → confirm FAIL naming `About.tsx` and `listUsers` → revert.
2. Temporarily add `globalThis.IS_REACT_ACT_ENVIRONMENT = false` to `web/tests/About.test.tsx` → run `steadyGuards.test.ts` → confirm FAIL naming `About.test.tsx` → revert.
3. Temporarily add `<p>Loading…</p>` to `web/src/About.tsx` → run `steadyGuards.test.ts` → confirm FAIL naming `About.tsx` → revert.

- [ ] **Step 4: Document the guards and probe in `docs/ci.md`**

Add a concise subsection in `docs/ci.md` describing `web/tests/steadyGuards.test.ts` (the `node` CI half) and `web/tests/support/steady.ts` (the Chromium browser probe half), citing `docs/superpowers/specs/2026-12-17-web-flash-prevention-design.md`. Ensure zero history-marker words trip `scripts/check-comments.mjs`.

- [ ] **Step 5: Run full local gate (`scripts/check-all.sh`)**

Send output to a scratch log under `/tmp/` (or session scratch) and inspect the summary line:
Run: `scripts/check-all.sh > /tmp/taiyaku-pr1-gate.log 2>&1; tail -n 30 /tmp/taiyaku-pr1-gate.log`
(Run without piping `scripts/check-all.sh` itself so exit status is preserved!)
Expected: exit 0, ending with `all green` (or `all green, except NOT MEASURED: standing corpus checks (TAIYAKU_CORPUS unset)` if `TAIYAKU_CORPUS` is unset).

- [ ] **Step 6: Commit**

```bash
git add web/tests/steadyGuards.test.ts docs/ci.md
git commit -m "Add CI steady guards and document stability test helpers"
```
