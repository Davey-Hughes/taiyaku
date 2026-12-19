# Web Flash Prevention PR 3: Shared Route Contract & 10-Route Rust SSR Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Coordinate all web routes through a single shared `docs/contracts/document-routes.json` contract and expand Rust-backed SSR + hydration from 3 routes to all 10 top-level shell routes with zero duplicate initial reads, zero layout shift, and zero raw session-hash leakage.

**Architecture:** `docs/contracts/document-routes.json` is the single source of truth read by `web/scripts/build-renderer.mjs` (renderer pair v3), `web/tests/contracts.test.ts`, `crates/taiyaku-serve/src/web_renderer/tests.rs`, and `crates/taiyaku-serve/src/document/tests.rs`. Rust's `document::snapshot` calls extracted `pub(crate)` synchronous `*_body` helpers from the existing HTTP API modules (never duplicating SQL or serialization), seeds `scans` and `openProposals` on `DocumentCommon` for admins so shell chrome renders on frame 1 without extra fetches, bumps `taiyaku_display` to v2 with `layout` and `editionSelector` for `/series/:id`, and hashes user session IDs on `/config/users` via `session::document_session_id`.

**Tech Stack:** Rust (`axum`, `rusqlite`, `serde`, `serde_json`, `cargo nextest`), TypeScript / React 19 / React Router 7, Vite (`build-renderer.mjs`), Vitest (`node`, `jsdom`, Playwright `browser`).

**Spec:** `docs/superpowers/specs/2026-12-17-web-flash-prevention-design.md` (§3, §5.3, §6)

## Global Constraints

- Three Vitest projects (`web/vite.config.ts`): `node` (`*.test.ts`), `jsdom` (`*.test.tsx`), `browser` (`*.browser.test.tsx`). CI runs `node` + `jsdom` + Rust + WASM; `scripts/check-all.sh` also runs `browser` locally.
- Per-file coverage floors (`scripts/coverage-floor.mjs`) apply to both Rust (`--all-features`) and `web/` (`node` + `jsdom` only — browser tests do not count toward web coverage). Every new branch in `web/src/` must be exercised by `node` or `jsdom` tests.
- No history comments (`scripts/check-comments.mjs`): comments explain why, invariants, and what breaks; never PR stories or past defects.
- Terminology: say "directory", never "folder", in UI text, docs, and new code.
- Renderer pair protocol (`web_renderer::VERSION` & `web/scripts/build-renderer.mjs`): bump from `2` to `3` so stale bundles fall back cleanly to the SPA.
- Display cookie (`taiyaku_display`): bump `version` from `1` to `2` with `layout: "grid" | "table"` and `editionSelector: boolean` under `#[serde(deny_unknown_fields)]`.
- Security & fallback invariants unchanged: 150 ms `BUDGET`, origin-bound `taiyaku_display`, `MAX_SEED` (4 MiB), `MAX_REPLY` (8 MiB), `Cache-Control: private, no-store`, zero inline scripts, never compare `principal.role` directly (always use `session::administers` / `session::administering_or_forbidden` per `auth/tests.rs`), silent SPA fallback on any unauthorized/missing/in-memory/error/timeout case.

## Review Focus

1. **Stored `token_sha256` leaking into `/config/users` SSR HTML or failing session revocation post-hydration:** `/config/users` SSR must emit only live sessions with `session::document_session_id`-hashed IDs (never raw `token_sha256`), and `DELETE /api/library/users/{id}/sessions/{sid}` must resolve `document-<64 hex>` IDs via `session::resolve_document_session_id`. (Pinned in Task 4 & Task 5.)
2. **`/about` SSR crashing on `location.origin` or shifting layout on `Copy address` button pop-in:** `About.tsx` renders `<CatalogAddress>` during Node SSR (`typeof location === 'undefined'`) and while `useDocumentPaint()` disables `canCopy`. It must take `catalogOrigin` from `InitialCatalogOrigin` and pass `keepsButtonRoom`. (Pinned in Task 2, Task 3, Task 6.)
3. **`/series/:id` reload with prior browser history (`window.history.state.idx > 0`) causing hydration mismatch or vertical CLS:** Node SSR has no `window.history.state` and renders `"Library"`. `useBack()` must guard `entryBefore()` for SSR and return `"Library"` while `useDocumentPaint()` is true, then reconcile to `"Back"` after hydration commit with zero React warnings and zero vertical CLS. (Pinned in Task 2 & Task 6.)
4. **Existing browsers sending a v1 `taiyaku_display` cookie (or missing `layout`/`editionSelector`):** `DocumentPresentation::from_cookie` must cleanly reject v1 cookies (SPA fallback) while `syncDocumentPreferences()` writes v2 on first client load so table-mode or edition-selector-off users never flash grid markup on `/series/:id`. (Pinned in Task 2, Task 5, Task 6.)
5. **In-memory DB (`:memory:`), missing/unauthorized/malformed `/series/:id`, or non-admin requests to admin routes:** `/config/backup` on `:memory:`, `/series/999` or `/series/01` or `/series/1?library=bad` or a series outside a reader's library grant, and any non-admin request to the 6 `adminOnly` routes must return `None` from `document::snapshot` and silently fall back to the SPA without leaking existence or throwing 500s. (Pinned in Task 5.)

---

## File Structure

- **Create:**
  - `docs/contracts/document-routes.json` — authoritative inventory of 10 `ssr` routes and all `clientOnly` routes.
- **Modify (Docs):**
  - `docs/contracts/README.md` — register `document-routes.json`.
  - `docs/ci.md`, `web/README.md`, `docs/status.md` — document the route contract, expanded SSR, and updated test counts.
- **Modify (Web source & build):**
  - `web/src/documentPreferences.ts` — add `layout` and `editionSelector`, bump `taiyaku_display` to v2.
  - `web/src/back.ts` — guard `entryBefore()` for Node SSR and defer `entryBefore()` until after `useDocumentPaint()` in `useBack()`.
  - `web/src/About.tsx` & `web/src/Routes.tsx` — accept `catalogOrigin` from `InitialCatalogOrigin` and pass `origin` + `keepsButtonRoom` to `CatalogAddress`.
  - `web/src/documentStart.ts` — move `scans` & add `openProposals` on `DocumentCommon`; add all 7 new `DocumentStart` page variants, validators, read-store mappings, and `initialDocument` / `hydrateDocument` handling.
  - `web/src/routeChunks.ts` — expand `preloadDocumentRoute(page)` to cover all non-`index.html` SSR routes (`LazyProposals`, `LazyAbout`, `LazyAccount`, `LazyConfig`).
  - `web/scripts/build-renderer.mjs` — read `docs/contracts/document-routes.json` for `routeEntries`; bump `version` `2` → `3`.
- **Modify (Rust server):**
  - `crates/taiyaku-serve/src/session.rs` — make `document_session_id` and `resolve_document_session_id` `pub(crate)`.
  - `crates/taiyaku-serve/src/library_api.rs` — extract `pub(crate) fn one_series_body`.
  - `crates/taiyaku-serve/src/curation.rs` — extract `pub(crate) fn list_body`.
  - `crates/taiyaku-serve/src/config_api.rs` — extract `pub(crate) fn rules_body` and `pub(crate) fn roots_body`.
  - `crates/taiyaku-serve/src/users_api.rs` — extract `pub(crate) fn document_users_body` (live sessions + hashed document session IDs) and resolve `document-<hex>` IDs in `revoke_session`.
  - `crates/taiyaku-serve/src/backup_api.rs` — extract `pub(crate) fn backups_body`.
  - `crates/taiyaku-serve/src/libraries_api.rs` — extract `pub(crate) fn split_editions_body`.
  - `crates/taiyaku-serve/src/web_renderer.rs` & `web_renderer/tests.rs` — bump `VERSION` to `3`, expand `ROUTES` to 10 IDs, verify against `document-routes.json`.
  - `crates/taiyaku-serve/src/document.rs` & `document/tests.rs` — v2 `DocumentPresentation`, 10 `DocumentRoute` & `PageStart` variants, `scans` + `open_proposals` on `DocumentStart`, `Series` `title_css` (grid vs table), security/fallback rules, contract parity tests.
- **Modify (Tests):**
  - `web/tests/contracts.test.ts`, `web/tests/prefs.test.ts`, `web/tests/back.hook.test.tsx`, `web/tests/About.test.tsx`, `web/tests/documentRender.test.ts`, `web/tests/renderWorker.test.ts`, `web/tests/documentHydration.test.tsx`, `web/tests/document.browser.test.tsx`, `web/tests/document.e2e.mjs`.

---

### Task 1: Shared Route Contract (`docs/contracts/document-routes.json`) & Web Route Parity Guard

**Files:**
- Create: `docs/contracts/document-routes.json`
- Modify: `docs/contracts/README.md:5-19`
- Modify: `web/tests/contracts.test.ts`
- Modify: `web/tests/routeStability.browser.test.tsx:1047-1080`

**Interfaces:**
- Produces: `docs/contracts/document-routes.json` with schema:
  ```json
  {
    "version": 1,
    "ssr": [
      {
        "id": "library" | "series" | "proposals" | "account" | "about" | "config-libraries" | "config-rules" | "config-users" | "config-backup" | "config-split-editions",
        "page": "library" | "series" | "proposals" | "account" | "about" | "configLibraries" | "configRules" | "configUsers" | "configBackup" | "configSplitEditions",
        "path": string,
        "entry": "index.html" | "src/Proposals.tsx" | "src/Account.tsx" | "src/About.tsx" | "src/Config.tsx",
        "adminOnly": boolean,
        "titleFonts": boolean,
        "reads": string[]
      }
    ],
    "clientOnly": [{ "path": string, "reason": string }]
  }
  ```
  Note actual client-only paths from `web/src/Routes.tsx`, `web/src/keptPage.ts`, `web/src/Config.tsx`, and `web/src/config.ts`: `/read/:work`, `/book/:work`, `/about/licence`, `/search`, `/config`, `/config/new-library`, `/config/new-account`, `/config/libraries/*`, `/config/users/*`, `/config/roots`.

- [ ] **Step 1: Write the failing contract test in `web/tests/contracts.test.ts`**

Add a `describe('document-routes contract', ...)` block to `web/tests/contracts.test.ts` that:
1. Loads `document-routes` via `loadContract<DocumentRoutesContract>('document-routes')` and asserts `version === 1`, unique `id`/`page`/`path` across `ssr` and `clientOnly`, and valid `entry` values.
2. Parses `PAGE_ROUTES` and `READER_ROUTES` from `../src/Routes.tsx?raw` (+ `COMIC_READER_PATH`, `BOOK_READER_PATH` from `../src/keptPage`), `TABS` from `../src/config`, and sub-routes in `../src/Config.tsx?raw`, asserting every declared concrete route path appears in either `ssr` or `clientOnly` (and no orphan paths exist in the contract).
3. Parses `SHELL_ROUTES` paths from `./routeStability.browser.test.tsx?raw`, asserting every top-level shell route (every `ssr` path normalized with sample `:id` → `1` plus `/about/licence`) is covered by `routeStability.browser.test.tsx`.
4. Update `routeStability.browser.test.tsx`'s `route completeness check` to import `../../docs/contracts/document-routes.json` and assert every `ssr` route (with `:id` → `1`) plus `/about/licence` is present in `SHELL_ROUTES`.

- [ ] **Step 2: Run test to verify it fails**

Run: `pnpm -C web test -- tests/contracts.test.ts`
Expected: FAIL with `ENOENT` opening `docs/contracts/document-routes.json`.

- [ ] **Step 3: Create `docs/contracts/document-routes.json` and register it in `docs/contracts/README.md`**

Write `docs/contracts/document-routes.json` with the 10 `ssr` entries from spec §5.3.A (using exact `reads` arrays) and the 10 `clientOnly` entries matching actual app routes (`/read/:work`, `/book/:work`, `/about/licence`, `/search`, `/config`, `/config/new-library`, `/config/new-account`, `/config/libraries/*`, `/config/users/*`, `/config/roots`).
Add a row for `document-routes.json` to the `## Contracts` table in `docs/contracts/README.md`, noting it is verified by `web/tests/contracts.test.ts`, `crates/taiyaku-serve/src/document/tests.rs`, `crates/taiyaku-serve/src/web_renderer/tests.rs`, and consumed by `web/scripts/build-renderer.mjs`.

- [ ] **Step 4: Run test to verify it passes**

Run: `pnpm -C web test -- tests/contracts.test.ts`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add docs/contracts/document-routes.json docs/contracts/README.md web/tests/contracts.test.ts web/tests/routeStability.browser.test.tsx
git commit -m "Add document-routes shared contract and route parity test"
```

---

### Task 2: Display Cookie v2 (`layout`, `editionSelector`), `back.ts` SSR Safety, and `About.tsx` `catalogOrigin`

**Files:**
- Modify: `web/src/documentPreferences.ts:11-79`
- Modify: `web/src/back.ts:158-163,240-384`
- Modify: `web/src/About.tsx:48-100`
- Modify: `web/src/Routes.tsx:121-126`
- Test: `web/tests/prefs.test.ts`
- Test: `web/tests/back.hook.test.tsx`
- Test: `web/tests/About.test.tsx`
- Modify (fixtures for new `DocumentPresentation` fields & v2 cookie): `web/tests/documentRender.test.ts`, `web/tests/documentHydration.test.tsx`, `web/tests/renderWorker.test.ts`, `web/tests/document.browser.test.tsx`

**Interfaces:**
- Produces:
  - `DocumentPresentation` in `web/src/documentPreferences.ts` now includes `layout: 'grid' | 'table'` and `editionSelector: boolean`; `syncDocumentPreferences()` writes `version: 2`.
  - `useBack(...)` in `web/src/back.ts` is safe when `typeof window === 'undefined'` and returns `"Library"` (ignoring `entryBefore()`) while `useDocumentPaint()` is `true`, reconciling to `entryBefore()` on client commit.
  - `About({ catalogOrigin }: { catalogOrigin?: string } = {})` in `web/src/About.tsx` renders `<CatalogAddress catalog={answer.catalog} origin={catalogOrigin} keepsButtonRoom />`, and `AboutScreen` in `web/src/Routes.tsx` reads `InitialCatalogOrigin` and passes `catalogOrigin` to `LazyAbout`.

- [ ] **Step 1: Write failing tests for all three changes**

1. In `web/tests/prefs.test.ts`:
   - Assert `readDocumentPreferences()` returns `layout: 'grid'` and `editionSelector: true` by default, and normalizes stored `layout: 'table'`, `editionSelector: false`, and invalid values (`layout: 'cards'`, `editionSelector: 'yes'`) back to defaults.
   - Assert `syncDocumentPreferences()` writes a base64url-encoded JSON cookie with `version: 2`, `layout`, and `editionSelector`.
2. In `web/tests/back.hook.test.tsx`:
   - Add a test rendering a component calling `useBack()` via `renderToString` under `StaticRouter` with `window` stubbed to `undefined` (or testing SSR + hydration where `window.history.state = { idx: 2 }`): verify SSR outputs `"Library"` without throwing, and hydrating with `hydrateRoot` produces zero `console.error` hydration warnings and updates the button text to `"Back"` after hydration.
3. In `web/tests/About.test.tsx`:
   - Add a test passing `catalogOrigin="https://books.example"` to `<About catalogOrigin="https://books.example" />` and asserting the OPDS catalog `<code>` renders `https://books.example/opds/v1.2/catalog` and reserves button room (`keepsButtonRoom`) when clipboard is unavailable.

- [ ] **Step 2: Run the tests to verify they fail**

Run: `pnpm -C web test -- tests/prefs.test.ts && pnpm -C web exec vitest run --project jsdom tests/back.hook.test.tsx tests/About.test.tsx`
Expected: FAIL (missing `layout`/`editionSelector` & `version: 2`, `window` / hydration mismatch in `useBack`, missing `catalogOrigin` prop / `keepsButtonRoom` in `About`).

- [ ] **Step 3: Implement the three changes**

1. `web/src/documentPreferences.ts`:
   - Add `'layout' | 'editionSelector'` to `LibraryPresentation`.
   - Normalize `layout: prefs.layout === 'table' ? 'table' : defaults.layout` and `editionSelector: typeof prefs.editionSelector === 'boolean' ? prefs.editionSelector : defaults.editionSelector` in `libraryPresentation(prefs)`.
   - Bump `version: 1` → `version: 2` in `syncDocumentPreferences()`.
   - Add `layout: 'grid', editionSelector: true` to existing `DocumentPresentation` test fixtures (`documentRender.test.ts`, `documentHydration.test.tsx`, `renderWorker.test.ts`, `document.browser.test.tsx`) and update the existing `version: 1` cookie assertion in `document.browser.test.tsx` so `tsc -b` and all tests stay green at this commit.
2. `web/src/back.ts`:
   - In `entryBefore()`, return `false` when `typeof window === 'undefined'`.
   - Import `useDocumentPaint` from `./shell`; call `const documentPaint = useDocumentPaint()` in `useBack()` and treat `const hasBefore = !documentPaint && entryBefore()` for the render-time return check (lines 376–383) so SSR and the hydration pass both render `"Library"`, then immediately reconcile to `"Back"` when `documentPaint` flips to `false` on client commit. Keep `go()` calling live `entryBefore()`.
3. `web/src/About.tsx` & `web/src/Routes.tsx`:
   - Update `export function About({ catalogOrigin }: { catalogOrigin?: string } = {})` to pass `origin={catalogOrigin}` and `keepsButtonRoom` to `<CatalogAddress>`.
   - Update `AboutScreen()` in `web/src/Routes.tsx` to read `const catalogOrigin = useContext(InitialCatalogOrigin)` and return `<LazyAbout catalogOrigin={catalogOrigin} />`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `pnpm -C web exec tsc -b && pnpm -C web test -- tests/prefs.test.ts && pnpm -C web exec vitest run --project jsdom tests/back.hook.test.tsx tests/About.test.tsx`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add web/src/documentPreferences.ts web/src/back.ts web/src/About.tsx web/src/Routes.tsx web/tests/prefs.test.ts web/tests/back.hook.test.tsx web/tests/About.test.tsx web/tests/documentRender.test.ts web/tests/documentHydration.test.tsx web/tests/renderWorker.test.ts web/tests/document.browser.test.tsx
git commit -m "Add v2 display preferences, SSR-safe useBack, and About catalogOrigin"
```

---

### Task 3: Expand Web SSR Seed, Chunk Preloading, and Renderer Bundle to All 10 Routes

**Files:**
- Modify: `web/src/documentStart.ts`
- Modify: `web/src/routeChunks.ts:156-161`
- Modify: `web/scripts/build-renderer.mjs:1-25,154-231`
- Modify: `web/tests/contracts.test.ts`
- Modify: `web/tests/documentRender.test.ts`
- Modify: `web/tests/renderWorker.test.ts`

**Interfaces:**
- Consumes: `docs/contracts/document-routes.json`, v2 `DocumentPresentation` (`layout`, `editionSelector`), `About({ catalogOrigin })`, SSR-safe `useBack()`.
- Produces:
  - `DocumentCommon` in `web/src/documentStart.ts`: `{ version: 1; url: string; account: Me; status: LibraryStatus; about: About; presentation: DocumentPresentation; scans?: ScanFeed; openProposals?: Inbox }`.
  - `DocumentStart` union covering all 10 `page` variants:
    - `library`: `{ page: 'library'; library: number | null; grid: Grid; home: HomeLists; titleOrder?: string[] }`
    - `series`: `{ page: 'series'; seriesId: number; library: number | null; series: { series: SeriesDetail; works: WorkCard[] } }`
    - `proposals`: `{ page: 'proposals'; proposals: Inbox }`
    - `account`: `{ page: 'account'; keys: ApiKey[]; sessions: SessionRow[]; catalogOrigin: string }`
    - `about`: `{ page: 'about'; catalogOrigin: string }`
    - `configLibraries`: `{ page: 'configLibraries'; libraries: Library[] }`
    - `configRules`: `{ page: 'configRules'; rules: { rules: Rule[]; complaints: string[] }; roots: { roots: Root[] }; acceptedProposals: Inbox }`
    - `configUsers`: `{ page: 'configUsers'; users: { users: User[] }; libraries: Library[] }`
    - `configBackup`: `{ page: 'configBackup'; backups: { backups: Backup[] } }`
    - `configSplitEditions`: `{ page: 'configSplitEditions'; splitEditions: { editions: SplitEdition[] } }`
  - `preloadDocumentRoute(page: DocumentStart['page'])` preloads `LazyProposals`, `LazyAbout`, `LazyAccount`, and `LazyConfig` (for all 5 `config*` pages).
  - `build-renderer.mjs` reads `docs/contracts/document-routes.json` for `routeEntries` and emits `pair.json` with `version: 3` and all 10 CSS route keys.

- [ ] **Step 1: Write failing tests in `contracts.test.ts`, `documentRender.test.ts`, and `renderWorker.test.ts`**

1. In `web/tests/contracts.test.ts`:
   - Add a test inspecting `preloadDocumentRoute` in `../src/routeChunks.ts?raw` (and invoking `preloadDocumentRoute` or asserting every `ssr` entry in `document-routes.json` whose `entry !== 'index.html'` has its `page` handled by `preloadDocumentRoute`, and every `ssr` `page` appears in `../src/documentStart.ts?raw`).
2. In `web/tests/documentRender.test.ts`:
   - Add `renderDocument` + `prepareDocument` tests (running in Node with `typeof window === 'undefined'`) for all 7 new routes:
     - `series` (both `layout: 'grid'` and `layout: 'table'`, with and without `library` / `?edition=...`, verifying series title, work titles, `"Library"` back label, and `seriesRead(id, library)` seeded)
     - `proposals` (verifying proposal rows render immediately without `0 open` or `Loading…`, `OPEN_PROPOSALS` seeded without duplicate map entries)
     - `about` (verifying `catalogOrigin` renders in `<code>`, commit/formats render, no `location` error)
     - `configRules` (verifying rules, roots, accepted-proposal markers, and `.editor-actions` above Preview; `RULES`, `ROOTS`, `ACCEPTED_PROPOSALS` seeded)
     - `configUsers` (verifying user rows render, `USERS` and `LIBRARIES` seeded)
     - `configBackup` (verifying backup rows render, `BACKUPS` seeded)
     - `configSplitEditions` (verifying split-edition rows render, `SPLIT_EDITIONS` seeded)
     - `openProposals` on `DocumentCommon` (e.g., on `configLibraries` / `library` for an admin): verifies sidebar badge renders count on frame 1 and `OPEN_PROPOSALS` is seeded.
   - Add `isDocumentStart` rejection cases for malformed seeds on each new variant (e.g., mismatched `/series/:id` URL vs `seriesId`, missing arrays/objects, malformed optional `scans` or `openProposals`).
3. In `web/tests/renderWorker.test.ts`:
   - Update expected `pair.json` `version` from `2` to `3` and expected `css` keys to all 10 `id`s loaded from `docs/contracts/document-routes.json`.
   - Add worker stdio render checks for at least `/series/1`, `/proposals`, `/about`, and `/config/rules` plus an invalid seed check.

- [ ] **Step 2: Run tests to verify they fail**

Run: `pnpm -C web test -- tests/contracts.test.ts tests/documentRender.test.ts tests/renderWorker.test.ts`
Expected: FAIL on missing contract checks, unsupported `DocumentStart` pages, and `version: 2` / 3-key `pair.json`.

- [ ] **Step 3: Implement `documentStart.ts`, `routeChunks.ts`, and `build-renderer.mjs`**

1. `web/src/documentStart.ts`:
   - Move `scans?: ScanFeed` and add `openProposals?: Inbox` on `DocumentCommon`.
   - Define the 7 new page interfaces (`SeriesDocument`, `ProposalsDocument`, `AboutDocument`, `ConfigRulesDocument`, `ConfigUsersDocument`, `ConfigBackupDocument`, `ConfigSplitEditionsDocument`) and extend `DocumentStart`.
   - Helper `hasPath(url, path)` (`url === path || url.startsWith(`${path}?`)`) and `isValidScanFeed(scans)` / `isValidInbox(inbox)` in `isDocumentStart`; validate all 10 `switch (start.page)` branches cleanly (for `series`, verify `seriesId` is a positive safe integer and `url` matches `/series/${start.seriesId}` or `/series/${start.seriesId}?...`; for optional `start.scans`, validate shape when defined; for optional `start.openProposals`, validate shape when defined).
   - Update `documentAnswers(start)`: include `[OPEN_PROPOSALS, start.openProposals]` in `common` when `start.openProposals !== undefined && start.page !== 'proposals'`, and map each of the 10 `page` variants to its exact `pageReads.ts` reads (`seriesRead(start.seriesId, start.library ?? undefined)`, `OPEN_PROPOSALS`, `RULES`/`ROOTS`/`ACCEPTED_PROPOSALS`, `USERS`/`LIBRARIES`, `BACKUPS`, `SPLIT_EDITIONS`).
   - Update `initialDocument(start, reads)`: attach `scans: start.scans` in `common`, `catalogOrigin: start.catalogOrigin` for `account` and `about`, and `libraryOrder` for `library`.
   - Simplify `hydrateDocument` scan seeding to `if (start.scans !== undefined) seedScanFeed(start.scans)`.
2. `web/src/routeChunks.ts`:
   - Expand `preloadDocumentRoute(page)` using a `switch (page)` covering `'proposals'` (`LazyProposals.load()`), `'account'` (`LazyAccount.load()`), `'about'` (`LazyAbout.load()`), and `'configLibraries' | 'configRules' | 'configUsers' | 'configBackup' | 'configSplitEditions'` (`LazyConfig.load()`).
3. `web/scripts/build-renderer.mjs`:
   - Bump `version = 3`.
   - Read `docs/contracts/document-routes.json` via `readFileSync(new URL('../../docs/contracts/document-routes.json', import.meta.url), 'utf8')` and build `routeEntries = Object.fromEntries(contract.ssr.map((route) => [route.id, route.entry]))`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `pnpm -C web test -- tests/contracts.test.ts tests/documentRender.test.ts tests/renderWorker.test.ts`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add web/src/documentStart.ts web/src/routeChunks.ts web/scripts/build-renderer.mjs web/tests/contracts.test.ts web/tests/documentRender.test.ts web/tests/renderWorker.test.ts
git commit -m "Expand web document start, chunk preloading, and renderer bundle to 10 routes"
```

---

### Task 4: Extract Shared Rust `*_body` Helpers & Document-Safe User Sessions

**Files:**
- Modify: `crates/taiyaku-serve/src/session.rs:1265-1290`
- Modify: `crates/taiyaku-serve/src/library_api.rs:377-427`
- Modify: `crates/taiyaku-serve/src/curation.rs:363-415`
- Modify: `crates/taiyaku-serve/src/config_api.rs:725-750,1998-2024`
- Modify: `crates/taiyaku-serve/src/users_api.rs:105-215,559-581`
- Modify: `crates/taiyaku-serve/src/backup_api.rs:76-96`
- Modify: `crates/taiyaku-serve/src/libraries_api.rs:296-315`

**Interfaces:**
- Produces (all `pub(crate)`):
  - `session::document_session_id(stored_id: &str) -> String`
  - `session::resolve_document_session_id(conn: &rusqlite::Connection, user_id: i64, session_id: &str) -> Result<Option<String>, String>`
  - `library_api::one_series_body(conn: &rusqlite::Connection, principal: &Principal, administers: bool, id: i64, library: Option<i64>) -> Result<Option<serde_json::Value>, (&'static str, String)>`
  - `curation::list_body(conn: &rusqlite::Connection, state: Option<&str>, kind: Option<&str>, min_score: f64) -> Result<serde_json::Value, String>`
  - `config_api::rules_body(conn: &rusqlite::Connection) -> Result<serde_json::Value, String>`
  - `config_api::roots_body(conn: &rusqlite::Connection, waiting: &HashSet<i64>) -> Result<serde_json::Value, String>`
  - `users_api::document_users_body(conn: &rusqlite::Connection, current_token: Option<&str>) -> Result<serde_json::Value, String>`
  - `backup_api::backups_body(state: &ServeState) -> Option<Result<serde_json::Value, String>>`
  - `libraries_api::split_editions_body(conn: &rusqlite::Connection) -> Result<serde_json::Value, String>`

- [ ] **Step 1: Write failing Rust tests for `document_users_body` and `users_api::revoke_session` with hashed document session IDs**

In `crates/taiyaku-serve/src/users_api.rs` (or its test module):
1. Add a test calling `users_api::document_users_body(&conn, Some(&admin_token))` verifying:
   - Returned JSON matches `{"users": [...]}` with `current: true` on the active session.
   - Every session `id` starts with `"document-"` and never equals or contains the raw stored `token_sha256`.
   - Expired sessions are omitted (uses `account::live_sessions_of`).
2. Add an HTTP test sending `DELETE /api/library/users/{id}/sessions/{document_sid}` (using the `document-<64 hex>` ID from `document_users_body`) verifying HTTP 204 and that the session is actually revoked, and that a bogus `document-<64 zeroes>` returns 404 without revoking anything.

- [ ] **Step 2: Run the new tests to verify they fail**

Run: `cargo nextest run -p taiyaku-serve users_api`
Expected: FAIL (missing `document_users_body` / `revoke_session` does not resolve `document-` IDs).

- [ ] **Step 3: Extract all 7 shared helpers and wire `users_api::revoke_session`**

1. `crates/taiyaku-serve/src/session.rs`: change `fn document_session_id` and `fn resolve_document_session_id` to `pub(crate) fn`.
2. `crates/taiyaku-serve/src/library_api.rs`: extract `pub(crate) fn one_series_body(...)` from `one_series`, keeping `one_series` calling it inside `on_the_library`.
3. `crates/taiyaku-serve/src/curation.rs`: extract `pub(crate) fn list_body(...)` from `list`, keeping `list` calling it inside `spawn_blocking`.
4. `crates/taiyaku-serve/src/config_api.rs`: extract `pub(crate) fn rules_body(conn)` from `list_rules` and `pub(crate) fn roots_body(conn, waiting)` from `list_roots`, keeping both handlers calling them.
5. `crates/taiyaku-serve/src/users_api.rs`:
   - Factor shared user assembly between `assembled` (HTTP) and `document_users_body` (SSR) so both build the exact same `user_json` shape; `document_users_body` fetches `account::live_sessions_of`, maps each session's `id` through `crate::session::document_session_id(&s.id)` before calling `user_json`, and preserves `current_token` matching against the raw `s.id` BEFORE replacing it with the hashed ID!
   - In `revoke_session`, resolve `sid` via `crate::session::resolve_document_session_id(&conn, id, &sid)` (mirroring `session::revoke_session`), returning 404 when a `document-...` ID matches no live session of that user.
6. `crates/taiyaku-serve/src/backup_api.rs`: extract `pub(crate) fn backups_body(state: &ServeState) -> Option<Result<serde_json::Value, String>>` (`directory(state).map(|dir| backup::list(&dir).map(|items| json!({ "backups": items.iter().map(backup_json).collect::<Vec<_>>() })))`) and call it from `list_backups`.
7. `crates/taiyaku-serve/src/libraries_api.rs`: extract `pub(crate) fn split_editions_body(conn)` from `list_split_editions` and call it from the handler.

- [ ] **Step 4: Run Rust tests across all touched modules (including `auth::tests::no_module_answers_the_role_question_alone`)**

Run: `cargo nextest run -p taiyaku-serve -E 'test(library_api|curation|config_api|users_api|backup_api|libraries_api|session|no_module_answers_the_role_question_alone)'`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add crates/taiyaku-serve/src/session.rs crates/taiyaku-serve/src/library_api.rs crates/taiyaku-serve/src/curation.rs crates/taiyaku-serve/src/config_api.rs crates/taiyaku-serve/src/users_api.rs crates/taiyaku-serve/src/backup_api.rs crates/taiyaku-serve/src/libraries_api.rs
git commit -m "Extract shared Rust JSON body builders and document-safe user sessions"
```

---

### Task 5: Expand Rust `web_renderer.rs` and `document.rs` to v3 / Cookie v2 / All 10 SSR Routes

**Files:**
- Modify: `crates/taiyaku-serve/src/web_renderer.rs:26-30`
- Modify: `crates/taiyaku-serve/src/web_renderer/tests.rs`
- Modify: `crates/taiyaku-serve/src/document.rs`
- Modify: `crates/taiyaku-serve/src/document/tests.rs`

**Interfaces:**
- Consumes: `docs/contracts/document-routes.json`, all 7 helpers from Task 4, `web/scripts/build-renderer.mjs` v3 protocol, `taiyaku_display` v2 cookie schema.
- Produces:
  - `web_renderer::VERSION = 3` and `web_renderer::ROUTES` containing all 10 route IDs from `document-routes.json`.
  - `DocumentPresentation` accepting `version == 2` with `layout: Layout` (`"grid" | "table"`) and `edition_selector: bool`.
  - `DocumentRoute` with all 10 variants + `css_route(&self) -> &'static str` + `is_admin_only(&self) -> bool`.
  - `DocumentStart` with optional `scans` and `open_proposals`, and `PageStart` with all 10 variants (`#[serde(tag = "page", rename_all = "camelCase", rename_all_fields = "camelCase")]`).
  - `title_css` extracting `series["series"]["title"]` always and `series["works"][*]["title"]` only when `presentation.layout == Layout::Grid`.

- [ ] **Step 1: Write failing contract and behavior tests in `web_renderer/tests.rs` and `document/tests.rs`**

1. In `crates/taiyaku-serve/src/web_renderer/tests.rs`:
   - Embed `include_str!("../../../../docs/contracts/document-routes.json")` and assert `ROUTES` matches every `ssr[*].id` in exact order/set.
   - Update `Fixture::pair` / worker handshake to version `3` and all 10 route CSS keys; verify version `2` is now rejected as stale.
2. In `crates/taiyaku-serve/src/document/tests.rs`:
   - Embed `include_str!("../../../../docs/contracts/document-routes.json")` and assert:
     - Every `ssr` path (mapping `/series/:id` → `/series/1`) is accepted by `DocumentRoute::from_uri`, its `css_route()` equals `entry.id`, and its `is_admin_only()` equals `entry.adminOnly`.
     - Every `clientOnly` path (mapping `:work` → `1`, `*` → `extra`) returns `None` from `DocumentRoute::from_uri`.
   - Update `display()` fixture to `version: 2` with `"layout": "grid"` and `"editionSelector": true`; test that `version: 1` and `version: 3` cookies fall back to SPA, and invalid `layout` falls back to SPA.
   - Add snapshot & render tests covering all 7 new routes (`/series/1`, `/series/1?library=1&edition=EN`, `/proposals`, `/about`, `/config/rules`, `/config/users`, `/config/backup` on a file-backed temp library, `/config/split-editions`).
   - Add security & fallback tests:
     - All 6 `adminOnly` routes return `None` / SPA fallback for a non-admin reader.
     - `/series/999`, `/series/0`, `/series/01`, `/series/1?library=bad`, and a series hidden by a library grant return `None` / SPA fallback.
     - `/config/backup` on an `:memory:` DB returns `None` / SPA fallback.
     - `/config/users` rendered HTML and `#document-start` JSON never contain any stored `token_sha256` hash.
     - Admin routes seed `openProposals` (and `scans`) on `DocumentStart`, except `/proposals` omits duplicate `openProposals` (seeding `proposals` alone).
     - `/series/:id` `title_css` includes work titles when `layout: "grid"` and omits work-only titles (keeping series title) when `layout: "table"`.

- [ ] **Step 2: Run Rust tests to verify they fail**

Run: `cargo nextest run -p taiyaku-serve -E 'test(web_renderer|document)'`
Expected: FAIL on v2/3-route mismatch and missing `DocumentRoute` variants.

- [ ] **Step 3: Implement `web_renderer.rs` and `document.rs`**

1. `crates/taiyaku-serve/src/web_renderer.rs`:
   - Bump `VERSION` to `3`.
   - Expand `ROUTES: [&str; 10]` to `["library", "series", "proposals", "account", "about", "config-libraries", "config-rules", "config-users", "config-backup", "config-split-editions"]`.
2. `crates/taiyaku-serve/src/document.rs`:
   - Add `#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)] #[serde(rename_all = "kebab-case")] enum Layout { Grid, Table }` and fields `layout: Layout`, `edition_selector: bool` to `DocumentPresentation`; require `prefs.version == 2` in `from_cookie`.
   - Expand `DocumentRoute` to all 10 variants; add `css_route(&self) -> &'static str` and `is_admin_only(&self) -> bool`.
   - Factor `parse_positive_id(&str) -> Option<i64>` and `parse_library_query(&Uri)` in `DocumentRoute::from_uri` to handle all 10 routes cleanly (allowing extra query params like `?edition=` on `/series/:id` while validating `library` and positive non-zero-prefixed `id`).
   - Add `#[serde(rename_all = "camelCase")]` + optional `scans: Option<Value>` and `open_proposals: Option<Value>` to `DocumentStart`, and expand `PageStart` (`#[serde(tag = "page", rename_all = "camelCase", rename_all_fields = "camelCase")]`) to all 10 variants matching Task 3's exact JSON schema.
   - Update `snapshot`:
     - Enforce `if route.is_admin_only() && !administers { return None; }` and `if matches!(route, DocumentRoute::Account) && session::refuse_a_device_credential(extensions).is_some() { return None; }` before locks.
     - Collect non-SQLite inputs BEFORE taking `state.library.read()`:
       - `let backups = matches!(route, DocumentRoute::ConfigBackup).then(|| backup_api::backups_body(state)?.ok());` (if `ConfigBackup` and `None`, return `None`).
       - `let scans = (administers || matches!(route, DocumentRoute::Library { .. } | DocumentRoute::ConfigLibraries | DocumentRoute::Proposals)).then(|| scan_feed::feed_body(state, extensions));`
       - `let waiting = matches!(route, DocumentRoute::ConfigLibraries | DocumentRoute::ConfigRules | DocumentRoute::ConfigUsers).then(|| scan_jobs::waiting_for_a_lock(state));`
     - Inside `state.library.read()` + `one_snapshot(&conn)`:
       - Call the shared `*_body` helpers from Task 4 (using `session::token_of(headers)` for `ConfigUsers` and `Account`; `origin_of(headers)` for `Account` and `About`).
       - Seed `open_proposals = (administers && !matches!(route, DocumentRoute::Proposals)).then(|| curation::list_body(&conn, Some("open"), None, 1.0).ok()).flatten()` (or propagate `?` on error so broken DB falls back cleanly).
   - Update `title_css` match in `render` to handle `PageStart::Series { series, .. }`: always include `series["series"]["title"]`, and include `series["works"][*]["title"]` only when `start.presentation.layout == Layout::Grid`.

- [ ] **Step 4: Run Rust tests to verify they pass**

Run: `cargo nextest run -p taiyaku-serve -E 'test(web_renderer|document|no_module_answers_the_role_question_alone)'`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add crates/taiyaku-serve/src/web_renderer.rs crates/taiyaku-serve/src/web_renderer/tests.rs crates/taiyaku-serve/src/document.rs crates/taiyaku-serve/src/document/tests.rs
git commit -m "Expand Rust web renderer and SSR snapshot to 10 shell routes"
```

---

### Task 6: Web Hydration (`jsdom`), Browser CLS (`browser`), and Live-Server Probe Coverage for All 10 Routes

**Files:**
- Modify: `web/tests/documentHydration.test.tsx`
- Modify: `web/tests/document.browser.test.tsx`
- Modify: `web/tests/document.e2e.mjs`

**Interfaces:**
- Consumes: Task 2 (`taiyaku_display` v2, SSR-safe `useBack`, `About` `catalogOrigin` + `keepsButtonRoom`), Task 3 (all 10 `DocumentStart` variants + `preloadDocumentRoute`), Task 5 (Rust v3 renderer & 10-route SSR).
- Produces: Full `jsdom` hydration coverage + Chromium CLS/DOM-reuse coverage across all 10 SSR routes, plus updated `document.e2e.mjs` live-server probe.

- [ ] **Step 1: Expand `web/tests/documentHydration.test.tsx` (`jsdom`) for all 10 routes**

Add hydration tests verifying for each of the 7 newly SSR'd routes (`/series/1` in grid & table mode, `/proposals`, `/about`, `/config/rules`, `/config/users`, `/config/backup`, `/config/split-editions`):
1. `renderDocument(start)` → `root.innerHTML` → `takeDocumentStart()` → `hydrateDocument(root, taken)` produces zero `console.error` hydration warnings and reuses key DOM nodes (`toBe`).
2. Zero duplicate initial `GET` requests are issued for any seeded read (`fetch` receives 0 GETs; `/config/rules` receives only its post-mount `POST /api/library/rules/preview`; admin routes with `openProposals` receive 0 `/api/library/proposals` GETs — also update the existing `configLibraries` test to include `openProposals` and verify zero `/api/library/proposals` fetches).
3. `/series/1` with `window.history.replaceState({ idx: 2 }, '')` renders `"Library"` in SSR HTML, hydrates with zero React mismatch warnings, and reconciles the `.page-back` button text to `"Back"` on commit.
4. `takeDocumentStart()` rejects invalid seeds for the new variants and returns `undefined`.

- [ ] **Step 2: Expand `web/tests/document.browser.test.tsx` (Chromium) for v2 cookie & CLS-free hydration**

1. Update existing `taiyaku_display` cookie assertions from `version: 1` to `version: 2` including `layout` and `editionSelector`, and add a check that switching `layout` (`table`) or `editionSelector` (`false`) updates the v2 cookie immediately.
2. Using `steady.ts` (`whileSettling` + `expectNoLayoutShift`), verify SSR → `hydrateDocument` in real Chromium across the new routes (`/series/1` grid & table with `history.state = { idx: 2 }` confirming `.page-back` `"Library"` → `"Back"` incurs zero vertical CLS, `/proposals`, `/about` under secure-context clipboard confirming `keepsButtonRoom` incurs zero vertical CLS, `/config/rules`, `/config/users`, `/config/backup`, `/config/split-editions`), asserting `shifts.total <= 0.001`, DOM node identity (`toBe`), and zero duplicate initial GET reads.

- [ ] **Step 3: Update `web/tests/document.e2e.mjs`**

Extend the live-server Playwright script to also probe cold loads of `/series/:id`, `/proposals`, `/about`, `/config/rules`, `/config/users`, `/config/backup`, and `/config/split-editions` (verifying SSR HTML arrives, `#document-start` is consumed, zero duplicate initial GET reads occur).

- [ ] **Step 4: Run `jsdom` and Chromium browser tests**

Run:
- `pnpm -C web exec vitest run --project jsdom tests/documentHydration.test.tsx`
- `pnpm -C web exec vitest run --project browser tests/document.browser.test.tsx`
Expected: PASS on both.

- [ ] **Step 5: Commit**

```bash
git add web/tests/documentHydration.test.tsx web/tests/document.browser.test.tsx web/tests/document.e2e.mjs
git commit -m "Verify hydration, zero CLS, and zero duplicate reads across all 10 SSR routes"
```

---

### Task 7: Hand-Mutation Checks, Docs, Full Gate (`scripts/check-all.sh`), and Real-Library Smoke Verification

**Files:**
- Modify: `docs/ci.md`
- Modify: `web/README.md`
- Modify: `docs/status.md`

- [ ] **Step 1: Run hand-mutation checks (spec §6 & `AGENTS.md`)**

1. Temporarily remove `"about"` from `ROUTES` in `crates/taiyaku-serve/src/web_renderer.rs` → run `cargo nextest run -p taiyaku-serve web_renderer::tests` → verify the `document-routes.json` contract test fails, then revert.
2. Temporarily remove `'about'` from `preloadDocumentRoute` in `web/src/routeChunks.ts` → run `pnpm -C web test -- tests/contracts.test.ts` → verify the contract parity test fails, then revert.

- [ ] **Step 2: Update documentation (`docs/ci.md`, `web/README.md`, `docs/status.md`)**

1. `docs/ci.md`: document `docs/contracts/document-routes.json` enforcement across `build-renderer.mjs`, `contracts.test.ts`, `web_renderer/tests.rs`, and `document/tests.rs`.
2. `web/README.md`: add a concise note on the 10-route SSR renderer (`build-renderer.mjs`, `docs/contracts/document-routes.json`, and `taiyaku_display` v2).
3. `docs/status.md`: update the Rust test count (both lines checked by `scripts/status-test-count.mjs`) and recounted `web/` `node`, `jsdom`, and `browser` test counts after running the full gate.

- [ ] **Step 3: Run the full local gate and save output to scratch log**

Run:
```bash
TAIYAKU_CORPUS="$PWD/corpus" scripts/check-all.sh > /home/davey/.local/state/agents/taiyaku/web-flash-prevention/scratch/pr3-check-all.log 2>&1
```
Read the tail of the log and confirm the exact last line is `all green` (or check any failure and fix before re-running). Re-verify `docs/status.md` counts match `target/nextest/default/junit.xml` and Vitest outputs.

- [ ] **Step 4: Smoke-test built renderer + server against a real library**

Build the web client + renderer (`pnpm -C web build:renderer` or project script) and `taiyaku serve` against a temporary copy/real library database in `/home/davey/.local/state/agents/taiyaku/web-flash-prevention/scratch/`. Run cold reloads (via `node web/tests/document.e2e.mjs` and/or Playwright against all 10 SSR routes) verifying:
- SSR HTML is served for `/`, `/series/:id`, `/proposals`, `/account`, `/about`, `/config/libraries`, `/config/rules`, `/config/users`, `/config/backup`, `/config/split-editions`
- Zero duplicate initial GET reads after hydration
- Zero layout shift / flash, including table-mode `/series/:id` and non-admin fallback on admin routes.

- [ ] **Step 5: Commit docs, run full-branch independent code review, and prepare PR 3**

```bash
git add docs/ci.md web/README.md docs/status.md
git commit -m "Document 10-route SSR contract and update test counts"
```
Dispatch a fresh code-review subagent on the full `origin/main..HEAD` diff before opening PR 3, address any findings, re-verify `scripts/check-all.sh`, then open PR 3 on Forgejo and merge via `forge-merge` once CI is green.
