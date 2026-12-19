# Web Flash Prevention PR 2 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Eliminate page-level visual flashes on shell routes by adding `keepPrevious` to `usePage`, migrating `Proposals.tsx` and `Shell.tsx`'s admin badge onto `usePage` / `pageReads.ts`, adding non-blank grounds to all lazy chunks, moving `.editor-actions` above Preview in `RuleEditor.tsx`, and covering all 11 top-level shell routes with a parametric Chromium stability test.

**Architecture:** `usePage` gains an options overload (`keepPrevious`) and returns the `addresses` matching its returned `answers` so filter switches hold the last settled view atomically without dropping `ready` or desyncing headers from rows. `Proposals.tsx` and `Shell.tsx` share `OPEN_PROPOSALS` and `PROPOSALS_PREFIX` in the read store (`reads.ts`), removing `InboxRefreshContext` and the remaining Guard 1 allowlist entries. Lazy chunks move to a required `Ground: ComponentType<P>` parameter backed by lightweight JSX grounds in `web/src/routeGrounds.tsx`, and `routeStability.browser.test.tsx` drives every top-level shell route through `steady.ts` in Chromium.

**Tech Stack:** TypeScript, React 19, React Router, Vitest (`node`, `jsdom`, and Playwright `browser` projects), Biome.

**Spec:** [docs/superpowers/specs/2026-12-17-web-flash-prevention-design.md](../specs/2026-12-17-web-flash-prevention-design.md) (§5.2)

## Global Constraints

- **Per-file coverage floors** (`scripts/coverage-floor.mjs`): every new production file in `web/src/` (`routeGrounds.tsx`) must be covered by `node`/`jsdom` tests, not only browser tests.
- **No history in code comments** (`scripts/check-comments.mjs`): comments state why and invariants, never PR stories or past defects.
- **Terminology:** say "directory", never "folder", in UI text, docs, and new code.
- **No flaky timing assertions:** synchronize frame and layout-shift assertions on deferred promises, `servedImages`, and `whileSettling` predicates — never fixed `setTimeout` sleeps.
- **Chromium iframe `hadRecentInput` caveat:** in Vitest Browser Mode's iframe, Chromium reports `hadRecentInput: false` even after real `userEvent.click`; pass `observeShifts: false` across intentional click transitions or start `observeLayoutShifts()` after the click/settled ground.
- **Commit style:** plain imperative sentence, no `feat:`/`fix:` prefix, no AI attribution lines.

## Review Focus

1. **Failed filter switch under `keepPrevious: true`:** switching from settled `Open` to `Dismissed` when `Dismissed` rejects must surface the error in `failures` (showing Retry) while preserving `Open`'s `answers` and `addresses` instead of blanking the list, and clear `failures` on retry success or returning to `Open` — pinned in Task 1 (`usePage.test.tsx`) and Task 2 (`Proposals.test.tsx`).
2. **Role- and placement-sensitive lazy grounds:** `ProposalsGround` must render `null` for non-admin users (`useGate()?.who.admin === false`), and `AccountGround` must render `null` when `placement === 'panel'`, avoiding wrong chrome flashing before the chunk loads — pinned in Task 3 (`Routes.lazy.test.tsx`).
3. **`RuleEditor` direct-child CSS containment:** moving `.editor-actions` and post-save summary lines (`p.saved`, `p.complaint`, `details.save-derive`) above Preview must keep the summary elements as direct children of `section.rule-editor` so `admin.css` (`contain: inline-size` and `max-width: 60ch`) stays intact — pinned in Task 4 (`RuleEditor.test.tsx`).
4. **Scan-end polling cadence on stalled proposal reads:** refreshing proposals on scan end in `scanFeed.ts` must not hold `publishOnceRead` waiting on `listProposals`, preserving scan-end publication and idle poll timing — pinned in Task 2 (`Shell.test.tsx` and `Proposals.test.tsx`).
5. **Warm-store revisit reconciliation on `/proposals`:** when `Shell` already cached `OPEN_PROPOSALS`, navigating to `/proposals` must render the cached inbox on frame 1 (zero flash) while still re-reading in the background so both `h1` and the sidebar badge update together — pinned in Task 2 (`Shell.test.tsx`) and Task 5 (`routeStability.browser.test.tsx`).

## File Structure

- **Create:**
  - `web/src/routeGrounds.tsx` — lightweight JSX ground components for all 7 lazy chunks.
  - `web/tests/routeStability.browser.test.tsx` — parametric Chromium stability suite covering all 11 top-level shell routes.
- **Modify:**
  - `web/src/usePage.ts` — `UsePageOptions`, `keepPrevious`, and `addresses` on `Page<T>`.
  - `web/src/curation.ts` — export `proposalsQueryString` (or `proposalsAddress`) for shared URL formatting.
  - `web/src/pageReads.ts` — `PROPOSALS_PREFIX`, `proposalsRead`, `OPEN_PROPOSALS`, `proposalStateOf`.
  - `web/src/scanFeed.ts` — non-blocking `void invalidatePrefix(PROPOSALS_PREFIX)` in `readScanAgain()`.
  - `web/src/Proposals.tsx` — migrate onto `usePage(..., { keepPrevious: true })`, initial `<h1>Proposals</h1>` + `<PageLoading />` hold, store invalidation.
  - `web/src/Shell.tsx` — migrate admin proposals badge onto `usePage([OPEN_PROPOSALS])`, drop `InboxRefreshContext.Provider`.
  - `web/src/shell.ts` — remove obsolete `InboxRefreshContext` and `useInboxRefresh`.
  - `web/src/config.ts` & `web/src/Config.tsx` — share `activeConfigTab(pathname)`.
  - `web/src/routeChunks.ts` — required `Ground: ComponentType<P>` parameter on `chunk(...)`, wired to `routeGrounds.tsx`.
  - `web/src/RuleEditor.tsx` — place `.editor-actions` and post-save summary lines above `<Section title="Preview">`.
  - `web/tests/usePage.test.tsx`, `web/tests/Proposals.test.tsx`, `web/tests/Shell.test.tsx`, `web/tests/Routes.lazy.test.tsx`, `web/tests/RuleEditor.test.tsx`, `web/tests/steadyGuards.test.ts`.
  - `docs/ci.md`, `web/README.md`, `docs/status.md`.

---

### Task 1: Extend `usePage` with `keepPrevious` and `addresses`

**Files:**
- Modify: `web/src/usePage.ts:50-254`
- Test: `web/tests/usePage.test.tsx`

**Interfaces:**
- Produces in `web/src/usePage.ts`:
  ```ts
  export interface UsePageOptions {
    readonly arrival?: PreparedReads
    readonly keepPrevious?: boolean
  }

  export interface Page<T extends readonly unknown[]> {
    readonly ready: boolean
    readonly answers: { readonly [K in keyof T]: T[K] | undefined }
    readonly failures: { readonly [K in keyof T]: unknown }
    readonly addresses: readonly (string | undefined)[]
    readonly loadingDrawn: boolean
  }

  export function usePage<T extends readonly unknown[]>(
    reads: { readonly [K in keyof T]: Read<T[K]> | undefined } | readonly [],
    options?: PreparedReads | UsePageOptions,
  ): Page<T>
  ```

- [ ] **Step 1: Write failing tests in `web/tests/usePage.test.tsx`**

Add a `describe('keepPrevious', ...)` block covering five cases:
1. `first mount still waits and shows loadingDrawn at 200ms`: mounts with `usePage<[string]>([a.read], { keepPrevious: true })`; asserts `ready === false`, `loadingDrawn === false` at 199 ms, `loadingDrawn === true` at 200 ms, and `ready === true`, `answers === ['first']`, `addresses === [a.read.address]` once `a` resolves.
2. `keeps the last settled answers and addresses while switching to an unread address`: settles on `a` (`'open'`), switches to unread `b` (held); asserts `ready === true`, `loadingDrawn === false`, `answers === ['open']`, `addresses === [a.read.address]` until `b` resolves, then swaps atomically to `answers === ['dismissed']`, `addresses === [b.read.address]`.
3. `renders immediately when switching to an address already kept in the store`: settles on `a`, switches to `b` and settles, then switches back to `a` while background re-read is held; asserts `answers === ['open']` and `addresses === [a.read.address]` on the first render after switching back.
4. `surfaces the new key's failure while preserving the last settled answers and addresses`: settles on `a` (`'open'`), switches to `b` which rejects with `new Error('boom')`; asserts `ready === true`, `answers === ['open']`, `addresses === [a.read.address]`, `failures[0]` is the error; then switching back to `a` clears `failures` to `[undefined]`.
5. `default (keepPrevious omitted/false) still drops ready to false on key change and accepts arrival via UsePageOptions`: verifies `usePage([a.read], { arrival: prepared })` works identically to `usePage([a.read], prepared)`, and switching keys without `keepPrevious` sets `ready === false`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `pnpm -C web vitest run --project jsdom tests/usePage.test.tsx`
Expected: FAIL on the new `keepPrevious` / `addresses` assertions.

- [ ] **Step 3: Implement `UsePageOptions`, `keepPrevious`, and `addresses` in `web/src/usePage.ts`**

- Normalize the second parameter:
  `const arrival = options instanceof Map ? options : options?.arrival`
  `const keepPrevious = options instanceof Map ? false : (options?.keepPrevious ?? false)`
- Track the last settled answer snapshot in state (e.g. `kept: { readonly key: string; readonly answers: readonly unknown[]; readonly addresses: readonly (string | undefined)[] } | undefined`), updated synchronously during render whenever `settledNow` is true and every read has a defined `answer` (or `list.length === 0`).
- When `keepPrevious && kept !== undefined`:
  - While `!ready` (new key in flight): return `ready: true`, `loadingDrawn: false`, `answers: kept.answers`, `addresses: kept.addresses`, `failures` all `undefined`.
  - Once `ready` for the new key: if the new key settled with a failure and lacks answers (`answers.some((a, i) => list[i] !== undefined && a === undefined)` and `failures.some(f => f !== undefined)`), return `ready: true`, `loadingDrawn: false`, `answers: kept.answers`, `addresses: kept.addresses`, and the new key's `failures`; otherwise return the new key's `answers`, current `addresses`, and `failures`.
- When `!keepPrevious` (or no `kept` snapshot yet): return current `ready`, `answers`, `failures`, `addresses` (`list.map(r => r?.address)`), and `loadingDrawn`.
- Keep `answers`, `failures`, and `addresses` memoized so unchanged renders preserve reference stability.

- [ ] **Step 4: Run tests to verify they pass**

Run: `pnpm -C web vitest run --project jsdom tests/usePage.test.tsx`
Expected: PASS (all existing + new `usePage` tests green).

- [ ] **Step 5: Commit**

```bash
git add web/src/usePage.ts web/tests/usePage.test.tsx
git commit -m "Add keepPrevious option and settled addresses to usePage"
```

---

### Task 2: Migrate `Proposals.tsx` and `Shell.tsx` admin badge onto `usePage` and remove Guard 1 allowlist

**Files:**
- Modify: `web/src/curation.ts:186-205`
- Modify: `web/src/pageReads.ts:190-210`
- Modify: `web/src/scanFeed.ts:45-56,340-353`
- Modify: `web/src/shell.ts:82-105`
- Modify: `web/src/Shell.tsx:16-55,180-220,310-325,470-485`
- Modify: `web/src/Proposals.tsx:100-355`
- Modify: `web/tests/steadyGuards.test.ts:50-58`
- Modify: `web/tests/Proposals.test.tsx`
- Modify: `web/tests/Shell.test.tsx`

**Interfaces:**
- Consumes: `usePage` with `{ keepPrevious: true }` and `addresses` from Task 1 (`web/src/usePage.ts`).
- Produces in `web/src/curation.ts`:
  - `export function proposalsAddress(filter: ProposalsFilter = {}): string` (returns `'/api/library/proposals' + queryString(filter)`).
- Produces in `web/src/pageReads.ts`:
  - `export const PROPOSALS_PREFIX = '/api/library/proposals'`
  - `export function proposalsRead(filter: ProposalsFilter): Read<Inbox>`
  - `export const OPEN_PROPOSALS: Read<Inbox>` (`proposalsRead({ state: 'open', min_score: INBOX_MIN_SCORE })`)
  - `export function proposalStateOf(address: string | undefined): ProposalState | undefined`

- [ ] **Step 1: Update `steadyGuards.test.ts` and write failing `Proposals.test.tsx` / `Shell.test.tsx` assertions**

1. In `web/tests/steadyGuards.test.ts`: remove `./Proposals.tsx` and `./Shell.tsx` from `ALLOWED_DIRECT_READS` (so `ALLOWED_DIRECT_READS` is empty `{}`).
2. In `web/tests/Proposals.test.tsx`:
   - Add a test asserting that while the first `listProposals` request is pending, `h1` is `'Proposals'` (never `'Proposals, 0 open'`), `.proposal-tabs` is `null` (never `'All 0'`), `ul.proposal-list` is `null`, `section.empty` is `null`, and `role="status"` (`Loading…`) appears only at `WAIT_DRAWN_AFTER_MS` (200 ms).
   - Update `discards a stale response...` (`lines 705-772`) and `discards a stale rejection...` (`line 774`) so initial pre-settle asserts `h1 === 'Proposals'` and no `<li>`/tabs, then settles initial load before triggering two overlapping filter requests out of order.
   - Update `heads the list with the state it was fetched for...` (`lines 1203-1264`) to test `Open` -> `Dismissed` (held: keeps `2 open`), `Dismissed` (empty) -> `Accepted` (held: keeps `0 dismissed` + `'Nothing dismissed'`), and `Accepted` -> `Open` (cached: immediately draws `2 open` while re-reading quietly).
   - Update the two `InboxRefreshContext` tests (`lines 592-639` and `1147-1202`) to verify `OPEN_PROPOSALS` in the shared read store is invalidated / re-read when drawn alongside `Proposals` (e.g. via `hold([OPEN_PROPOSALS.address])` or a sibling `usePage([OPEN_PROPOSALS])` subscriber) instead of wrapping in `InboxRefreshContext.Provider`.
   - Add a test for a failed filter switch (`Open` settled -> click `Dismissed` -> rejects): asserts `[role="alert"]` and `button.retry` appear while `Open`'s heading and rows remain on screen, and clicking `Open` clears the alert.
3. In `web/tests/Shell.test.tsx`:
   - Replace `recountProbe` (`useInboxRefresh`) at `lines 127-137` and `479-512` with `invalidate(OPEN_PROPOSALS)` (mirroring `rereadProbe` for `LIBRARY_STATUS`).

- [ ] **Step 2: Run tests to verify they fail**

Run: `pnpm -C web vitest run --project node tests/steadyGuards.test.ts && pnpm -C web vitest run --project jsdom tests/Proposals.test.tsx tests/Shell.test.tsx`
Expected: FAIL (`steadyGuards` reports `./Proposals.tsx` and `./Shell.tsx` importing `listProposals`; new `Proposals` tests fail on `0 open` flash and removed context).

- [ ] **Step 3: Implement read-store wiring in `curation.ts`, `pageReads.ts`, `scanFeed.ts`, `shell.ts`, `Shell.tsx`, and `Proposals.tsx`**

1. `web/src/curation.ts`: export `proposalsAddress(filter: ProposalsFilter = {}): string` and have `listProposals` call `getJson<Inbox>(proposalsAddress(filter))`.
2. `web/src/pageReads.ts`:
   - Export `PROPOSALS_PREFIX = '/api/library/proposals'`.
   - Export `proposalsRead(filter: ProposalsFilter): Read<Inbox>` wrapping `() => listProposals(filter)` (arrow function required so `vi.mock` works).
   - Export `OPEN_PROPOSALS = proposalsRead({ state: 'open', min_score: INBOX_MIN_SCORE })`.
   - Export `proposalStateOf(address: string | undefined): ProposalState | undefined` parsing `state` query param and validating against `PROPOSAL_STATES`.
3. `web/src/scanFeed.ts`: in `readScanAgain()`, call `void invalidatePrefix(PROPOSALS_PREFIX)` right after `for (const listener of scanEndListeners) listener()` (fire-and-forget so `publishOnceRead` is never delayed by a stalled proposal request).
4. `web/src/shell.ts`: delete `InboxRefreshContext` and `useInboxRefresh`.
5. `web/src/Shell.tsx`:
   - Replace `openProposals` state, `inboxReads`, `refreshInbox`, the `listProposals` `useEffect`, and `<InboxRefreshContext.Provider>` with:
     `const { answers: [openInbox] } = usePage<[Inbox]>(admin ? [OPEN_PROPOSALS] : [])`
     `const openProposals = openInbox === undefined ? undefined : inboxTotal(openInbox.counts)`
   - Remove `INBOX_MIN_SCORE`, `listProposals`, and `onScanEnd` imports if no longer referenced in `Shell.tsx`.
6. `web/src/Proposals.tsx`:
   - Compute `currentRead = proposalsRead({ state, kind, min_score: showWeak ? 0 : INBOX_MIN_SCORE })` and call `const { ready, answers: [inbox], failures: [readFailure], addresses, loadingDrawn } = usePage<[Inbox]>([currentRead], { keepPrevious: true })`.
   - Keep a single `useEffect` subscribing to `onScanEnd(() => setLibraryRevision((r) => r + 1))`.
   - Replace `reload` with `const reload = () => { void invalidate(currentRead, ...readsUnder(PROPOSALS_PREFIX)) }`.
   - Derive `shown = proposalStateOf(addresses[0]) ?? state` and `failure = readFailure === undefined ? undefined : messageOf(readFailure)`.
   - Clear `expanded` synchronously during render when `inbox !== undefined && expanded !== null && !inbox.proposals.some((p) => p.id === expanded)`.
   - Before first settle (`!ready`): render `<div className="proposals"><h1>Proposals</h1><PageLoading drawn={loadingDrawn} /></div>`.
   - On first-load failure (`ready && inbox === undefined`): render `<div className="proposals"><h1>Proposals</h1>{failureBanner}</div>` (no `0 open`, no `All 0`, no empty `<ul>`, no `EmptyState`).
   - Once `inbox !== undefined`: render existing heading (`<h1><span className="visually-hidden">Proposals, </span>{total} {shown}</h1>`), optional failure banner, state pills, kind tabs, weak-check row, list/`EmptyState`, and `ProposalProblem`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `pnpm -C web vitest run --project node tests/steadyGuards.test.ts && pnpm -C web vitest run --project jsdom tests/Proposals.test.tsx tests/Shell.test.tsx tests/Routes.test.tsx tests/scanFeed.test.tsx`
Expected: PASS across all five test files.

- [ ] **Step 5: Commit**

```bash
git add web/src/curation.ts web/src/pageReads.ts web/src/scanFeed.ts web/src/shell.ts web/src/Shell.tsx web/src/Proposals.tsx web/tests/steadyGuards.test.ts web/tests/Proposals.test.tsx web/tests/Shell.test.tsx
git commit -m "Migrate Proposals and Shell badge onto usePage and shared read store"
```

---

### Task 3: Non-blank grounds for lazy chunks and static chunk-ground guard

**Files:**
- Create: `web/src/routeGrounds.tsx`
- Modify: `web/src/config.ts:26-75`
- Modify: `web/src/Config.tsx:44-60`
- Modify: `web/src/routeChunks.ts:39-147`
- Modify: `web/tests/Routes.lazy.test.tsx:602-635`
- Modify: `web/tests/steadyGuards.test.ts`

**Interfaces:**
- Produces in `web/src/config.ts`:
  - `export function activeConfigTab(pathname: string): Tab | undefined`
- Produces in `web/src/routeGrounds.tsx`:
  - `export function ComicReaderGround(): ReactNode`
  - `export function BookReaderGround(): ReactNode`
  - `export function ConfigGround(): ReactNode`
  - `export function ProposalsGround(): ReactNode`
  - `export function AccountGround(props: { placement?: 'page' | 'panel' }): ReactNode`
  - `export function AboutGround(): ReactNode`
  - `export function LicenceGround(): ReactNode`
- Modifies in `web/src/routeChunks.ts`:
  - `function chunk<P extends object>(fetch: () => Promise<ComponentType<P>>, failed: ComponentType<P>, Ground: ComponentType<P>): ChunkScreen<P>` (renders `createElement(Ground, props)` when `!type`).

- [ ] **Step 1: Write failing tests in `web/tests/steadyGuards.test.ts` and `web/tests/Routes.lazy.test.tsx`**

1. In `web/tests/steadyGuards.test.ts`: add Guard 4 (`every chunk(...) call in routeChunks.ts specifies an explicit ground`) importing `../src/routeChunks.ts?raw`, parsing all `chunk(...)` / `chunk<...>(...)` calls (excluding `function chunk`), and asserting each has 3 non-empty top-level arguments. Include unit tests proving a 2-arg call (both with and without generic `<Props>` and with a trailing comma) fails while a 3-arg call passes.
2. In `web/tests/Routes.lazy.test.tsx`:
   - Update `'keeps the shell drawn, its main empty, until the chunk lands'` (`lines 618-631`) to assert that while `LazyConfig` is held at `/config/rules`, `<main>` renders `.config`, `.config-nav` with `Rules` marked `aria-current="page"`, no `Loading…` at 199 ms, and `Loading…` (`[role="status"]`) at 200 ms.
   - Add held-chunk tests for `LazyProposals`, `LazyAccount` (`placement="page"` and `placement="panel"`), `LazyAbout`, and `LazyLicence`: each renders its matching header (and `‹ About` back link on `/about/licence`) immediately, `Loading…` only at 200 ms, and `ProposalsGround` renders `null` for non-admin (`admin: false`) while `AccountGround` renders `null` for `placement="panel"`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `pnpm -C web vitest run --project node tests/steadyGuards.test.ts && pnpm -C web vitest run --project jsdom tests/Routes.lazy.test.tsx`
Expected: FAIL (`steadyGuards` flags the 6 `chunk(...)` calls missing a 3rd arg; `Routes.lazy.test.tsx` sees empty `<main>`).

- [ ] **Step 3: Implement `activeConfigTab`, `web/src/routeGrounds.tsx`, and required `Ground` in `web/src/routeChunks.ts`**

1. `web/src/config.ts` & `web/src/Config.tsx`: extract `activeConfigTab(pathname: string): Tab | undefined` using `Config.tsx:48-54`'s exact lowercased prefix-matching logic and call it from `Config.tsx`.
2. `web/src/routeGrounds.tsx`:
   - `ComicReaderGround`: returns `null` (comment: `.reader-route` already grounds the comic reader black from frame 1).
   - `BookReaderGround`: `<main className="reader book-reader" aria-busy="true" />`.
   - `ConfigGround`: `useLocation()` + `activeConfigTab(pathname)` + `useDrawnWait(true)` rendering `<div className="config"><h1 className="visually-hidden">Configuration</h1><nav className="config-nav" aria-label="Configuration"><ul>...</ul></nav><PageLoading drawn={loadingDrawn} /></div>`.
   - `ProposalsGround`: `useDrawnWait(true)` + `useGate()`: returns `null` if `useGate()?.who.admin === false`, else `<div className="proposals"><h1>Proposals</h1><PageLoading drawn={loadingDrawn} /></div>`.
   - `AccountGround({ placement })`: `useDrawnWait(true)`; returns `null` if `placement === 'panel'`, else `<section className="account" aria-label="Account"><PageHeader level={1} title="Account" /><PageLoading drawn={loadingDrawn} /></section>`.
   - `AboutGround`: `<section className="about" aria-label="About"><PageHeader level={1} title="About" /><PageLoading drawn={useDrawnWait(true)} /></section>`.
   - `LicenceGround`: `<section className="about licence" aria-label="Licence"><PageHeader level={1} title="Licence" back={{ to: '/about', label: 'About' }} /><PageLoading drawn={useDrawnWait(true)} /></section>`.
3. `web/src/routeChunks.ts`:
   - Change `chunk`'s 3rd parameter to required `Ground: ComponentType<P>` and render `type ? createElement(type, props) : createElement(Ground, props)`.
   - Pass the 7 ground components to `LazyApp`, `LazyBookReader`, `LazyConfig`, `LazyProposals`, `LazyAccount`, `LazyAbout`, and `LazyLicence`.

- [ ] **Step 4: Run tests and verify coverage floor**

Run: `pnpm -C web vitest run --project node tests/steadyGuards.test.ts && pnpm -C web vitest run --project jsdom tests/Routes.lazy.test.tsx tests/Config.test.tsx`
Expected: PASS. Verify `routeGrounds.tsx` has high line/branch coverage in jsdom.

- [ ] **Step 5: Commit**

```bash
git add web/src/config.ts web/src/Config.tsx web/src/routeGrounds.tsx web/src/routeChunks.ts web/tests/Routes.lazy.test.tsx web/tests/steadyGuards.test.ts
git commit -m "Add non-blank grounds to lazy route chunks and enforce them in steady guards"
```

---

### Task 4: Move `.editor-actions` and post-save summary above Preview in `RuleEditor.tsx`

**Files:**
- Modify: `web/src/RuleEditor.tsx:965-1108`
- Modify: `web/tests/RuleEditor.test.tsx:270-310`

**Interfaces:**
- No exported API changes; preserves all CSS classes (`.editor-panes`, `.editor-actions`, `.saved`, `.complaint`, `details.save-derive`, `.settings-section`) and keeps post-save lines as direct children of `section.rule-editor`.

- [ ] **Step 1: Write failing DOM-order test in `web/tests/RuleEditor.test.tsx`**

Add a test asserting that after loading rules and saving, inside `section.rule-editor`:
1. `.editor-panes` precedes `.editor-actions` (`compareDocumentPosition` & `Node.DOCUMENT_POSITION_FOLLOWING`).
2. `.editor-actions` precedes `p.saved` and `details.save-derive`, and both remain direct children of `section.rule-editor`.
3. `p.saved` and `details.save-derive` precede the Preview `.settings-section` (`.preview`'s closest `.settings-section`).

- [ ] **Step 2: Run test to verify it fails**

Run: `pnpm -C web vitest run --project jsdom tests/RuleEditor.test.tsx`
Expected: FAIL on the new ordering test (currently Preview precedes `.saved` and `.editor-actions`).

- [ ] **Step 3: Reorder blocks in `web/src/RuleEditor.tsx`**

Inside the `listed !== undefined` branch of `section.rule-editor`, move `<div className="editor-actions">` first, then the post-save summary elements (`saved !== undefined && <p className="saved">...`, `saved?.complaints.map(...)`, `saved !== undefined && <details className="save-derive">...`), and place `<Section title="Preview" ...>` last at the bottom of the page. Keep all elements as direct children of `section.rule-editor`.

- [ ] **Step 4: Run jsdom and browser tests for `RuleEditor`**

Run: `pnpm -C web vitest run --project jsdom tests/RuleEditor.test.tsx && pnpm -C web vitest run --project browser tests/RuleEditor.browser.test.tsx`
Expected: PASS in both jsdom and browser.

- [ ] **Step 5: Commit**

```bash
git add web/src/RuleEditor.tsx web/tests/RuleEditor.test.tsx
git commit -m "Move RuleEditor actions and save summary above Preview"
```

---

### Task 5: Parametric route stability browser test, hand-mutation checks, and docs

**Files:**
- Create: `web/tests/routeStability.browser.test.tsx`
- Modify: `docs/ci.md:1418-1453`
- Modify: `web/README.md:36-60`
- Modify: `docs/status.md:205-209`

**Interfaces:**
- Consumes: `whileSettling`, `observeLayoutShifts`, `expectNoLayoutShift`, `expectNoIntermediate` (`web/tests/support/steady.ts`), `servedImages` (`web/tests/support/servedImages.ts`), `TABS` (`web/src/config.ts`), `routeGrounds.tsx`, and `AppRoutes` (`web/src/Routes.tsx`).

- [ ] **Step 1: Write `web/tests/routeStability.browser.test.tsx`**

Structure the Chromium browser suite around a single declarative `SHELL_ROUTES` fixture table covering all 11 top-level shell routes (`/`, `/series/1`, `/proposals`, `/account`, `/about`, `/about/licence`, `/config/libraries`, `/config/rules`, `/config/users`, `/config/backup`, `/config/split-editions`):
1. **Route completeness check:** parses top-level `<Route path="...">` entries from `../src/Routes.tsx?raw` (excluding `/search`, `*`, and reader paths) and expands `/config/*` via `TABS` from `../src/config.ts`, asserting every resulting top-level shell route appears in `SHELL_ROUTES`.
2. **First visit (fast <200 ms & slow >200 ms + held images / delayed preview):**
   - For each route in `SHELL_ROUTES`:
     - Holds its primary API promise(s) with `deferred()` and (for `/` and `/series/1`) serves cover images via `servedImages.serve(...)` (with `onTestFinished(() => servedImages.stop(run))`). For `/config/rules`, also holds `previewRules` separately after `getRules` resolves.
     - Mounts `<GateContext value={adminAccount}><MemoryRouter initialEntries={[route.path]}><AppRoutes /></MemoryRouter></GateContext>` outside `act()` using `whileSettling` (`observeShifts: false` during initial mount).
     - **Fast path (<200 ms):** asserts no intermediate frame shows `EmptyState`, `Loading…`, `0 open`, or `All 0`, and that the shell is present before resolving APIs. Once body settles, starts `observeLayoutShifts()`, releases `servedImages` (or `previewRules` on `/config/rules`), waits for settle, and asserts `expectNoLayoutShift(summary, 0.001)`.
     - **Slow path (>200 ms):** keeps API held past `WAIT_DRAWN_AFTER_MS`, asserts `Loading…` appears cleanly (no `EmptyState` / `0 open` / `All 0`), then resolves and asserts settled body renders cleanly with `CLS <= 0.001` through image decode / preview expansion.
3. **Revisit (warm read store):**
   - For each route in `SHELL_ROUTES`: visits route once to warm `reads.ts`, navigates away to a sibling route (`/about` or `/`), holds the route's next API response, clicks back (`observeShifts: false` during click per Chromium iframe caveat), asserts frame 1 renders settled body from cache with zero `Loading…` and zero `EmptyState` flash, then starts `observeLayoutShifts()`, resolves background re-read with identical data, and asserts `CLS === 0`.
4. **Chunk-held navigation (all 5 lazy shell routes: `/proposals`, `/account`, `/about`, `/about/licence`, `/config/libraries`):**
   - Run this block first (while each `chunk(...)` module's `landed` cache is still unset), gating the 5 lazy modules via `vi.mock(..., async (importOriginal) => { await waitGate(...); return importOriginal() })` without statically importing them in the test file. Assert that while each chunk is held, `<main>` is non-empty and displays the matching ground header/nav (`h1` or `.config-nav`), and that releasing the gate and swapping from ground to loaded screen preserves header/nav geometry (`top` and `height` delta `<= 0.5 px`) with `expectNoLayoutShift(..., 0.001)`.
5. **Proposals filter-switch stability:**
   - On `/proposals`, settles `Open` (`2 open`), clicks `Dismissed` while `Dismissed` is held, and asserts every sampled frame keeps `2 open` and 2 rows (zero `0 open`, `0 dismissed`, `All 0`, or `Loading…` flash) until `Dismissed` settles atomically.

- [ ] **Step 2: Run `routeStability.browser.test.tsx` in Chromium**

Run: `pnpm -C web vitest run --project browser tests/routeStability.browser.test.tsx`
Expected: PASS (all parametric cases green).

- [ ] **Step 3: Perform hand-mutation checks (per spec §6 and `AGENTS.md`)**

1. Temporarily remove `{ keepPrevious: true }` (or revert `Proposals.tsx`'s `!ready` hold to render `0 open`) -> run `routeStability.browser.test.tsx` -> confirm it FAILS catching the flash -> revert.
2. Temporarily replace `AboutGround` with `() => null` in `routeChunks.ts` -> run `routeStability.browser.test.tsx` and `Routes.lazy.test.tsx` -> confirm blank-`<main>` detection FAILS -> revert.
3. Temporarily remove the 3rd arg from one `chunk(...)` call in `routeChunks.ts` -> run `steadyGuards.test.ts` -> confirm Guard 4 FAILS -> revert.

- [ ] **Step 4: Update `docs/ci.md`, `web/README.md`, and `docs/status.md`**

1. `docs/ci.md` (`### Stability guards and the browser probe`): update Guard 1 description (remove the temporary `Proposals.tsx`/`Shell.tsx` allowlist note), document Guard 4 (`routeChunks.ts` explicit `ground`), and document `routeStability.browser.test.tsx`.
2. `web/README.md` (`## Routes`): include `/about` and `/about/licence` in the lazy route list and note that lazy shell routes draw non-blank grounds while their chunks load.
3. Run the web `node`, `jsdom`, and `browser` test projects (and full `scripts/check-all.sh`) to obtain exact final test counts and update `docs/status.md` (`## What is built`) with the verified numbers.

- [ ] **Step 5: Run full local gate and commit**

Run full `scripts/check-all.sh` redirecting output to `/home/davey/.local/state/agents/taiyaku/web-flash-prevention/scratch/check-all.log`, verify exit status `0`, and check its exact final line (`all green` or `all green, except NOT MEASURED: ...`).

```bash
git add web/tests/routeStability.browser.test.tsx docs/ci.md web/README.md docs/status.md
git commit -m "Add parametric route stability browser tests and update docs"
```
