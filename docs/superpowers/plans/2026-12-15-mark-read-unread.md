# Mark as read and Mark as unread (O810) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let a reader select covers and finish or reset the selected works for their own account, including a series or a mix of Continue cards and library tiles.

**Architecture:** The web sends one selection. The server expands series in the same scope as the listing, then writes the entire change atomically. Continue still decides completion from the newest position and its evidence; a manual finish supplies that evidence deliberately.

**Tech Stack:** Rust, rusqlite, Axum, React, TypeScript, Vitest and Playwright. Use existing dependencies.

**Spec:** [Continue shows the next volume; mark as read and unread](../specs/2026-12-06-continue-next-volume-and-mark-read-design.md), PR 2 and the **2026-12-07 amendment**. O809 landed in #378. The amendment supersedes the slot-only rule.

## Global Constraints

- One request, one transaction for the writes. Every account can act on its own progress. Never change notes, another reader's positions or the completion rule. Do not repurpose `completed_at` or `read_count`.
- `?library=` limits which works participate. The reader's grant determines the end of an edition. Read targets the edition the work opens in, not the cover preview; unread clears this reader's positions across **all editions** of the work.
- Select covers in Continue, the library grid, search results and the series **grid**. No series table, permanent status badges, Select all, edition preference (O811) or dismissal from Continue (O815).
- Entering or leaving selection moves nothing. Preserve ordinary navigation, panels, keyboard focus, row scrolling and server-rendered first paint outside selection. Use “directory” in copy.
- Run the named tests before and after each change, see the intended failure, then reintroduce the defect by hand and observe the relevant failure before restoring and committing. Keep logs and private preview data outside the repository.

## Review Focus

1. A scoped series, its Continue card and a hidden sibling: update the visible work once; do not shorten its ending to the library filter.
2. A long final EPUB block and a changed revision: deliberate completion must reopen at the end and must expire when the revision changes.
3. A delayed save and a failed batch: neither a stale resurrection after unread nor a suppression of a valid save after rollback.
4. A standalone book appearing twice, intermixed with series sorted “apart”: count it once and select ranges by displayed list, not source order.
5. A narrow touch screen or a library change while a request is pending: no shifting covers, stray reader navigation or late dismissal of a new selection.

---

## Execution and evidence

Start from `origin/main` in the dedicated O810 worktree. Use the project gate as documented in `CONTRIBUTING.md`. On rebase, compare the patch series with `git range-diff`: custom covers shares the browse controls and server routes, and web next volume touches reader startup. Recheck those joins if either lands. Each task ends with its own focused check and a commit of just its files.

### Task 1: Resolve a selection to the reader's actual endings

**Files:** `crates/taiyaku-library/src/{lib,browse,finished}.rs`, new `crates/taiyaku-library/src/marks.rs` and `marks/tests.rs`, `finished/tests.rs` in the same source directory.

**Interfaces:** Export `marks::Selection { works: Vec<i64>, series: Vec<i64> }`, `Action::{Read, Unread}` and `prepare(conn: &Connection, user: i64, library: Option<i64>, selection: &Selection, action: Action) -> Result<Prepared, MarkError>`. `Prepared` holds the scope, request and sorted, deduplicated work targets for revalidation. Expose only the EPUB inputs needed by Task 3 via `Prepared::books(&self) -> &[BookInput]` (work id, edition key, member path, digest, block count and revision). `MarkError::{Invalid, Changed, Store(String)}` separates bad input, an unusable selection and storage errors.

- [ ] Test `scoped_series_and_explicit_work_resolve_once`: one work spans A and B, another belongs to B alone. Grant both, list A, select the first work plus their series twice. Expect just the first work, opening in its last-read B edition. Grant A only and expect its visible fallback. Cover the hidden hub, missing work, no grant, overlapping roots and an explicit target outside the listing. Require the same refusal for missing and inaccessible explicit targets, with no writes.
- [ ] Test `manual_end_matches_the_readers_end` with `finished/tests.rs`'s `three_member_edition` and `scanned_book`: a hidden prefix, a hidden tail, a last spread, a final credit, PDF under the relevant feature and a one-block book. Assert full slot, exact anchor and `accepts_observation` for the right grant; reject a wrong half, zero pages, unsupported format and changed revision. Unread needs no openable end.
- [ ] Run `cargo test -p taiyaku-library --lib marks::` and `cargo test -p taiyaku-library --lib finished::` red for the new cases, then green after the following changes. Run the PDF case with `--all-features` too.
- [ ] In `browse.rs` share `narrowed`, `works_of` and the `one_series` eligibility predicates. Resolve membership in sets, excluding missing works, without loading a whole catalogue or issuing a listing per volume. Resolve `opens` for these IDs under **account** access. Use bound values, chunk large sets below SQLite's parameter limit and test across a chunk boundary.
- [ ] In `finished.rs` derive candidates from `layouts_of`, `end_of`, `member_page` and `epub_revision`, retaining the full numbering. Require `approves` for paged media; for EPUB the candidate still needs Task 3's file verification. Do not call `follow::mark_read`: it intentionally skips existing positions.
- [ ] In `marks.rs` prepare in a single read snapshot with `account::access_for`. Retain enough identity to detect a replaced work, changed membership, opening edition or end before committing. Test that an empty selection and nonpositive IDs are invalid. Verify, hand-mutate the scope and end rules, restore and commit.

### Task 2: Order both actions with ordinary reader saves

**Files:** `crates/taiyaku-library/src/{state,marks}.rs`, `state/tests.rs`, `marks/tests.rs`.

**Interfaces:** Consume Task 1's `Prepared`. Export `marks::apply(conn: &Connection, order: &ProgressOrder, arrival: Arrival, prepared: &Prepared, verify: impl Fn(&BookInput) -> bool) -> Result<(), MarkError>`. The verification callback checks already prepared evidence; no decoding inside the write lock.

- [ ] Test `unread_clears_only_my_positions`: two readers, two editions, a hidden edition and notes. Expect `progress` empty for the caller, the notes and other reader unchanged. Test `read_wins_without_erasing_other_editions`: verify the selected edition is first even with tied timestamps and a hidden former winner, its anchor and evidence match, other rows and existing counters survive, and a later ordinary save can win.
- [ ] Test `empty_unread_still_orders_saves`, `newer_save_beats_one_work_in_a_batch` and `failed_batch_publishes_no_arrival`. Reverse arrivals deterministically; after an empty reset the earlier save returns `Landed::Superseded`. Inject failure on the second work: the first write rolls back and an earlier ordinary save returns `Landed::Written`. Change grant, series membership or revision between prepare and apply; no stale selection may commit.
- [ ] Run `cargo test -p taiyaku-library --lib state::tests` and `cargo test -p taiyaku-library --lib marks::` to demonstrate failure.
- [ ] Factor the ordering critical section in `state.rs` from `put_progress_in_order_with_end`: `IMMEDIATE` first, then the shared `ProgressOrder` mutex through commit and publication. Skip superseded work IDs individually, revalidate remaining targets against this transaction and refuse a changed or unverified batch before publication. Record successful arrivals even for zero-row deletes.
- [ ] Unread deletes by caller and work. Read uses the verified end and `Numbering::Store`; share `upsert_progress`'s preservation of counters. Ensure the live write sorts first under `updated DESC, edition ASC` even on a same-second edition change; keep import's explicit timestamps and ordinary save evidence clearing. Verify the stored winner in the transaction, refusing a non-orderable imported timestamp rather than reporting a false finish.
- [ ] Repeat both commands green; manually omit zero-row publication and force early publication on failure to prove the race and rollback tests. Restore and commit.

### Task 3: One reader request, with served-book verification

**Files:** `crates/taiyaku-serve/src/{book,library_api,routes}.rs`, new `library_api/marks.rs`, `library_api/tests.rs`, `auth/tests.rs` under that source directory.

**Interfaces:** `POST /api/library/marks[?library=N]`, body `{"action":"read","works":[7],"series":[3]}` or `"action":"unread"`. Both arrays required, at least one nonempty. No client-supplied user, slot, edition or evidence. `204` on success, `400` for invalid selection, `409` with a non-identifying retry message for changed, unavailable or unverifiable targets, normal request extraction and storage errors otherwise. Explicit missing and inaccessible IDs get the same response; hidden siblings of a valid series are simply outside the target set.

- [ ] In `library_api/tests.rs` build on `two_volumes_of_two_editions`, `only_the_exact_visible_comic_end_proves_completion` and the one-block EPUB fixture. Exercise the actual router as a non-admin: a mixed request changes Home, series, search and `GET` progress; read advances Continue, unread restores the Unread filter, and unread on an untouched suggestion leaves it there. Verify the final block reopens with valid evidence; corrupt a terminal image reference or replace the file between phases and expect `409` and **no** comic change. Also cover duplicate targets, an inaccessible library, invalid body, an ungranted sibling and another reader.
- [ ] Add the method/path and proof cases to `auth/tests.rs` for anonymous refusal, grant and narrowing. Run `cargo test -p taiyaku-serve --lib library_api::tests` and `cargo test -p taiyaku-serve --lib auth::tests::every_route` red.
- [ ] In `book.rs` share the `document` predicate for `progress_revision` with `verify_mark_book(input: &BookInput) -> Result<FileStamp, String>`. Require verified archive digest, matching stamp, member, count, revision and numbered terminal images. Reuse the book reader/cache rather than rendering or aligning other editions. Verify each required EPUB outside the write transaction and check the matching stamp again in `apply`; unread skips file access entirely.
- [ ] Add `library_api::marks::mark` using `State<Arc<ServeState>>`, `Extension<Principal>`, `Query<HomeQuery>` and the JSON body. Take `Arrival::next()` before waiting. Use the server's blocking library work path, `marks::prepare`, verified books and `marks::apply` with `Library::progress_order()`. Register in `guarded_routes`, `grant_postures` and `narrowing_postures` in `routes.rs`.
- [ ] Repeat both commands plus `cargo test -p taiyaku-serve --lib book::` green; bypass the file check and library narrowing separately to see their tests fail. Restore and commit.

### Task 4: Web selection, ranges and one scoped request

**Files:** new `web/src/coverSelection.ts`, `web/tests/coverSelection.test.ts`; `web/src/library.ts`, `web/tests/library.test.ts`.

**Interfaces:** `` type CoverKey = `book:${number}` | `series:${number}` `` matches `tileKey`. Export `type MarkAction = 'read' | 'unread'`, `type CoverList = 'continue' | 'grid' | 'volumes'`, `type Selection = { keys: ReadonlySet<CoverKey>; anchor?: { list: CoverList; key: CoverKey } }` and `toggle(selection: Selection, list: CoverList, order: readonly CoverKey[], key: CoverKey, shift: boolean): Selection`. `markCovers(action: MarkAction, keys: ReadonlySet<CoverKey>, library?: number): Promise<void>` sends Task 3's request.

- [ ] Test `selects the inclusive range in drawn order in either direction`: interleaved source order, apart order **series then books**, and filtered hits. Treat both apart sections as one logical grid per the spec's drawn order. Shift adds the range to existing choices. A different list or vanished anchor toggles just the destination. The last toggled key anchors the next range.
- [ ] Test `one work in two places counts once`: `book:7` and `series:7` remain distinct, both instances of `book:7` reflect one toggle. Assert exact `POST` URL, arrays, action and one call via `sendJson`; no `?library=` for all libraries. Verify a `409` rejects.
- [ ] Run `pnpm -C web exec vitest run --project node tests/coverSelection.test.ts tests/library.test.ts` red.
- [ ] Implement pure selection and shared ordering with `keepsApart` and the rendered tile sequence. Reuse `narrowedTo` and `sendJson` for the request. Repeat green; substitute source order and omit the scope independently, verify failures, restore and commit.

### Task 5: Select mode on the Library and series pages

**Files:** new `web/src/CoverSelect.tsx`, `web/src/useCoverSelection.ts`, `web/tests/CoverSelect.test.tsx`; modify `web/src/{Library,Series,SeriesGrid,VolumeTile,Shell}.tsx`, `web/src/styles/{shell,library}.css`, `web/tests/{Library,Series,SeriesGrid,keptPage.routes}.test.tsx`.

**Interfaces:** `useCoverSelection(scope: string, library: number | undefined): CoverSelection` consumes Task 4. Return `active`, `pending`, `error`, `keys`, `start()`, `cancel()`, `toggle(list, order, key, shift)` and `submit(action): Promise<void>`. `CoverSelect.tsx` supplies `SelectRow` and a shared cover toggle. Pass the same controller to Continue and its grid; use a separate instance for the series page.

- [ ] Test `selects Continue and a grid tile in one operation`, `selects search hits without losing the query`, `series keeps its title and marks works not preview editions` and `table has no Select`. Assert disabled empty actions, ×, check states, Space/Enter, Shift-click, missing-file covers, duplicate work identity, no navigation and no panel opening in either panel preference.
- [ ] Test `one submit survives a slow response`: prevent a duplicate action, keep the selection and expose a retryable alert on refusal. On success call `invalidateLibraryViews` once and exit; never resubmit a committed mark on refresh failure. Change library, search or series during a pending response and revisit a retained page. Old choices must not reappear; a late completion refreshes data without cancelling the new selection.
- [ ] Run `pnpm -C web exec vitest run --project jsdom tests/CoverSelect.test.tsx tests/Library.test.tsx tests/Series.test.tsx tests/SeriesGrid.test.tsx tests/keptPage.routes.test.tsx` red.
- [ ] Implement the hook, using route identity and `useOnReveal` for retained pages. Track a selection generation across submit, cancel and navigation. Preserve query and filter state. Await outstanding reader saves via `progressSavedWithin(OPENING_SAVE_WAIT_MS)` from `api.ts` before posting; test with a delayed PUT. Close open panels through their existing close path, respecting editor saves. Let popovers, panels and the phone drawer consume Escape before selection; coordinate the drawer handler in `Shell.tsx`. Restore focus to a surviving entry control on exit.
- [ ] Replace Library search/Select/View or series Select/View in place with **× · N selected · Mark as read · Mark as unread**. Keep the series title. Make idle Select available on touch and keyboard. Add a top-left dot on hover-capable covers using hover or focus-visible. Keep each tile's moving first child intact for `reseat`; place the dot beside the normal link, never inside it.
- [ ] In selection render one named, pressed-state toggle per cover, with ring/check and no live navigation, panel or download targets. Suppress hover/focus panel activation too. Keep ordinary links and cover fallback behavior when inactive. Style overlays without affecting dimensions, including Continue's existing `i` and series alignment marks.
- [ ] Repeat jsdom tests green and run `pnpm -C web run typecheck`. Restore a live link in selection and remove the response-generation check separately to verify failures. Restore and commit.

### Task 6: Prove layout, focus and pointer behavior in browsers

**Files:** new `web/tests/CoverSelect.browser.test.tsx`; use fixtures from `web/tests/{Series.tile,Library.continue,Library.continue.panel.keys,Shell}.browser.test.tsx`. Adjust Task 5 components and styles only where the browser cases require it.

- [ ] At 390 and 1280 CSS pixels compare head height, cover rectangles and Continue scroll offset before entry, after entry and after cancel. Exercise long titles and apart layout. With touch, verify Select remains reachable and no idle dot persists. On hover and keyboard check dot reveal, no sticky mouse-focus dot, visible focus, and alignment through reflow.
- [ ] Check Shift-click opens no window, the next click after cancel navigates normally, Escape dismisses only the topmost layer, and Space does not scroll. After a successful mark cover both a changed Continue count (row resets) and a next-volume replacement at the same count (preserve the existing row rule).
- [ ] Run `pnpm -C web exec vitest run --project browser tests/CoverSelect.browser.test.tsx tests/Library.continue.browser.test.tsx tests/Series.tile.browser.test.tsx tests/Shell.browser.test.tsx`. Force a height change and a touch-visible dot separately and see the new tests fail. Restore, correct any real failures, repeat green and commit.

### Task 7: Owner preview and real-library check

**Files:** built `web/` and `taiyaku serve`; record measured results in `docs/notes.md`. No committed database, credentials, images or fixture archives.

- [ ] Build `scripts/build-wasm.sh`, `pnpm -C web run build` and `cargo build -p taiyaku-cli --all-features`. Use the branch web build with the branch server. Work on a **copy** of a real library, with scans off, plus a disposable reader and generated examples where the copy lacks a case.
- [ ] Compare Home, series and search before and after both actions. Finish an in-progress comic and a long EPUB, check the next volume and reopening, then reset a multi-edition work. Verify its notes survive and a second reader's positions are identical. Record the scope of the evidence, including any unmeasured cases.
- [ ] Serve the scratch preview on `127.0.0.1:4399` when available. Give Davey a way to try the dot, ring, check and Select row on a populated Library and series grid. Wait for his verdict on the look before finalizing. Retest any requested changes and commit measured notes.

### Task 8: Guide, status and gate

**Files:** `docs/guide/reading.md` (“The web app”), `web/README.md` (Routes), `docs/status.md` (Open items, counts and What comes next), `docs/notes.md`.

- [ ] Document how to enter, extend and cancel selection; what a series affects; how marks affect positions, notes and Continue; and why resetting an untouched suggestion leaves it visible.
- [ ] Insert **O810 [x]** between O809 and O811. The number is reserved in prose, with **no existing table row**. Increase total and closed by one, insert it into the closed list, verify both open counts stay unchanged for O810 alone, and count any separately filed findings independently. Cross-check prose against test names and observations.
- [ ] Run `scripts/check-all.sh` with installed Playwright browsers and `TAIYAKU_CORPUS` when available; capture its exit status and full output in scratch. Use the actual Rust JUnit count and web results to refresh `docs/status.md`; if the count check blocks the gate, update it and run through to completion. Quote the gate's final line verbatim, including any unmeasured checks.
- [ ] Check `git diff --check` and `node scripts/check-comments.mjs`; commit the docs. Have the full `origin/main...HEAD` diff reviewed and report the findings before opening a PR.
