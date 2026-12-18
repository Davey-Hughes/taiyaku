# Web flash prevention: shared stability harness, page defaults, and expanded SSR

2026-12-17. Systematic prevention and detection of visual flashing (blank frames, premature empty/zero states, layout shifts, and cold-reload flashes) across `web/` and `crates/taiyaku-serve/`.

## 1. Intent and why

Past PRs hardened individual hotspots in `web/` — `usePage` + `reads.ts` (specs `2026-10-27-loading-reads-design.md` and `2026-10-28-loading-library-design.md`), `keptPage.ts` (#329), `ReaderSessionHost.tsx` (#466), `Cohort` / `TwoCells` (#472), `renderDocument.tsx` (#379), and proposal-detail geometry (#475). Yet flashing still recurs whenever a new page or view is built, for five structural reasons:

1. **Default tests collapse intermediate frames.** Most `jsdom` and browser tests run inside `act()` with immediately resolved mocks. `act()` flushes commits before any paint, and `jsdom` has no layout engine (`getBoundingClientRect` returns zeroes). Only a handful of bespoke browser tests inspect real frames outside `act()`.
2. **Stability test helpers are fragmented.** `byHand.ts`, `motion.ts` (`eachFrame`), `wait.ts` (`watchDrawn`), and `firstCommit.tsx` already exist, yet 25 test files still duplicate manual `IS_REACT_ACT_ENVIRONMENT` toggles (~38 blocks), 4 browser tests hand-roll their own `rAF`/`MutationObserver` loops, and no test uses Chromium's `PerformanceObserver` (`layout-shift`).
3. **Anti-flash page defaults are opt-in.** Nothing prevents a route from fetching in raw `useEffect` + `useState` (`Proposals.tsx` still does, painting `0 open` and `All 0` before its first answer and repeating that on every revisit).
4. **Code-split chunks blank `<main>`.** `chunk()` in `web/src/routeChunks.ts` defaults to `ground = () => null`. Only `LazyBookReader` supplies a ground; every other lazy shell route blanks `<main>` while its chunk downloads.
5. **Rust-backed SSR covers only 3 routes.** `document.rs` / `documentStart.ts` pre-renders `/`, `/account`, and `/config/libraries`, and requires maintaining 5 separate hardcoded route lists across Rust and TypeScript. Every other route reloads to an empty `#root`, waits for JS, waits for `/api/me` in `Gate.tsx`, and then starts its page reads.

This design fixes all five systematically so that existing screens are flash-free, duplicated stability test plumbing is consolidated, and adding a new page without stability coverage or SSR classification fails automated checks.

## 2. Goals, non-goals, and anti-goals

### Goals

- **Detect flashing automatically** across every top-level browse/shell route in real Chromium (layout shifts via `PerformanceObserver`, per-frame `rAF` state invariants, DOM mutation checks, delayed API responses, delayed images, lazy chunk arrival, and SSR hydration).
- **Consolidate duplicated test plumbing** into one cohesive stability toolkit (`byHand.ts`, `motion.ts`, `wait.ts`, and new `steady.ts`), migrating all ~38 manual `IS_REACT_ACT_ENVIRONMENT` sites and the 4 bespoke frame-sampling loops.
- **Guard structural causes in CI** (`web/tests/` `node` project) since CI does not run the Playwright browser project.
- **Make new shell pages steady by construction:** migrate `Proposals.tsx` onto `usePage` (with keep-previous support for filter switches), give lazy shell chunks non-blank `ground`s, and coordinate routes through a shared contract JSON (`docs/contracts/document-routes.json`).
- **Expand Rust-backed SSR** to all 10 top-level shell routes (`/`, `/series/:id`, `/proposals`, `/account`, `/about`, `/config/libraries`, `/config/rules`, `/config/users`, `/config/backup`, `/config/split-editions`) while reusing each route's existing Rust JSON body logic.

### Non-goals

- **No SSR for readers (`/read/:work`, `/read-book/:work`).** Readers depend on WASM/sidecar/EPUB layout, already draw dark grounds immediately, preload chunks on hover/focus (`readerLink.ts`), and stage volume switches in `ReaderSessionHost.tsx`.
- **No SSR for `/about/licence`, `/search`, or Config create/detail sub-routes** (`/config/libraries/new`, `/config/libraries/:name`, `/config/libraries/:name/directories/:id`, `/config/users/new`, `/config/users/:name`, `/config/roots` redirect). `/about/licence` bundles large licence text chunks intentionally split out of first paint; `/search` is a redirect; sub-routes are low-frequency admin forms/redirects that still get chunk grounds and browser stability coverage.
- **No SSR error rendering for 403/404/409 cases.** As with existing `configLibraries`, an unauthorized, missing-resource, or in-memory-DB request returns `None` from `document::snapshot` and falls back to the SPA, which renders the server's existing API error message.
- **No Playwright in CI.** CI remains `node` + `jsdom` + Rust + WASM; browser stability tests run in `scripts/check-all.sh` locally, while static guards and `jsdom` hydration/first-commit tests run in CI.

### Anti-goals

- **No flaky timing assertions.** Frame and layout-shift checks must synchronize on explicit deferred promises, image release commands (`servedImages`), and explicit frame/settle predicates — never fixed `setTimeout` sleeps that race machine load.
- **No duplicated business logic between HTTP APIs and SSR.** `document.rs` must call shared `*_body` functions in the API modules, never copy SQL queries or JSON serialization.
- **No lowering of coverage thresholds or weakening of CSP/security headers.** Every new module must meet `scripts/coverage-floor.mjs`, and SSR HTML keeps zero inline scripts, `taiyaku_display` origin binding, and `BUDGET` (150 ms) fallback.

## 3. Constraints

- **Three Vitest projects** (`web/vite.config.ts`): `node` (`*.test.ts`, runs in CI), `jsdom` (`*.test.tsx`, runs in CI), and `browser` (`*.browser.test.tsx`, Chromium + optional scrollbars/WebKit/Firefox, runs locally in `scripts/check-all.sh`).
- **Per-file coverage floors** (`scripts/coverage-floor.mjs`) apply to both Rust (`--all-features`) and `web/` (`node` + `jsdom`). Any new production file in `web/src/` must be covered by `node`/`jsdom` tests, not only browser tests.
- **Cross-platform contract convention** (`docs/contracts/README.md`): shared JSON in `docs/contracts/` loaded at test time by `web/tests/contracts.test.ts` (`node:fs`) and Rust (`include_str!`), plus read by `web/scripts/build-renderer.mjs` at renderer build time.
- **No comments recording history** (`scripts/check-comments.mjs`): comments explain why and invariants, never PR stories or past defects.
- **Renderer pair protocol** (`crates/taiyaku-serve/src/web_renderer.rs` and `web/scripts/build-renderer.mjs`): `pair.json` validates exact route CSS keys. Expanding the required route set requires bumping the pair `VERSION` from `2` to `3` so stale renderer bundles are cleanly rejected and fall back to the SPA.
- **Display mirror cookie** (`taiyaku_display`, `web/src/documentPreferences.ts` and `crates/taiyaku-serve/src/document.rs`): `DocumentPresentation` uses `#[serde(deny_unknown_fields)]`. Adding `/series/:id` display preferences (`layout` and `editionSelector`) requires bumping the cookie `version` from `1` to `2` so stale v1 cookies take a single clean SPA fallback while `syncDocumentPreferences()` writes v2, avoiding a grid↔table flash on upgrade.
- **Terminology:** UI text, docs, and new code say "directory", never "folder".

## 4. Approaches considered

### Approach A (Selected): Full sweep + 25-file test cleanup
Shared `docs/contracts/document-routes.json`, full top-level shell SSR (all 10 routes), unified `steady.ts` probe + `routeStability.browser.test.tsx`, static CI guards in `node`, `Proposals.tsx` onto `usePage` + lazy chunk grounds, and migration of all ~38 manual `IS_REACT_ACT_ENVIRONMENT` blocks across 25 test files onto `byHand.ts` alongside the 4 duplicated frame-sampling loops.

- **Why selected:** Eliminates all duplicated `IS_REACT_ACT_ENVIRONMENT` boilerplate and frame-sampling code in one clean pass, guarantees every top-level shell route has SSR + chunk ground + CLS/frame coverage, and enforces future route compliance mechanically through the shared contract and CI guards.

### Approach B (Rejected): High-traffic SSR only, no shared contract
Expand SSR only to `/series/:id`, `/proposals`, and `/about`, leaving `/config/rules`, `/config/users`, `/config/backup`, and `/config/split-editions` client-only, keeping the 5 SSR route lists synced by hand, and leaving the 25 test files' `IS_REACT_ACT_ENVIRONMENT` blocks untouched.

- **Trade-off:** Smaller diff, but leaves cold-reload flashes on 4 admin routes and leaves route lists vulnerable to silent drift.

### Approach C (Rejected): Shared contract + all shell SSR, without sweeping legacy `IS_REACT_ACT_ENVIRONMENT` sites
Same contract, SSR, probe, route matrix, and page fixes as A, but migrates only the 4 bespoke frame-sampling loops and leaves ~30 unrelated `IS_REACT_ACT_ENVIRONMENT` blocks for opportunistic cleanup.

- **Trade-off:** Smaller test-only diff than A, but leaves inconsistent `IS_REACT_ACT_ENVIRONMENT = true` restoration patterns across the test tree.

## 5. Architecture and delivery plan

The work splits into **three sequential PRs**, each independently green under `scripts/check-all.sh`:

1. **PR 1 — Shared stability test toolkit, 25-file cleanup, and static CI guards** (`web/` only)
2. **PR 2 — Page-construction defaults (`usePage` keep-previous, `Proposals.tsx`, chunk grounds) and route stability browser matrix** (`web/` only)
3. **PR 3 — Shared `document-routes.json` contract and Rust-backed SSR for all 10 top-level shell routes** (`docs/contracts/`, `web/`, `crates/taiyaku-serve/`)

---

### 5.1 PR 1: Stability test toolkit, consolidation, and static CI guards

#### A. Upgrade `web/tests/support/byHand.ts` and sweep 25 test files

- Fix `byHand(run)` to **save and restore** the prior `globalThis.IS_REACT_ACT_ENVIRONMENT` value in `finally` (instead of hardcoding `true`), preventing corruption if nested or called under non-default settings.
- Export `withoutAct<T>(run: () => T | Promise<T>): Promise<T>` from `byHand.ts` for synchronous/custom-settle callers that must disable `IS_REACT_ACT_ENVIRONMENT` without forcing `byHand`'s trailing 2-frame `rAF` wait (e.g., `jsdom` tests like `Routes.lazy.test.tsx`, `Licence.test.tsx`, `Libraries.test.tsx`, `App.test.tsx`, and browser tests that manage their own frame loop).
- Migrate all ~38 manual `globalThis.IS_REACT_ACT_ENVIRONMENT = false ... finally { ... = true }` blocks across the 25 test files and support modules (`support/touch.ts`, `support/callout.ts`, `support/spreadReader.tsx`, etc.) to use `byHand` or `withoutAct`.
- Keep `browser-setup.ts` as the single place that sets the initial `IS_REACT_ACT_ENVIRONMENT = true`.
- Add unit coverage for `byHand` / `withoutAct` (including restore-on-throw and nested restoration) in a `jsdom` test (`web/tests/support/byHand.test.tsx`) if not already covered.

#### B. Add `web/tests/support/steady.ts` (shared browser flash & CLS probe)

Compose the existing primitives (`withoutAct` / `byHand`, `motion.ts`'s `eachFrame`, `wait.ts`'s `watchDrawn`) with Chromium's Layout Instability API into one reusable probe for browser tests:

```ts
export interface SteadySnapshot<T = void> {
  readonly frame: number
  readonly value: T
}

export interface LayoutShiftSummary {
  readonly total: number
  readonly entries: readonly { readonly value: number; readonly startTime: number }[]
}

export interface SteadyRun<T> {
  readonly frames: readonly SteadySnapshot<T>[]
  readonly mutations: readonly string[]
  readonly shifts: LayoutShiftSummary
}
```

Core capabilities of `steady.ts`:

1. **`observeLayoutShifts()`**: Installs a `PerformanceObserver({ type: 'layout-shift', buffered: false })` that ignores shifts with `hadRecentInput === true`, tracks total CLS score and individual shift entries, and automatically disconnects in `onTestFinished` (or on `stop()`). Throws a clear error if called in an engine without `layout-shift` support unless marked optional, since `routeStability.browser.test.tsx` runs in Chromium.
2. **`watchFrames<T>(read: () => T)`**: Wraps `motion.ts`'s `eachFrame` (which runs inside a `ResizeObserver` after layout observers) with a stop handle and collected `SteadySnapshot<T>[]` array, plus an optional `watchDrawn` text/state observer so intermediate DOM states between two `rAF`s are also captured.
3. **`whileSettling<T>(options)`**: Runs `act`ion outside `act()` (`withoutAct`), sampling every frame and layout shift from before the action until `settled()` holds for `quietFrames` consecutive frames (default `5`, configurable up to `20` for animations, with an explicit timeout error naming the predicate). Returns `SteadyRun<T>`.
4. **Reusable assertions**:
   - `expectNoLayoutShift(run, max = 0.001)`: fails with the shift list when unexpected CLS exceeds `max`.
   - `expectNoIntermediate(run, predicate, label)`: fails if any sampled frame or mutation matched a forbidden transient state (e.g., premature `EmptyState`, `Loading…` before 200 ms, empty `<main>`, `0 open`).
   - `expectMovesAtMost(tops, max)`: counts distinct vertical position changes (replacing `Account.browser.test.tsx`'s local `movesOf`).

#### C. Consolidate duplicated frame/stability loops onto `steady.ts`

Replace the 4 duplicated bespoke frame loops with `steady.ts`:
- `web/tests/Account.browser.test.tsx` (`movesOf`) → `whileSettling` + `expectMovesAtMost`.
- `web/tests/bookCharacters.browser.test.tsx` (local `eachFrame`) → `watchFrames` from `steady.ts` (backed by `motion.ts`'s `eachFrame`).
- `web/tests/Libraries.shell.browser.test.tsx` (hand-rolled `MutationObserver` + `rAF` sampler around lines 2374–2390) → `watchFrames` / `whileSettling`.
- `web/tests/Library.scanLine.browser.test.tsx` (hand-rolled `rAF` sampler around lines 129–131) → `watchFrames`.

#### D. Static CI guards (`web/tests/steadyGuards.test.ts`, `node` project)

Mirrors `web/tests/styles/hasRestyle.css.test.ts` (loads `web/src/**/*.tsx` via Vite `import.meta.glob(..., { query: '?raw', eager: true })` and runs in CI on every PR):

1. **No raw `useEffect` page-data fetching in route screens.** Inspects every top-level route screen referenced by `Routes.tsx` and `Config.tsx` (`Library.tsx`, `Series.tsx`, `Proposals.tsx`, `Account.tsx`, `About.tsx`, `Licence.tsx`, `Libraries.tsx`, `RuleEditor.tsx`, `Users.tsx`, `Backup.tsx`, `SplitEditions.tsx`). Fails if any screen imports client read functions from `./api`, `./library`, `./libraries`, `./users`, `./backup`, `./rules`, `./splitEditions`, `./curation`, `./about` and invokes them inside `useEffect` directly instead of going through `usePage` / `reads.ts` / `pageReads.ts`.
   - In PR 1, `Proposals.tsx` is placed in an explicit, dated allowlist entry with comment pointing to PR 2; PR 2 removes the entry once `Proposals.tsx` migrates.
   - Non-page on-demand reads (such as `DirPicker.tsx` directory browsing, `RuleEditor.tsx` POST preview, `Series.tsx` hover work detail, `ProposalRow.tsx` expanded evidence) live in child components or are explicitly allowlisted with a documented reason.
2. **No ungated `Loading…` copy.** Scans `web/src/**/*.tsx` for `Loading` status text rendered outside `PageLoading`, `WaitWords`, `VolumeLoadingPill`, or a `useDrawnWait`-gated condition (catching immediate loading flashes before 200 ms).
   - `NotePanel.tsx`'s `'Loading notes…'` and `ProposalRow.tsx`'s `'Reading the evidence…'` (which is explicitly held steady by reserved placeholder geometry) are evaluated: `NotePanel.tsx` keeps its explicit allowlist entry or adopts `useDrawnWait`, and `ProposalRow.tsx`'s reserved-geometry placeholder is explicitly allowlisted with reason.
3. **No raw `IS_REACT_ACT_ENVIRONMENT` assignments in `web/tests/`.** Scans `web/tests/**/*.{ts,tsx}` and allows `IS_REACT_ACT_ENVIRONMENT` only in `web/tests/support/browser-setup.ts`, `web/tests/support/byHand.ts`, and `web/tests/support/byHand.test.tsx`, so future tests cannot reintroduce the manual toggle pattern.

---

### 5.2 PR 2: Page-construction defaults and route stability browser matrix

#### A. Extend `usePage` with `keepPrevious` option (`web/src/usePage.ts`)

Add an optional third parameter (or options object) to `usePage`:

```ts
export interface UsePageOptions {
  readonly arrival?: PreparedReads
  /**
   * Keep rendering the last settled answers when `reads` changes to an unread
   * address set (e.g. changing an in-page filter), instead of dropping `ready`
   * to `false`. First mount still waits for every address to settle.
   */
  readonly keepPrevious?: boolean
}
```

Behavior when `keepPrevious: true`:
- **First mount (no previous settled answers yet):** identical to today — `ready` is `false` until every read settles, `loadingDrawn` becomes `true` after `WAIT_DRAWN_AFTER_MS` (200 ms), and body draws atomically in one commit.
- **Address change (e.g. switching proposal state/kind/threshold):** if the new address already has a fresh cached entry in `reads.ts`, it renders immediately and re-reads quietly (zero flash). If the new address is unread or stale, `usePage` keeps returning `ready: true` along with the **last settled `{ answers, key }`** until the new address set settles, then swaps in one commit. `loadingDrawn` stays `false` while previous content is shown (or exposes a separate `switchingDrawn` if a caller wants subtle pending feedback without blanking).
- **Backward compatibility:** existing callers (`usePage(reads)` and `usePage(reads, arrival)`) keep exact current behavior (stale-never-shown on library switches, where showing Library A's covers under Library B's heading would be wrong). Overload or clean migration of the single `arrival` caller (`Library.tsx` / tests) keeps call sites readable.

#### B. Migrate `Proposals.tsx` (and `Shell.tsx` badge) onto `usePage` / `pageReads.ts`

- Add `proposalsRead(filter: ProposalsFilter)` and `OPEN_PROPOSALS` (`proposalsRead({ state: 'open', min_score: INBOX_MIN_SCORE })`) to `web/src/pageReads.ts`, plus `PROPOSALS_PREFIX = '/api/library/proposals'` for prefix invalidation (`readsUnder`).
- Update `Proposals.tsx` to read its inbox via `usePage<[Inbox]>([proposalsRead({ state, kind, min_score })], { keepPrevious: true })`:
  - **Before first settle:** renders a stable page header (`<h1>Proposals</h1>`) and `<PageLoading drawn={loadingDrawn} />` — **never** `0 open`, `All 0`, or an empty `<ul>` before the first answer lands.
  - **On revisit:** draws the cached inbox immediately on frame 1 and quietly re-reads in the background (updating at most once if changed).
  - **On filter change:** because `keepPrevious: true`, the header (`N open`), tabs, and rows continue describing the **last settled answer's state** (preserving `Proposals.tsx`'s existing invariant from lines 21–33) until the new filter settles, then swap atomically in one render.
  - **On accept/dismiss/reopen or scan-end:** invalidates `readsUnder('/api/library/proposals')` (and `OPEN_PROPOSALS`) through the store instead of a local `reloads` counter, so both the inbox and the sidebar badge update together.
- Update `Shell.tsx`'s admin proposals badge to read `OPEN_PROPOSALS` through `usePage` (like `LIBRARY_STATUS` already does in `Shell.tsx`), eliminating its separate `useEffect` fetch and letting `/proposals` and the sidebar share the same cached store entry.
- Remove `Proposals.tsx` from PR 1's static guard allowlist.

#### C. Non-blank `ground`s for lazy shell chunks (`web/src/routeChunks.ts`)

Currently `LazyConfig`, `LazyProposals`, `LazyAccount`, `LazyAbout`, and `LazyLicence` inherit `ground = () => null`, leaving `<main>` completely empty while a chunk downloads on first in-app navigation.

- Extract minimal, zero-dependency shell headers (or reuse `PageHeader` + `PageLoading` + `TABS` from `config.ts`, which are tiny and already pure) so each lazy shell route renders a matching `ground` while its chunk loads:
  - `LazyConfig`: draws `<div className="config">` with the `<nav className="config-nav">` tab bar (`TABS`, with `aria-current="page"` matching current pathname) + delayed `<PageLoading>` after 200 ms.
  - `LazyProposals`: draws `<div className="proposals"><h1>Proposals</h1>` + delayed `<PageLoading>`.
  - `LazyAccount`: draws `<div className="account"><PageHeader title="Account" />` + delayed `<PageLoading>`.
  - `LazyAbout`: draws `<PageHeader title="About" />` + delayed `<PageLoading>`.
  - `LazyLicence`: draws `<PageHeader title="Licence" />` + delayed `<PageLoading>`.
- Each `ground` uses `useDrawnWait(true)` so a fast chunk (<200 ms) shows only the static header/nav without flashing `Loading…`, and a slow chunk (>200 ms) shows `Loading…` in the exact same slot the screen's own `PageLoading` uses.
- Update `web/tests/Routes.lazy.test.tsx` to verify each lazy route's `ground` renders its header immediately and `Loading…` only at 200 ms, and add a static check in `steadyGuards.test.ts` requiring every `chunk(...)` call in `routeChunks.ts` to specify a `ground` explicitly.

#### D. Eliminate `/config/rules` preview layout shift (`web/src/RuleEditor.tsx`)

- Move `.editor-actions` (`Save`, `Import`, `Export`) and the post-save summary lines above the `<Section title="Preview">` block in `RuleEditor.tsx` (user ruling).
- Because `POST /api/library/rules/preview` runs asynchronously post-mount (and after SSR hydration), placing Preview at the bottom of the page means its tabpanel expanding from empty to populated pushes nothing below it, eliminating CLS on both in-app navigation and cold reloads without guessing a fixed preview height or running library derivation inside SSR's 150 ms budget.
- Update any order-sensitive assertions in `RuleEditor.test.tsx` / `RuleEditor.browser.test.tsx` to match the new section order.

#### E. Parametric route stability browser test (`web/tests/routeStability.browser.test.tsx`)

Add a Chromium browser test driving **every** top-level shell route (`/`, `/series/1`, `/proposals`, `/account`, `/about`, `/about/licence`, `/config/libraries`, `/config/rules`, `/config/users`, `/config/backup`, `/config/split-editions`) through `steady.ts`:

1. **First visit (fast <200 ms & slow >200 ms API + held images via `servedImages`):**
   - Outside `act()` (`whileSettling`).
   - Before API resolves (<200 ms): no `EmptyState`, no `Loading…`, no `0 open` / zero-count flash, header/shell present.
   - After 200 ms (slow path): `PageLoading` appears cleanly; no layout shift on images decoding once `servedImages.release` runs.
   - Total unexpected CLS `<= 0.001` from settled body through image decode.
2. **Revisit (warm read store):**
   - Navigate away and back; body renders on frame 1 from cache, zero `Loading…`, zero unexpected CLS (`0`) as background re-read settles with identical data.
3. **Chunk-held navigation (for lazy routes):**
   - While chunk promise is held, `<main>` is never blank (ground header/nav present), and swapping from ground to loaded screen incurs zero unexpected CLS on the header/nav.
4. **Completeness check:** Reads the route list from `Routes.tsx` / `Config.tsx` (and in PR 3, from `docs/contracts/document-routes.json`) so adding a new route without adding a fixture fails the test.

---

### 5.3 PR 3: Shared `document-routes.json` contract and Rust-backed SSR expansion

#### A. Shared contract: `docs/contracts/document-routes.json`

Create `docs/contracts/document-routes.json` (and register it in `docs/contracts/README.md`) as the single authoritative inventory of web routes and their SSR configuration:

```json
{
  "version": 1,
  "ssr": [
    {
      "id": "library",
      "page": "library",
      "path": "/",
      "entry": "index.html",
      "adminOnly": false,
      "titleFonts": true,
      "reads": ["status", "about", "grid", "home"]
    },
    {
      "id": "series",
      "page": "series",
      "path": "/series/:id",
      "entry": "index.html",
      "adminOnly": false,
      "titleFonts": true,
      "reads": ["status", "about", "series"]
    },
    {
      "id": "proposals",
      "page": "proposals",
      "path": "/proposals",
      "entry": "src/Proposals.tsx",
      "adminOnly": true,
      "titleFonts": false,
      "reads": ["status", "about", "proposals"]
    },
    {
      "id": "account",
      "page": "account",
      "path": "/account",
      "entry": "src/Account.tsx",
      "adminOnly": false,
      "titleFonts": false,
      "reads": ["status", "about", "keys", "sessions"]
    },
    {
      "id": "about",
      "page": "about",
      "path": "/about",
      "entry": "src/About.tsx",
      "adminOnly": false,
      "titleFonts": false,
      "reads": ["status", "about"]
    },
    {
      "id": "config-libraries",
      "page": "configLibraries",
      "path": "/config/libraries",
      "entry": "src/Config.tsx",
      "adminOnly": true,
      "titleFonts": false,
      "reads": ["status", "about", "libraries"]
    },
    {
      "id": "config-rules",
      "page": "configRules",
      "path": "/config/rules",
      "entry": "src/Config.tsx",
      "adminOnly": true,
      "titleFonts": false,
      "reads": ["status", "about", "rules", "roots", "acceptedProposals"]
    },
    {
      "id": "config-users",
      "page": "configUsers",
      "path": "/config/users",
      "entry": "src/Config.tsx",
      "adminOnly": true,
      "titleFonts": false,
      "reads": ["status", "about", "users", "libraries"]
    },
    {
      "id": "config-backup",
      "page": "configBackup",
      "path": "/config/backup",
      "entry": "src/Config.tsx",
      "adminOnly": true,
      "titleFonts": false,
      "reads": ["status", "about", "backups"]
    },
    {
      "id": "config-split-editions",
      "page": "configSplitEditions",
      "path": "/config/split-editions",
      "entry": "src/Config.tsx",
      "adminOnly": true,
      "titleFonts": false,
      "reads": ["status", "about", "splitEditions"]
    }
  ],
  "clientOnly": [
    { "path": "/read/:work", "reason": "Comic reader (WASM/sidecar/page decode)" },
    { "path": "/read-book/:work", "reason": "EPUB reader (chapter layout/fonts)" },
    { "path": "/about/licence", "reason": "Large bundled licence text chunk" },
    { "path": "/search", "reason": "Client redirect to /?q=" },
    { "path": "/config/libraries/*", "reason": "Admin detail/create sub-routes" },
    { "path": "/config/users/*", "reason": "Admin detail/create sub-routes" },
    { "path": "/config/roots", "reason": "Legacy redirect to /config/libraries" }
  ]
}
```

Parity enforcement:
- **`web/scripts/build-renderer.mjs`** reads `docs/contracts/document-routes.json` directly to build `routeEntries` (no hardcoded list) and bumps renderer pair `version` from `2` to `3`.
- **`web/tests/contracts.test.ts`** verifies every route declared in `Routes.tsx` and `Config.tsx`'s `TABS` appears in `document-routes.json` (either `ssr` or `clientOnly`), that `preloadDocumentRoute` handles every non-entry `ssr` route, and that `routeStability.browser.test.tsx`'s fixture table covers every shell route.
- **`crates/taiyaku-serve/src/document/tests.rs` & `web_renderer/tests.rs`** embed `docs/contracts/document-routes.json` via `include_str!` and assert that `web_renderer::ROUTES`, `DocumentRoute::from_uri`, and `css_route` match every `ssr` entry in the contract (including `adminOnly` enforcement).

#### B. Extract shared Rust JSON body builders (no duplicated queries)

Extract `pub(crate)` synchronous body helpers from existing handlers so both HTTP handlers and `document::snapshot` call the exact same code:

| Module | Extracted helper | Used by HTTP handler & SSR route |
| --- | --- | --- |
| `library_api.rs` | `one_series_body(conn, principal, administers, id, library)` | `GET /api/library/series/{id}` & `DocumentRoute::Series` |
| `curation.rs` | `list_body(conn, state, kind, min_score)` | `GET /api/library/proposals` & `DocumentRoute::Proposals` + `DocumentRoute::ConfigRules` (accepted) |
| `config_api.rs` | `rules_body(conn)` and `roots_body(conn, state)` | `GET /api/library/rules`, `GET /api/library/roots` & `DocumentRoute::ConfigRules` |
| `users_api.rs` | `users_body(conn)` | `GET /api/library/users` & `DocumentRoute::ConfigUsers` |
| `backup_api.rs` | `backups_body(state)` (returns `Option<Result<Value, String>>`; `None` for `:memory:`) | `GET /api/library/backups` & `DocumentRoute::ConfigBackup` |
| `libraries_api.rs` | `split_editions_body(conn)` | `GET /api/library/split-editions` & `DocumentRoute::ConfigSplitEditions` |

#### C. Expand `crates/taiyaku-serve/src/document.rs` and `web_renderer.rs`

- Bump `web_renderer::VERSION` from `2` to `3` and expand `ROUTES` to all 10 `id`s from the contract.
- Expand `DocumentRoute`:
  - `Library { library: Option<i64>, chip: LibraryChip }` (`/`)
  - `Series { id: i64, library: Option<i64> }` (`/series/:id`, validating positive safe integer `id` and optional valid `library` query param, matching `seriesPageRead` in `web/src/pageReads.ts`)
  - `Proposals` (`/proposals`, matching no query or ignored unknown query; note `Proposals.tsx` defaults to `state: 'open', kind: undefined, min_score: 1` from component state rather than URL params)
  - `Account` (`/account`)
  - `About` (`/about`)
  - `ConfigLibraries` (`/config/libraries`)
  - `ConfigRules` (`/config/rules`)
  - `ConfigUsers` (`/config/users`)
  - `ConfigBackup` (`/config/backup`)
  - `ConfigSplitEditions` (`/config/split-editions`)
- Security and fallback rules in `snapshot`:
  - Every `adminOnly` route (`Proposals`, `ConfigLibraries`, `ConfigRules`, `ConfigUsers`, `ConfigBackup`, `ConfigSplitEditions`) checks `session::administers(extensions)` and returns `None` if false (SPA fallback shows 403).
  - `Account` keeps `session::refuse_a_device_credential(extensions)`.
  - `Series` calls `one_series_body`: if `Ok(None)` (missing or hidden by library grant), returns `None` (SPA fallback shows 404 without leaking existence).
  - `ConfigBackup` calls `backups_body(state)` before taking the SQLite lock (or outside `one_snapshot` since it reads the backup directory on disk): if `None` (in-memory library) or `Err`, returns `None` (SPA fallback shows 409/500).
- Scan feed & admin badge seeding:
  - Seed `scans` (`scan_feed::feed_body`) whenever `route` displays scan state (`Library`, `ConfigLibraries`, `Proposals`) or whenever `session::administers(extensions)` is true (since `Shell.tsx` mounts `<AdminScanFeed />` and `<ProposalStatus />` for admins on every shell route).
  - For admins on any SSR route, also seed the default open proposals count (`openProposals` or reuse `proposals` on `/proposals`) — **builder call:** either include optional `openProposals?: Inbox` on `DocumentCommon` for admins so the sidebar badge renders on frame 1 without a follow-up fetch on every admin page, or seed `proposals` on `/proposals` alone and let other admin routes fetch the badge quietly. Including optional `openProposals` on `DocumentCommon` when `administers` is cheap (one indexed SQLite query inside the existing read snapshot) and eliminates sidebar-badge pop-in on every admin reload; mark this as recommended in the spec.
- **Display cookie (`taiyaku_display`, minor call):** Extend `DocumentPresentation` in both `crates/taiyaku-serve/src/document.rs` and `web/src/documentPreferences.ts` with `layout: 'grid' | 'table'` and `editionSelector: boolean` (sourced from `BrowsePrefs` in `libraryPresentation`), and bump `taiyaku_display` from `version: 1` to `version: 2`. A browser presenting a v1 cookie cleanly falls back to the SPA once while `syncDocumentPreferences()` writes v2, preventing table-mode or edition-selector-off users from flashing grid markup on `/series/:id`. Update `document.browser.test.tsx` and `crates/taiyaku-serve/src/document/tests.rs` for v2 and v1-fallback coverage.
- **Font-swap prevention (`title_css`, minor call):**
  - Extend `title_css` matching in `document.rs` to extract titles from `PageStart::Series`: always scan `series["title"]`, and scan `works[*]["title"]` only when `presentation.layout == Grid` (table rows render in the UI font rather than `--font-title`).
- **SSR safety for `useBack()` on `/series/:id` (`web/src/back.ts`, minor call):**
  - Guard `entryBefore()` in `web/src/back.ts` so Node SSR (`typeof window === 'undefined'`) and initial `documentPaint` render return `false` (`"Library"`) without touching `window.history.state`.
  - After hydration, reconcile in a layout effect when `window.history.state?.idx > 0` so a reloaded tab with prior in-app history still navigates back and shows `"Back"`. Keep `.back` button height fixed so `"Library"` → `"Back"` causes zero vertical CLS, and explicitly allow that single in-place label reconciliation in `/series/:id` reload hydration tests.
- Keep all existing safeguards unchanged: 150 ms `BUDGET`, `taiyaku_display` origin-bound cookie check, `MAX_SEED` (4 MiB), `MAX_REPLY` (8 MiB), `Cache-Control: private, no-store`, and silent SPA fallback on any failure or timeout.

#### D. Expand `web/src/documentStart.ts`, `routeChunks.ts`, and `renderDocument.tsx`

- Extend `DocumentStart` union, `isDocumentStart` validator, `documentAnswers` read-store mapping, and `initialDocument` in `web/src/documentStart.ts` to cover all 10 `page` variants:
  - `series`: seeds `seriesRead(start.seriesId, start.library ?? undefined)`.
  - `proposals`: seeds `OPEN_PROPOSALS` (`proposalsRead({ state: 'open', min_score: INBOX_MIN_SCORE })`).
  - `about`: seeds only `common` (`LIBRARY_STATUS`, `ABOUT`).
  - `configRules`: seeds `RULES`, `ROOTS`, `ACCEPTED_PROPOSALS`.
  - `configUsers`: seeds `USERS`, `LIBRARIES`.
  - `configBackup`: seeds `BACKUPS`.
  - `configSplitEditions`: seeds `SPLIT_EDITIONS`.
  - Optional `openProposals` on `DocumentCommon` (when present): seeds `OPEN_PROPOSALS` for `Shell.tsx`'s admin badge.
- Update `preloadDocumentRoute(page)` in `web/src/routeChunks.ts` to preload `LazyProposals`, `LazyAbout`, `LazyAccount`, and `LazyConfig` (for all 5 `config*` pages).
- Update `web/tests/document.browser.test.tsx`, `web/tests/documentHydration.test.tsx`, and `web/tests/renderWorker.test.ts` to verify SSR markup, hydration DOM-node reuse, zero duplicate initial API reads, zero CLS across hydration (using `steady.ts`), and SPA fallback for all 10 routes.

## 6. Verification and gates

Every PR runs:
- Full `scripts/check-all.sh` (Rust fmt, clippy, pedantic, doc-links, all-features + default-features tests & coverage floor, `status-test-count.mjs`, `check-comments.mjs`, WASM, web lockfile, biome, `tsc -b`, `vitest run --coverage`, web coverage floor, and local Playwright `browser` project across Chromium, scrollbars Chromium, WebKit, and Firefox).
- **Hand-mutation checks** (per `AGENTS.md` and `docs/ci.md`):
  - PR 1: introduce a deliberate 10 px late-inserting div in a test route and confirm `steady.ts` fails on CLS; introduce a raw `useEffect` fetch in a route screen and confirm `steadyGuards.test.ts` fails in `node`.
  - PR 2: remove `keepPrevious` or revert `Proposals.tsx`'s initial hold and confirm `routeStability.browser.test.tsx` catches the `0 open` flash; remove a lazy chunk `ground` and confirm blank-`<main>` detection fails.
  - PR 3: remove a route from `web_renderer.rs` or `documentStart.ts` and confirm the contract tests fail; verify real-library cold reloads (`Ctrl+Shift+R`) across `/`, `/series/:id`, `/proposals`, `/config/*`, `/account`, and `/about` on a built renderer + server with zero duplicate initial reads and zero flash.
- Update `docs/ci.md` (documenting the static guards and `routeStability.browser.test.tsx`), `docs/contracts/README.md` (adding `document-routes.json`), `web/README.md`, and `docs/status.md` (test counts and open/closed items) in the corresponding PRs.

## 7. Left to the builder

- Exact TypeScript option/return naming inside `web/tests/support/steady.ts` and exact CSS class names for lazy chunk `ground` wrappers (so long as they reuse existing `PageHeader`, `config-nav`, and `PageLoading` classes and produce zero CLS on chunk swap).
- Exact file-by-file commit ordering within PR 1's 25-file `byHand`/`withoutAct` migration.
- Whether `Config.tsx`'s 5 tabs share one CSS entry (`src/Config.tsx`) in `pair.json` (recommended, since Vite already bundles `Config.tsx` as one chunk) or split per tab.
- Exact `NotePanel.tsx` treatment in PR 1 (allowlist vs migrating `'Loading notes…'` to `useDrawnWait`).
