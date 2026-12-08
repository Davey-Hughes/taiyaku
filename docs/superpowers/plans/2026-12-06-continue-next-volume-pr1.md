# Continue shows the next volume, PR 1 (O809): Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A volume or standalone book whose last page has been on screen leaves Continue, and when its series' next volume is in the library and unopened, that volume shows in Continue instead.

**Architecture:** "Finished" is derived on the server each time Continue is read. A work is finished when its reader's newest position equals the last slot that reader can see in that edition. That last slot is `finished::last_slots`, which PR 2's Mark as read also calls. It is computed from the store's layout through `taiyaku_core`'s own slot expansion and narrowing. `next_volume::next_volumes` finds, for each series whose furthest-read work is finished, the next work in `browse::SERIES_ORDER`. `browse::home` merges those works with the unfinished ones by time before its cap of 20. The two readers change only what they write: the true last slot (manga) or the last block (books) whenever the last page is on screen.

**Tech Stack:** Rust (rusqlite, `taiyaku-core`'s `Edition`/`Narrowed`), TypeScript/React (vitest `node`, `jsdom` and `browser` projects).

**Spec:** `docs/superpowers/specs/2026-12-06-continue-next-volume-and-mark-read-design.md` ("the design"): "PR 1: Continue shows the next volume (O809)", the O811 and O815 sections, and "Left to the builder". PR 2 (O810) is not planned here.

## Owner decision before Task 6 (D1): a volume whose last pages are skipped credits

**RULED 2026-12-06 ~12:00Z: (a). Option (b) is filed as O816 (open) by Task 9.**

No closed O-row conflicts with "save the true last slot when the last page is on screen" (see Pre-flight). One module rule does: `web/src/modules/credits.ts`. With its `skip` setting on (it is off by default), credit pages at a volume's end are never drawn, so the last group drawn is not the last slot. The design says the saved slot must then count as the end. So when the last drawn group is on screen, Task 6 writes the edition's true last slot. On reopening, `restore` puts the reader on that slot. `skippedApartFrom` exempts the page a reader stands on, and "restoring saved progress that points at one" is one of the four reasons its doc gives for drawing a skipped page. So the volume reopens on its last credit page, one view past the one the reader left. The design's "restoring it must land on the same view" fails in this one case.

- **(a), the plan's default:** accept it. Restore is unchanged, the credits rule is untouched, and the case exists only with `skip` on.
- **(b):** a restored position at the edition's last slot, whose page `skip` sets aside, opens on the last group drawn. This departs from the credits doc's restore reason for this one case. A reader who stood on that credit page on purpose would then reopen one group back. It adds a step to Task 6, Step 3, plus a test.

The controller asks the owner before Task 6. Tasks 1–5 and 7 do not depend on the answer.

## Pre-flight findings (2026-12-06, worktree at 1c5bdb56 plus two design commits; origin/main is one commit on, #370, CLI and status.md only)

- **Two-page saves (`pairing.ts`'s `stepToGroup`, O28; O426, O433):** no conflict. The first-slot rule governs where an arrow lands and which slot a swap, a note or `b` answers from. This plan leaves the reader's in-memory slot alone and changes only the slot written. A restored last slot puts the reader on a pair's second slot. O426 already describes that state, and `regroup.browser.test.tsx` tests it ("from a pair's second slot, a restored place …").
- **Books (status.md's 2026-11-18 ruling, the paragraph from "Paged, in every reading mode, a book left with no panel set in beside the text reopens on the page it was left on"; O573):** no conflict. `resumeBlock` already saves the last block for a last page that no block opens on (the block carried onto it) and for a last page holding only figures. In both cases the page reopens where those rulings say. The new rule changes only a last page on which a block opens. The last block opens on that same page, so the book reopens there.
- **`opens` (O84):** unchanged. A next volume has no position, so its card opens the hub, as the design asks. One existing difference is noted, not fixed. `opens` takes the newest position and falls back to the hub when the grant hides that position's edition. `get_progress` (routes.rs) leaves out positions on hidden editions, so the reader resumes the newest visible one. This plan's "newest decides" follows `opens` (Choices).
- **`completed_at`:** no row, open or closed. `schema/001_initial.sql` (the `progress` comment) and library-store spec §3.4 already say "read = slot at the last slot"; this PR implements that. `state/tests.rs`' `put_progress_leaves_completed_at_and_read_count_alone` stays as it is.
- **Continue rows O285, O288, O301, O303, O304, O417:** layout only. O301's "a change in the number of cards drops a kept place" now also fires when a finished card leaves or a next volume arrives, which is intended. O701's "the Continue strip is unchanged" is a scope note, not a ruling.
- **Chapters design §8 (approved 2026-12-02):** this PR builds its volume half ahead of 5d. Series order is today's. 5c (worktree `content-chapters-5c`) changes it through `SERIES_ORDER`.
- **Skipped pages at an edition's end:** only the credits module's `skip`, which is off by default (`creditsModule.defaults`). It is carried out by `groups`, so a skipped trailing slot is in no group. Manga scroll mode writes a position only on arrows and never from a hand scroll (`hooks.ts`' `useScrollToCurrent` doc). That gives one rule for every layout: "the group on screen is the last group" means the end. See D1.
- **Narrowed editions:** positions are stored in the whole edition's numbering. The manga reader PUTs `at`, which `put_progress` places by anchor (`progress::place`). The book reader PUTs a slot that `View::slot_to_full` maps. The end an account can reach is therefore `Narrowed::slot_to_full(last narrowed slot)`, the full slot of the last visible member's last page and half, and it is not the whole edition's end when a later member is hidden. Visibility is `browse::visible_members`' (`member_clause` under the account's grant). Never `?library=`, which narrows listings only.
- **Book slots:** a reflowable EPUB member's `pages` is `book.blocks.len()` (`scan.rs`' `pages_of`). The reader clamps to `blocks.length - 1`. Task 5 pins that the two agree.

## Global Constraints

- **Finished** (the design): a position is at its end when its slot **equals** `last_slots`' answer for (work, edition) under the reader's own grant. A work is finished when its newest position (`updated DESC, edition`, `opens_by_work`'s order) is at its end. A position on an edition the account sees nothing of is never at its end.
- **`completed_at` is neither written nor read** by Continue or `read`. `state::put_progress` is unchanged.
- **One slot derivation:** the end comes from `taiyaku_core`'s `Edition::slots` and `Narrowed`, built from the store's `member` and `page_flag` rows. No SQL counts spreads into slots: `Edition::slots`' doc keeps one derivation so that two cannot disagree, and `modules/credits.ts`' `creditSlotsIn` doc makes the same argument against a second one.
- **O85:** `last_slots`, `newest_positions` and `next_volumes` each run a fixed number of statements, however many works or editions they are given.
- **Series order** is `browse::SERIES_ORDER`, read by `one_series` and `next_volumes` and by nothing that spells it again.
- **Times compare as times:** every sort key is read through SQLite's `datetime(…)`. A document's `…T…Z` and SQLite's `… …` then order by time, which they do not do as strings.
- **The card is the ordinary Continue card.** `WorkCard`, `work_json` and the web types are unchanged, and the link names no edition.
- **Words:** "directory", never "folder". Comments say why only (`node scripts/check-comments.mjs` exits 0). A comment may name O809, O811 or O815, and it tells no history. Set `scripts/comment-budget.json` per area to what the guard reports.
- **Tests assert per element** (per work id, per field, per access). Every new test is watched failing. Hand-apply the defect the Rules table names, run the test, see it FAIL, revert, and run `git diff --exit-code` on the file. The report quotes each red line.
- **Rust gate (crates the task names):** `cargo test -p <crate> --all-features -- --test-threads=8 >| <scratchpad>/<crate>.log 2>&1; echo "exit=$?" >> <scratchpad>/<crate>.log`, then `rg -a 'test result|panicked|exit=' <log>` (pass: `exit=0` and every `test result: ok`). Also `cargo fmt --all -- --check` and `cargo clippy -p <crate> --all-targets --all-features -- -D warnings`.
- **Web setup, once per worktree:** `cp -a /home/davey/projects/taiyaku/web/node_modules <worktree>/web/` (copied, never symlinked), then `scripts/build-wasm.sh` if `crates/taiyaku-wasm/pkg` is absent. **Web gate:** in `web/`, run `./node_modules/.bin/vitest run --reporter=default --project node --project jsdom >| <scratchpad>/web.log 2>&1` (pass: the `Tests` line has no `failed`), then `pnpm -C web run lint` and `pnpm -C web run typecheck`. Run a browser file alone with `--project browser <file>`, and read `/proc/loadavg` before believing a red one. Only Task 9 runs `scripts/check-all.sh`.
- **Shell:** zsh with noclobber (start a log with `>|`). Use absolute paths, because `cd` is zoxide. Never pipe a gate through `tail`. Scratch goes in the session scratchpad. Evidence goes in `/home/davey/projects/taiyaku/.superpowers/sdd/2026-12-06-continue-next-volume/evidence/`, written by Bash. A delete is its own call naming literal absolute paths.
- **Rebase, never merge:** run `git fetch origin && git rebase origin/main` before each task. If 5c merges first and changes `one_series`' order, its order goes into `SERIES_ORDER`, and Tasks 3–4's tests run again.
- **O-numbers:** this PR opens and closes O809 and opens O811, O815 and O816 (D1's option b). Rows a review opens take O817, then O818, then O819, then whatever the controller assigns.
- **Commits** say what they hold, carry no AI attribution, never `--amend`; no push.

## Review Focus

1. **A grant narrowed after reading.** The newest position is on an edition the account no longer sees, or past the end it now sees. Expected: the work stays in Continue (no false finish). Task 2: `a_newest_position_the_grant_hides_keeps_the_work_continuing` (R19).
2. **Positions in two time formats.** A progress document's `…T…Z` sits beside SQLite's `… …`. Expected: Continue orders by time. Task 4: `times_from_a_document_and_from_sqlite_sort_as_times` (R20).
3. **Two editions saved in the same second.** Expected: the tie goes as `opens` breaks it (`edition` ascending), so a card's cover and its finished state agree. Task 2, inside R2's test.
4. **A series spread over two libraries,** viewed from the library that lacks the next volume. Expected: no card on that page, and the card on the library that holds it and on the page for all libraries. Task 4 (R7).
5. **A missing volume** (files gone) between a finished one and the next. Expected: it is neither furthest nor next, and the volume after it shows. Task 3 (R18).

---

## Choices this plan settles

| Question | Choice | Task |
|---|---|---|
| Where the end is computed | Rust, from the store's `member`/`page_flag` rows, batched, through `Edition::slots` and `Narrowed` (one derivation); in `finished.rs` so PR 2 calls the same function | 1 |
| "At its end" | `slot == end`, not `>=`: a position past what the account now sees is not finished (anti-goal: no false finish) | 1, 2 |
| Newest position on a hidden edition | Not finished, so the work stays. This follows `opens`; the newest *visible* position, which the reader resumes, was the alternative. *Guess* | 2 |
| Furthest read, tie on last volume | The later in `SERIES_ORDER`. *Guess* | 3 |
| "Cannot see" for furthest and next | The account's grant: an edition with a member under it (`root_clause` over the account), not missing, with a volume. `?library=` only decides whether the page shows the card (the design: "on a library page that does not hold the next volume, the series shows nothing"). *Reading of the design* | 3, 4 |
| Missing works | Neither furthest nor next, as Continue lists no missing work. *Guess* | 3 |
| "No position on the next volume" | True by construction: the next's volume is above the furthest's, which is the greatest among positioned visible works. R5 covers it | 3 |
| Sort keys | Continuing: `MAX(datetime(updated))` over the work's positions. Next: the later of `datetime(work.imported)` and the series' newest read. Stable sort descending over [continuing, next], continuing first on a tie, then the cap | 4 |
| `read` | Finished works, newest read first, cap 20 (never drawn) | 2 |
| Manga write | `savedSlot` at `recordProgress`. The in-memory slot is untouched (O28, O426) | 6 |
| Book write | `blockToSave` beside `resumeBlock`, which keeps its own tests | 7 |
| Skipped credits at the end | D1: (a), owner 2026-12-06; (b) filed as O816 | 6, 9 |

## Shapes shared across tasks

**`crates/taiyaku-library/src/finished.rs`** (`pub mod finished;` in `lib.rs`; tests in `finished/tests.rs`):

```rust
/// The last slot `account` can see in each (work id, edition key), in the whole
/// edition's numbering; absent where it sees no member with a page, or the edition is gone.
pub fn last_slots(conn: &Connection, account: &Access, editions: &[(i64, String)])
    -> Result<HashMap<(i64, String), u32>, String>;

/// One reader's newest position on a work, as `opens_by_work` orders them.
pub(crate) struct Newest { pub edition: String, pub slot: u32, /** MAX(datetime(updated)) over the work's positions */ pub read_at: String }
pub(crate) fn newest_positions(conn: &Connection, user_id: i64) -> Result<HashMap<i64, Newest>, String>;
/// The works of `newest` whose newest position is at its end for `account`.
pub(crate) fn finished(conn: &Connection, account: &Access, newest: &HashMap<i64, Newest>) -> Result<HashSet<i64>, String>;
```

**`crates/taiyaku-library/src/browse.rs`:** `pub(crate) const SERIES_ORDER: &str = "w.volume, w.volume_end IS NOT NULL, w.volume_end, w.id";` Its doc names its readers and that 5c, 5d and Track #3's "next in series" change or read it here.

**`crates/taiyaku-library/src/next_volume.rs`** (`mod next_volume;`; tests in `next_volume/tests.rs`):

```rust
pub(crate) struct Next { pub work_id: i64, /** later of datetime(imported) and the series' newest read_at */ pub since: String }
/// Per series: the next work after its furthest-read one, where that one is finished.
pub(crate) fn next_volumes(conn: &Connection, account: &Access, newest: &HashMap<i64, Newest>, finished: &HashSet<i64>)
    -> Result<Vec<Next>, String>;
```

**Web:** `web/src/pairing.ts`: `export function savedSlot(all: Group[], slot: number, last: number): number` returns `last` when the group holding `slot` is the last of `all`, and `slot` otherwise, including when no group holds it. `web/src/bookPages.ts`: `export function showsEnd(text: HTMLElement): boolean` and `export function blockToSave(text: HTMLElement | null, last: number): number`, which returns `last` when `text` shows its end and `resumeBlock(text)` otherwise.

## Rules, tests and the defects they must catch

Each test's fixture makes right and wrong differ. The implementer hand-applies every defect listed and quotes the red line. Fixtures are 2-page volumes unless stated. Set `volume`, `volume_end` and `imported` with `UPDATE` rather than through name parsing.

| # | Rule | Test (file) | What makes right and wrong differ | Defects to hand-apply |
|---|---|---|---|---|
| R1 | A spread counts two slots; the last pair's first slot is not the end | `the_end_counts_a_spread_as_two_slots` (finished); `a_volume_left_on_its_last_pairs_first_slot_is_still_continuing` (browse) | 3 pages, spread on page 2: end 3, where `pages - 1` is 2; positions at 2 and at 3 | spreads dropped from the layout; `slot + 1 >= end` |
| R2 | The newest position decides | `the_newest_position_decides_whether_a_work_is_finished` (browse; replaces `a_work_finished_in_one_edition_and_open_in_another_is_still_continuing`) | One work, `en` at its end, `raw` at 0, run with `en` newer (leaves), with `raw` newer (stays), and with both in one second (`en` decides, leaves). Alphabetical and recency orders disagree in the second run | any edition at its end finishes; any edition open keeps it (today's rule); tie by `edition DESC` |
| R3 | A range book is finished as volumes 1 to 3; after v01 alone comes v02 | `a_range_book_brings_the_volume_above_its_last`, `after_a_single_volume_comes_the_next_single_not_a_range_starting_there` (next_volume) | v01 (1), v01-03 (1–3), v02, v03, v04. v01-03 finished gives v04; v01 finished gives v02 | `volume` for the last volume; `>=` for "above" |
| R4 | A skipped volume stays skipped | `a_skipped_volume_stays_skipped` (next_volume) | 1 and 3 finished, 1 read last, 2 never opened, 4 present: next 4, 2 nowhere | next = first unopened in series order; furthest = most recently read |
| R5 | An unfinished furthest read shows only itself | `an_unfinished_furthest_read_shows_only_itself` (browse) | 5 finished and read last, 6 never opened, 7 half-read: Continue holds 7, not 6 | furthest = most recently read; furthest = greatest finished |
| R6 | A next volume outside the grant does not exist | `a_volume_outside_the_grant_is_passed_over` (next_volume) | 3 finished; 4 under a root the account is not granted; 5 granted: next 5 | candidates read without the grant clause (gives 4, then dropped: nothing) |
| R7 | Furthest over the grant, next shown only where the page holds it | `a_next_volume_shows_only_on_a_page_that_holds_it` (browse) | 1–3 and 5 in library B, 4 in library A, 3 finished, account sees both: `?library=A` gives 4, `?library=B` gives nothing from the series, no library gives 4 | furthest under the listed access (A shows nothing); candidates under the listed access (B shows 5) |
| R8 | The last volume leaves; a later one comes back by its arrival | `the_last_volume_leaves_and_a_new_one_comes_back_by_its_arrival` (browse) | 1–3, 3 finished: nothing from the series. Then v4 inserted with `imported` after a read of another work, which was itself after v3's finish: v4 first | sort by last read only |
| R9 | A book in no series has no next | `a_finished_book_in_no_series_brings_nothing` (next_volume) | Two unfiled works, volumes 1 and 2; 1 finished: nothing, and 1 not in Continue | NULL series grouped as one series |
| R10 | Sort by the later of arrival and last read, merged before the cap | `continue_merges_next_volumes_by_time_before_its_cap` (browse) | 20 continuing works read at distinct times; next volume A arrived after its series' last read, B's series read after B arrived, each timed between two continuing works: 20 cards, A and B at their indices, the two oldest continuing works dropped | next volumes after the cap; before every continuing work; key = arrival only; key = last read only |
| R11 | An edition that grows past a finished position comes back | `an_edition_grown_past_a_finished_position_is_continuing_again` (browse) | Position at the end, then a member row added (Every): back in `continuing`, out of `read` | ends cached across calls in a `static`; finished decided by the anchor page being its member's last |
| R12 | A narrowed edition ends at its last visible member, in whole numbering | `a_narrowed_edition_ends_at_its_last_visible_member` (finished) | Members A (2), B (3), C (4) under three roots, merged; spreads on pages 3 and 6. Ends: Every 10, {A,C} 10, {A,B} 5, {B} 5, {A} 1 | whole edition for every access ({B} 10); narrowed numbering ({B} 3); every spread counted ({A} 3, {B} 6) |
| R13 | `completed_at` decides nothing | `a_position_at_its_end_is_read_and_completed_at_decides_nothing` (browse; replaces `a_completed_position_is_read_rather_than_continuing`) | X: `completed_at` set, slot 0, so continuing. Y: at its end, `completed_at` NULL, so read | `completed_at IS NULL` back in membership; `read` from `completed_at` |
| R14 | The next volume opens its hub | `a_next_volume_opens_its_hub_and_is_unread` (browse) | Hub `raw`; the finished volume read in `en`: next's `opens == "raw"`, `unread` true | the edition read carried over (O811's rule) |
| R15 | Half volumes count | `after_volume_one_comes_one_and_a_half` (next_volume) | 1 finished; 2 (lower id) and 1.5 (higher id): next 1.5 | order by id first; next = volume + 1 |
| R16 | A book's last page saves its last block | `blockToSave`/`showsEnd` cases (bookPages.test.tsx); reopen cases (bookPlace.browser) | Last page with blocks 1 and 2 opening on it: 2 (`resumeBlock` says 1); the page before: its own first block | `blockToSave = resumeBlock`; `showsEnd` one page early; vertical read on the horizontal axis |
| R17 | The manga reader writes the last slot when the last group is on screen | `savedSlot` cases (pairing.test.ts); App.test.tsx cases | Two-page volume ending in a pair; a volume whose last page is a credit with `skip` on | `savedSlot` returns `slot`; returns the group's last slot (credit case); applies to every group |
| R18 | A missing volume is neither furthest nor next | `a_missing_volume_is_passed_over` (next_volume) | 3 finished, 4 missing, 5 present: next 5 | `missing_since IS NULL` dropped from candidates |
| R19 | A hidden newest position is not an end | `a_newest_position_the_grant_hides_keeps_the_work_continuing` (browse) | Older `raw` at its end, newer `en` at 0 under a root outside the grant: continuing | newest among visible positions only |
| R20 | Times sort as times | `times_from_a_document_and_from_sqlite_sort_as_times` (browse) | Series last read `2026-08-02T08:00:00Z`, next imported `2026-08-02 09:00:00`, a continuing work read `2026-08-02 08:30:00`: next first | raw string comparison (`T` sorts after a space) |
| R21 | A work with no volume is never furthest or next | `a_work_with_no_volume_is_never_furthest_or_next` (next_volume) | A volume-less work X (`volume` NULL, so first in `SERIES_ORDER`) beside 1 and 2; 1 finished: next 2, with X unopened and again with X finished and read last | `volume IS NOT NULL` dropped from the candidates (gives X); X counted as furthest |

## Lanes

Tasks 1 → 2 → 3 → 4 → 5 run in order in this worktree. Tasks 6 and 7 touch only `web/`, so each may run in a lane of its own (its own worktree, reports to the evidence directory by Bash, never `--amend`); Task 6 waits for D1. Task 8 needs 1–7, and Task 9 comes last.

---

### Task 1: The end of an edition, as its reader sees it

~70 calls. **Files:** Create `crates/taiyaku-library/src/finished.rs` and `crates/taiyaku-library/src/finished/tests.rs`; Modify `crates/taiyaku-library/src/lib.rs` (the module line, in order).

**Interfaces:** produces `finished::last_slots` (Shapes). Consumes `browse::member_under` through `Access::grant_clause` and `Access::bound`, the clause `visible_members` reads, plus `taiyaku_core::{Edition, Member, Narrowed}` and the work's `reading` (parsed as `project` parses it).

- [ ] **Step 1: Failing tests** in `finished/tests.rs`. Build the fixture as `browse/tests.rs`' `merged_edition_library` builds it, with a third root and chapter (c001 2 pages, c002 3, c003 4, one merged edition). Plant `page_flag` spreads on pages 3 and 6 by `INSERT` after the derive. Build each `Access::Only` as `a_merged_edition_counts_only_the_members_the_grant_allows` does.
  - R12 `a_narrowed_edition_ends_at_its_last_visible_member`: one `assert_eq!` per access, with the values in R12.
  - R1 `the_end_counts_a_spread_as_two_slots`: a 3-page work, spread on page 2, Every: end 3.
  - `an_edition_no_member_of_which_is_visible_has_no_end`: Only {a root holding none of it}, and an edition key the work does not have. Both are absent, and `len()` counts only the present ones.
  - `ends_are_answered_for_many_works_at_once`: three works in one call, each its own end (2-, 3- and 4-page works: 1, 2, 3). This pins the batching to the right work.
- [ ] **Step 2: Run** `cargo test -p taiyaku-library --all-features -- --test-threads=8 finished::`. Expected: FAIL (no such module).
- [ ] **Step 3: Implement `last_slots`.** One statement reads the members, in ordinal order, with each one's visibility flag computed as `visible_members` computes it. One reads the spreads and one the works' reading, all for the whole set. Build each `Edition` and take `slots(reading).len() - 1` when every member is visible, or else `Narrowed::new` (no end when it answers `None`) and `slot_to_full` of its last slot. Doc: why it is the account's grant and never a listing's `library` (the reader is sent the account's view), and that PR 2's Mark as read writes this slot.
- [ ] **Step 4: Run** them; Rust gate (taiyaku-library).
- [ ] **Step 5: Mutations:** R12's three and R1's spreads-dropped, each red and reverted.
- [ ] **Step 6: Commit:** "The last slot an account can see in an edition".

### Task 2: Finished, derived: a finished work leaves Continue

~130 calls. **Files:** Modify `crates/taiyaku-library/src/finished.rs` (`Newest`, `newest_positions`, `finished`), `crates/taiyaku-library/src/browse.rs` (`home` and its doc, `Home`'s doc); Test: `crates/taiyaku-library/src/finished/tests.rs`, `crates/taiyaku-library/src/browse/tests.rs`.

**Interfaces:** consumes `last_slots`. Produces `newest_positions`, `finished` (Shapes). `home` makes one `works_of` call over every positioned, present work visible in `listed`, then splits it: finished works go to `read` and the rest to `continuing`, both kept in the order `works_of` returns (newest read first). Ends are read under `access`, the account's grant, never `listed`.

- [ ] **Step 1: The premise sweep, before any test changes.** Temporarily make `finished` panic with `"O809-FINISHED"` for any work it would answer, wire it into `home`, and run the taiyaku-library and taiyaku-serve suites. Every test that panics is one whose premise changes: on a 2-page fixture, a position at slot 1 now finishes the work. Save the list to the evidence directory. For each, the report says whether it meant "still reading" (move its slot to 0) or "finished" (keep it, and assert `read`). Revert the panic.
- [ ] **Step 2: Failing tests** (browse/tests.rs unless stated): R2, R13 and R1's `a_volume_left_on_its_last_pairs_first_slot_is_still_continuing`, R11, R19. In finished/tests.rs, `newest_positions_breaks_a_tie_by_edition_as_opens_does`: `en` and `raw` share an `updated` second, the answer names `en`, and the work's card in `home` opens `en` too, both asserted as the literal. The existing tests that change meaning:
  - `a_completed_position_is_read_rather_than_continuing` becomes R13's `a_position_at_its_end_is_read_and_completed_at_decides_nothing`.
  - `a_work_finished_in_one_edition_and_open_in_another_is_still_continuing` becomes R2's `the_newest_position_decides_whether_a_work_is_finished`. It pinned `completed_at`; the design reverses its rule.
  - `every_home_list_narrows_to_the_library`: the "done" work's position moves to its end slot instead of setting `completed_at`. Its meaning is unchanged.
  - `position_on(conn, work_id, completed)` (the missing-work tests' helper): `completed` writes the end slot instead of `completed_at`. Meaning unchanged.
  - Every test Step 1 listed, as the report decided.
- [ ] **Step 3: Run** them. Expected: R2, R11, R13 and R19 FAIL against today's `home`.
- [ ] **Step 4: Implement** `newest_positions` (one statement), `finished`, and `home`'s split. Rewrite `home`'s doc, which currently describes `completed_at` and `MAX(completed_at)`, to say what finished is and why the newest position decides.
- [ ] **Step 5: Run;** Rust gate (taiyaku-library, taiyaku-serve).
- [ ] **Step 6: Mutations:** R2's three, R13's two, R1's `slot + 1 >= end`, R11's two, R19's.
- [ ] **Step 7: Commit:** "A work read to its end leaves Continue".

### Task 3: The next volume after the furthest read

~110 calls. **Files:** Create `crates/taiyaku-library/src/next_volume.rs` and `crates/taiyaku-library/src/next_volume/tests.rs`; Modify `crates/taiyaku-library/src/browse.rs` (`SERIES_ORDER`; `one_series` reads it), `crates/taiyaku-library/src/lib.rs`.

**Interfaces:** consumes `Newest` and `finished`'s set. Produces `SERIES_ORDER` and `next_volumes` (Shapes). The rule, from the design: for each series holding a positioned work, take the furthest read. That is the greatest last volume (`volume_end`, else `volume`) among positioned works the grant shows that are present and have a volume, with a tie going to the later in series order. Only if it is finished, the next is the first work in `SERIES_ORDER`, among works the grant shows that are present and have a volume, whose `volume` is above that last volume. `since` is the later of the next's `datetime(imported)` and the newest `read_at` among the series' positioned works.

- [ ] **Step 1: Failing tests** in `next_volume/tests.rs`, calling `next_volumes` directly: R3 (both), R4, R6, R9, R15, R18, R21. Plus `a_tie_on_last_volume_goes_to_the_later_in_series_order` (v01-03 and v03 both end at 3: v03 half-read gives nothing whichever was read last; v03 finished and v01-03 half-read gives v04; defect: the tie to the earlier in series order reverses both), `a_finished_volume_names_the_next_and_its_time` (1 finished, 2 present: `[Next { work_id: v2, since: max(imported, read) }]`, with `imported` set later than the read) and `a_furthest_read_unfinished_names_nothing`. Each asserts the whole `Vec` (work ids and `since`). The same file's `one_series_lists_in_series_order`, or the existing `one_series_returns_the_series_and_its_works` if it already pins order with a range and a single at one volume, keeps `one_series` honest through the move.
- [ ] **Step 2: Run** `cargo test -p taiyaku-library --all-features -- --test-threads=8 next_volume::`. Expected: FAIL.
- [ ] **Step 3: Implement.** `SERIES_ORDER` with a why-doc. `one_series` passes it as its `order`. `next_volumes` uses a fixed number of statements (positioned works with series and volumes under the grant; candidates of those series ordered by `w.series_id, {SERIES_ORDER}`), and the choice is made in Rust.
- [ ] **Step 4: Run;** Rust gate (taiyaku-library).
- [ ] **Step 5: Mutations:** every defect in R3, R4, R6, R9, R15, R18 and R21; `SERIES_ORDER` spelled out again inside `next_volumes` with `w.id` first (R15 red).
- [ ] **Step 6: Commit:** "Name the next volume after a series' furthest-read one".

### Task 4: Continue shows the next volume

~100 calls. **Files:** Modify `crates/taiyaku-library/src/browse.rs` (`home`); Test: `crates/taiyaku-library/src/browse/tests.rs`.

**Interfaces:** consumes `next_volumes`. `home` reads the next volumes' cards with one `works_of` over `listed` (`w.id IN (…) AND w.missing_since IS NULL`), so a card the page does not hold drops out there. It then merges them with `continuing` by the sort keys in Choices and takes `LIST_CAP`.

- [ ] **Step 1: Failing tests** (browse/tests.rs): R5, R7, R8, R10, R14, R20, and `a_finished_volume_brings_the_next_into_continue`. That last one has 1–3, with 1 finished. `continuing` is exactly `[v2]` and `read` exactly `[v1]`, and v2's card has every `WorkCard` field a `works_of` card of v2 has.
- [ ] **Step 2: Run** them. Expected: FAIL.
- [ ] **Step 3: Implement** the merge. `home`'s doc says what `continuing` holds now and why the cap comes after the merge.
- [ ] **Step 4: Run;** Rust gate (taiyaku-library, taiyaku-serve).
- [ ] **Step 5: Mutations:** every defect in R5, R7, R8, R10, R14 and R20.
- [ ] **Step 6: Commit:** "Continue shows the next volume of a finished one".

### Task 5: The server's routes, end to end

~60 calls. **Files:** Test: `crates/taiyaku-serve/src/library_api/tests.rs` (no production change is expected; if one is needed, report it rather than make it).

- [ ] **Step 1: Tests.**
  - Rewrite `home_counts_an_edition_by_what_its_account_opens_whichever_library_it_is_opened_from`. Its `read` strip now comes from a position each reader writes **through `PUT /api/works/{slug}/progress`** at its own last slot, as the sidecar it is sent numbers it (`raw` has 9 full slots: part1 0–1 and part3 5–8 under Manga, part2 2–4 under Kids). Stored ends: Administrator and Both 8, KidsOnly 4 (sent slot 2), MangaOnly 8. Its `continuing` strip comes from one slot short. Defects: the end read through the listing's access (Administrator at `?library=80` sees part2 only, so 8 reads unfinished: red); the whole edition for every account (KidsOnly's 4 reads unfinished: red).
  - `a_book_read_to_its_last_block_leaves_continue` over `test_support::one_book` with three paragraphs. Count the blocks from the route the book reader loads. PUT `blocks - 1` and the book is in `read`, not in `continuing`; PUT `blocks - 2` and it is continuing. Defect: `scan.rs`' `pages_of` counts one block more (red).
  - `a_next_volume_card_has_a_continuing_cards_keys`: the exact key set of a next-volume card equals a continuing card's; `opens` is the hub; `unread` is true.
- [ ] **Step 2: Run;** Rust gate (taiyaku-serve).
- [ ] **Step 3: Mutations** as listed.
- [ ] **Step 4: Commit:** "Each reader's own last slot finishes a volume, through the routes".

### Task 6: The manga reader writes the last slot when the last group is on screen

~90 calls, after D1. **Files:** Modify `web/src/pairing.ts` (`savedSlot`), `web/src/App.tsx` (`recordProgress`: the slot written and its `at` are `savedSlot(groupedRef.current ?? [], slot, slotCount(edition) - 1)`'s); Test: `web/tests/pairing.test.ts`, `web/tests/App.test.tsx`, `web/tests/regroup.browser.test.tsx`.

- [ ] **Step 1: Failing tests.**
  - `pairing.test.ts`, `savedSlot`, one `expect` per case: groups `[[0],[1,2],[3,4]]`, last 4: slot 3 gives 4, slot 1 gives 1, slot 0 gives 0. Groups `[[0],[1,2]]` with slot 3 skipped, last 3: slot 1 gives 3. `[[0,1],[2]]`, last 2: slot 2 gives 2. A slot in no group comes back unchanged.
  - `App.test.tsx`, two-page mode (`JSON.stringify({ mode: 'two' })` as its neighbours set it), on a fixture whose two-page grouping ends in a pair (check `groups`' output for it first). (1) An arrow onto the last pair PUTs `{ edition, slot: last, at: memberPage(last) }`. (2) An arrow back PUTs the previous pair's first slot. (3) A restore at `last` draws the last pair's two pages, the ones drawn when it was left, and PUTs nothing. (4) With `credits.skip` on and the last page a credit, an arrow onto the last drawn group PUTs `last`. Under D1 (b), also (5): that restore draws the last drawn group.
  - `regroup.browser.test.tsx`, real keys outside `act` as its neighbours do: right to left and left to right, arrows to the last pair save `last` (its `saves` helper). Its seven existing cases, including "at the last page standing alone, b stores nothing", stay green.
- [ ] **Step 2: Run** the node and jsdom files. Expected: the new cases FAIL.
- [ ] **Step 3: Implement.** `savedSlot`'s doc says why the written slot differs from the slot stood on (O28's first-slot rule stays for arrows, swaps and notes; a finished volume is written at its last slot, O809).
- [ ] **Step 4: Run** the web gate, then `regroup.browser.test.tsx` alone in the browser project.
- [ ] **Step 5: Mutations:** R17's three.
- [ ] **Step 6: Commit:** "The manga reader writes a volume's last slot when its last pages are on screen".

### Task 7: The book reader writes the last block when the last page is on screen

~110 calls. **Files:** Modify `web/src/bookPages.ts` (`showsEnd`, `blockToSave`), `web/src/BookReader.tsx` (the three save sites that call `resumeBlock`: the placing effect's two and `onScroll`'s. Each passes the edition read's `blocks.length - 1` to `blockToSave`); Test: `web/tests/bookPages.test.tsx`, `web/tests/bookPlace.browser.test.tsx`.

- [ ] **Step 1: Failing tests.**
  - `bookPages.test.tsx`, a new `describe('the block saved where the book ends')` beside "the block saved for the page showing", on its stub geometry. For `showsEnd`: true on the last page and false on the page before, paged horizontal; paged vertical (by `scrollTop`); two pages side by side whose second page is the last; scrolled to the end and one line short, both axes. For `blockToSave`: R16's case (the last page with blocks 1 and 2 opening on it gives 2) and the page before it (that page's first opening block).
  - `bookPlace.browser.test.tsx`, inside "reopening a paged book returns to the page it was left on", for each of its views: left on the last page where two blocks open, the PUT names the last block, and each reopening shows that page (`pageShown`). Scrolled to the end, the PUT names the last block and the reopening shows the end. Compared and paged, the PUT names the column read's last block. Its existing cases stay green.
- [ ] **Step 2: Run** them. Expected: the new cases FAIL.
- [ ] **Step 3: Implement** from `flowOf`, `pitchOf`, `pageShown` and `along`. Do not add a second notion of "page".
- [ ] **Step 4: Run** the web gate, then `bookPlace.browser.test.tsx` and `bookPages.browser.test.tsx` alone in the browser project.
- [ ] **Step 5: Mutations:** R16's three.
- [ ] **Step 6: Commit:** "The book reader writes its last block when its last page is on screen".

### Task 8: Real material, and the owner's look (controller with a subagent)

~80 calls. Evidence: `…/evidence/real-material/`.

- [ ] **Step 1: Copies.** Touch a marker. Check with `fuser` that nothing holds `/home/davey/temp/manga-test/library.db` (if something does, stop and ask), then `cp` it with its `-wal` and `-shm` into the scratchpad, never by a hard link. The controller asks the owner for a NAS backup from the web UI's Backup tab. Put a downloaded file in a new empty directory and check it with `PRAGMA integrity_check`. Each store is copied twice, once for `before` and once for `after`.
- [ ] **Step 2: Two builds:** `before` is `origin/main` in a scratch worktree; `after` is HEAD. Serve each copy on the scratch recipe (127.0.0.1:4399, or :4398 if that port is taken). For every account holding `progress` rows, set a scratch password on the copy (`taiyaku library user password <name> --db <copy>`) and save `GET /api/library/home` from each build.
- [ ] **Step 3: Compare,** in `compare.md`. List every card that left `continuing`; each must have its newest position at its edition's end, checked by SQL on the copy. Any other is a false finish, which goes back to Task 2. List every card that arrived; each must be a next volume (its series' furthest read finished, no position on it). Put anything unexplained in `findings.md`.
- [ ] **Step 4: The owner looks** at the `after` server's Continue row (the design's call: the next volume is an ordinary card). A mark they ask for becomes a new row, not this PR.
- [ ] **Step 5: Clean up.** Kill each server by PID (`ss -lptn`, `/proc/<pid>/exe`). Delete the copies in one call naming literal paths. `find /home/davey/temp/manga-test -newer <marker>` prints nothing.

### Task 9: Docs, the whole gate and the mutation sweep

~100 calls. **Files:** `docs/status.md`, `docs/mutants-baseline.md`, `scripts/comment-budget.json`, and the PR body file `…/evidence/pr-body.md`. `docs/notes.md` only if Task 8 recorded a measurement worth keeping: then one short section citing its evidence file, and no figure from it goes in status.md.

- [ ] **Step 1: Every changed sentence.** Run `rg -n -i 'completed_at|continuing|continue strip|continue row|finished' crates/taiyaku-library/src crates/taiyaku-serve/src web/src README.md` and read every hit. Fix live text this branch made false (`home`'s and `Home`'s docs if Task 2 left any). Dated specs, plans and closed rows stay as written.
- [ ] **Step 2: `docs/status.md` by the open-items ritual.** Run the sweep on the way in and on the way out: `grep -c '^| O[0-9]' docs/status.md`, `grep -c '^| O[0-9]* | \[x\]' docs/status.md`, and `grep -n -A1 '^What remains:' docs/status.md` (the count word wraps). Rows +4, closed +1, open +3 against main at the rebase: the count word at the head of "Open items", the closed count, and O809 in the closed list in numeric order; the "leaving N" sentence; and the "What remains" count. Every new row has exactly six `|`; escape a pipe inside code. Sites are named by symbol, never by line. One paragraph, "**The PR that opens and closes O809 and opens O811, O815 and O816**, on <date>, …", with the four bullets after it, above "What remains".
  - **O809 [x]**, opened and closed: a finished volume or standalone book leaves Continue, and the next volume in the library shows there. What finished means (the newest position at the last slot the reader can see), the next volume's rule in a sentence, and the sites: `finished::last_slots`, `next_volume::next_volumes`, `browse::home`, `browse::SERIES_ORDER`, `pairing.ts`'s `savedSlot`, `bookPages.ts`'s `blockToSave`. Opened by "the owner, 2026-12-06".
  - **O811 [ ]**: the design's O811 text. Sites `reading.ts`'s `restore`, `browse::opens_by_work`, `library.ts`'s `readerPath`. "The owner, 2026-12-06; likely a user-level setting."
  - **O815 [ ]**: the design's O815 text, with its three open questions. Site `browse::home`. "The owner, 2026-12-06."
  - **O816 [ ]**: D1's option (b), owner 2026-12-06 "record b as a follow up". With the credits module's `skip` on, a finished volume whose last pages are skipped credits reopens on its last credit page, one view past the one the reader left: the true last slot is saved so the volume counts as finished, `restore` lands on it, and `skippedApartFrom` exempts the page a reader stands on. What would close it: a restored position at the edition's last slot whose page `skip` sets aside opens on the last group drawn (a reader who stood on that credit page on purpose then reopens one group back). Sites `modules/credits.ts`'s `skippedApartFrom`, `reading.ts`'s `restore`, `pairing.ts`'s `savedSlot`. "The owner, 2026-12-06."
  - D1's ruling goes in O809's bullet in one sentence. Deferrals from reviews take O817, then O818, then O819. Read the test counts off Step 3's runs (Rust from the JUnit report the gate checks; `node` and `jsdom` from their own runs, which no gate checks). Never add to the old figures.
- [ ] **Step 3: The whole gate.** Run `env -u TAIYAKU_CORPUS NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8 scripts/check-all.sh >| <scratchpad>/gate.log 2>&1; echo "exit=$?" >> <scratchpad>/gate.log` detached (it prints little for minutes), then `rg -a 'all green|FAIL|exit=' <scratchpad>/gate.log`. Expected: `exit=0` and the `all green` line, quoted in the report. The gate's last step is the browser project, which CI never runs. This PR's local-only browser checks are `regroup.browser.test.tsx` (all three of its browsers), `bookPlace.browser.test.tsx`, `bookPages.browser.test.tsx`, and the Continue row's `Library.continue*.browser.test.tsx` (unchanged code, read here because the row's card count now moves). The report names each with its pass count.
- [ ] **Step 4: Mutants,** after committing: `flock /run/user/1000/taiyaku-mutants.lock sh -c 'while pgrep -x cargo-mutants >/dev/null; do sleep 30; done; exec scripts/mutants.sh --since main' >| <scratchpad>/mutants.log 2>&1`. Each survivor in this branch's code gets a test that kills it, or a line in the PR body saying why not. Check the unviable count against what changed before believing a clean run, and add the run's row to `docs/mutants-baseline.md`.
- [ ] **Step 5: The PR body file,** short (the owner's rule: the body is the squash message), one paragraph per line: what a reader sees change, the watched failures in one line, D1's ruling, and that CI runs no browser project. Use few figures. Title: `Continue shows the next volume (closes O809; opens three rows)` (62 characters; title plus ` (#NNN)` must fit 72).
- [ ] **Step 6: Commit:** "Continue next volume: status, counts and baseline".

## Finishing (controller)

1. Rebase on `origin/main` (range-diff, tree check, gate again if anything moved).
2. Run a whole-branch review over `origin/main..HEAD`, asking for a "where I disagree with a task review" section, then a review of its fixes. Grep each fixed finding's shape across the branch.
3. Run the pre-merge claim check over the rows, the PR body and any notes, scoped after each correction to the correction commit plus the body.
4. Tell the owner the review ran and what it found, then open the PR through the gitea MCP. Merge by `forge-merge --dry-run <N>` then `forge-merge --yes <N>` once reviewed and green, unless an owner question (the card's look) is still open.

## Spec coverage

| Design (PR 1) | Task |
|---|---|
| Finished = position at the last slot the reader can see; spread = 2 slots; book = blocks; narrowed end in whole numbering | 1, 5 |
| The newest position decides; replaces the `completed_at` rule | 2 |
| An edition that grows past a finished position comes back | 2 (R11) |
| `completed_at` neither written nor used; `read` = finished by derivation | 2 (R13) |
| Readers save the true end: two-page last spread, restore lands on the same view | 6 |
| Books save the last block on the last page, restore on the same page | 7 |
| Skipped pages at the end | Pre-flight, D1, 6 |
| Series order in one place | 3 |
| Furthest read; only a finished one gets a next; no-volume works never furthest or next; half volumes; range book; skipped volume | 3 (R3, R4, R15, R21) |
| No position on the next volume | 3 (by construction), 4 (R5) |
| Visibility: grant for furthest and next, page for showing | 3 (R6), 4 (R7) |
| Which edition opens: hub, link names none | 4 (R14), 5 |
| Sort: later of arrival and last read, merged before the cap of 20 | 4 (R10, R20) |
| The card is ordinary | 5, 8 |
| The last volume leaves; a later one comes back by arrival | 4 (R8) |
| A book in no series has no next | 3 (R9) |
| O811 and O815 filed | 9 |
| One server function for "the end" that PR 2 calls | 1 |
