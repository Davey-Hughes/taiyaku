# Content matching PR 5d: reading. Implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A reader's place and notes follow a chapter's page when a derive moves the chapter to another work, a volume that collects chapters a reader read past counts as read, and Continue brings a series back with its chapter entry, including an entry that grows past a finished reader (design §7, §8; closes O801).

**Architecture:** A new crate-private module, `follow`, moves (or copies) reader rows between works by the page they name, and holds two helpers pack cuts B reuses: `read_through`, a pure test of whether a position lies past a piece, and `mark_read`, which writes a verified end under the reader's grant. Derive snapshots the chapter editions holding reader rows before it writes, retires a chapter edition left standing whose files another work now holds (O243's shape (c), for chapters only), then follows the rows that no longer resolve and marks the volumes read through. `next_volume` offers the chapter entry after the last volume, and `browse::home` sorts a work grown past a finished position by the arrival of its newest file. No migration.

**Tech Stack:** Rust (`taiyaku-library`, `taiyaku-serve`, `taiyaku-cli`), SQLite through rusqlite, React/TypeScript (`web/`: two scan report rows).

**Spec:** `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md` §7 (:613-625), §8 (:627-643), Delivery 4 (:762-764), "Checks that prove it" (:779-803; the 5d browser checks :799-801). Pack cuts §7, which the move must also serve: `git show 3038789e:docs/superpowers/specs/2026-11-22-content-matching-pack-cuts-design.md | sed -n 207,221p`. Continue's own design and its post-review amendment: `docs/superpowers/specs/2026-12-06-continue-next-volume-and-mark-read-design.md` (:55-82, :133-140). Line numbers here are on `838f2316`; O836's squash moves some of them (Task 3's Step 0 gives the shifts).

## Where this runs

- Worktree `/home/davey/projects/taiyaku/.claude/worktrees/content-chapters-5d`, branch `content-chapters-5d`. BASE is the merge-base with `origin/main` the ledger records, moved by each rebase; never `--amend`; never push from a task.
- Ledger `/home/davey/projects/taiyaku/.superpowers/sdd/2026-12-12-content-chapters-5d/progress.md`; briefs and reports beside it (a report's first line `STATUS: DONE` or `STATUS: BLOCKED: <why>`). EV is `/home/davey/.local/state/agents/taiyaku/content-chapters-5d/evidence/`; BIG (stores, library copies, release builds) is `/home/davey/.local/state/agents/taiyaku/content-chapters-5d/scratch/`. Nothing under `target/` is evidence.
- Cargo: `CARGO_TARGET_DIR=/home/davey/.local/state/agents/taiyaku/content-chapters-5d/scratch/target`, `--test-threads=8` (`NEXTEST_TEST_THREADS=8`, `RUST_TEST_THREADS=8` for the gate). The shell is zsh: noclobber (start a log with `>|`), `grep` is a function (use `rg`), `cd` is zoxide (use `git -C` and absolute paths). Long runs go into a log; read its summary lines; never pipe a gate through `tail`.
- Subagent-driven, `model: "opus"` on every Agent call, one implementer at a time. An implementer who finds an instruction here wrong reports it rather than repairing it.

## Scope: what of §7 and §8 is on main

| Design | On 838f2316 | 5d |
| --- | --- | --- |
| §8 "Finished is derived"; a finished item leaves Continue | `finished::finished` (finished.rs:332), `browse::home` partitions on it (browse.rs:1641-1683): O809, #378 | kept |
| §8 "The next volume shows too" | `next_volume::next_volumes` (next_volume.rs:53), merged by time before the cap (`browse::with_next_volumes`, browse.rs:1703-1746): O809 | kept |
| §8 an entry grown past a finished position is unfinished again | derived: the end is read from the edition as it is now (`an_edition_grown_past_a_finished_position_is_continuing_again`, browse/tests.rs:1047, a volume edition grown by an `INSERT`) | Task 7 pins it for an entry grown by a scan and a derive |
| §8 ... "and comes back" | not done: a positioned work sorts by its last read (browse.rs:1668, :1746), so a grown entry read long ago sits where it was | Task 7 |
| §8 a series comes back with its next item, "a volume, an extra's item or the chapter entry" | volumes only: `first_above` reads `w.chapter_entry = 0` (next_volume.rs:165) | Task 6 adds the entry; extras' items are 5e's (design §6, :609-611) |
| §7 rows move with a chapter, by page, under the same key; none deleted; one that cannot move waits | only whole works (`fold::absorb`, fold.rs:1958) and whole editions (`fold::move_edition`, fold.rs:2279; `joins::move_left_behind`, derive/joins.rs:759) move; nothing moves part of an edition (O801) | Tasks 1, 3, 4 |
| §7 a position past the chapters a new volume collected counts that volume read | nothing marks a volume read (O810's Mark as read is not built) | Tasks 2, 5 |
| §7 a place inside a collected chapter reaches the volume's own page by ⇄ | needs the alignment 5e's placement stores (design §4, "Into a volume") | 5e |
| §7 anchors are never rewritten | `state::` resolves anchors on every read (state.rs:595-660) | kept: `follow` writes `work_id` and `slot`, never an `at_` column |

## Decisions this plan makes (read before Task 1)

1. **What moves.** A position or a note on a chapter edition moves when its own edition no longer holds its page and, among the editions this derive wrote on other works under the same key, exactly one holds it as a member or, where none does, exactly one holds it among the copies it does not show (`state::copies_aside`, state.rs:711). A member wins over a copy aside because it shows the page itself, while a copy aside only stands for it (spec §7: "the same page of the same file"). It lands with its anchor untouched and the slot `state::` would answer for it there: a position's by `resolve_position`'s rule or `onto_the_shown_copy`'s page; a note's where its page and half are a member's, or at the shown copy's page, where it reads stale until its file shows, as a whole fold already places one (`an_entry_whose_chapters_all_join_one_volume_folds_into_it_with_its_readers_rows`, chapter_tests.rs:1631). Open question 3 asks Davey to confirm the note case.
2. **What waits** (design §7: "a row that cannot move waits on its old work"): a row naming no page, a row no written edition holds, a row two editions hold as members (or, where no member holds it, two hold among their copies aside), a position whose reader already holds one on the target edition, and a note whose id the reader already holds on the target work. Nothing is overwritten, re-keyed or dropped: the O78 drop of an identical note copy is a fold's, not this move's. A waiting row stays exactly as it was and is counted in `DeriveReport::waiting_rows` on each derive that finds it.
3. **A row that names no page** (O243's "A fix must ... decide"): it waits. A row with no anchor names no file, so nothing says which work its page went to; a per-row move never carries one as its number. A whole fold still carries one as its number, as it does today.
4. **Ground truth, spread flags and alignment spans do not follow a row.** `truth_member` is provenance for a whole edition's list (`001_initial.sql:295-320`), so moving one page's boxes would assert archives they were never drawn against; a spread flag and an alignment span number slots of their own edition. They stay on their work and key. Where Task 4 retires a chapter edition, its flags and a solver's alignments go as `retire` takes them today, counted in `discarded_rows` (derive.rs:4455). O243 keeps this limit.
5. **Chapter material only.** The move and the retirement act on editions whose members are chapters (`member.copy_chapter = 1`, written by derive for every member of an edition holding one, browse.rs:630). Volume works keep the 2026-11-04 ruling on O243 (both works stand) and the copies design's call that a mover's old work keeps its readers' rows (copies design §4).
6. **Read through.** Comparing in the source edition's page order as it stood before the derive wrote, a position counts a volume read when every page of that edition the volume now holds under the same key lies before the position's page, and the position's own page is not one of them (page, not file: pack cuts B's pieces are parts of one file). The mark is a position at the last slot of that volume's edition under that key the reader can see, with comic end evidence, dated with the entry position's `updated`, so a volume read last year does not jump to the top of Continue. A reader who already holds a position on that edition keeps it untouched. Under a grant that sees no page of it, or where a visible member is not paged, nothing is written.
7. **Continue's next item** (Task 6): the series' chapter entry is next when no volume lies above the furthest-read volume, the reader holds no position on the entry, and it exists for the account. Its hand number places it nowhere (5c-1's ruling). It sorts by the later of its newest file's arrival (`scan_entry.first_seen`, read through `browse::MEMBER_SCAN`, browse.rs:896) and the series' last read. Open question 1 asks Davey whether a positioned entry should instead count as the series' furthest item, as §8's words could be read.
8. **A grown work comes back** (Task 7): a positioned work whose newest position carries end evidence that no longer proves its end sorts by the later of its last read and the arrival of the newest file in that position's edition the account sees. A work being read with no end evidence keeps its read time.

## How pack cuts B calls this (no code in 5d)

- On a cut: `follow::follow(conn, (uncut, key), &pieces, How::Copy)` puts each place and note on the piece holding its page and leaves the uncut book's rows waiting there (pack §7). For each position on the uncut book, `follow::read_through(&uncut_edition, &at, |page| piece_holds(page))`, then `follow::mark_read(conn, user, piece, key, &updated)`.
- On an un-cut: `follow::follow(conn, (piece, key), &[uncut], How::Move)` for each piece; a collision with the waiting row leaves the piece's row waiting on the piece (pack §7: both kept), so B must not delete a piece's work while a row waits on it.
- `follow` finds a page through `Edition::slot_of` (taiyaku-core sidecar.rs:313); B makes a piece's part-of-file member answer it for the pack pages it holds.

## Global Constraints

- **No migration.** Main ends at 044; O836 adds none; 5d needs none. If a task finds it needs one, it stops and reports: the number is claimed from the coordinator as "045".
- **No progress or note row is deleted** by any 5d path (design §7, pack §7): `rg -n "DELETE FROM (progress|note)" crates/taiyaku-library/src/follow.rs crates/taiyaku-library/src/derive/reading.rs` answers nothing.
- **Anchors are never rewritten** (design §7; copies design §6): no 5d statement changes an existing row's `at_sha256`, `at_nth`, `at_page` or `at_half`; only `mark_read`'s new row gets them, from `state::`.
- `completed_at` and `read_count` keep the schema's meaning (design §8; schema 001:205-209); 5d writes neither except as a moved row carries them.
- Clippy pedantic blocks on `--lib --bins` (#403); `#[expect(...)]` with a reason where a lint must yield.
- A code comment says why (AGENTS.md); history, measurements and the PR's story go to `docs/notes.md`.
- Every test that names a defect is watched failing with that defect applied by hand, the red run's failing assertion recorded in EV; booleans and orderings are mutated both ways; assertions are per element (a whole-row or whole-list equality, never a count alone).
- Fixtures place the right and the wrong answer on different pages: a moved row's destination slot differs from its stored slot, and read-through fixtures hold positions both before and after the collected chapters. Scoped exception (pre-flight 2026-12-12): Task 4's flips of :3312, :3519 and :3067 keep `hub_directory_in_source`'s `en` = [c001, c002] on both works, so a moved row keeps its slot there; their right and wrong answers differ by work (spec "Checks": "a position left on the old work"), and Task 1 pins the slot computation. The shared helper is not changed.
- Scan report copy is the owner's (5c-1 rulings): Task 8 uses the labels Davey approves (open question 2).

## Closed decisions this plan keeps

Grepped the 394 closed rows of `docs/status.md` and the design for Continue, finished, position, progress, place, read through, mark read, next volume and fold (hits in `/home/davey/.local/state/agents/taiyaku/content-chapters-5d/planning/preflight-closed-rows.json`).

- **O121, O240, O244:** a row moves as the page and half it names, never as its number; `state::` writes anchors and resolves them on read. Decision 1 keeps both.
- **O78:** a note id is never re-keyed; differing copies refuse a fold. Decision 2 goes further for a per-row move: an id clash waits, identical or not.
- **O809 and the Continue post-review amendment (2026-12-07):** finished is derived from the newest position and its current evidence; a next item has no position of its own and opens in the hub (O811 stays open); it sorts by the later of its arrival and the series' last read, merged before the cap; Mark as read must establish a verified end under the reader's grant, which `mark_read` does.
- **5c-1 (docs/notes.md "Content matching PR 5c-1", 2026-12-09):** competing progress is never collapsed into a volume (`competing_progress_stays_on_both_works_when_an_entry_empties_into_a_volume`, chapter_tests.rs:1718, stays green); a hand volume number never makes the entry a volume for the next-volume choice or the furthest-read comparison (`a_hand_numbered_chapter_entry_dates_the_series_without_becoming_furthest_read` stays green; Task 6 rewrites `an_unread_hand_numbered_chapter_entry_is_not_a_next_volume` so it still pins that the number places nothing); the entry lists last.
- **O243, 2026-11-04:** both works stand in shapes (a) to (c) for volume material. Decision 5.
- **Copies design §4:** a content join's old work keeps its readers' rows. Decision 5.
- **O815:** removing a card from Continue is undesigned; 5d adds the entry and the grown entry as cards and no remove action.

## Where 5d meets O836

`git diff --stat 838f2316...o836-chapter-in-title` (branch head 0aead0d3 when this was planned; the brief named 5162e71a) touches `derive.rs` (`classify`, :2614-2619), `derive/chapter_tests.rs` (adds tests after :1598), `chapter_entry.rs` (`place_in`), `rules.rs`, `naming.rs`, `chapter_name.rs`, `status.md`, `notes.md` and the chapters design (+2 lines). 5d edits `derive.rs` elsewhere (the tail near :1164-1189, `retire`, `may_retire`, before `pending` at :975, `DeriveReport`), edits existing tests in `chapter_tests.rs` (Tasks 3, 4 and 5 name them) and makes some of its helpers `pub(super)`, and does not call `chapter_entry::place_of`. New derive tests go in `derive/reading/tests.rs` so neither branch appends to the other's file. Tasks 1 and 2 run on 838f2316 before O836 merges: they touch `follow.rs`, `follow/tests.rs`, `lib.rs`, `fold.rs` and `state.rs`, none of which O836 does. Task 3 starts with the rebase onto O836's squash (its Step 0, with the line shifts). Tasks 6 and 7 touch no file O836 does either, so the controller may run them before Task 3.

## Review Focus

1. A reader holding places on both the entry and the volume under one key, both mid-way: neither is lost or overwritten; the entry's waits and is counted (Task 3, competing-progress test with a note added).
2. One chapter's bytes in two series under one key: the row waits rather than jumping to a series it was not read in (Task 1, `a_row_two_editions_hold_waits`).
3. A grant that hides the volume's chapter edition, or part of it, when it is marked read: no mark where the reader sees no page; the mark at the last page they see otherwise (Task 2).
4. A derive run twice: the second moves, marks and writes nothing, and reports the same waiting rows, including a row left waiting on a retired chapter edition's key (Tasks 3, 4 and 5).
5. A note id the reader already holds on the target (a copied notes sidecar): both notes kept, nothing re-keyed or dropped (Task 1).

---

### Task 1: `follow::follow`

**Files:**
- Create: `crates/taiyaku-library/src/follow.rs`, `crates/taiyaku-library/src/follow/tests.rs`
- Modify: `crates/taiyaku-library/src/lib.rs` (`mod follow;` beside `mod fold;`, :32); `crates/taiyaku-library/src/fold.rs` (`keep_position_end_identity`, :2493, becomes `pub(crate)` and is reused, not copied); `crates/taiyaku-library/src/state.rs` (`resolve_position`, `resolve_note`, `copies_aside`, `onto_the_shown_copy` are already `pub(crate)`; widen nothing else. `past_spares`' doc says "no note comes here, as a note never moves off its page" (:655): amend it to say a followed note stands stale at the shown copy's page until its file shows (Decision 1))

**Interfaces:**
- Produces, in `follow`:
  - `pub(crate) struct Onto { pub work_id: i64, pub key: String }`
  - `pub(crate) enum How { Move, Copy }`: `Move` is for a page that left `from` (a row whose page `from` still holds stays and is not reported); `Copy` is for a page `from` keeps while another work shows it (every row whose page an `Onto` holds is copied, the source untouched).
  - `pub(crate) enum Row { Position { user_id: i64 }, Note { user_id: i64, id: String } }`
  - `pub(crate) enum Why { NamesNoPage, NoHolder, SeveralHolders, PositionHeld, NoteIdHeld }`
  - `pub(crate) struct Waiting { pub row: Row, pub why: Why }`
  - `pub(crate) struct Followed { pub positions: usize, pub notes: usize, pub waiting: Vec<Waiting> }` (`Default`). `Followed`, `Waiting`, `Row` and `Why` derive `Debug` and `PartialEq`, as the tests compare them.
  - `pub(crate) fn follow(conn: &Connection, from: (i64, &str), onto: &[Onto], how: How) -> Result<Followed, String>`: one transaction (`crate::Nested`, as `fold::move_edition` opens one); each row of `from` that names a page goes to the one `Onto` whose layout (`project::layout`) holds it, preferring a member over a copy aside; ties between two `Onto` of one kind wait (Decisions 1-2). Under `Move` a row naming no page is reported waiting only where `from` holds no edition. After a position lands, `fold::keep_position_end_identity` runs on its target edition.

- [ ] **Step 1: Write the failing tests** in `follow/tests.rs`. Fixture: work S, edition `raw` = [x (3 pages), y (2 pages)]; work T, edition `raw` = [w (4 pages), y (2 pages)]; so y's page 1 is slot 4 on S and slot 5 on T. Work U, edition `raw` = [v (4 pages)] with y as a spare (`pages_before` 2), built by SQL as browse tests build members. Rows are written with `state::put_progress` / `put_notes` so their anchors are real, then S's y member is deleted where a test needs the page gone.
  - `a_position_follows_its_page_to_the_work_holding_its_file`: `Move`, S holds [x] only; the row is on (T, raw) at slot 5, every column but `work_id` and `slot` equal to the row before (read with `SELECT *`), none on S; `Followed { positions: 1, notes: 0, waiting: [] }`.
  - `a_note_follows_its_page_and_half`: a note with a region, a colour and `at_half` = right on a spread-free page: on T at slot 5, every other column equal.
  - `a_row_whose_page_its_edition_still_holds_stays`: `Move` with y still on S: nothing written, nothing waiting.
  - `a_copy_leaves_the_source_row_waiting`: `Copy`: S's rows byte-identical, T holds copies at slot 5.
  - `a_row_naming_no_page_waits`: `at_*` NULL, S's edition deleted: `Waiting { why: NamesNoPage }`, row unchanged.
  - `a_row_no_edition_holds_waits` (`NoHolder`) and `a_row_two_editions_hold_waits` (T and a second work T2 both hold y as members: `SeveralHolders`).
  - `a_member_is_preferred_over_a_copy_aside`: `Move` with `onto` = [U, T], the copy-aside holder first: the row is on T at slot 5, nothing on U.
  - `a_position_the_reader_holds_on_the_target_waits`: run twice, once with S's row newer and once older: both rows byte-identical after, `PositionHeld`.
  - `a_note_id_the_reader_holds_on_the_target_waits`: identical copies and differing copies: both kept, `NoteIdHeld`.
  - `a_position_on_a_spare_opens_its_page_of_the_shown_copy`: onto U: slot 3 (v's page 3 = `pages_before` 2 + page 1), anchor still y's; `state::progress(U)` answers slot 3.
  - `a_note_on_a_spare_lands_stale_at_the_shown_copys_page`: onto U: slot 3; `state::notes(U)` marks it stale.
  - `end_evidence_stays_only_where_it_names_the_targets_end`: a position with comic end evidence on y's last page: kept onto an edition ending at y, cleared onto T2 = [y, z].
  - `another_readers_rows_are_untouched`.
- [ ] **Step 2: Run them; all fail** (`follow` does not exist). `cargo test -p taiyaku-library follow:: -- --test-threads=8 >| EV/task1-red.log`.
- [ ] **Step 3: Implement `follow`** to the Interfaces above.
- [ ] **Step 4: Run green**, then the whole crate: `cargo test -p taiyaku-library -- --test-threads=8 >| EV/task1-crate.log`; read its `test result:` lines.
- [ ] **Step 5: Watch each test fail against its defect**, one at a time, recording the failing assertion: the stored slot kept (`a_position_follows...`); the first of two holders taken; newer-wins on a held position, both orders; an identical note dropped; `Copy` deleting the source; a member not preferred over a spare (`a_member_is_preferred_over_a_copy_aside`); `keep_position_end_identity` skipped; `Move` moving a row its edition still holds. Revert each.
- [ ] **Step 6: Commit** `follow.rs`, `follow/tests.rs`, `lib.rs`, `fold.rs`, `state.rs`: "Move reader rows between works by the page they name".

### Task 2: `follow::read_through` and `follow::mark_read`

**Files:**
- Modify: `crates/taiyaku-library/src/follow.rs`, `crates/taiyaku-library/src/follow/tests.rs`

**Interfaces:**
- Consumes: `account::access_for` (account.rs:226), `finished::last_slots` (finished.rs:55), `state::put_progress_at_with_end` (state.rs:307), `EndObservation::Comic`.
- Produces:
  - `pub(crate) fn read_through(source: &Edition, at: &MemberPage, in_piece: impl Fn(&MemberPage) -> bool) -> bool`: by page order (`Edition::locate`, `total_pages`), not slots; true when `source` holds `at`, holds at least one page `in_piece` names, and every such page lies strictly before `at`'s, so `at`'s own page is never one of them. Write that as the strict comparison, not as a second check: a separate inside check would make `<=` in place of `<`, and the check's own removal, equivalent mutants.
  - `pub(crate) enum Marked { Marked, Held, NoEnd }`
  - `pub(crate) fn mark_read(conn: &Connection, user_id: i64, work_id: i64, key: &str, updated: &str) -> Result<Marked, String>`: `Held` where the reader holds a position on (work, key), untouched; `NoEnd` where their grant sees no page of it or a visible member is not paged (`Format::PAGED`); otherwise a position at the last slot they see, its anchor that slot's page, comic end evidence on that anchor, `updated` as given.

- [ ] **Step 1: Write the failing tests.**
  - `read_through` over source [a (2), b (3), c (2)]: at c p0 with piece {a, b} true, {b} true, {a} true; at b p1 with {b} false (inside), {c} false (after), {a} true; at b p2 with {b} false (a chapter's last page is inside it: spec §7, pack §7 "wholly before"); at b p0 with {a} true; any `at` with {} false; an `at` the source does not hold false. Name: `a_position_reads_through_only_a_piece_wholly_before_it`.
  - `a_marked_volume_is_finished_and_dated_when_read`: two-member paged edition; `Marked`; the row's slot is the last, `end_observation` names its page, `updated` is the given time, and `browse::home` lists the work in `read`, not `continuing`.
  - `a_held_position_is_never_overwritten`: `Held`; the row byte-identical.
  - `a_narrowed_grant_marks_the_last_page_it_sees`: an edition across two roots, a grant of the first: the mark sits on the first root's last page, and `home` under that grant lists it read.
  - `nothing_is_marked_where_the_grant_sees_no_page_or_a_member_is_not_paged`: `NoEnd` both ways; no row written.
- [ ] **Step 2: Run them red** (`EV/task2-red.log`).
- [ ] **Step 3: Implement both.**
- [ ] **Step 4: Run green, then the crate** (`EV/task2-crate.log`).
- [ ] **Step 5: Watch them fail against:** `<=` in place of the strict `<` (the b p2 case) and the comparison reversed; "any" for "every"; `updated` replaced by now; `Held` ignored (upsert); the whole edition's end used in place of the grant's. The inside clause has no mutant of its own: strict "before" implies it, so record it in EV as equivalent, not as a survivor.
- [ ] **Step 6: Commit:** "Read a piece through, and mark a volume read with its end".

### Task 3: Derive follows the rows a chapter left behind

**Files:**
- Create: `crates/taiyaku-library/src/derive/reading.rs`, `crates/taiyaku-library/src/derive/reading/tests.rs`
- Modify: `crates/taiyaku-library/src/derive.rs`: `mod reading;` beside `mod joins;` (:6367); the snapshot just before `let mut pending` (:975), only in `Mode::Full`; the call after the `for (work, keys) in &retired` corrections (:1175-1187) and before `joins::write_alignments` (:1189); `DeriveReport` gains `waiting_rows: usize` and the docs of `moved_positions` (:400) and `moved_notes` (:430) name the per-row follow. `crates/taiyaku-library/src/derive/chapter_tests.rs`: helpers the new tests use become `pub(super)`; tests below. `crates/taiyaku-serve/src/config_api.rs` (`derive_report_json`, :1549, destructured with no `..`) and its tests; `crates/taiyaku-cli/src/library.rs` (`derive_summary`, :974) and `library/tests.rs`.

**Interfaces:**
- Consumes: `follow::follow`, `How::Move`.
- Produces, in `derive::reading`:
  - `pub(super) struct Before`: per (work id, key), the edition as it stood (members' digest, pages, `root_id`, path, in ordinal order) and the positions on it (`user_id`, anchor, `updated`). It holds every edition with a chapter member (`copy_chapter = 1`) on which a progress or note row stands, and every (work, key) on which a row stands and the work holds no edition, where the row's anchor names a digest some chapter member holds (`copy_chapter = 1`): an emptied entry's key, and a volume's key whose chapter edition Task 4 retired while a row waited on it. So a waiting row is found and counted again on every derive (Decision 2), and the scope stays chapters only (Decision 5).
  - `pub(super) fn before(conn: &Connection) -> Result<Before, String>`: two statements however many works (O85's habit).
  - `pub(super) fn follow_chapters(conn: &Connection, before: &Before, written_editions: &BTreeSet<(i64, String)>, report: &mut DeriveReport) -> Result<(), String>`: for each (work, key) of `before`, `follow` with `Onto` = every edition in `written_editions` under that key on another work holding one of the digests its rows name; adds to `moved_positions`, `moved_notes`, `waiting_rows`.

- [ ] **Step 0: Rebase onto O836's squash.** Tasks 1 and 2 ran on 838f2316; O836 merges before this task starts. The controller gives the squash SHA. `git -C <worktree> fetch origin && git -C <worktree> rebase origin/main`; `git -C <worktree> merge-base --is-ancestor <squash> HEAD` exits 0; Tasks 1-2's tests run green on the rebased tree (`cargo test -p taiyaku-library follow:: -- --test-threads=8 >| EV/task3-rebase.log`). Record the new BASE in the ledger. O836 adds 10 lines to `derive.rs` inside `classify` (:2614-2619) and 123 to `chapter_tests.rs` after :1598; at its branch head 0aead0d3 the citations of Tasks 3-5 move as below. Confirm each with `rg -n` on the rebased tree, as the squash may differ from that head.

  | File | Unmoved | Moved |
  | --- | --- | --- |
  | `derive.rs` (+10) | `moved_positions` :400, `moved_notes` :430, `let mut pending` :975, the retired loop :1175-1187, `write_alignments` :1189 | `spare_paths` :4218→:4228, its writer :4243→:4253; `retire` :4268→:4278 (member query :4285-4290→:4295-4300, written-edition skip :4313→:4323); `spare_paths`' readers :4366→:4376, :4389→:4399, :4567→:4577, :4600→:4610; `left` :4382→:4392; `hubs` :4436-4462→:4446-4472 (`discarded_rows` :4455→:4465); `may_retire` :4595→:4605 (doc :4593-4594→:4603-4604); `mod joins;` :6367→:6377 |
  | `chapter_tests.rs` (+123) | `readers_rows` :816, `shelved_in` :1091, :1570 | :1631→:1754, :1718→:1841, :1806→:1929, :2282→:2405, :2402→:2525, :3067→:3190, :3232→:3355, :3250→:3373, :3312→:3435, :3519→:3642 |
- [ ] **Step 1: Write the failing tests** (in `derive/reading/tests.rs` unless named in `chapter_tests.rs`).
  - In `chapter_tests.rs`, `an_entry_whose_chapters_all_join_their_volumes_leaves_the_series_page_and_keeps_its_readers_rows` (:1806) becomes `..._leaves_the_series_page_and_its_readers_rows_follow_their_pages`: the place and note on c180's page 1 are on volume 19, at the page of v19.cbz that page opens on (`readers_rows` = `[("note", v19, Some(("Series - v19.cbz", 1))), ("progress", v19, Some(("Series - v19.cbz", 1)))]`), anchors unchanged, `report.waiting_rows` 0. A second case puts the chapters under `en`: both rows on v19's `en` edition at `("Series - v19 c180.cbz", 1)`.
  - In `chapter_tests.rs`, `competing_progress_stays_on_both_works_when_an_entry_empties_into_a_volume` (:1718) keeps every assertion and adds a note on the entry: it follows to the volume; `report.waiting_rows` 1 (the position).
  - `a_rule_taking_some_chapters_to_another_series_takes_their_readers_rows`: A's entry [c001, c002, c003], c003 under `A/late/`, a rule giving `A/late/` to B; user 1 on c003 page 1, user 2 on c001 page 0: user 1's place on B's entry at c003 page 1, user 2's still on A at c001.
  - `a_move_taking_one_directory_of_an_entry_takes_its_readers_rows`: Source holds two directories of S under one key (`d/S/S - c001.cbz`, `e/S/S - c003.cbz`, both `shelved_in(.., None)`; `hub_directory_in_source`, chapter_tests.rs:3232, puts d under `en` and is Task 4's shape, not this one), e moved to Target (`moved_to_target`, :2402), so c003's pages stand at lower slots on Target's [c003] than behind c001 on Source: a place on c003 page 1 is on Target's entry at c003 page 1; one on c001 stays on Source's row.
  - Two cases built by SQL as Task 1's fixture is (S's members marked `copy_chapter = 1`), calling `before` and `follow_chapters` directly with `written_editions` given; the row on (S, `en`) names y's page, which S no longer holds:
    - `a_page_held_under_two_keys_follows_under_its_own`: T holds y as a member under `raw` and under `en`, both written: the row is on (T, `en`).
    - `an_edition_derive_did_not_write_is_no_holder`: T holds y under `en`, written; a third work T3 holds y under `en` in an edition not in `written_editions`: the row is on (T, `en`).
  - `a_second_derive_follows_nothing`: after the first case, a second derive leaves `progress` and `note` byte-identical, `moved_positions` and `moved_notes` 0, `waiting_rows` as before.
  - serve: `derive_report_json` carries `waiting_rows`; CLI: the summary names waiting rows where there are any (the test beside `derive_summary`'s others).
- [ ] **Step 2: Run red** (`EV/task3-red.log`): `cargo test -p taiyaku-library derive:: -- --test-threads=8`, plus the serve and cli tests named.
- [ ] **Step 3: Implement** `Before`, `before`, `follow_chapters`, the two calls in `derive_in`, the report field, its JSON and its CLI clause.
- [ ] **Step 4: Run green**, then `cargo test --workspace -- --test-threads=8 >| EV/task3-ws.log`.
- [ ] **Step 5: Watch them fail against:** the follow call removed; the key ignored when choosing `Onto` (`a_page_held_under_two_keys_follows_under_its_own`); `written_editions` not required (`an_edition_derive_did_not_write_is_no_holder`); rows that still resolve moved; waiting counted as moved. The snapshot taken after the writes is Task 5's mutation: `follow` reads rows from the store, so Task 3's tests likely pass under it.
- [ ] **Step 6: Commit:** "Follow a moved chapter's readers' rows on derive".

### Task 4: Retire a chapter edition left standing (O243's shape (c), chapters)

**Files:**
- Modify: `crates/taiyaku-library/src/derive.rs`: `Wrote::spare_paths` (:4218) maps a path to (work, key), as `member_paths` does, so a spare's key can be checked; its writer (:4243), its readers (:4366, :4389, :4567, :4600) and `Wrote`'s doc follow. `retire` (:4268) reads `m.copy_chapter` in its member query and gains a `chapters_left` arm beside `left` (:4382): every member a chapter, each file a member this derive wrote on another work under the same key (`Wrote::member_paths`) or a spare it filed on another work under the same key (`Wrote::spare_paths`). `may_retire` (:4595) takes `written_editions` and also answers true where an edition this derive did not write holds a chapter member (`retire` skips written editions anyway, :4313). Not wherever any member is a chapter: that would run `retire`'s full member read (:4285-4290) on every derive of a library holding chapters, the read `may_retire` exists to spare (its doc, :4593-4594, which names the new case). `crates/taiyaku-library/src/derive/chapter_tests.rs`: the four tests below.

**Interfaces:**
- Consumes: Task 3's `follow_chapters`, which runs after `retire` and so takes the retired edition's rows.
- Produces: no new item; `retired_editions`, `kept_editions` and `discarded_rows` count as `retire` counts today, and a retired hub takes `hubs`' key as today (:4436-4462).

- [ ] **Step 1: Write the failing tests** (flip each in place, renaming off `_o243`):
  - `switching_matching_back_on_leaves_the_chapters_edition_on_its_volume_o243` (:2282) becomes `switching_matching_back_on_retires_the_chapters_edition_on_its_volume`: on derive 1 volume 18 holds `raw` alone (`held_files` without the two `Some(18.0)` chapter rows), `retired_editions` 1 and `kept_editions` 0; derives 2 and 3 retire nothing. A place on c171's page 1 on volume 18's `en` edition is on the entry's `en` edition at c171 page 1 after derive 1. This is the design's "a Split back" route until 5e builds Split. The fixture gains `en/Series/Series - c169.cbz` (no volume number, as c172), so c171's page 1 is slot 7 on the entry's `en` [c169, c170, c171, c172] against slot 4 on volume 18's `en` [c170, c171]; the `held_files` expectations gain its row. A second case also places the reader on the entry's `en` before the switch: the volume's row waits (`PositionHeld`) on volume 18 under `en`, which holds no edition after derive 1, byte-identical throughout, and `waiting_rows` is 1 on derive 1 and again on derive 2 (Task 3's `Before` finds it again).
  - `a_move_under_another_edition_key_leaves_the_departed_key_stale_o243` (:3312), `a_link_under_another_edition_key_leaves_the_departed_key_stale_o243` (:3519), `a_spanning_entry_under_two_edition_keys_leaves_the_departed_key_stale_o243` (:3067): Source's row holds `raw` alone, its hub `raw`; `kept_editions` 0; Target's grant lists only Target's entry; a place on a departed chapter is on Target's entry at its page. These three keep `hub_directory_in_source`'s `en` = [c001, c002] on both works, so the moved place keeps its slot: the scoped exception in Global Constraints (the right and wrong answers differ by work).
  - Guard, unchanged and named in the step's log: `removing_the_directory_of_one_of_two_editions_keeps_its_stale_edition_beside_the_copys_work` (derive/tests.rs:10417, O243's volume shape (c)) stays green.
  - Run `a_moved_directory_holding_the_hub_edition_leaves_the_row_to_its_library` (:3250), whose fixture leaves d's `en` edition as Source's hub: if it pins that edition, update it to Source's `raw` hub and say so in the report.
- [ ] **Step 2: Run red** (`EV/task4-red.log`).
- [ ] **Step 3: Implement** the arm and `may_retire`'s answer.
- [ ] **Step 4: Run green, then the workspace** (`EV/task4-ws.log`).
- [ ] **Step 5: Watch them fail against:** the `copy_chapter` condition dropped (the volume guard goes red); the same-key condition dropped; `may_retire` unchanged (the toggle test stays stale); "every member" relaxed to "any".
- [ ] **Step 6: Commit:** "Retire a chapter edition whose files another work holds".

### Task 5: Volumes read through count as read

This task's marks turn Task 3's flipped :1806 test red: in both of its cases user 1's place at c180 page 1 lies past c170, which volume 18 collects under the same key, so v18 is marked read. Step 1 extends that test, which also pins §7's second bullet at derive level.

**Files:**
- Modify: `crates/taiyaku-library/src/derive/reading.rs` and `reading/tests.rs`; `derive.rs` (the call after `follow_chapters`; `DeriveReport` gains `read_through: usize`); `config_api.rs` and its tests; `taiyaku-cli/src/library.rs` and its tests; `crates/taiyaku-library/src/derive/chapter_tests.rs` (Task 3's flipped :1806 test).

**Interfaces:**
- Consumes: `Before`, `follow::read_through`, `follow::mark_read`.
- Produces: `pub(super) fn read_through_volumes(conn: &Connection, before: &Before, wrote: &Wrote, report: &mut DeriveReport) -> Result<(), String>`: for each chapter-entry edition (S, K) of `before`, the volumes (works with `chapter_entry = 0`) this derive wrote a file of it to under K (`Wrote::member_paths`, `Wrote::spare_paths`, each naming its key since Task 4); for each position `before` holds on (S, K), each such volume `read_through` names gets `mark_read(user, volume, K, &position.updated)`; `Marked` adds to `read_through`.

- [ ] **Step 1: Write the failing tests** (`reading/tests.rs`). Fixture, matching off: `en/Series/` holds `Series - c160.cbz`, `Series - v18 c170.cbz`, `Series - v19 c180.cbz`, `Series - c200.cbz` (2 pages each) and `raw/Series/` holds nothing at first, so every chapter is in the entry; positions are put; then `raw/Series/Series - v18.cbz` and `Series - v19.cbz` (4 pages) arrive and a scan and derive run. Each test builds the fixture afresh and places only its own reader, so its `report.read_through` counts that reader's marks alone.
  - `a_position_past_the_chapters_a_volume_collected_counts_that_volume_read`: user 1 at c200 page 1: (v18, `en`) and (v19, `en`) hold a position at their last slot with end evidence and user 1's entry `updated`; `home` lists both in `read`; user 1's entry row unchanged; `report.read_through` 2.
  - `a_position_inside_a_collected_chapter_counts_only_the_volumes_before_it`: user 2 at c180 page 0: the place follows to (v19, `en`) at c180 page 0; v18 counted read; v19 not in `read`.
  - `a_position_before_the_collected_chapters_counts_nothing`: user 3 at c160 page 1: no row on either volume.
  - `a_position_the_reader_holds_on_the_volume_is_kept`: not on the shared fixture, which has no volume 18 work before v18.cbz arrives. Built as `competing_progress_stays_on_both_works_when_an_entry_empties_into_a_volume` (chapter_tests.rs:1718) builds its own: the four chapters and both volume files under `raw`, matching on, so the chapters are in the entry; user 4 placed on (v18, `raw`) mid-way and on the entry at c200 page 1; then matching off and a derive, which makes the chapters spares of the volume files: user 4's (v18, `raw`) row byte-identical after; v19 marked on `raw` at v19.cbz's last page.
  - `a_second_derive_marks_nothing`: `progress` byte-identical, `read_through` 0.
  - In `chapter_tests.rs`, Task 3's flipped :1806 test: both cases' expected `readers_rows` gain v18's mark, the `raw` case `("progress", v18, Some(("Series - v18.cbz", 3)))` and the `en` case `("progress", v18, Some(("Series - v18 c170.cbz", 1)))`.
  - serve and CLI: `read_through` in the JSON and the summary.
- [ ] **Step 2: Run red** (`EV/task5-red.log`).
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run green, then the workspace** (`EV/task5-ws.log`).
- [ ] **Step 5: Watch them fail against:** an entry counted as a volume; the key ignored; the position's `updated` replaced by now; "inside" counted as through; the comparison flipped both ways; the snapshot taken after the writes (these tests and Task 4's :2282 flip go red).
- [ ] **Step 6: Commit:** "Count a volume read when its chapters were read past".

### Task 6: Continue offers the chapter entry after the last volume

**Files:**
- Modify: `crates/taiyaku-library/src/next_volume.rs` (module doc :1-20; `first_above` :154-205; new `arrived`); `next_volume/tests.rs`; `browse/tests.rs` (one `home` test).

**Interfaces:**
- Consumes: `browse::MEMBER_SCAN` (browse.rs:896), `browse::root_clause` (:328), `finished::Newest`.
- Produces:
  - `pub(crate) fn arrived(conn: &Connection, account: &Access, asked: &[(i64, Option<String>)]) -> Result<HashMap<i64, String>, String>`: per work, the newest `datetime(se.first_seen)` among the members `account` sees, in the named edition where one is named, else in any; one statement however many works.
  - `first_above` takes `newest` too; a series' chapter entry is its next when no volume above qualifies, the reader holds no position on it, and it exists for the account; `since` is the later of `arrived` and the series' newest read.

- [ ] **Step 1: Write the failing tests** (`next_volume/tests.rs`, the `shelf` fixture; `first_seen` set by SQL as `fingerprints/tests.rs:314` does).
  - `after_the_last_volume_finished_the_chapter_entry_is_next`: shelf [1, 2] and an entry; 2 finished at T1; the entry's newest file first seen at T2 > T1: `[next(entry, T2)]`; with T2 < T1: `[next(entry, T1)]`.
  - `a_volume_above_comes_before_the_entry`: 1 finished, 2 unread: `[next(2, ..)]`.
  - `an_entry_holding_a_position_is_never_next`: 2 finished; the entry finished, then mid-way: nothing either way.
  - `an_unread_hand_numbered_chapter_entry_is_not_a_next_volume` is replaced by `a_hand_numbered_entry_is_next_only_by_its_place`: shelf [1, 3, 4→entry numbered 2], 1 finished: next is 3; shelf [1, 3→entry numbered 2], 1 finished: next is the entry.
  - `an_entry_the_grant_hides_is_not_next`, and `a_file_the_grant_hides_does_not_date_the_entry`.
  - In `browse/tests.rs`: `home_lists_the_next_entry_by_its_arrival_before_the_cap`.
- [ ] **Step 2: Run red** (`EV/task6-red.log`).
- [ ] **Step 3: Implement**; update the module doc's "A chapter entry ... dates its series without being eligible as its furthest read or next volume".
- [ ] **Step 4: Run green**; `home_costs_the_same_number_of_statements_however_many_works_it_lists` (browse/tests.rs:4959) stays green; then the crate (`EV/task6-crate.log`).
- [ ] **Step 5: Watch them fail against:** the position check dropped (a finished entry offered); `min` in place of `max` in `arrived`; the grant clause dropped; the entry allowed ahead of a volume above; the hand number read as a volume.
- [ ] **Step 6: Commit:** "Offer the chapter entry after the last volume".

### Task 7: A work grown past a finished reader comes back

**Files:**
- Modify: `crates/taiyaku-library/src/browse.rs` (`home` :1641-1695, `with_next_volumes` :1703-1746, the `home` doc :1609-1640); `browse/tests.rs`; `crates/taiyaku-library/src/finished.rs` (`Newest`'s `end`, :266, is private: add a `pub(crate)` accessor rather than widen the field).

**Interfaces:**
- Consumes: `next_volume::arrived`, `finished::newest_positions` (with the new `Newest` end accessor), `finished::finished`.
- Produces: in `home`, the works whose newest position has `end` and is not in `done`, each with its edition, read through `arrived`; `with_next_volumes` sorts such a card by the later of its `read_at` and its arrival.

- [ ] **Step 1: Write the failing tests** (`browse/tests.rs`), on a real tree scanned and derived:
  - `an_entry_grown_past_a_finished_reader_comes_back_first`: an entry [c001, c002] finished at T1 (comic end evidence on c002's last page), another work read at T2; c003 arrives (first seen T3 > T2), scan and derive: `continuing` = [entry, other], `read` without the entry. With T3 < T2: [other, entry].
  - `a_work_read_without_evidence_keeps_its_read_time_when_it_grows`: the same entry at c001 page 0, no end evidence: [other, entry] whatever T3.
  - `an_end_the_grant_no_longer_shows_keeps_its_read_time`: stale evidence with no newer file: sorts by T1.
  - `a_grown_entry_takes_a_place_under_the_cap`: twenty-one continuing works, the grown entry newest by arrival: listed first, the oldest read dropped.
- [ ] **Step 2: Run red** (`EV/task7-red.log`).
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run green**; the O85 `home` test stays green; then the crate.
- [ ] **Step 5: Watch them fail against:** arrival applied to every continuing work; the edition ignored (any key's file dates it); `max` replaced by the arrival alone.
- [ ] **Step 6: Commit:** "Bring back a work that grew past a finished reader".

### Task 8: The scan report shows waiting rows and volumes counted read

Davey took the recommended labels (open question 2, 2026-12-12).

**Files:**
- Modify: `web/src/config.ts` (`Derived`: `waiting_rows`, `read_through`), `web/src/ScanReport.tsx` (two `Count` rows after "Notes moved"), `web/tests/support/derive.ts`, `web/tests/ScanReport.test.tsx`.

- [ ] **Step 1: Write the failing tests:** each row renders with its count and Davey's label, and is absent at 0 as the neighbouring `Count` rows are.
- [ ] **Step 2: Run red:** `./node_modules/.bin/vitest run --reporter=default tests/ScanReport.test.tsx` from `web/`.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run green, then the web gate** (`scripts/check-all.sh`'s web half, into `EV/task8-web.log`; quote its `all green` line).
- [ ] **Step 5: Watch them fail** with the two rows swapped and with one label altered.
- [ ] **Step 6: Commit:** "Show waiting rows and volumes counted read in the scan report".

### Task 9: Docs

**Files:**
- Modify: `docs/status.md`, `docs/notes.md`.

- [ ] **Step 1: Close O801** as a five-part edit (memory "Open items ritual"): row ticked, closed by this PR, saying what follows, what waits and why (decisions 1 to 4); the "N are now closed" sentence; "What remains"; the Rust test count (gated by `scripts/status-test-count.mjs`); the web counts measured with `vitest run --project node` and `--project jsdom`, not added up.
- [ ] **Step 2: Narrow O243**: shape (c) for chapter editions retires (Task 4); shapes (a), (b), (c) for volume material, the Tachidesk shape (a) and the measurement rows of decision 4 remain.
- [ ] **Step 3: One sentence each on O811 and O815**: the entry offered next, and a grown entry, are further Continue cards each covers.
- [ ] **Step 4: Open one row** (number from the coordinator): a derive cancelled between its writes and its tail marks no volume read for the chapters it moved, since the next derive's snapshot is taken after those writes. Head count word, "leaving N", row, bullet, "What remains".
- [ ] **Step 5: notes.md section** "Content matching PR 5d: reading (<date>)": the decisions above, what each flipped test now pins, pack cuts B's calls, and no measurement this plan has not run.
- [ ] **Step 6: Grep the bare O-numbers** (O801, O243, O811, O815, the new one) across `docs/` and `web/src/` and read every hit.
- [ ] **Step 7: Commit:** "Record 5d in the status and notes".

## After the tasks (the controller's)

1. Whole-branch review of BASE..HEAD, then a review of its fixes.
2. Mutation sweep on the branch diff under the flock (`flock /run/user/1000/taiyaku-mutants.lock`, after `pgrep -x cargo-mutants`), with the unviable count read.
3. Claim check of the status rows, notes and PR body; re-pass scoped to each correction commit.
4. The design's 5d browser checks (:799-801) on a scratch server (127.0.0.1:4399): matching off, a place on `Series - v18 c171.cbz` in the entry follows it into volume 18 when `Series - v18.cbz` arrives, and back to the entry when matching is switched on; an entry finished by a reader returns to Continue when a chapter is added and scanned; finishing a volume whose next is held shows the next in Continue (O809, again). Screens and steps to EV.
5. A real-material check on a copy of the test library (`/home/davey/temp/manga-test`, read-only mount; never write through a hard-linked copy) with matching off, a prediction written first: which places follow, which wait, which volumes count read.
6. Final gate at low load; quote the `all green` line.

## Open questions for Davey

Answered by Davey 2026-12-12 ~08:46Z: every recommendation below is taken.

1. **Is a positioned chapter entry the series' furthest item?** §8 says Continue offers "the next unfinished item after" the furthest item read; read literally, a reader who finished volume 1 and then reads the entry gets no volume 2 card. The plan keeps today's rule, pinned by 5c-1's `a_hand_numbered_chapter_entry_dates_the_series_without_becoming_furthest_read`: the entry dates the series but is never its furthest, and is offered next only after the last volume. Recommended: keep it, since a reader who skipped ahead still has volume 2 to read and O815 will let them dismiss the card.
2. **Scan report labels** for Task 8. Recommended: "Reading positions and notes left waiting" and "Volumes counted as read", beside the existing "Reading positions moved" and "Notes moved".
3. **A note on a chapter that becomes a spare of its volume** (matching off, the chapter under the volume file's own key). Recommended: it follows to the volume and shows stale at the volume's page, as a whole fold already does (decision 1), rather than waiting unseen on the emptied entry.
