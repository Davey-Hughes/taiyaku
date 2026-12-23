# Retire an edition whose files a derive filed under another key Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** When a rule, a directory's key or an accepted proposal moves every file of an edition to another key on the same work, the derive that does it drops the old edition, gives the work the new hub, and takes readers' places and notes along (closes O709).

**Architecture:** `derive::retire` already deletes editions a derive did not write, repairs `work.hub` and renames the hand document. It gains one more case, decided from `Wrote::member_paths` (path to the work and key this derive filed it under). In the same transaction as the delete, `follow::follow` carries the readers' rows to the new keys by the page they name. An edition holding anything set by hand stands, as today.

**Tech Stack:** Rust, SQLite (crate `taiyaku-library`); one string in `taiyaku-cli`; comments in `web/`; guides. No migration, no schema change, no new report field.

**Spec:** the decision of 2026-12-22, quoted here because it has no design document: when a rule or key change moves every file of an edition to another key on the same work, derive drops the old edition; its own PR, closing O709. The accepted cost was that positions and notes on the old key stop showing and stay in the store; this plan does better at no new machinery.

## The rule

An edition this derive did not write is retired when all of these hold:

1. At least one of its files was written by this derive as a member of **the same work** under another key.
2. Every other file was too, or is gone from the scan (`Scanned::gone`). A file under no directory, scanned and placed nowhere, or filed on another work keeps the edition.
3. Its work has no `taiyaku.json` (`work.sidecar_path IS NULL`): the document would bring the edition back on the next import.
4. It holds nothing set by hand (Task 2 lists the columns).

What follows from it:

| Case | Result |
| --- | --- |
| Files spread over two new keys | Retired; each row follows its own page |
| One file gone from disk, the rest under a new key | Retired |
| Every file gone (renamed and re-keyed in one scan) | Stands, as today |
| A file filed as a spare | The existing spare case decides, unchanged; rows wait on the old key |
| Directory paused, or not reached by this scan | Retired: a derive files the readings the store holds, whoever read them last |
| The old edition is the hub | `work.hub` becomes the key this derive hashed (`hubs`), by the code already there |
| Spread flags | Go with the edition; the new one has its own |
| Solver alignments naming the old key | Left waiting, as every retirement leaves them; nothing reads them |
| A row naming no page, or whose reader already has a place under the new key | Waits on the old key and shows again if the key returns |

## Global Constraints

- Work on branch `kept-edition-retire`. The PR title is a plain sentence ending `(closes O709)`.
- No migration. `DeriveReport` gains and loses no field, so the HTTP report, web types and iOS stay as they are.
- A hand-set value is never deleted or moved without the report saying so; here it is never deleted at all.
- Comments say why, with no history and no measurements (`node scripts/check-comments.mjs`, which also holds a comment budget per area). Cite O-numbers or a `docs/notes.md` section.
- Say "directory", never "folder". No home path or host in code, tests, docs or commit text.
- Every new test is watched failing against the defect it names, applied by hand.
- Run whole test projects, not named tests, before a commit: `cargo test -p taiyaku-library --lib -- --test-threads=8`.
- A store is only ever read through a copy.

## Review Focus

1. **A finished volume.** After a key change it must still be finished, with its read count, and undoing the key must bring the rows back. Test `a_finished_volume_stays_finished_and_undoing_the_key_takes_its_rows_back` (Task 2).
2. **A tab left open on the old key** saves its place there after the retirement. The save is kept and the place under the new key is not overwritten. Test `a_place_saved_under_a_retired_key_waits_beside_the_one_that_followed` (Task 2).
3. **Previewing a rule** runs a derive and rolls it back. It must retire nothing and move no row. Test `previewing_a_key_change_leaves_the_edition_and_its_rows` (Task 2).
4. **A hand value cleared later.** The edition stood because of it, so the next derive must retire it. Test `an_edition_holding_hand_work_stands_until_it_is_gone` (Task 2).
5. **An EPUB.** Its places name pages of a file as a comic's do and must follow too. Test `a_books_rows_follow_it_to_its_new_key` (Task 2).

---

### Task 1: Follow a note to another key of its own work

`follow::follow` was written for a page that changes works. For a note moving between two keys of one work, `already_held` asks whether the reader holds that note id on the target work, finds the note itself, and leaves it waiting.

**Files:**
- Modify: `crates/taiyaku-library/src/follow.rs` (`already_held`, about line 357, and its two callers; the module doc, lines 1-4)
- Test: `crates/taiyaku-library/src/follow/tests.rs`

**Interfaces:**
- Produces: `fn already_held(conn: &Connection, row: &Row, from_work: i64, onto: &Onto) -> Result<Option<Why>, String>`, answering `Ok(None)` for a `Row::Note` whose `onto.work_id == from_work`. `follow`'s signature is unchanged and now serves `onto` on the source's own work.

- [ ] **Step 1: Write the failing test** `a_row_follows_its_page_to_another_key_of_its_work`. Fixture: work S's edition `raw` holding y, with reader 1's place and note `01NOTE` on a page of y; then rename that edition's key to `en` with an `UPDATE`, so the rows' key names no edition and `en` holds the page. Call `follow(&conn, (S, "raw"), &[Onto { work_id: S, key: "en".into() }], How::Move)` and assert `Followed { positions: 1, notes: 1, waiting: vec![] }`, and that both rows are as before but for `edition = "en"`.
- [ ] **Step 2:** Run `cargo test -p taiyaku-library --lib follow:: -- --test-threads=8`. Expected: FAIL, `notes: 0` and one `Waiting` with `Why::NoteIdHeld`.
- [ ] **Step 3: Implement** the new parameter. The caller in `carry` passes `from_work`; the caller in the mark-read path (about line 506) passes `onto.work_id`. Say in the function's comment that a note's key is (reader, work, id), so on its own work the row it would find is itself. Widen the module doc's first sentence to "or to another key of the same work".
- [ ] **Step 4:** Run the same command. Expected: PASS, with every existing `follow` test unchanged, in particular `a_note_id_the_reader_holds_on_the_target_waits`, which pins `Why::NoteIdHeld` across works.
- [ ] **Step 5: Hand mutations.** Return `Ok(None)` for every note: `a_note_id_the_reader_holds_on_the_target_waits` must fail. Return it for none: the new test must fail.
- [ ] **Step 6: Commit** "Follow a note to another key of its own work".

### Task 2: Retire the edition

**Files:**
- Modify: `crates/taiyaku-library/src/derive.rs`: `retire` (4660-4912), `may_retire` (5020-5072), the doc of `copy_set_of` (5074-5078), and the `DeriveReport` field docs `kept_editions` (258-276), `moved_positions` (411), `moved_notes` (441), `waiting_rows` (465), `retired_editions` (656)
- Modify: `crates/taiyaku-library/src/import.rs`: the docs at 116-122, 515-526, 928-937 and the comment at 1054-1062
- Test: `crates/taiyaku-library/src/derive/rekey_tests.rs` (already in the worktree, uncommitted, with its `mod` line in `derive.rs`), `derive/tests.rs`, `derive/joins/tests.rs`

**Interfaces:**
- Consumes: `follow::follow` as Task 1 leaves it; `crate::fold::discarded`; `Scanned::gone`; `Wrote::member_paths`.
- Produces: `fn holds_hand_work(conn: &Connection, edition: i64, work: i64, key: &str) -> Result<bool, String>` in `derive.rs`; `fn may_retire(conn: &Connection, written_editions: &BTreeSet<(i64, String)>) -> Result<bool, String>`, true when the store holds any edition this derive did not write.

- [ ] **Step 1: Run the tests already written.** `cargo test -p taiyaku-library --lib rekey_tests -- --test-threads=8`. Expected on unchanged code: 4 pass (`an_edition_a_sidecar_names_stands`, `an_edition_with_a_file_placed_nowhere_stands`, `an_edition_with_a_file_still_under_its_key_is_rewritten_not_retired`, `previewing_a_key_change_leaves_the_edition_and_its_rows`) and 17 fail, each on an assertion showing the old key beside the new, none on a panic in the fixture. The table at the end of this task lists them.
- [ ] **Step 2: Implement `holds_hand_work`** as one `SELECT EXISTS` per source, joined by `OR`. True when any of these holds something:
  - `work.sidecar_path` of the work (rule 3 above, asked here so one call decides)
  - `edition.label_hand`, `language_hand`, `kind_hand`, `custom_cover_sha256`
  - a `credit` row on the edition; a `page_flag` of kind `credit`
  - a `member` of the edition with `chapter_declared` set and `chapter_source IS NOT 'filename'`
  - a `truth_page` or `book_pin` row on (work, key)
  - an `alignment` on the work naming the key at either end whose `by IS NOT 'solver'`, or holding a `run` with `by = 'hand'`
- [ ] **Step 3: Implement the case in `retire`**, beside `set_left`. While deciding, collect the set of (work, key) the edition's files went to; that set is what `follow` takes as `onto`. Ask `holds_hand_work` last, since it is the only part that queries. An edition that any existing case also takes keeps that case's behaviour, except that its rows follow when this case holds too.
- [ ] **Step 4: Inside the retirement's transaction**, for this case only: skip the `discarded_rows` count (nothing set by hand is taken, and the new edition has its own spreads); after the `DELETE`, call `follow(&tx, (work, &key), &onto, How::Move)`, which finds no source edition and so weighs every row; add its counts to `moved_positions` and `moved_notes`; add its waiting rows to `waiting_rows` only where the edition is not all chapters, because `reading::follow_chapters` runs later in the same derive and counts a chapter edition's.

  It must be the same transaction: a derive that died between the delete and the follow would leave a volume's rows on a key no later derive looks at.
- [ ] **Step 5: Simplify `may_retire`** to its new signature. Its other questions (a spare filed, a content move, a key shaped as a copy's, a work no group wrote, a chapter) all describe editions this derive did not write, which is now the whole question. Rewrite `copy_set_of`'s doc, which cites the removed `GLOB`.
- [ ] **Step 6: Update the tests that pinned the old outcome** (second table). Change only the expectation or fixture named there.
- [ ] **Step 7:** Run the whole library project. Expected: PASS.
- [ ] **Step 8: Hand mutations**, each applied alone, run, and reverted:

  | Mutation | Must fail |
  | --- | --- |
  | Accept a file filed on another work | `an_unaccepted_proposal_leaves_only_the_edition_whose_file_went_to_another_work` |
  | Ask that any file moved, not every one | `an_edition_with_a_file_placed_nowhere_stands` |
  | Drop "at least one moved" | `an_edition_whose_every_file_is_gone_stands` |
  | Drop each line of `holds_hand_work` in turn | the case of that name in `an_edition_holding_hand_work_stands_until_it_is_gone`; the sidecar line, `an_edition_a_sidecar_names_stands` |
  | Ask that all files went to one key | `an_edition_whose_files_go_to_two_keys_is_retired_and_each_row_follows_its_page` |
  | Do not accept a gone file | `an_edition_with_a_file_gone_from_disk_is_retired_once_the_rest_show_under_another_key` |
  | `may_retire` answers `false` | `a_directory_keyed_after_its_first_scan_shows_each_file_once` |
  | Do not call `follow` | `a_finished_volume_stays_finished_and_undoing_the_key_takes_its_rows_back` |
  | Count waiting rows for a chapter edition too | `a_place_naming_no_page_waits_and_is_counted_once` |
  | Count `discarded_rows` | `a_retired_editions_derived_values_are_not_counted_discarded` |

- [ ] **Step 9: Doc comments.** `kept_editions` now counts an edition a derive did not name because it holds hand work, its work has a `taiyaku.json`, or a file of it is placed nowhere, on another work, or gone with every other. `retired_editions` and `retire` gain this case and say its rows follow. `moved_positions`, `moved_notes` and `waiting_rows` say a row may follow to another key of its work. In `import.rs`, "a rule edit that renames an edition key leaves the old edition in place" is true of the import alone: say that `derive::retire` then drops it.
- [ ] **Step 10: Commit** "Retire an edition whose files a derive filed under another key".

**The tests in `rekey_tests.rs`**

| Test | Pins |
| --- | --- |
| `a_directory_keyed_after_its_first_scan_shows_each_file_once` | A directory's key, the hub, a place and a note, and a second derive that changes nothing |
| `a_rule_keying_a_directory_after_its_first_scan_shows_each_file_once` | A rule's key |
| `an_accepted_proposal_shows_each_file_once` | An accepted `edition-of` proposal |
| `an_unaccepted_proposal_leaves_only_the_edition_whose_file_went_to_another_work` | What O74 keeps |
| `an_edition_whose_files_go_to_two_keys_...`, `..._still_under_its_key_is_rewritten_not_retired`, `..._gone_from_disk_...`, `..._placed_nowhere_stands`, `an_edition_whose_every_file_is_gone_stands` | The edges of the condition |
| `a_paused_directorys_edition_is_retired_as_a_rule_keys_it` | A paused directory |
| `an_edition_a_sidecar_names_stands`, `an_edition_a_person_labelled_stands`, `an_edition_holding_hand_work_stands_until_it_is_gone` | Hand work |
| `a_books_rows_follow_it_to_its_new_key`, `a_place_already_held_under_the_new_key_stands_and_the_old_one_waits`, `a_place_naming_no_page_waits_and_is_counted_once`, `a_finished_volume_...`, `a_place_saved_under_a_retired_key_...` | Readers' rows |
| `a_chapter_entry_keyed_after_its_first_scan_shows_each_file_once` | A chapter entry kept whole |
| `a_retired_editions_derived_values_are_not_counted_discarded`, `previewing_a_key_change_leaves_the_edition_and_its_rows` | The report and the preview |

**Existing tests that change**

| Test | Change |
| --- | --- |
| `derive/tests.rs` 164 `editing_a_rule_re_derives_the_library_without_touching_the_filesystem` | Only the three `colour` editions stand |
| 216 `a_rule_edit_that_renames_an_edition_key_leaves_the_old_edition_standing_and_counts_it` | Retired 3, kept 0; rename to say it is retired |
| 14423 `taking_over_a_nested_directory_leaves_the_rows_an_in_root_rule_edit_leaves` | Kept (0, 0); rows on `en` |
| 19064 `a_rule_made_key_n_whose_file_shows_under_a_key_of_no_set_stands` | `raw-2` is retired; rename |
| 19979 `an_old_edition_holding_a_file_shown_beside_its_copy_stands` | The old `raw` is retired; rename |
| `derive/joins/tests.rs` 10179 `a_rule_renaming_the_key_of_a_joined_raw_retires_its_old_copy_edition_whichever_comes_first` | `ja` goes on the derive that applies the rule, with the switch off and in both orders with it on; the place and note on `ja` go to `raw`. The place on `ja-2` is past its file's last page, so it names no page and stays waiting, as today |
| `derive/tests.rs` 1522 and 1759, through the helper `a_kept_edition` (1696) | Fixture only: give the old edition a hand label first, so an edition is still kept |
| 18870 `a_fold_follows_the_spares_this_derive_wrote_not_a_kept_editions`, 19369 `a_paused_kept_edition_keeps_its_spares` | Fixture only: the same hand label |
| 19125 `retire_looks_only_where_a_copy_can_be`, 19179 `a_key_is_a_copys_own_only_where_may_retire_looks` | `may_retire`'s new contract: false with every edition written, true with one unwritten; keep 19179's assertions on `copy_set_of` |

These pin a kept edition and must pass **unchanged**: `a_book_a_rule_titles_apart_leaves_the_work_to_the_part_holding_its_hub` (O710), `removing_the_directory_of_one_of_two_editions_keeps_its_stale_edition_beside_the_copys_work` (O243 (c)), `removing_the_older_directory_of_a_split_volume_leaves_its_work_unfolded`, `an_edition_holding_any_file_that_is_no_spare_stands`, `a_stale_edition_on_a_written_work_is_not_evidence`, and `import/tests.rs` `a_rescan_that_no_longer_names_an_edition_leaves_it_standing`.

### Task 3: Chapter editions whose files went to several works

> **Do this task only if the owner has said yes to it.** The decision covers files that moved to another key "on the same work". A chapter entry's chapters can go to several works at once, some staying in the entry and some joining volumes, all under the new key. Without this task such an entry keeps showing its files twice.

**Files:**
- Modify: `crates/taiyaku-library/src/derive.rs` (`retire` and its doc)
- Test: `derive/rekey_tests.rs`, `derive/chapter_tests.rs` 4142-4215

**Interfaces:**
- Consumes: the case Task 2 added. For an edition whose every member is a chapter (`chapters` in `retire`), rule 1 becomes "written as a member of any work under any key". Volumes keep the same-work rule (the ruling of 2026-11-04, O243).

- [ ] **Step 1: Write the failing test** `a_chapter_edition_whose_files_went_to_two_works_under_a_new_key_is_retired`: `Foo/Foo c001` to `c003` (2 pages each), derived under no key; a place at slot 3 (c002) and a note at slot 0 (c001) on `raw`; then a rule giving `c002` the series Bar, and the directory keyed `en`. After one derive, in `shelf`'s form:

  ```rust
  vec![
      "Bar v- en: en[Foo c002.cbz]".to_owned(),
      "Foo v- en: en[Foo c001.cbz, Foo c003.cbz]".to_owned(),
  ]
  ```

  the place is on Bar's `en` at slot 1, the note on Foo's `en` at slot 0, and `counts(&report)[..6] == [0, 1, 0, 1, 1, 0]`.
- [ ] **Step 2:** Run `rekey_tests`. Expected: FAIL, Foo keeping `raw` with all three files.
- [ ] **Step 3: Implement.** Keep the condition that this derive wrote the edition's work (`hubs.contains_key(&work)`): for a volume rule 1 implies it, for a chapter edition it no longer does, and without it a work could be left with no edition.
- [ ] **Step 4: Pin that condition** with `a_chapter_entry_a_fold_refuses_keeps_its_edition`, since no existing test fails without it: `Foo/Foo c001`, `c002` and `Bar/Bar c003` under no key; then a rule giving `^Foo/` the series Bar, and the directory keyed `en`. Bar's `en` holds all three chapters, so the fold finds no edition of the same files and refuses. Assert that Foo's entry keeps `raw` with c001 and c002, that Bar's entry holds `en` alone, and `unfolded_works == 1`. This fixture has not been run: if the entry folds, find one the fold refuses rather than changing the assertion.
- [ ] **Step 5: Reverse `a_chapter_edition_one_of_whose_files_left_under_another_key_stands`** and rename it `a_chapter_edition_whose_files_left_under_other_keys_is_retired`. Source's row keeps `raw` alone with c003; the first derive reports (retired 1, kept 0, moved positions 2, waiting 0) and the second all zeros; reader 1's place is on Target's `fr` at slot 1 and reader 2's on Target's `en` at slot 1.
- [ ] **Step 6:** Run the whole library project. Expected: PASS, no other test changed.
- [ ] **Step 7: Hand mutations.** Apply the wider rule to volumes: `an_unaccepted_proposal_...` must fail. Drop the `hubs` condition: Step 4's test must fail.
- [ ] **Step 8: Commit** "Retire a chapter edition whose files went to several works under new keys".

A limit to state in the notes: `reading::read_through_volumes` matches a volume to an entry by key, so a volume that collected chapters under the new key is not marked read from a place that stood under the old one.

### Task 4: The words that describe a kept edition

**Files:**
- Modify: `crates/taiyaku-cli/src/library.rs` 1110-1125; test `crates/taiyaku-cli/src/library/tests.rs` 1673-1705
- Modify: `web/src/config.ts` 312-320 and 372-378 (comments only)
- Modify: `docs/guide/libraries.md` (after the paragraph ending "ticked or not.", about line 214, and the `--unaccept` paragraph, about line 426); `docs/guide/accounts.md` 89-97

- [ ] **Step 1: Change the CLI test first.** The clause no longer always means another work or a chapter: expect `, {positions} position(s) and {notes} note(s) followed their page to another edition`, and for `waiting_rows` `, {n} position(s) and note(s) left waiting where they were`. Rename the test `derive_summary_names_rows_that_followed_their_page_without_a_fold`. Run `cargo test -p taiyaku-cli` and see it fail; change the two strings and the comment above them; see it pass. `editions kept` and `editions retired (each file a spare, shown elsewhere or gone)` stay true and stay as they are, as do the web labels.
- [ ] **Step 2: `web/src/config.ts`.** `retired_editions`: readers' rows follow their page where the files went to another key, and otherwise wait on the old one. `waiting_rows`: a row that could not follow its page to another work or key.
- [ ] **Step 3: `docs/guide/libraries.md`**, a new paragraph after "Edition key before the first scan":

  > Giving a directory another edition key after its first scan, or adding a rule that sets one, moves its files to that key at the next scan. The edition they leave goes, and each reader's place and notes follow the page they were on. A place that names no page, or whose reader already has a place under the new key, is kept under the old key and shows again if that key comes back.
  >
  > The old edition stays beside the new one, showing its files twice, while it holds something set by hand: a label, language, kind or cover, credits or credit pages, a chapter number, an alignment, a book pin or ground truth. Clear it and scan again, and the edition goes. It also stays where a `taiyaku.json` lists it, or where one of its files went to another work or could not be placed. The scan report counts such editions as Editions kept.

  Without Task 3 that is exact. With it, add after "went to another work": "(for a volume; a chapter entry's edition goes once all its chapters are shown elsewhere)".
- [ ] **Step 4: `--unaccept`.** Replace "and leaves standing what it already derived" with: "The next scan files the material as it was before the accept; an edition whose file has since gone to a work of its own stays on the work it left."
- [ ] **Step 5: `docs/guide/accounts.md`, Split editions.** After "then scan that directory", add: "Its files move to the new key, and readers' places and notes go with them."
- [ ] **Step 6:** Run `pnpm -C web typecheck` and `pnpm -C web lint`; read the three guide passages once more against the tests in Task 2. Commit "Describe what a key change does to the old edition".

### Task 5: Run it on a copy of a real store

Changes nothing in the repository; its figures go in Task 6's notes section.

- [ ] **Step 1:** Build `taiyaku` from `origin/main` and from the branch, into two binaries. Take a fresh copy of the store with `sqlite3 <store> ".backup <copy>"`, and never open the original for writing.
- [ ] **Step 2: Level the ground.** Run main's `taiyaku library derive --db <copy>` until a run changes no edition, then copy that file twice. This keeps main's own pending changes out of the comparison.
- [ ] **Step 3: Seed readers' rows on the second copy,** on every edition listed by the query below that holds no row: one place and one note per edition, anchored to the first page of a middle file (`at_sha256`, `at_nth = 0`, `at_page = 1`).

  ```sql
  -- Files standing in two editions of one work.
  SELECT e.work_id, m.path, count(DISTINCT e.key) AS editions
    FROM member m JOIN edition e ON e.id = m.edition_id
   GROUP BY e.work_id, m.path HAVING count(DISTINCT e.key) > 1;
  ```

- [ ] **Step 4: Run the branch's derive on both copies, twice each.** Record before and after: files in two editions of one work; files in two editions anywhere; editions, members and works; works whose `hub` names no edition; kept and retired counts. The second run must retire nothing.
- [ ] **Step 5: Prove no other member moved.** Dump `work_id, key, ordinal, path, sha256` for every member before and after and compare with `comm`. Expected: lines removed belong only to retired editions, and **no line is added**. Compare `work.id, content_key, title, series_id, volume, slug` the same way: only `hub` differs, only on the works that lost an edition.
- [ ] **Step 6: Check the seeded rows:** each place and note of a retired edition is on an edition that holds its file.
- [ ] **Step 7: The case that found this.** On a copy where one directory of a volume series was keyed after its first scan, check that each volume holds the file once, under the new key and with that hub, and that volumes with a matching partner keep their joins.

Expected on a store as it stood on 2026-12-22, after main's derive: 539 files in two editions of one work and 941 in two editions anywhere; after Tasks 1 and 2, 261 and 663 with 6 editions retired; with Task 3, 0 and 0 with 10 retired. A different store gives different figures; what must hold is Step 5.

### Task 6: Records, gate and review

**Files:**
- Modify: `docs/status.md`, `docs/notes.md`

- [ ] **Step 1: O709's row** (2264): tick it, and rewrite it to say what was done, which tests pin it, and what remains: an edition holding hand work, one a `taiyaku.json` names, and one with a file on another work stand and are counted. Expect a conflict in this row if another branch has added to it.
- [ ] **Step 2: Counts.** Add O709 to the "are now closed" list and correct both counts (line 1584: 448 closed and 274 open as this was written, so 449 and 273) and "What remains: the N open items" (9981). Take O709 out of the list near 8393. Recount rather than trust these numbers: other PRs move them.
- [ ] **Step 3: Rows that name this behaviour.** O74 (1786): narrowed. After the un-accept and a scan the volume's own work is clean; an edition whose file went back to another work stands (`an_unaccepted_proposal_...`). Its decision stays open. O710 (2265): still open; its file stands on two works, so drop "The derive half is O709's". O711 (2266): still open; the preview counts neither kept nor retired editions. O243 (1955) and O801 (2310): (c) still stands for volumes; O801's follow now also serves a key change on one work. With Task 3 only: O243 and O835 cite `a_chapter_edition_one_of_whose_files_left_under_another_key_stands` by name; give the new name and outcome.
- [ ] **Step 4: `docs/notes.md`:** one dated section, "An edition left by a key change (O709)": the rule, why hand work keeps an edition standing, why rows follow in the retirement's transaction, Task 5's before and after figures, and, with Task 3, its limit. Point the sections that state the old behaviour to it ("A chapter edition left standing (O243)").
- [ ] **Step 5:** Correct the Rust test count in `status.md` with `scripts/status-test-count.mjs`.
- [ ] **Step 6: Gate.** Run `scripts/check-all.sh --local-only` into a log and quote its closing line. Commit "Record the closing of O709".
- [ ] **Step 7: Mutation sweep** of the branch, `scripts/mutants.sh --since main`, one sweep at a time on the machine. Kill each survivor with a test or justify it.
- [ ] **Step 8: Full branch review** by a reviewer given the decision quoted under Spec and the whole diff, not this plan's reasoning. Fix, re-run the gate, then report what the review found before opening the PR.
- [ ] **Step 9: Check each figure and test name** the PR adds to `status.md`, the notes and the description against the code or Task 5's output.
