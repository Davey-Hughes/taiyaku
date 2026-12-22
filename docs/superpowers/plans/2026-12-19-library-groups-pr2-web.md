# Library groups PR 2 (web) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Draw each account's arrangement in the web sidebar (groups that collapse), give a group its own library page at `/?group=G`, server-rendered first page included, and let every account edit its arrangement in a Libraries section on the Account page.

**Architecture:** The web learns one narrowing type, `Narrow` (a library or a group), which every read, link and first-page key carries where it carried a library id. A new `arrangement.ts` holds the wire types, the client for `/api/me/library-arrangement`, the sidebar's model and the save checks the server's 400s mirror, all tested against `docs/contracts/library-arrangement.json`. The editor is a pure model (`arrangementEdit.ts`), a save queue that sends one save at a time, and a section component driven by keyboard and by pointer. `document.rs` reads `?group=` for `/` and `/series/{id}`, and the display cookie carries which groups are collapsed so the first page draws them closed.

**Tech Stack:** React 19 + TypeScript (Vite, vitest node/jsdom/browser projects, biome), Rust (axum, serde) for the first page and the cookie.

**Spec:** `docs/superpowers/specs/2026-12-18-library-groups-design.md` ("Web", "A group's scope", "Docs and status", "Delivery" 2). PR 1's plan, `docs/superpowers/plans/2026-12-18-library-groups-pr1-server.md`, describes the server this builds on.

## Global Constraints

- Worktree `~/projects/taiyaku/.claude/worktrees/library-groups-pr2`, branch `library-groups-web`, from `origin/main` at `1ec296d65` (#514). Keep it current with `git rebase origin/main`, never a merge. `web/node_modules` and `crates/taiyaku-wasm/pkg` are copies from the main checkout; never symlink them.
- Web tests: `pnpm -C web exec vitest run --project <node|jsdom|browser> tests/<file> --reporter=default` (`*.test.ts` node, `*.test.tsx` jsdom, `*.browser.test.tsx` browser). Typecheck `pnpm -C web typecheck` (never `tsc -p .`, which checks nothing), lint `pnpm -C web lint`. Component tests use `tests/support/mount.ts` and `act`; `@testing-library/react` is not a dependency. A real mouse in browser tests is `tests/support/mouse.ts`.
- Rust: `cargo test -p taiyaku-serve --lib document::tests -- --test-threads=8`; lints `cargo clippy --workspace --lib --bins --all-features -- -W clippy::pedantic -A clippy::too_many_lines -D warnings`, the same without `--all-features`, and `cargo fmt --all --check`.
- Comments say why; no dates, PR or commit numbers or history (`scripts/check-comments.mjs`: at most 8 lines a block). A comment may point at O932, a `docs/notes.md` section or the spec. Say "directory", never "folder". Commit messages are plain sentences, no prefixes, no AI credit lines.
- **Hand-mutation for every new test** (`docs/ci.md`, "Hand-mutation, and the two ways it lies"): back the file up with `cp`, apply the named defect with the edit tool, `grep` that it landed, watch the test fail, restore, check `git status`. Each task names its mutations; assert per element, and mutate orderings and booleans both ways.
- Wire shapes (PR 1, in the contract): an item is `{"kind":"group","id":7,"name":"Manga","libraries":[11,12]}` or `{"kind":"library","id":15}`; `GET` and an accepted `PUT` answer `{"revision":N,"items":[…]}`; `PUT` takes `{"base":N,"items":[…]}` with a new group sent without `id`; 409 answers the current arrangement; 400 answers `text/plain`. The status is `{ libraries, arrangement, restricted }`, and its `arrangement` keeps empty groups and groups whose libraries are all hidden (the clients leave both out).
- Server rules the web mirrors (`crates/taiyaku-library/src/arrangement.rs`): a name is trimmed by Rust's `str::trim` (Unicode White_Space; JavaScript's `trim` differs on U+FEFF and U+0085, so mirror Rust's set), counted in code points (`[...name].length`, never `.length`), at most 100, and clashes under ASCII case folding only (`Äpfel` and `äpfel` are two names); a save holds at most 1000 groups. Tests take both limits from the contract (`saves.group_count.limit`) and a new group's id from the rule in `saves.new_ids` (one above the highest group id the stored arrangement holds), never from literals.
- **Exact copy** (`{name}` is a group's or library's name):
  - Sidebar collapse button: accessible name `{name} libraries`, title `Hide {name}` when open, `Show {name}` when closed.
  - Group page: document title and hidden h1 `{name}`; search placeholder `Search {name}`; empty state `No such group` over "There is no group here to show: it may have been deleted, or this account may not see any of its libraries."
  - Account section: title `Libraries`, description "The order and groups of the libraries in your sidebar. Each account arranges its own." Handle `Move {name}`; group name box labelled `Rename {name}`; `Delete {name}`; box labelled `New group name` and button `New group`.
  - Places: `in {group}, {i} of {n}`; `top level, after {previous}`; `top level, first`. Live region: lift `{name} lifted, {place}. Arrow keys move it, Space drops it, Escape puts it back.`; step `{name}, {place}`; drop `{name} dropped, {place}.`; cancel `{name} put back, {place}.`
  - Status line: `Saving…`, `Saved.`, `These libraries were changed elsewhere, so this shows them as they are now.`, `This change was not saved.`, and for a 400 `This change was not saved: {server text}.` A name the client refuses shows the server's own sentence (`a group needs a name`, `a group name is at most 100 characters`, `` a group is already called `{name}` ``).
- Collapse store: `loadPrefs`/`savePrefs` id `sidebar-groups` (key `taiyaku.prefs.sidebar-groups`), value `{ "<account id>": number[] }`, the collapsed group ids per account. The display cookie mirrors it as `collapsedGroups`, the same shape, at most 64 ids in all (the store keeps the rest; they draw open on a first page and close on hydration).

## Calls this plan makes, for the owner to check

1. `/?group=G&library=N` (and `/series/{id}` with both) is refused as the API refuses it: the first page answers the plain page, as every malformed first-page address does today (`?library=abc`), and the page draws "No such library", as it does for `?library=abc`. The handoff's "must answer 400" is read as this, not as an HTTP 400 on the HTML document.
2. A collapsed group is drawn collapsed on the server-rendered first page, through the display cookie (`documentPreferences.ts`: "The browser's stores remain authoritative; Rust sees only this display slice"). Without it every collapsed group opens on first paint and closes a moment later.
3. The Libraries section comes first on the Account page, above Password.
4. A group the status does not list, or one holding no library the account sees, draws "No such group" (the sidebar leaves the second out too).
5. A new group is added at the end of the top level.
6. The editor's status line is one line at the section's foot, present and empty from the first draw, so a message appearing moves nothing.
7. The Continue heading's rule is lowered with the sidebar's and stays level with the Libraries rule (O288).

## Review Focus

1. **Two accounts on one browser:** each keeps its own collapsed groups, though both have a group 1. Test: Task 4, `collapse is kept per account`.
2. **A second edit before the first save answers, and an answer landing mid-lift:** the second save waits and is based on the first answer's revision, naming the new group by the id that answer gave; a 409 landing while a row is lifted puts the row down and draws what is current. Tests: Task 8, `a second drop waits for the first answer` and `a conflict during a lift puts the row back`.
3. **Names outside the Basic Multilingual Plane:** a hundred `𝄞` is a hundred characters on both sides. Test: Task 3, a new contract save case.
4. **A library the arrangement does not place** (granted after the status was read, or a status whose `arrangement` lacks it): drawn once at the end, never missing. Test: Task 3, `every listed library is drawn once`.
5. **A touch drag the browser takes over** (`pointercancel`): the row goes back and nothing is saved. Test: Task 9, `a cancelled pointer puts the row back`.

## Pre-flight: closed decisions this plan meets

- PR 1's Task 7 pinned `/?group=` to the every-library first page "until the web reads groups"; Task 2 replaces that test on purpose, as the spec's "from PR 2 on" says.
- O288 (closed): the Continue heading's rule lies level with the Libraries heading's (`web/src/styles/library.css:85-104`, by arithmetic over the seal, the heading and the padding). Task 5 changes three of its terms and must keep it.
- O174 (closed): a keyboard user can skip the sidebar. The collapse buttons add tab stops inside it; the skip link must still pass them.
- O200 (open): the sidebar's list is read again when Configuration → Libraries changes. The arrangement rides in the same status read, so it follows.
- The owner's no-shift rulings: opening, refusing and closing an editor move nothing (memory: the PR 2 rename callout). Call 6 keeps the status line's room from the first draw rather than adding it on demand.
- `prefs.ts` is the only module that touches `localStorage`; the collapse store goes through it.

## Files

| File | Responsibility |
| --- | --- |
| `web/src/library.ts` | `Narrow`, `narrowParam`, `narrowedTo`, `sameNarrow`; API functions take a `Narrow`; `LibraryStatus.arrangement` |
| `web/src/pageReads.ts`, `searchHits.ts`, `useCoverSelection.ts`, `SeriesGrid.tsx`, `Series.tsx`, `libraryLinks.ts`, `ReaderSessionHost.tsx`, `keptPage.ts`, `Search.tsx` | carry a `Narrow` where they carried a library id |
| `crates/taiyaku-serve/src/document.rs`, `document/tests.rs` | the first page reads `?group=`; the cookie's `collapsedGroups` |
| `web/src/documentStart.ts` | the seed's `group` and its keys |
| `web/src/arrangement.ts` (new) | wire types, client, `sidebarRows`, `groupOf`, save checks |
| `web/src/Sidebar.tsx`, `sidebarGroups.ts` (new), `Shell.tsx`, `documentPreferences.ts`, `styles/shell.css`, `styles/library.css` | groups, collapse, headings, wordmark |
| `web/src/Library.tsx`, `EmptyState.tsx` | a group's page |
| `web/src/arrangementEdit.ts` (new) | the editor's pure model: places, steps, moves, announcements |
| `web/src/useArrangementSaves.ts` (new) | one save at a time, 409 and failure handling |
| `web/src/LibraryArrangement.tsx`, `arrangementDrag.ts` (new), `Account.tsx`, a stylesheet beside Account's | the editor section, keyboard and pointer |
| `docs/contracts/library-arrangement.json` | one new save case (Review Focus 3) |
| `docs/guide/reading.md`, `docs/guide/server.md`, `docs/contracts/README.md`, `docs/status.md` | docs |

---

### Task 1: The web narrows by group

**Files:**
- Modify: `web/src/library.ts:209-261,343-348`, `web/src/pageReads.ts:78-150`, `web/src/searchHits.ts:69-78`, `web/src/useCoverSelection.ts:61,196`, `web/src/SeriesGrid.tsx:178`, `web/src/Library.tsx:330-361,414,781`, `web/src/Series.tsx:277-303,379`, `web/src/libraryLinks.ts:111-121`, `web/src/ReaderSessionHost.tsx:112`, `web/src/keptPage.ts:335`, `web/src/Search.tsx:16`, `web/src/Sidebar.tsx:61-62` (compile only), `web/src/documentStart.ts:286-292` (compile only: `{ library }` from `start.library`)
- Test: `web/tests/library.test.ts`, `web/tests/pageReads.test.ts`, `web/tests/Library.test.tsx`, `web/tests/Series.test.tsx`, the Search redirect's test

**Interfaces:**
- Produces (`library.ts`): `export type Narrow = { library: number } | { group: number }`; `export function narrowParam(params: URLSearchParams): Narrow | undefined | 'invalid'` (each value by `libraryParam`'s digit rule; a `library` and a `group` key together, whatever their values, are `'invalid'`); `export const narrowedTo = (path: string, narrow?: Narrow) => string` (appends `library=N` or `group=G` with `?` or `&`); `export function sameNarrow(a?: Narrow, b?: Narrow): boolean`. `libraryParam` stays.
- Produces: `home`, `grid`, `oneSeries`, `search`, `markCovers` take `narrow?: Narrow` where they took `library?: number`; so do `gridRead`, `homeRead`, `libraryReads`, `seriesRead`, `searchRead`, `useSearchHits(q, narrow, typed)` and `useCoverSelection(scope, narrow, visible?)`. `seriesPageRead(id, params)` reads `narrowParam` and answers `undefined` for `'invalid'`.

- [ ] **Step 1: Write the failing tests.**
  - `library.test.ts`, `describe('narrowParam')`: `group=3` → `{ group: 3 }`; `library=4` → `{ library: 4 }`; none → `undefined`; `group=3&library=4`, `library=4&group=`, `group=0`, `group=03`, `group=abc`, `group=` → `'invalid'`. `narrowedTo('/api/library/series', { group: 3 })` is `/api/library/series?group=3`, and `narrowedTo('/x?a=1', { group: 3 })` is `/x?a=1&group=3`. `sameNarrow({ group: 3 }, { library: 3 })` is false.
  - `pageReads.test.ts`: `libraryReads({ group: 3 })`' addresses are `/api/library/series?group=3` and `/api/library/home?group=3`; `seriesPageRead(12, new URLSearchParams('group=3'))` addresses `/api/library/series/12?group=3`; with `group=3&library=4` it is `undefined`; `searchRead('x', { group: 3 })`' address carries `group=3`.
  - `Library.test.tsx`: at `/?group=7` the page calls `library.grid` and `library.home` with `{ group: 7 }`, and a tile links to `/series/<id>?group=7`; at `/?group=7&library=4` neither is called; a search typed at `/?group=7` calls `library.search(q, { group: 7 })`.
  - `Series.test.tsx`: `/series/12?group=7` calls `library.oneSeries(12, { group: 7 })`. The Search redirect: `/search?q=x&group=7` lands on `/?q=x&group=7`.
- [ ] **Step 2: Run them** (node and jsdom, the files above): they fail to compile or fail on the group cases.
- [ ] **Step 3: Implement** the Interfaces. `Library.tsx` and `Series.tsx` take `narrowParam(params)`; where they used `library === 'invalid'` they test the narrow. `Series.tsx`'s `libraryFiltered` is true for either key. `libraryLinks.ts` compares the link's narrow with the page's by `sameNarrow` and pre-reads `libraryReads(narrow)`. `Search.tsx` keeps `group` as it keeps `library`. The title and empty states for a group are Task 6's.
- [ ] **Step 4: Run** the four files, then `pnpm -C web test`, `pnpm -C web test:jsdom`, `pnpm -C web typecheck` and `pnpm -C web lint`: all pass.
- [ ] **Step 5: Hand-mutate:** (a) `narrowedTo` writes `library=` for a group → the pageReads test; (b) `narrowParam` answers `{ library }` when both keys are set → the both-keys Library test; (c) `SeriesGrid` links without the narrow → the tile test; (d) `Search.tsx` drops `group` → the redirect test.
- [ ] **Step 6: Commit** (`git commit -m "Narrow the web's reads and links by ?group="`).

### Task 2: A group's first page

**Files:**
- Modify: `crates/taiyaku-serve/src/document.rs:122-236,322-372,510-633`, `crates/taiyaku-serve/src/document/tests.rs` (replace `a_group_address_gets_the_every_library_first_page` at `:1237-1290`; extend the invalid tables at `:1057-1067` and `:1531-1534`), `web/src/documentStart.ts:59-72,174-202,274-322`
- Test: `web/tests/documentRender.test.ts`, `web/tests/documentHydration.test.tsx`

**Interfaces:**
- Consumes: Task 1's `Narrow`, `libraryReads(narrow)`, `seriesRead(id, narrow)`; `library_api::scope_of`'s rule, `browse::Scope::Group { owner, id }`, `browse::group_scope(&conn, &principal.access, principal.user_id, id)` (`None` for a group the caller does not have or that holds nothing it sees).
- Produces: `DocumentRoute::Library { library: Option<i64>, group: Option<i64>, chip }` and `DocumentRoute::Series { id, library, group }`; `from_uri` parses `group` with `parse_positive_id` and answers `None` when both keys are present. `PageStart::Library` and `PageStart::Series` gain `group: Option<i64>` (JSON `"group": N | null`). Web: `LibraryDocument.group: number | null`, `SeriesDocument.group: number | null`.

- [ ] **Step 1: Write the failing Rust tests.**
  - `a_group_address_gets_the_groups_first_page` (replaces PR 1's test, same fixture: nested Manga/Kids, account 1's group 5 holding Kids): `from_uri("/?group=5")` is `Library { library: None, group: Some(5), chip: All }`; the seed's `group` is 5 and `library` null; its `grid` equals the body of `GET /api/library/series?group=5` (one series) and its `home` that of `/api/library/home?group=5`.
  - `a_series_first_page_under_a_group`: `/series/<kids series>?group=5`' seed has `group` 5 and `series` equal to `/api/library/series/<id>?group=5`.
  - `a_group_and_a_library_together_get_the_plain_page`: `/?group=5&library=<manga>` and `/series/<id>?library=<manga>&group=5` answer `INDEX`, and `from_uri` is `None` for both.
  - `a_group_the_caller_lacks_gets_the_plain_page`: `/?group=99`, and a group id only account 2 has, asked by account 1, answer `INDEX`.
  - Add `?group=0`, `?group=03`, `?group=abc`, `?group=` to both invalid tables.
  - `search_under_a_group_keeps_the_ranked_order` (beside the search route's tests in `library_api`, carried from PR 1: no test pins ranked order under a narrowing): a query matching titles in both of a group's libraries and in one outside it answers under `?group=` the every-library answer's hits in the same order, the outside library's left out. It passes on arrival; mutate by reversing the group branch's order to see it fail.
- [ ] **Step 2: Run** `document::tests`: the new tests fail.
- [ ] **Step 3: Implement** the Rust Interfaces. `snapshot` builds the scope from the group when there is one, checks it with `group_scope` as it checks a library with `library_scope` (`:555-557`), and passes it to `grid_body`, `home_body`, `one_series_body`.
- [ ] **Step 4: Write the failing web tests.** `documentRender.test.ts`: `documentAnswers` of a library seed with `group: 3` keys `/api/library/series?group=3` and `/api/library/home?group=3`; of a series seed with `group: 3` keys `/api/library/series/12?group=3`; `isDocumentStart` refuses a seed whose `library` and `group` are both numbers, or whose `group` is neither a number nor null. `documentHydration.test.tsx`: a `/?group=3` seed hydrates without fetching the grid or home.
- [ ] **Step 5: Implement** the web Interfaces in `documentStart.ts` (a private `narrowOf(start)`); run the web files, then `pnpm -C web test`, `test:jsdom`, `typecheck`, `lint`, the `document::tests` run and both clippy runs.
- [ ] **Step 6: Hand-mutate:** (a) `from_uri` ignores `group` → the first Rust test; (b) `snapshot` passes `library.into()` for a group → the grid equality; (c) drop the both-keys check → the plain-page test; (d) skip `group_scope` → the lacking-group test (it would seed empty lists); (e) `documentAnswers` ignores `group` → the web keys test.
- [ ] **Step 7: Commit** (`git commit -m "Render a group's first page from ?group="`).

### Task 3: The arrangement on the web

**Files:**
- Create: `web/src/arrangement.ts`, `web/tests/libraryArrangement.contract.test.ts`, `web/tests/arrangement.test.ts`
- Modify: `web/src/library.ts:182-197` (`LibraryStatus.arrangement: ArrangementItem[]`), `web/src/pageReads.ts` (`LIBRARY_ARRANGEMENT`), `docs/contracts/library-arrangement.json` (one save case), and every test fixture that builds a `LibraryStatus` (typecheck finds them; give them `arrangement` with every library at the top level)

**Interfaces:**
- Produces (`arrangement.ts`):
  - `interface ArrangedGroup { kind: 'group'; id: number; name: string; libraries: number[] }`, `interface ArrangedLibrary { kind: 'library'; id: number }`, `type ArrangementItem = ArrangedGroup | ArrangedLibrary`, `interface Arrangement { revision: number; items: ArrangementItem[] }`, `type SavedItem = ArrangedLibrary | (Omit<ArrangedGroup, 'id'> & { id?: number })`.
  - `libraryArrangement(): Promise<Arrangement>` (GET); `saveArrangement(base: number, items: SavedItem[]): Promise<SaveOutcome>` with `type SaveOutcome = { kind: 'saved'; arrangement: Arrangement } | { kind: 'conflict'; arrangement: Arrangement } | { kind: 'refused'; message: string }` (200, 409, 400); any other answer throws, a 401 as `api.ts`'s `request` does.
  - `type SidebarRow = { kind: 'library'; library: LibraryEntry; afterGroup: boolean } | { kind: 'group'; id: number; name: string; libraries: LibraryEntry[] }`; `sidebarRows(libraries: readonly LibraryEntry[], arrangement: readonly ArrangementItem[] | undefined): SidebarRow[]`: the arrangement's order; ids not in `libraries` dropped; a group left with no library dropped; a library placed twice drawn at its first place; every library the arrangement does not place appended at the top level in `libraries`' order; `afterGroup` true for a top-level library whose drawn predecessor is a group.
  - `groupOf(libraries, arrangement, id): { id: number; name: string; libraries: LibraryEntry[] } | undefined`: the group as `sidebarRows` draws it, or `undefined`.
  - `GROUP_NAME_LIMIT = 100`, `GROUP_LIMIT = 1000`; `trimName(name: string): string` (Rust's `str::trim` set); `groupNameRefusal(name: string, others: readonly string[]): string | undefined` (`others` the other groups' names; the clash sentence names the other's trimmed name); `saveRefusal(items: readonly SavedItem[]): string | undefined`: the server's sentence for a group count over the limit, a library placed twice, a group id listed twice, and each name rule taken in item order; `undefined` otherwise (it cannot know `no group {id}`).
- Produces (`pageReads.ts`): `LIBRARY_ARRANGEMENT = read('/api/me/library-arrangement', libraryArrangement)`.

- [ ] **Step 1: Add the contract case** "a name of a hundred characters outside the Basic Multilingual Plane": a save at the stored revision adding a group named `𝄞` a hundred times, code 200, its answer written as the other 200 cases' are (the new group's id per `new_ids`). Run `cargo test -p taiyaku-library --lib arrangement -- --test-threads=8` and `cargo test -p taiyaku-serve --lib library_arrangement -- --test-threads=8`: both still pass, so the server agrees.
- [ ] **Step 2: Write the failing contract test** (node, loading the contract with `contracts.test.ts`'s `readFileSync` pattern):
  - For each `arrangements[]` case, with `libraries` built from `expect.libraries` and the contract's names: the libraries `sidebarRows` draws, flattened, are exactly `expect.libraries`; no group row has no library; in the empty-group case neither group is drawn.
  - For each `saves.cases` entry: a 400 whose answer is not a `no group` sentence gives `saveRefusal(save.items) === answer`; a 200 or 409 gives `undefined`.
  - `group_count`: `limit` new empty groups named 1 to `limit` give `undefined`; one more gives `group_count.answer`; `GROUP_LIMIT === limit`.
  - `saveArrangement` against a stubbed `fetch` replaying each case: 200 → `saved` with the case's answer, where the new group's id equals one above the highest group id in `saves.stored` (computed, per `new_ids`); 409 → `conflict` with `saves.current`; 400 → `refused` with the sentence; a 500 throws. The request is `PUT` with `content-type: application/json` and the body `{ base, items }`.
- [ ] **Step 3: Write the failing unit tests** (`arrangement.test.ts`): `every listed library is drawn once` (libraries 1–3, an arrangement placing 1 in a group and 1 again at the top level: 1 drawn once, in the group, then 2 and 3 at the end); `a status without an arrangement draws every library at the top level`; `afterGroup` set only after a drawn group; `trimName` keeps U+FEFF and strips U+0085 and U+3000.
- [ ] **Step 4: Implement** the Interfaces; give every `LibraryStatus` fixture an `arrangement`. Run both files, `pnpm -C web test`, `test:jsdom`, `typecheck`, `lint`.
- [ ] **Step 5: Hand-mutate:** (a) keep empty groups → the empty-group case; (b) count `.length` → the new astral case; (c) fold with `toLowerCase` → the `Äpfel` case; (d) drop the append of unplaced libraries → `every listed library is drawn once`; (e) map 409 to `refused` → the conflict case; (f) JavaScript's `trim` → the `trimName` test.
- [ ] **Step 6: Commit** (`git commit -m "Read and save the library arrangement on the web, checked against the contract"`).

### Task 4: The sidebar draws groups, and a group collapses

**Files:**
- Create: `web/src/sidebarGroups.ts`
- Modify: `web/src/Sidebar.tsx`, `web/src/Shell.tsx:412-416` (pass `arrangement`), `web/src/documentPreferences.ts` (the `collapsedGroups` slice), `crates/taiyaku-serve/src/document.rs:26-48` (`DocumentPresentation`), `web/src/styles/shell.css:617-670,1165-1171`
- Test: `web/tests/Sidebar.test.tsx`, `web/tests/documentRender.test.ts`, `web/tests/documentHydration.test.tsx`, `crates/taiyaku-serve/src/document/tests.rs`, `web/tests/Shell.browser.test.tsx`

**Interfaces:**
- Consumes: Task 3's `sidebarRows`, `ArrangementItem`; Task 1's `narrowParam`, `narrowedTo`; `viewIn`/`withView`; `useGate()?.who.user_id`; the `DocumentPreferences` context.
- Produces: `SidebarProps` gains `arrangement?: ArrangementItem[]`. `sidebarGroups.ts`: `COLLAPSE_PREF_ID = 'sidebar-groups'`; `collapsedGroups(account: number): ReadonlySet<number>`; `setGroupCollapsed(account: number, group: number, collapsed: boolean): void` (stores, then `syncDocumentPreferences()`); `useCollapsedGroups(account: number | undefined): [ReadonlySet<number>, (group: number) => void]`, whose first value on a seeded page is the presentation's slice for `account`, as the browse presentation hydrates. `DocumentPresentation` (web and Rust) gains `collapsedGroups?: Record<string, number[]>` (Rust: `#[serde(default)] collapsed_groups: Option<BTreeMap<i64, Vec<i64>>>`, refused past 64 ids in all; the cookie stays `version: 2`).

- [ ] **Step 1: Write the failing jsdom tests** (`Sidebar.test.tsx`, arrangement `[group 7 Manga [2, 1], library 3, group 8 Ebooks [4]]`, account 1):
  - `draws each group's libraries under its heading`: the nav's links read Libraries, Manga, the names of 2 and 1, 3's, Ebooks, 4's.
  - `a group's name opens its page with the chip and sort`: at `/?show=unread&sort=added` Manga links to `/?group=7&show=unread&sort=added`; at `/?group=7` that link has `aria-current="page"` and the Libraries heading does not.
  - `the rule collapses the group`: a button named `Manga libraries`, `aria-expanded="true"`, `title="Hide Manga"`, `aria-controls` the id of Manga's list; a click makes it `false` and `Show Manga`, and Manga's libraries are not drawn.
  - `collapse is kept per account`: account 1 collapses group 7; remounted as account 2, group 7 is open; as account 1 again, closed; the store holds `{"1":[7]}` under `taiyaku.prefs.sidebar-groups`.
  - `a collapsed group holding the open library is drawn as where you are`: at `/?library=2` with group 7 collapsed, Manga's link has `aria-current="location"`; opened, it has none, and 2's link has `aria-current="page"`.
  - `a library after a group has a rule above it`: 3's list item has the class `after-group`; 2's and 4's do not.
  - `a group with nothing to draw is left out`: an empty group 9 draws no heading.
- [ ] **Step 2: Write the failing first-page tests.** Rust `a_collapsed_groups_slice_reaches_the_seed`: a v2 cookie with `collapsedGroups: {"1":[5]}` renders and the seed's `presentation.collapsedGroups` equals it; one of 65 ids answers `INDEX`; the existing cookies without it still render. Web `documentRender.test.ts`: `renderDocument` of a seed whose presentation collapses group 5 for the seed's account draws group 5's button with `aria-expanded="false"` and none of its library links; for another account's slice it draws them. `documentHydration.test.tsx`: hydrating that seed logs no hydration mismatch (check with a control `console.error` marker and `--reporter=default`).
- [ ] **Step 3: Implement.** The group heading reuses `.sidebar-heading`'s look: the name a link in the title face and `--muted`; the rule is the collapse button filling the rest of the row, at least 24px tall (44px under a coarse pointer, as the rows there), its line `1px` `--line` in both states and `2px` under the pointer; libraries flush under the heading; `.after-group` draws a plain `--line` rule above itself; `aria-current="location"` is drawn in `--accent` as `page` is. The phone drawer is the same Sidebar.
- [ ] **Step 4: Browser check** in `Shell.browser.test.tsx`: the collapse button's box is at least 24px tall and reaches the column's right edge less its padding; toggling it moves nothing above the group (the heading's `getBoundingClientRect` and every row above it unchanged).
- [ ] **Step 5: Run** the files, both clippy runs, `pnpm -C web test`, `test:jsdom`, `typecheck`, `lint`.
- [ ] **Step 6: Hand-mutate:** (a) key the store by group alone → `collapse is kept per account`; (b) no `after-group` class → its test; (c) draw empty groups → its test; (d) the first render ignores the presentation slice → the render and hydration tests; (e) `aria-current="location"` while open → its test; (f) the group link without `withView` → the chip test.
- [ ] **Step 7: Commit** (`git commit -m "Draw the account's library groups in the sidebar, each collapsible"`).

### Task 5: The sidebar's headings and wordmark

The prototype's settled look (decision 7), in CSS only.

**Files:**
- Modify: `web/src/styles/shell.css:617-634,818-826,867-901`, `web/src/styles/library.css:85-104` (and the coarse-pointer resets below it)
- Test: `web/tests/styles/shell.css.test.ts`, the browser test that holds O288 (find it: `rg -l "side-rule|level with" web/tests`), `web/tests/phoneBar.browser.test.tsx`

Targets, at the desktop layout: the Libraries heading at `--text-body` (16px), group headings and Theme at `--text-ui`; every sidebar heading's rule, and a group's collapse rule, translated down `0.2em` of its heading's size with a transform; the column's wordmark name at `calc(var(--text-h3) + 2pt)` (22.67px), its seal's glyphs and padding scaled by the same ratio (13.6px glyphs; 4px 3px 3px becomes about 4.53px 3.4px 3.4px), and the name lifted `0.155em` by an offset that moves nothing else; the phone bar's wordmark unchanged; the Continue heading's rule lowered `0.2em` of its own size and still level with the Libraries rule (O288), its `--seal`, `--side-half` and both rules' lowering in the margin's sum.

- [ ] **Step 1: Write the failing browser assertions:** computed font sizes (Libraries 16px, a group 14px, the column's name 22.67px ±0.01, the seal 13.6px, the phone bar's name and seal unchanged); each heading's `::after` transform is a downward translate of 0.2em; the column wordmark's box is the same height with and without the lift; the O288 test, updated to the new terms, holds within its tolerance.
- [ ] **Step 2: Run them:** they fail on the new values.
- [ ] **Step 3: Implement** the targets; rewrite the comment over `.continue h2` to name the new terms.
- [ ] **Step 4: Run** the files and `pnpm -C web test` (the CSS node tests).
- [ ] **Step 5: Hand-mutate:** (a) the lowering as `margin-top` instead of a transform → the unchanged-box assertion; (b) leave `--side-half` at `--text-ui` → O288; (c) scale the phone bar's wordmark too → the phone bar assertion.
- [ ] **Step 6: Screenshot** the sidebar at 1280×800 in light and dark, before (main) and after, into the lane's scratch for the owner; look at the pixels (rules at the lower-case middle, the seal's glyphs centred on the name).
- [ ] **Step 7: Commit** (`git commit -m "Set the sidebar's headings and wordmark as the prototype settled them"`).

### Task 6: A group's page

**Files:**
- Modify: `web/src/Library.tsx:171-184,330-378,430-435,796,1002-1003`, `web/src/EmptyState.tsx:59,159-162`
- Test: `web/tests/Library.test.tsx`, `web/tests/back.hook.test.tsx`

**Interfaces:**
- Consumes: Task 1's `narrowParam`; Task 3's `groupOf`.
- Produces: `EmptyState` kind `'no-group'`.

- [ ] **Step 1: Write the failing tests** (status: libraries 1–3, group 7 Manga [1, 2]): at `/?group=7` the document title and the hidden h1 are `Manga` and the search placeholder `Search Manga`; at `/?group=99`, and at `/?group=8` for a group 8 whose only library the status does not list, the page draws `No such group` with its sentence and offers no search box; at `/?group=7&library=1` it draws `No such library` (call 1); the first-run states (no library scanned yet) are judged over the group's libraries, as over one library's. `back.hook.test.tsx`: a series opened from `/?group=7` goes back to `/?group=7`.
- [ ] **Step 2: Run them:** they fail.
- [ ] **Step 3: Implement:** where the page finds `entry` for a library it finds `groupOf(...)` for a group; `emptyKind` answers `'no-group'` for an unknown group and judges the others over the group's libraries.
- [ ] **Step 4: Run** the files, `pnpm -C web test:jsdom`, `typecheck`, `lint`.
- [ ] **Step 5: Hand-mutate:** (a) the title falls back to `Library` → the title test; (b) `groupOf` ignores visibility → the group-8 test; (c) the both-keys address drawn as `no-group` → call 1's test.
- [ ] **Step 6: Commit** (`git commit -m "Give a library group its own page"`).

### Task 7: The editor's model

**Files:**
- Create: `web/src/arrangementEdit.ts`, `web/tests/arrangementEdit.test.ts`

**Interfaces:**
- Consumes: Task 3's `Arrangement`, `SavedItem`.
- Produces:
  - `interface EditGroup { kind: 'group'; key: string; id?: number; name: string; libraries: number[] }`, `type EditItem = ArrangedLibrary | EditGroup`, `type RowRef = { kind: 'library'; id: number } | { kind: 'group'; key: string }`, `type Place = { group?: string; index: number }` (a group's key and an index inside it, or the top level).
  - `editItems(arrangement: Arrangement): EditItem[]` (a stored group's key is `g<id>`); `placesFor(items, row: RowRef): Place[]`: the slots of the list with the row taken out, in reading order (a group's slots are top-level only; a library's include every index of every group, an empty one too); `placeOf(items, row): Place`; `moveTo(items, row, place): EditItem[]`; `step(items, row, by: -1 | 1): EditItem[] | undefined` (the neighbouring slot, `undefined` at an end); `describePlace(items, row, names: ReadonlyMap<number, string>): string` (the copy's three forms; `{previous}` is the previous top-level item's name); `withoutGroup(items, key)` (its libraries at the top level where it was, in order); `withNewGroup(items, name, key)` (at the top level's end, empty, no id); `renamed(items, key, name)`; `toSave(items): SavedItem[]`; `adoptIds(sent: readonly EditItem[], answer: Arrangement): Map<string, number>` (the n-th id-less group sent takes the id of the n-th answered group whose id the sent items did not hold).

- [ ] **Step 1: Write the failing tests** over `[G7 Manga [11, 12], L15, G8 Ebooks []]` with names: `placesFor` a library and for a group, listed in full; Ebooks' only slot is offered to a library and never to a group; `step` down from 15 enters Ebooks at index 0, down from 12 leaves Manga below it, up from Manga's first slot leaves above it; `step` past either end is `undefined`; `describePlace` gives `in Manga, 2 of 2`, `top level, after Manga` and `top level, first`; `withoutGroup` of Manga gives `[L11, L12, L15, G8]`; `adoptIds` over the contract's first 200 case maps the new group's key to the id that answer gives.
- [ ] **Step 2: Run** (node): they fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the file, `typecheck`, `lint`.
- [ ] **Step 5: Hand-mutate:** (a) offer a group the slots inside groups → the group places test; (b) skip a group's top edge in `step` → the enter-Ebooks test; (c) `withoutGroup` appends at the end → its test.
- [ ] **Step 6: Commit** (`git commit -m "Model moves, steps and places in the library arrangement editor"`).

### Task 8: The editor on the Account page: keyboard and saving

**Files:**
- Create: `web/src/useArrangementSaves.ts`, `web/src/LibraryArrangement.tsx`, `web/tests/LibraryArrangement.test.tsx`
- Modify: `web/src/Account.tsx:871-995` (the page placement only), the stylesheet holding Account's page styles
- Test: also `web/tests/Account.test.tsx`

**Interfaces:**
- Consumes: Tasks 3 and 7; `LIBRARY_STATUS` for names; `invalidate`, `writeRead` (`reads.ts`); `Section` (`settingsLayout.tsx`).
- Produces: `useArrangementSaves(initial: Arrangement): { items: EditItem[]; status: SaveStatus; commit(next: EditItem[]): void }` with `type SaveStatus = 'idle' | 'saving' | 'saved' | 'changed-elsewhere' | { notSaved: string | undefined }`. `commit` shows `next` at once; one `PUT` is in flight at a time, and the latest uncommitted state goes next, based on the last answer's revision, its new groups' ids adopted. A 200 stores the answer (`writeRead(LIBRARY_ARRANGEMENT, …)`) and `invalidate(LIBRARY_STATUS)`; a 409 shows and stores the current arrangement, drops what was waiting and refreshes the status; a 400, another status or a network failure shows the last stored arrangement and drops what was waiting. `LibraryArrangement.tsx` exports `LibraryArrangementSection()`, which draws its own `Section level={2}`.

- [ ] **Step 1: Write the failing jsdom tests** (`fetch` stubbed as `Account.test.tsx`'s `server()` does, with deferred answers where order matters):
  - `draws groups as boxes holding their libraries`, each row with its `Move {name}` handle, each group with `Rename` and `Delete`.
  - `Space lifts, the arrows step, Space drops` (and again with Enter for Space): on Volumes' handle, the live region reads the lift, each step and the drop in the exact copy; focus is on Volumes' handle after every step (`document.activeElement`); no request is sent before the drop; the drop sends one `PUT` with the `GET`'s revision and the moved items.
  - `Escape puts the row back`: the order is as before, the cancel copy is read, nothing is sent.
  - `a second drop waits for the first answer`: a New group then a drop into it before the first answer lands; the second `PUT` leaves only after the first answers, with its `base` and naming the new group by the id the first answer gave.
  - `a conflict draws what is current`: a 409 answering the contract's `saves.current` draws that arrangement and `These libraries were changed elsewhere, so this shows them as they are now.`; `a conflict during a lift puts the row back`: with a row lifted when it lands, the lift ends and focus stays on that row's handle.
  - `a failed save keeps the last stored arrangement`: a 500 draws the order before the drop and `This change was not saved.`; a 400 adds the server's sentence.
  - `a name is checked before it is sent`: New group with white space alone, or ` MANGA` beside Manga, shows the server's sentence and sends nothing.
  - `deleting a group leaves its libraries where it was`, in one `PUT`; `a rename saves on Enter and Escape restores it`.
  - `a save refreshes the sidebar`: after a 200, `/api/library/status` is read again.
  - `the status line is there from the first draw`: its element exists, empty, before any edit.
  - `Account.test.tsx`: the page placement has a `Libraries` section before Password, for an administrator and for a restricted non-administrator alike; the panel placement has none.
- [ ] **Step 2: Run them:** they fail.
- [ ] **Step 3: Implement.** The live region is a visually hidden `aria-live="polite"` element drawn empty with the section; the status line sits at the section's foot with one line's height kept; a handle is a `button`; arrow keys call `preventDefault` while lifted; the moved row's handle is refocused after each step (a row that changes parent is remounted); a group's name is an input styled as its text, saved on Enter or blur when changed and valid, restored on Escape.
- [ ] **Step 4: Run** the files, `pnpm -C web test:jsdom`, `typecheck`, `lint`.
- [ ] **Step 5: Hand-mutate:** (a) save on every step → the no-request-before-drop assertion; (b) base each save on the `GET`'s revision → the second-drop test; (c) keep the local order on a 409 → the conflict test; (d) skip the refocus → the focus assertion; (e) no pre-check → the name test; (f) render the section in the panel too → the Account test.
- [ ] **Step 6: Commit** (`git commit -m "Edit the library arrangement on the Account page by keyboard"`).

### Task 9: The editor by pointer

**Files:**
- Create: `web/src/arrangementDrag.ts`, `web/tests/arrangementDrag.test.ts`, `web/tests/LibraryArrangement.browser.test.tsx`
- Modify: `web/src/LibraryArrangement.tsx`, its stylesheet

**Interfaces:**
- Consumes: Task 7's `placesFor`, `moveTo`; Task 8's `commit`.
- Produces: `placeAt(items: readonly EditItem[], row: RowRef, y: number, slots: readonly { place: Place; y: number }[]): Place` (the permitted slot nearest the pointer's y, from each slot's drawn position) and `useRowDrag(...)` for the section: pointer events on the handle (`touch-action: none`, `setPointerCapture` in a `try` as `Labeller.tsx` does), lift after a few pixels of travel, the row following the pointer by transform, a placeholder of the row's height at the slot it would land in; `pointerup` drops (a save only if the place changed), `pointercancel` and Escape put it back.

- [ ] **Step 1: Write the failing node tests** for `placeAt`: above every slot → the first; between two group slots → the nearer; a group dragged across Manga's libraries → a top-level slot only.
- [ ] **Step 2: Write the failing browser tests** with `tests/support/mouse.ts`: drag Volumes' handle into empty Ebooks and drop → one `PUT` with Volumes in Ebooks, and the placeholder stood in Ebooks before the drop; drag it out again to the top level; drag the Manga group below Comics; `a cancelled pointer puts the row back` (a `pointercancel` mid-drag: order unchanged, nothing sent); the handle's computed `touch-action` is `none`; `nothing moves when a drop's answer lands`: with the `PUT` held, every row's rect after the drop is recorded, the answer (the same arrangement, a new revision) released, and every rect is unchanged; the sidebar shows the new order without a reload.
- [ ] **Step 3: Run them:** they fail.
- [ ] **Step 4: Implement.**
- [ ] **Step 5: Run** the files, the whole `browser` project once (`pnpm -C web test:browser`, logged to the lane's scratch), `typecheck`, `lint`.
- [ ] **Step 6: Hand-mutate:** (a) native `draggable` in place of pointer events → the mouse test; (b) save on `pointercancel` → its test; (c) drop `touch-action: none` → its assertion; (d) re-key a group when its id arrives → the unchanged-rects test.
- [ ] **Step 7: Commit** (`git commit -m "Move libraries and groups in the arrangement editor by pointer"`).

### Task 10: Docs and status

**Files:**
- Modify: `docs/guide/reading.md:96` (after the sidebar paragraph), `docs/guide/server.md:303-313`, `docs/contracts/README.md` (the `library-arrangement.json` row), `docs/status.md` (the O932 row, the web test figures, the Rust test count)
- Add: this plan

- [ ] **Step 1: `reading.md`:** a paragraph on groups in the sidebar (a group's name opens its libraries together; its rule hides and shows them, remembered on this device) and a short section, "Arranging your libraries", on the Account page's Libraries section: drag a handle or use Space, the arrows and Space; New group; rename in place; Delete leaves the libraries at the top level; what a clash with another device shows. The iOS app's editor comes with PR 3.
- [ ] **Step 2: `server.md`:** replace "The server-rendered first page does not read `?group=` yet, …" with what Task 2 built: `/?group=G` and `/series/{id}?group=G` are rendered from the group's reads; with `library` too, or for a group the caller lacks, the plain page is served. If the guide describes the display cookie, add `collapsedGroups`.
- [ ] **Step 3: `contracts/README.md`:** the row's verifiers gain `web/tests/libraryArrangement.contract.test.ts`.
- [ ] **Step 4: `status.md`'s O932 row** (it stays open; six pipes): the italic part gains what PR 2 built (the sidebar's groups and collapse, a group's page and first page, the Account page's editor by keyboard and pointer, the web's contract test), and **What remains** becomes the iOS cache, sidebar, group view and editor (PR 3). Recount the web figures the status gives by running the projects they count, and set the Rust test count from Task 11's run (`node scripts/status-test-count.mjs target/nextest/default/junit.xml` passes). Grep the bare `O932` afterwards.
- [ ] **Step 5: Commit** (`git commit -m "Document library groups on the web"`).

### Task 11: The full gate

- [ ] **Step 1: Wait for room:** no other taiyaku gate, mutation sweep or release build running (`pgrep -a cargo`, `pgrep -x cargo-mutants`), and `/proc/loadavg`'s first figure under 32.
- [ ] **Step 2: Run it.** `mkdir -p ~/.local/state/agents/taiyaku/library-groups/scratch && NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8 scripts/check-all.sh >| ~/.local/state/agents/taiyaku/library-groups/scratch/gate-1.log 2>&1`. Never pipe the gate.
- [ ] **Step 3: Read it.** Quote the last line verbatim (`all green`, or `all green, except NOT MEASURED:` and its list). On a red, read the failing section; for the flaky browser classes in memory's "Browser gate: Chromium crash", rerun the whole `browser` project before suspecting the branch. Fix, commit, rerun into `gate-2.log`.

### Task 12: A copy of a real library, and the owner's try

Scratch: `~/.local/state/agents/taiyaku/library-groups/scratch/real-run/`. A merge to main deploys, so this runs before the PR opens.

- [ ] **Step 1: Ask the owner** for a fresh backup of the live store (one yes per backup), then take it as PR 1's Task 10 did: `ssh root@<nas>`, container `taiyaku`, an integrity check, `0600` files in a `0700` directory, the NAS staging copy removed. Copy it to `main.db` and `branch.db`, pause every root in both, `sha256sum` the backup.
- [ ] **Step 2: Build** `taiyaku-cli` in release from a detached worktree of `origin/main` and from the branch (each its own `CARGO_TARGET_DIR`), and each side's web with its renderer (`web/scripts/build-renderer.mjs`' `buildRenderer`; `vite build` alone builds no first-page renderer). The copy has no `local` account: set a password on the administrator in both copies.
- [ ] **Step 3: Serve** main on 127.0.0.1:4398 and the branch on :4399 (ports checked free first), sign in with `POST /api/session` and an `origin` header.
- [ ] **Step 4: An account with no arrangement:** request `/` and `/?library=N` for every library with `Accept: text/html` and a `taiyaku_display` cookie, from both; the seeds are identical apart from the new `group: null`, and the sidebar markup differs only by Task 5's classes, if at all. Record what differs.
- [ ] **Step 5: Arrange on the branch:** PUT two groups splitting the libraries; `/?group=G`' seed equals `/api/library/series?group=G` and `/api/library/home?group=G`; the sidebar markup draws both groups; a cookie collapsing one draws it closed; `/?group=G&library=N` gets the plain page.
- [ ] **Step 6: The owner's try:** serve the branch over a scratch copy of the local test library (`~/temp/manga-test`, the recipe in memory's "UI work: prototype on a live server"), with main's build on the next port, and tell the owner what to try (collapse, a group's page, the editor by mouse, touch and keyboard) and what differs from the prototype. Changes they ask for become tasks before the PR.
- [ ] **Step 7: Clean up:** stop each server by PID (`ss -lptn`, `/proc/<pid>/exe`), check the ports again, the backup's digest unchanged.
- [ ] **Step 8: Record** a `docs/notes.md` section, "Library groups PR 2: the web against a copy of a real library (<date>)": what was compared, what differed, what Step 5 and the owner's try showed. Cite it in the O932 row; commit.

### Task 13: Whole-branch review

- [ ] **Step 1:** Dispatch a fresh review subagent with the whole of `git diff origin/main...HEAD`, the spec, this plan and AGENTS.md: correctness, the spec's anti-goals (another account's groups or collapse, a save undoing another device's edit, a visible library missing or drawn twice, editing kept to administrators, anything shifting under the pointer when a save lands), the Review Focus lines, accessibility of the editor and the collapse, and the comment rules. Not the `code-review` skill with no arguments.
- [ ] **Step 2:** Fix each finding with a test watched failing first; review the fixes too and grep each fixed finding's shape across the branch. Rerun the gate if code changed. Report the findings to the owner before any PR opens.

### Task 14: Claim check and PR body

- [ ] **Step 1: Claim check:** every figure and name the branch adds to `docs/status.md`, `docs/notes.md`, the guides and the PR body, against the code or the measurement: copy, test names, the counts, the notes section's title. Repeat after every correction, scoped to it.
- [ ] **Step 2: Draft the PR** for the owner. Title: `Draw library groups in the web sidebar and edit them on the Account page`. Body, one line per paragraph: O932 stays open for PR 3; the sidebar's groups and collapse; a group's page and first page; the editor; the contract case added; the calls above; the gate's last line; the review's findings; the notes section.

### After the merge

- Write the PR 3 handoff for the Mac-side session (the spec's iOS section, the server and web as they shipped, the contract's web test as the model for TaiyakuKit's), update `library-groups/handoff.md` and the lanes table, and ask before deleting Task 12's scratch.
