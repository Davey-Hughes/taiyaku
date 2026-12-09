# Content matching PR 5c-1: the chapter entry. Implementation plan

**Post-#380 rebase:** Main now ends at `039_progress_end.sql` (#378). The
chapter entry uses `040_chapter_entry.sql` and `migration_40_*` tests wherever
this plan originally calls them 039. The entry-schema fixture starts at 039;
the proposal retirement fixture starts at 038 and upgrades through both.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Loose chapters become readable: every loose chapter of a series is a member of that series' chapter entry, one work per series listed after its last volume, except that in a library with matching off a `vN cM` file joins held volume N by its name, never in place of the volume's own file.

**Architecture:** A pure module, `chapter_entry`, says where a chapter stands in its entry (number, extra, range, numberless; a declared number wins) and what the entry is called. Derive stops leaving loose chapters out: it hashes them, stages them into a group per series keyed apart from every volume, finds that group's work again by a new address (`work.chapter_entry`, migration 039), orders its members by place, and titles it from what it holds. Browse lists the entry after every volume and never takes it as the cover while another work can be. The scan report counts what derive did with chapters, and `attach-chapters` is retired.

**Tech Stack:** Rust (`taiyaku-library`, `taiyaku-serve`, `taiyaku-cli`), SQLite through rusqlite, React/TypeScript (`web/`: the scan report, the volume panel's pick, the proposals inbox).

**Spec:** `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md`, Delivery item 3 as the owner narrowed it on 2026-12-06: §1, §6 short of its items between volumes, §4's rule for matching off, §9's report and the retirement of `attach-chapters`; "Checks that prove it", "Left to the builder", "Calls made in this document", "Conflicts with earlier rulings" 2. §2 (Tachidesk) is 5c-2's; §5 (copies) waits for 5e. 5b's record: `docs/notes.md`, "Content matching PR 5b: chapters in the match pass (2026-12-05)"; rows O776 to O780.

**Rulings:** `/home/davey/projects/taiyaku/.superpowers/sdd/2026-12-06-content-chapters-5c/rulings.md` (the owner's four of 2026-12-06 ~07:20Z, then the controller's on the pre-flight). The pre-flight report, whose finding numbers (F1 to F22) this plan cites: `.superpowers/sdd/2026-12-06-content-matching-chapters-entry/preflight-report.md` in the worktree. Each ruling is written into the task it governs.

## Where this runs

- Worktree `/home/davey/projects/taiyaku/.claude/worktrees/content-chapters-5c`, branch `content-chapters-5c`, rebased onto `origin/main` 5ed8601f (#370); this plan's commits sit on top of it. **Task 1 runs now; Tasks 2 to 13 after books-no-series PR 2 merges** (owner's order); "Before Task 2" rebases onto main once it has. Never `--amend`; never push from a task.
- Ledger: `/home/davey/projects/taiyaku/.superpowers/sdd/2026-12-06-content-chapters-5c/progress.md`. Evidence: `/home/davey/projects/taiyaku/.superpowers/sdd/content-chapters-5c-evidence/` (call it EV). Large outputs (library copies, scratch stores, release builds): `/home/davey/temp/content-chapters-5c/` (call it BIG).
- Cargo: the worktree's own `target/`, `--test-threads=8` (`NEXTEST_TEST_THREADS=8` for the gate). Run with `git -C` or an absolute cwd; `cd` is zoxide here. Long runs go into a log file; read its summary lines, never pipe a gate through `tail`.
- Agents on opus; execution subagent-driven (owner, 2026-12-06). An implementer who finds an instruction here wrong reports it rather than repairing it.

## Pre-flight: rulings and flags

1. **5c is split** (owner, ruling 1). **5c-1** is this plan: the entry, `vN cM`, series order and cover, the report, `attach-chapters` retired. **5c-2**, its own plan and session after 5c-1 merges: Tachidesk's layout as a rule kind of its own and the real-material check with 5a's Tachidesk copy (outline at the end).
2. **Copies of a chapter (§5) wait for 5e** (owner, ruling 2; O340: the copy rule applies from 5e on). 5c-1 reads no chapter pair; every copy of a chapter shows in the entry. 5c-2 has no copies task.
3. **O777: the match job's label is the owner's words.** The string is `matching: 'Matching volumes'` (`web/src/scanFeed.ts:514`). Since 5b its count is the volumes due plus the loose chapters due (`match_pass`'s count for `Step::Matching`); from Task 7a it includes `vN cM` files in libraries with matching on. The owner is asked at Task 5's prototype; Task 8 sets the words if given, and O777 stays open if not (ruling 4).
4. **The entry's editions are per edition key** (owner, ruling 3, accepted for now): a series whose chapters sit under two keys gets two reading sequences in its entry.
5. **The entry's title names the numbers it holds**, not "Chapters after volume N" (owner, ruling 4): with matching on every chapter goes to the entry, chapters its volumes print included. The words are chosen at Task 5's prototype and set in Task 8 (F20).
6. **Migration 039** (controller, F14). PR 2 is not merged (`origin/main` 5ed8601f is #370); its branch sits on 1c5bdb56 and takes 038, so 5c takes 039. "Before Task 2" checks it.
7. **Nothing live changes on deploy.** A copy of the NAS store taken 2026-12-06 ~07:03Z (WAL of 2026-12-05 23:00): libraries Manga and Light Novels, both matching on; 340 works; no member carries a chapter number, so no member's rules read a `vN cM` chapter; no `attach-chapters` proposal; no `chapter_lookup` row. Migration 039 adds a column at 0 and deletes no row. Chapter-only scan entries, which become members, are not covered by those counts; Task 10 counts them on a fresh copy (F19).
8. **Closed rows and fixture comments this touches** (memory "pre-flight must read closed decisions"); no conflict beyond Conflicts 2, which the owner approved with the design:
   - O77 [x] pinned `unattached_chapter_dirs`'s chapter-only guard (`only_a_directory_resolving_a_chapter_and_no_volume_is_asked_about`). Task 9 deletes that function; the chapter predicate gets its own tests, each half watched failing (Tasks 3a and 7a).
   - O114 [x]'s test drives an `attach-chapters` proposal across a title correction and a rescan; Task 9 re-bases it on `same-series`.
   - O320 [x] and O336 [x] (the paused freeze): `frozen_entries` lets a chapter-only entry "pass as it is" because it made no member; members now, they pass by held reading (Task 6). O450 [x] is the early pass's row ("a chapter-only file … holds nothing"), which Task 6 covers.
   - PR 2's notes (unmerged) say a chapter-only directory in no series is counted as an unattached chapter directory and raises no proposal. 5c reverses that for a chapter in no series, which stands alone as a book (Task 3a); Task 12's notes say so.
   - Fixture comments that state the old behaviour: `derive/tests.rs:28-37` (doc of `chaptered`, defined at `:38-44`), `:96-98`; `proposals/tests.rs:3667-3669`. The scanner-spec §7 test is `a_chapter_organised_directory_produces_members_and_no_work` (`derive/tests.rs:194`), renamed in Task 3a.
   - No closed row rules on series order, on a volume-less work as cover, on `vN cM` grouping or on the slug of a new kind of work; `browse/tests.rs:3981`'s range-after-its-volume order is kept.
9. **Switching matching derives nothing** (only the copies switch does, `libraries_api.rs` `patch_library`), so the matching-off rule takes effect at the next derive, as PR 3's joins do. Not changed here.

## Calls this plan makes

- **What derive takes as a chapter.** An admitted entry the rules give a chapter, not claimed by an entry above it (a chapter inside a volume's directory stays part of that member). With no volume it goes to its series' entry. With a volume as well (`vN cM`): where any library with matching on reaches its directory (`matches::reach`, as 5b's participation reads it), it goes to the entry and its volume is only a hint; where none does, it joins volume N's group by name if that group holds a file reading no chapter, and otherwise goes to the entry. A chapter with pages is hashed as any member is (`hashes`, `chapter_only`; F1). A marked chapter speaks for its subtree as a marked volume does: a chapter-named directory holding image directories is one member and its inner chapters are suppressed (F21); a directory of chapter archives (no pages of its own) is no member, and its archives are.
- **A chapter in no series stands alone as a book**, as PR 2 makes any book in no series, carrying `number(place)` as its chapter so a range is never written as its first chapter. Under PR 2's directory rule a chapter counts as numbered, so a chapter alone in its directory takes that directory's series; only a chapter directly under a root, or under a kept rule 1 that gives none, has no series (F2).
- **The entry's group** is `(Some(series), None, None, Some(Alone::Chapters))`, a new `Alone` variant. Its editions are per edition key (ruling 3). Its work is found by `(series_id, chapter_entry = 1)` in `held_work`, ordered as the volume arm orders (`HELD_FIRST`, then id), so it keeps its row when every chapter changes in one derive.
- **A chapter's place** is read from its file name by `taiyaku_read::read_chapter_name` (5a's frozen reader, ported by 5b), unless its member carries a declared number: `chapter_source` set and not `filename` (a hand edit or ComicInfo; a NULL-source number is the derive's to overwrite, as `chapter_after` reads it, `derive.rs:4754-4768`; F8). A `regex` rule's `chapter` capture does not order the entry (F9: the spec's §1 names only the admin's hand number; Task 12 files the row). Members of an entry edition sort by place: number order; at one number a plain chapter, then an extra, then a range; a range at its first number; numberless last; ties by `natural_cmp` of `rel_path`.
- **An entry member's `chapter_declared`** (`write_chapters`, source `filename`) is its place's number for a numbered chapter and NULL for a range or a numberless one. Members of volume works keep today's rule.
- **No copies in 5c-1** (ruling 2). `copy_sets::copies_of` treats a candidate with a place as a piece, so an entry edition is one copy to `pick` and to `measure_heights` alike, and no entry member's height is read (F3). Two copies of one number both show, side by side.
- **The volume's own file is always the copy shown.** In a volume group, a copy holding a chapter never orders before a copy holding none, whatever its height, pages, name or a stored pick; under the volume file's key the chapters are its spares, under a key of their own an edition of their own. The volume panel offers no pick on a copy holding a chapter, and the pick route refuses one (409, a copies refusal's shape; controller, F11).
- **Title and slug.** The entry's derived title comes from `chapter_entry::entry_title` and is written each derive by `retitled` (`derive.rs:2879`: `title_derived`, `title = COALESCE(title_hand, …)`), and `unchanged` compares it; the range path rewrites a title only when `volume_end` changes and a Scan import never retitles a found row (F5). Its slug is made once from `"{series} chapters"` through `import::slug_token` (`ruridragon-chapters`) and kept; `mint_slug` reads `chapter_entry` the way it reads `end` (a column, or a literal 0 where its migration-23 twin `mint_slug_before_ranges` runs before 039 exists; F6).
- **Series order and cover.** `w.chapter_entry` sorts before `w.volume` in the series' works (`browse.rs:1244`) and in `cover_edition` after the hand-set cover term (`browse.rs:628`).
- **The report** (Task 8): `unattached_chapter_dirs` goes; `chapters_in_entries` (members written into entries) and `chapters_by_name` (`vN cM` files joined to their volume by name) come, drawn and marked `data-zero` at 0 as every other Count is; the CLI prints each only when non-zero, as it does today (F12).
- **`attach-chapters` retired** (Task 9): no longer raised, its refusal gone, `derive::unattached_chapter_dirs` deleted, its rows deleted by migration 039, its label gone from the inbox. O189 narrows.

## Storage: migration 039

New `crates/taiyaku-library/src/schema/039_chapter_entry.sql` (Task 3a writes the first two statements; Task 9 adds the `DELETE`). Comments follow the repo's (why only).

```sql
-- A series' chapter entry (PR 5 design §6): the one work per series holding
-- the loose chapters no volume holds. Found again by its series alone, as a
-- volume is by its number, so it keeps its row, and the positions and notes on
-- it, however its chapters change.
ALTER TABLE work ADD COLUMN chapter_entry INTEGER NOT NULL DEFAULT 0
  CHECK (chapter_entry IN (0, 1));
CREATE INDEX work_chapter_entry ON work (series_id) WHERE chapter_entry = 1;

-- A loose chapter is read in its series' entry, so no directory of chapters
-- waits on this question any more (PR 5 design §9).
DELETE FROM proposal WHERE kind = 'attach-chapters';
```

## Global Constraints

- **5c places nothing in a volume by pages or numbers** (that is 5e). No derive or route reads `chapter_match`, `chapter_lookup` or the chapter bars in 5c-1.
- **Copies of a chapter wait for 5e** (ruling 2): no chapter copy pair is read; every copy of a chapter shows.
- With matching on, every chapter of a series goes to its entry; with matching off, a `vN cM` chapter joins held volume N by its name, never in place of the volume's file (design, Delivery 3).
- Every extra and range sits in the entry at its number's place; every numberless chapter at its end; the entry lists after the last volume (§6).
- Migration 039; main ends at 037, PR 2 takes 038. Schema tests are named `migration_39_…`, as PR 2's `migration_38_…` are (F18).
- The live store's figures in flag 7 are a claim: Task 10 re-reads them from a fresh copy.
- "Directory", never "folder", in product code, UI words and docs (owner, 2026-12-02). Comments hold the why only (project `CLAUDE.md`).
- UI words are the owner's: provisional text until Task 5, then what the owner chose (ledger), never invented.
- O-numbers claimed: O799 to O803; Task 12 files F9's row from them. Release the unused in the ledger.
- Every test named for a rule is watched failing with its defect applied by hand, the failure quoted in the task report (memories "tests that pass against their own defect", "plans need executed fixtures").
- CI never runs the web browser project: a task touching a `*.browser.test.tsx`, or a type a browser test builds, runs it locally, `./node_modules/.bin/vitest run --project browser --reporter=default <files>` from `web/`.

## Review Focus

1. **Three shapes of chapter on disk.** A directory of page images is one member of the entry, like an archive; a chapter-named directory holding image directories is one member and its inner chapters are suppressed (F21); a directory holding chapter archives is no member and its archives are. Task 3a tests `a_chapter_directory_of_images_is_one_member_of_the_entry`, `a_chapter_directory_holding_image_directories_is_one_member`, `a_directory_of_chapter_archives_is_no_member_and_its_archives_are`.
2. **A paused directory.** Its chapters stay in the entry from their held readings; a chapter added while it is paused is not hashed and waits for the Scan. Task 6 test `a_paused_directorys_chapters_keep_their_entry_and_a_new_one_waits_for_its_scan`.
3. **A directory two libraries reach, one matching by content and one not.** Matching applies: its `vN cM` chapter goes to the entry. Task 7a test `a_chapter_any_matching_library_reaches_goes_to_the_entry`.
4. **An entry every chapter of which joins its volume** (matching switched off, then a derive). The entry leaves the series page and no reader row on it is deleted. If derive's superseded path cannot give that, the task reports what it does and stops for the controller. Task 7a test `an_entry_whose_chapters_all_join_their_volumes_leaves_the_series_page_and_keeps_its_readers_rows`.
5. **A chapter in no series**: a chapter file directly under a root (F2) stands alone as a book, makes no entry, and carries `number(place)`. Task 3a test `a_chapter_in_no_series_stands_alone`.

---

## Files

| File | What changes | Task |
| --- | --- | --- |
| `crates/taiyaku-library/src/chapter_entry.rs` (new), `chapter_entry/tests.rs` (new), `lib.rs` | places, order, title, declared numbers | 1, 8 |
| test files the probe names | fixtures move from chapters to parts | 2a, 2b, 2c |
| `schema/039_chapter_entry.sql` (new), `schema.rs`, `schema/tests.rs` | migration | 3a, 9 |
| `crates/taiyaku-library/src/derive.rs`; `derive/chapter_tests.rs` (new, `#[cfg(test)] mod chapter_tests;`) | the entry, `vN cM`, paused and early reads, report | 3a, 6, 7a, 8 |
| `derive/copy_sets.rs` and tests; `derive/fill.rs` and tests | `copies_of`'s piece arm; a chapter copy never first; early pass | 3a, 6, 7a |
| `crates/taiyaku-library/src/import.rs` | the entry's slug | 3a |
| `crates/taiyaku-library/src/preview.rs` and tests | doc at `:203-205`; the preview places a chapter | 3a |
| tests that read a library holding loose chapters (`derive/tests.rs`, `proposals/tests.rs`, `derive/fill/tests.rs`, `browse/tests.rs`, CLI) | assertions move to the entry | 3b |
| `crates/taiyaku-library/src/browse.rs` and tests | order and cover | 4 |
| `crates/taiyaku-library/src/chapter_matches.rs` and tests | the loose predicate's `vN cM` arm | 7a |
| `crates/taiyaku-library/src/copies.rs` (`CopyCard`), `crates/taiyaku-serve/src/curation.rs` (`pick_copy`) and tests, `crates/taiyaku-serve/src/library_api.rs` (`copy_json`), `web/src/library.ts`, `web/src/VolumePanel.tsx`, `web/tests/Series.test.tsx` | no pick on a chapter copy | 7b |
| `crates/taiyaku-serve/src/config_api.rs` and tests; `crates/taiyaku-cli/src/library.rs` and tests; `derive/tests.rs`, `derive/fill/tests.rs`; `web/src/ScanReport.tsx`, `web/src/config.ts`, `web/tests/ScanReport.test.tsx`, `web/tests/support/derive.ts`, `web/tests/Config.browser.test.tsx`, `RootRow.test.tsx`, `RuleEditor.test.tsx`, `RemoveRoot.test.tsx`; `web/src/scanFeed.ts` if O777's words come | the report | 8 |
| `crates/taiyaku-library/src/proposals.rs` and tests; `schema/tests.rs`; `crates/taiyaku-serve/src/curation/tests.rs`; `crates/taiyaku-cli/src/library/tests.rs`; `web/src/curation.ts`; `web/tests/Proposals*.test.tsx`, `ProposalRow.test.tsx`, `curation.test.ts`, `markup.browser.test.tsx` | `attach-chapters` retired | 9 |
| `docs/notes.md`, `docs/status.md` | the record | 12 |

**Overlap with books-no-series PR 2** (not merged; its branch sits on 1c5bdb56). Both change: `derive.rs`, `derive/tests.rs`, `derive/copy_sets.rs` and tests, `derive/fill.rs` and tests, `derive/joins/tests.rs`, `browse.rs`, `preview.rs` and tests, `proposals.rs` and tests, `schema.rs`, `schema/tests.rs`, `scan/tests.rs`, `tests.rs`, `crates/taiyaku-cli/src/library.rs` and tests, `crates/taiyaku-serve/src/config_api.rs` and tests, `web/src/ScanReport.tsx`, `web/src/config.ts`, `web/tests/ScanReport.test.tsx`, `web/tests/support/derive.ts`. 5c-2 adds `rules.rs`, `rules/tests.rs`, `web/src/rules.ts`, `web/src/RuleList.tsx`. PR 2 makes `Staged.series` and `GroupKey`'s series `Option<String>`, gives `own_key` a `path` argument and `Alone` a `TitledUnder` variant, gives `Engine::resolve` a `Shape`, and adds `DeriveReport::kept_seed_rule`; every task from 2a on is written against that. **Only Task 1 can start before PR 2 merges**: it adds a file and a `mod` line to `lib.rs`, which PR 2 leaves alone.

---

### Task 1: The entry's places and title words

Pure; runs now, on `origin/main`. ~45 calls.

**Files:** Create `crates/taiyaku-library/src/chapter_entry.rs`, `crates/taiyaku-library/src/chapter_entry/tests.rs`; Modify `crates/taiyaku-library/src/lib.rs` (`pub(crate) mod chapter_entry;`).

**Interfaces (Produces):**
- `pub(crate) enum Place { Numbered { number: f64, extra: bool }, Range { first: f64, last: f64 }, Numberless }` (`Debug, Clone, Copy, PartialEq`)
- `pub(crate) fn place_of(file_name: &str, declared: Option<f64>) -> Place`: `read_chapter_name`'s reading; a `declared` number wins as `Numbered { number, extra: number.fract() != 0.0 }`. No other input: a `regex` rule's `chapter` capture does not order the entry (F9).
- `pub(crate) fn place_order(a: &Place, a_rel_path: &str, b: &Place, b_rel_path: &str) -> std::cmp::Ordering`: the order in Calls.
- `pub(crate) fn number(place: &Place) -> Option<f64>`: the number `write_chapters` writes (`Numbered` only).
- `pub(crate) fn entry_title<'p>(places: impl IntoIterator<Item = &'p Place>) -> String`: provisional words, `"Chapters {lo}–{hi}"` from the lowest number or range start to the highest number or range end, `"Chapter {n}"` for one number, `"Chapters"` when none is numbered; a number prints by `f64`'s `Display` (`12`, `100.5`). Task 8 sets the owner's words.
- `pub(crate) fn declared_chapters(conn: &Connection) -> Result<HashMap<String, f64>, String>`: `member.sha256` to `chapter_declared` where `chapter_source` is set and is not `filename`. A NULL-source number is not declared: `chapter_after` (`derive.rs:4754-4768`) treats it as the derive's to overwrite (F8).

- [ ] **Step 1: Tests**, names pinned by 5b's `chapter_name/tests.rs` readings, each with the defect it is watched failing against:
  - `a_name_gives_its_place`: `c100.5` → `Numbered{100.5, true}`; `c065_extra` → `Numbered{65, true}`; `S - c182-228.cbz` → `Range{182, 228}`; `C4 Scans_Ch. 12.cbz` → `Numbered{12, false}`; `(1r0n) f.cbz` → `Numberless`.
  - `a_declared_number_wins_over_the_name`: `place_of("c012.cbz", Some(13.0))` is `Numbered{13, false}`; `Some(12.5)` is extra. Defect: `declared` ignored.
  - `a_range_sits_at_its_first_number_and_is_never_that_chapter`: sorted `[c183, c182-228, c182_extra, c182, c181]` reads `c181, c182, c182_extra, c182-228, c183`; `number` of the range is `None`. Defects: extra and range swapped at one number; a range compared by its last number (F7).
  - `an_extra_sorts_after_the_chapter_of_its_number`: `c065_extra` after `c065`, before `c066`; `c100.5` between `c100` and `c101`.
  - `a_numberless_chapter_sorts_after_every_numbered_one`: numberless after `c999` and after a range ending at 1000. Defect: the numberless-last arm dropped.
  - `one_number_is_broken_by_the_path`: two `c012` places under two paths order by `natural_cmp`.
  - `the_title_names_the_lowest_and_highest_number_held`: `[c010, c182-228, c003]` (in that order) → `"Chapters 3–228"`; `[c007]` → `"Chapter 7"`; `[Numberless]` → `"Chapters"`; numberless beside numbered does not change the span. Defect: the span taken from the first and last places as given rather than the lowest and highest (F7).
  - `declared_chapters_reads_hand_and_comicinfo_numbers_only`: an in-memory store with four members, sources `hand`, `comicinfo`, `filename` and NULL (each with a number): the map holds the first two. Defects: `filename` admitted; a NULL source admitted (F8).
- [ ] **Step 2:** Run `cargo test -p taiyaku-library chapter_entry -- --test-threads=8`: fails to build (module missing).
- [ ] **Step 3:** Implement. Run again: pass. Apply each named defect by hand, watch its test fail, quote each failure.
- [ ] **Step 4: Commit:** "A chapter's place in its entry, read from its name or its declared number".

### Before Task 2: rebase onto main after PR 2

- [ ] Once PR 2 has merged: `git -C <worktree> rebase origin/main`. Check: `ls crates/taiyaku-library/src/schema/` ends at `038_*.sql` (PR 2's); if not, stop for the controller. `git log --oneline origin/main..HEAD` is the plan commits and Task 1's. `cargo test --workspace --no-run` builds; Task 1's tests pass. Record `origin/main`'s SHA as BASE in the ledger; every later "since BASE" means it.

### Task 2: Fixtures that build a volume from chapter files move to parts (2a, 2b, 2c)

Behaviour-neutral, modelled on PR 4a's Task 5 (`docs/superpowers/plans/2026-11-22-content-matching-copies.md:168-176`), which needed a fix round. About 260 name sites across 21 test files match a volume-and-chapter pattern; the probe decides which are fixtures. Split by crate up front (controller, F15); each part is its own commit and review. In every part, each test the probe names is sorted: (a) it needs a volume of several files: rename its files from chapters to parts (`Series - v01 - part1`, `part2`; `taiyaku_read::part_number`), keeping pages and order, and drop a chapter marker beside a part (`v03 - part1 - c9` → `v03 - part1`); (b) it is about a `vN cM` file as such: left for Task 7a, listed; (c) it asserts a chapter number written on a member (`write_chapters`): left for Task 7a, which gives it a volume file under another key, listed.

#### Task 2a: the probe, and taiyaku-library's derive tests

~100 calls. **Files:** `derive/tests.rs` (`chaptered`, `:38-44`, doc `:28-37`, and its 8 callers; `chaptered_in_parts`, `:50`), `derive/copy_sets/tests.rs`, `derive/joins/tests.rs`, `derive/fill/tests.rs`, as the probe names them.

- [ ] **Step 1: The probe.** In a scratch commit never kept, `classify` prints `VCHAPTER <thread name> <rel_path>` to stderr when it stages an entry whose resolved volume and chapter are both set. Run the `taiyaku-library`, `taiyaku-serve` and `taiyaku-cli` tests with `-- --nocapture --test-threads=8` into logs; collect test names (a line from another thread is traced by its path); drop the commit; `git diff --exit-code BASE -- crates/` is clean apart from Task 1. Write `EV/vchapter-tests.txt`, grouped by crate and file; 2b and 2c read it.
- [ ] **Step 2:** Sort and change the `derive/` tests it names. Rewrite the fixture comments that state the old behaviour (`derive/tests.rs:28-37`, `:96-98`) to say what the fixture now is.
- [ ] **Step 3: Run** each (a) test on this branch's unchanged code: it passes, and fails with the defect its doc names hand-applied (one per file at least, quoted). `cargo test -p taiyaku-library derive -- --test-threads=8` passes.
- [ ] **Step 4: Commit:** "Derive's fixtures that need a volume of several files use parts, not chapters".

#### Task 2b: taiyaku-library's other tests

~100 calls. **Files:** as `EV/vchapter-tests.txt` names them; expected among them `scan/tests.rs`, `stamp/tests.rs`, `state/tests.rs`, `schema/tests.rs`, `matches/tests.rs`, `copies/tests.rs`, `proposals/tests.rs`, `preview/tests.rs`, `browse/tests.rs`, `tests.rs`.

- [ ] **Step 1:** Sort and change them as above. **Step 2:** Run as in 2a Step 3; `cargo test -p taiyaku-library -- --test-threads=8` passes. **Step 3:** Run the probe again over `taiyaku-library`: only (b) and (c) tests print. **Commit:** "The library's other fixtures that need a volume of several files use parts".

#### Task 2c: taiyaku-serve's and taiyaku-cli's tests

~60 calls. **Files:** as the list names them; expected among them `crates/taiyaku-serve/src/curation/tests.rs` and `crates/taiyaku-cli/src/duplicates/tests.rs`.

- [ ] **Step 1:** Sort and change them as above. **Step 2:** Run as in 2a Step 3 for both crates. **Step 3:** The probe over all three crates prints only (b) and (c) tests; the Rust tests of the three crates pass. **Commit:** "The server's and CLI's fixtures that need a volume of several files use parts".

### Task 3a: Migration 039 and the chapter entry

~140 calls (Steps 1 to 4 of the first draft; controller, F16). Its commit leaves red the existing tests whose fixtures hold loose chapters; 3b makes them green, and 3a's report lists them from a run of the three crates.

**Files:** Create `schema/039_chapter_entry.sql` (the `ALTER` and the index), `derive/chapter_tests.rs`; Modify `schema.rs` (`Migration::Sql` after 038), `schema/tests.rs`, `derive.rs` (`hashes` and `chapter_only`, `Produces`, `classify`, `Alone`, `own_key`, `held_work`, `write_work` and `unchanged`, `page_order`, `title_of`, `write_chapters`, the `retitled` call), `derive/copy_sets.rs` (`copies_of`), `import.rs` (`slug_base`, `mint_slug`), `preview.rs` (doc `:203-205`), `derive/tests.rs` (the rename, and `the_bytes_to_hash_leave_out_what_classify_does_not_hash` re-pinned).

**Interfaces:**
- Consumes: Task 1's `Place`, `place_of`, `place_order`, `number`, `entry_title`, `declared_chapters`.
- Produces: `Alone::Chapters`; `Candidate.place: Option<chapter_entry::Place>` (`Some` for a loose chapter, in an entry or standing alone); `fn is_entry(key: &GroupKey) -> bool`; `work.chapter_entry` written 1 for an entry, 0 otherwise. `report.unattached_chapter_dirs` keeps counting the directory of each loose chapter until Task 8 replaces it.

- [ ] **Step 1: Tests** in `derive/chapter_tests.rs`, on fixtures built with `scan::tests`' writers, each file of one series in one directory (under PR 2 each holding directory names a series):
  - `a_directory_of_loose_chapters_makes_its_series_chapter_entry` (the renamed `a_chapter_organised_directory_produces_members_and_no_work`, moved here): `Series/Series - c001` … `c003` beside `Series/Series - v01`: two works; the entry's `chapter_entry` is 1, `volume` NULL, members `c001`, `c002`, `c003` in that order.
  - `a_series_of_chapters_alone_is_one_entry`: no volume held: one work, the entry.
  - `the_entry_orders_its_members_by_place`: under two name prefixes, `[B] S - c009` beside `[A] S - c010` (natural order and place order disagree, F22), with `c009.5`, `c008-012` and a name the rules read as a chapter and `read_chapter_name` as numberless (expected `C4 Scans_(1r0n).cbz`, 4 by `builtin-chapter`; check both readings first and pick another name if either differs): members in `place_order`, the numberless one last.
  - `a_range_member_carries_no_chapter_number` and `an_entry_member_carries_its_places_number`: `member.chapter_declared` NULL for `c182-228`, 12 for `C4 Scans_Ch. 12`.
  - `a_hand_number_moves_a_chapter_in_its_entry`: `chapter_declared` 1.5 with source `hand` on `c004` through `librarydoc`; derive: it sits between `c001` and `c002` and keeps 1.5.
  - `the_entry_keeps_its_work_row_when_every_chapter_changes`: a reader's position on the entry; every chapter file replaced by new bytes and names; derive: same work id, the position row still names it.
  - `a_second_derive_writes_nothing`: `derive` twice; the second's report shows no work written or rekeyed, as the existing idempotence tests read it.
  - `the_entry_is_titled_from_what_it_holds` (Task 1's provisional words), including a title that moves while the members stay put: a hand 3.5 on the last of `c001` to `c003` makes the title end at 3.5 on the next derive (F5); `a_hand_title_on_the_entry_survives_a_new_chapter`; `the_entrys_slug_names_its_series` (`series-chapters`, kept when its title changes), with `schema/remake/tests.rs` still passing (F6).
  - `copies_of_one_number_and_a_range_stay_one_reading_sequence`: in one directory, two files reading chapter 5 with different bytes, a range `c004-006` and a numberless one: all four members of the entry's one edition, no `spare` row, no `page_height` row for any of them (F3).
  - `the_bytes_to_hash_leave_out_what_classify_does_not_hash` (`derive/tests.rs`, PR 2's line `:12136`), re-pinned with a chapter's bytes in the total (F1).
  - `the_rule_preview_places_a_loose_chapter_in_its_entry_without_keeping_it`: preview a rule giving the chapters' directory another series; the row's `after` names that series' entry; the store holds no new work afterwards.
  - Review Focus 1's three tests and Review Focus 5's (a chapter file directly under a root: a work in no series, `chapter_declared` its place's number; a range there carries NULL).
  - Migration: `migration_39_marks_no_work_an_entry` in `schema/tests.rs`, as its neighbours plant rows at 038.
- [ ] **Step 2:** Run `cargo test -p taiyaku-library chapter_tests -- --test-threads=8` into a log: each fails (no entry is made).
- [ ] **Step 3: Implement**, by the Calls: `hashes` and `chapter_only` stop leaving chapters out, so a chapter with pages is hashed, counted in the hash total and held back by an early pass as any member is (F1); `Produces` loses `ChapterDirectory` (a marked chapter speaks for its subtree as a marked volume does; one with no pages is `Nothing`); `classify` stages a chapter-only entry with `place` from `place_of(name, declared)` and `chapter` from `number`, keyed by `own_key`'s new arm, and still records its directory in `chapter_dirs`; a chapter in no series keeps PR 2's standalone key with its place's number; `held_work` gets the entry arm; `write_work` writes `chapter_entry`, the title by `retitled` and the slug through `slug_base`'s entry case, with `mint_slug` reading `chapter_entry` as it reads `end`; `unchanged` compares `chapter_entry` and the title; `page_order` compares two `place`s by `place_order` first; `copies_of` treats a candidate with a `place` as a piece.
- [ ] **Step 4:** Run the new tests: pass. Watch each fail with its defect hand-applied and quote each: the entry keyed by path; `place_order` replaced by `natural_cmp`; `chapter` from the rules for a range; no entry arm in `held_work`; `unchanged` blind to the title (the hand-3.5 case); `copies_of`'s piece arm removed; `hashes` still leaving chapters out.
- [ ] **Step 5: Commit:** "Loose chapters are read in their series' chapter entry (migration 039)".

### Task 3b: Tests that read a library holding loose chapters expect its entry

~120 calls (Step 5 of the first draft; controller, F16).

**Files:** the tests 3a's report lists. Expected: in `derive/tests.rs` (PR 2's lines) `several_chapter_directories…` `:4060`, `the_chapters_inside_a_volume…` `:4119`, `a_chapter_directory_inside_another…` `:4178`, `only_a_directory_resolving_a_chapter_and_no_volume_is_asked_about` `:4202`, `loose_chapters_are…` `:4257`, `a_chapter_only_dir_names…` `:9043`, `a_paused_directory_keeps…` `:12697`; and the callers of `scan::tests::fixture()` (`scan/tests.rs:15-26`), which holds the Kaguya chapter: 39 in `derive/tests.rs`, 26 of which read work, series or member counts or rows, 5 in `proposals/tests.rs`, 2 in `derive/fill/tests.rs`, 1 in `browse/tests.rs`, 1 in `crates/taiyaku-cli`'s tests; and `preview/tests.rs` where it reads chapter rows.

- [ ] **Step 1:** Run the three crates' tests into a log; list every failure against 3a's list.
- [ ] **Step 2:** Change each assertion to the entry (a work more, its members, its title), keeping what the test is for; no test is deleted unless its whole subject is gone, and each such test is named in the report.
- [ ] **Step 3:** For one changed test per file, hand-apply the defect its doc names and watch it fail, quoted. The Rust tests of the three crates pass. **Commit:** "Tests that read a library holding loose chapters expect its entry".

### Task 4: The entry lists after every volume and is no cover while another work can be

~60 calls.

**Files:** Modify `crates/taiyaku-library/src/browse.rs` (`:1244` works order, `:628` `cover_edition`), `browse/tests.rs`.

- [ ] **Step 1: Tests:** `the_entry_lists_after_the_last_volume` (volumes 1 to 3 and an entry whose work id is the smallest, written first: `series` lists v1, v2, v3, entry); `a_one_shot_still_lists_before_volume_1` (today's order for a volume-less work that is not an entry); `the_entry_is_no_cover_while_a_volume_can_be` (`cover_work` and the grid's `cover` name volume 1's edition); `a_series_of_chapters_alone_is_on_the_grid_with_its_entry_as_cover`; `a_hand_set_cover_on_the_entry_stands` (the `cover_work_id` term stays first).
- [ ] **Step 2:** Run: the first and third fail. Implement `w.chapter_entry` before `w.volume` in both orderings. Run: pass. Watch each fail with the term removed from one ordering at a time.
- [ ] **Step 3:** `cargo test -p taiyaku-library browse -- --test-threads=8` passes. **Commit:** "The chapter entry lists after every volume and stands as no cover while another work can".

### Task 5: The entry on a scratch server: the owner looks

§9: the owner decides UI by trying it, before its tests are written (memory "UI work: prototype on a live server"). ~60 calls plus the owner's time.

- [ ] **Step 1: Material.** Stamp a marker. `cp` (never `ln`) from `/home/davey/temp/manga-test` into `BIG/proto/library/`, keeping relative paths: `Chapters/` of Spy × Family, Sousou no Frieren and its Fan Translated, One Piece, Grand Blue Dreaming and Kaguya-sama wo Kataritai - Fan Translated; their series' `Volumes/` and `Raw/` paths; One Piece's Cover Stories directory under `Volumes/`. Under PR 2's directory rule the Cover Stories directory is a series of its own, so its ranges make that series' entry, not One Piece's. For the pick (Step 2), a second directory: a volume file and a `vN cM` copy of one of its chapters (an existing pair `ls` finds, or a chapter file `cp`'d under a `vN cM` name inside `BIG/proto`, never in manga-test). Never open `manga-test/library.db`.
- [ ] **Step 2: A scratch commit, never kept,** adds the two report counts of Task 8 with provisional labels; two or three title wordings selectable by an environment variable read in `entry_title` (for example `Chapters 3–228`, `Chapters 3 to 228`, `Chapters, 3 to 228`); and Task 7b's hidden pick control, crudely (a copy any of whose files reads a chapter draws no pick). Build release into `BIG/target-proto`. Library `Manga` over the first copy (`--library Manga`), matching on; library `Off` over the second directory, matching off; an edition key per root (the `vN cM` copy under the volume's key); admin `local`/`pw`; `serve` on `127.0.0.1:4399` as a background task (not `nohup`), PID recorded.
- [ ] **Step 3: Report to the controller**: the URL; the series to open (Spy × Family, Frieren, One Piece and its Cover Stories series, Kaguya-sama wo Kataritai, the `Off` library's volume); what to look at: the entry's tile after the volumes, its title in each wording, the reader opening it in number order, the Cover Stories ranges in place, the scan report's two lines, the volume panel of the `Off` volume showing the chapter copy with no pick, and **O777**: the match job's label (flag 3). The controller relays; the owner's words go into the ledger verbatim.
- [ ] **Step 4:** When the owner has looked: stop by PID (`ss -lptn` to confirm the port is free); drop the scratch commit; `find /home/davey/temp/manga-test -newer <marker>` prints nothing; delete `BIG/proto` (its own Bash call, absolute path).

### Task 6: The entry across paused directories, early passes and series moves

~100 calls.

**Files:** Modify `derive.rs` (`frozen_entries`, `Loose.sha256`'s doc), `derive/fill.rs`; tests in `derive/chapter_tests.rs`, `derive/fill/tests.rs`.

- [ ] **Step 1: Tests:** Review Focus 2; `an_early_pass_holds_back_an_entry_until_its_new_chapter_is_hashed` (the early pass leaves the entry's group as it leaves any group waiting on a hash, `fill::early_writes`); `a_rule_moving_every_chapter_to_another_series_takes_its_readers_rows_to_that_series_entry` (a reader's position on A's entry ends on B's entry, on the same page of the same file, whether derive rekeys A's row or folds it); `the_match_pass_lists_the_same_chapters_derive_puts_in_entries` (`chapter_matches::chapters` over the fixture equals the entry members with whole prints, as 5b's one-walk rule asks).
- [ ] **Step 2:** Run: the paused test fails at the "pass as it is" arm (`frozen_entries`: a chapter-only entry no longer skips the held-reading checks). Implement; run; watch each fail with its defect applied.
- [ ] **Step 3: Commit:** "A paused directory's chapters stay in their entry, and early passes wait on a new chapter's hash".

### Task 7a: A file naming a volume and a chapter

~130 calls.

**Files:** Modify `derive.rs` (the reach read once per derive; `classify`'s `vN cM` arm; `own_key_of`; a pass over the staged entries before `place`; `loose_chapters`), `derive/copy_sets.rs` (order), `chapter_matches.rs`'s doc; tests in `derive/chapter_tests.rs`, `derive/fill/tests.rs`, `derive/copy_sets/tests.rs`, `chapter_matches/tests.rs` (`a_file_naming_a_volume_and_a_chapter_is_no_loose_chapter` `:281` becomes `…_is_a_loose_chapter_where_matching_is_on`, with the off case beside it), and the (b) and (c) tests of `EV/vchapter-tests.txt`.

**Interfaces:** Produces `Staged.by_name: bool` (a `vN cM` staged into volume N's group by name), read by Task 8's count.

- [ ] **Step 1: Tests:**
  - `with_matching_on_a_volume_and_chapter_file_goes_to_the_entry`: `Kaguya-sama wo Kataritai - v01 c001.cbz` and `v01 c002`, no volume held: one entry, no volume-1 work (R1 case b).
  - `with_matching_on_it_goes_to_the_entry_even_where_its_volume_is_held`: `Series - v18.cbz` and `Series - v18 c170.5.cbz`: volume 18 holds only its own file.
  - `with_matching_off_it_joins_its_held_volume_by_name`: the same with the library's matching off: volume 18's work holds both, the chapter a spare of the volume's copy under one key, an edition of its own under another.
  - `with_matching_off_it_goes_to_the_entry_where_its_volume_is_not_held`.
  - `a_chapter_is_never_shown_in_place_of_its_volumes_file`: matching off, one key, the chapter files' pages taller and more of them, and a `copy_pick` row planted for a chapter's digest (as a store from before 7b could hold): the volume's file is shown.
  - `an_early_pass_holds_back_the_entry_for_an_unhashed_volume_and_chapter_file` (in `derive/fill/tests.rs`): an unhashed `vN cM` file in a matching-on directory holds back its series' entry group, not volume N's; in a matching-off directory, volume N's (F10). Defect: `own_key_of` left keying it by volume.
  - Review Focus 3 and 4's tests.
  - Each (b) and (c) test of Task 2, now asserting the new rule, or for (c) a volume file under another key so the chapter numbers still land on members.
- [ ] **Step 2:** Run into a log: each fails. Implement by the Calls; `loose_chapters` uses the same predicate, so the match pass lists `vN cM` chapters where matching is on. Run: pass. Watch each half of the predicate fail mutated by hand (matching read as off; "held" read as "any file at volume N"; the chapter copy allowed first), and the early-pass defect, each quoted.
- [ ] **Step 3:** Rust tests of the three crates pass. **Commit:** "A file naming a volume and a chapter is a chapter, joining its volume by name only where matching is off".

### Task 7b: No pick on a chapter copy

The pick Task 7a's order overrides must not be offered (controller, F11). ~70 calls.

**Files:** Modify `crates/taiyaku-library/src/copies.rs` (`CopyCard` gains `chapter: bool`, a copy any file of which reads a chapter), `crates/taiyaku-serve/src/library_api.rs` (`copy_json` sends `"chapter"`), `crates/taiyaku-serve/src/curation.rs` (`pick_copy`, `:785`), `web/src/library.ts` (`CopyCard`), `web/src/VolumePanel.tsx` (the rows that build `choice`, `:620-690`); tests in `crates/taiyaku-serve/src/curation/tests.rs`, `crates/taiyaku-serve/src/library_api`'s tests, `web/tests/Series.test.tsx`, and `web/tests/copies.test.ts` where it builds a `CopyCard`.

- [ ] **Step 1: Tests:** `a_pick_naming_a_chapter_copy_is_refused` (serve): matching off, a volume file and a `vN cM` chapter of it under one key; `POST /api/library/copies/{chapter's sha256}/pick` answers 409 with `copy {sha256} of edition {edition} of work {work} holds a chapter, and a volume's own file is always the copy shown` (a `NoAnswer::Refused`, shaped as `pick_copy`'s `Absent` sentence is), and no `copy_pick` row is written; defect: the refusal removed (200, a row stored). The work API's copy card carries `chapter: true` for it and `false` for the volume's file; defect: `chapter` read from the shown copy only. In `web/tests/Series.test.tsx`, beside the existing pick tests: the panel draws no pick control on a copy whose card has `chapter`, and draws one on the volume's file; defect: the condition removed.
- [ ] **Step 2:** Run each: fails. Implement. Run: pass; watch each defect fail, quoted. Web: `./node_modules/.bin/vitest run --project jsdom --reporter=default tests/Series.test.tsx tests/copies.test.ts` from `web/`, `tsc`, and the browser project over `tests/Series.panel.browser.test.tsx` (CI never runs it).
- [ ] **Step 3: Commit:** "The volume panel offers no pick on a chapter copy, and the pick route refuses one".

### Task 8: The owner's words: the entry's title and the scan report

~130 calls. The words are what the ledger records from Task 5 (ruling 4: chosen at the prototype, set here).

**Files:** Modify `chapter_entry.rs` (`entry_title`) and its tests; `derive.rs` (`DeriveReport`: `unattached_chapter_dirs` out, `chapters_in_entries` and `chapters_by_name` in, each with a doc saying what it counts; `chapter_dirs` and its counting go); `derive/tests.rs` and `derive/fill/tests.rs` (every read of `unattached_chapter_dirs`: 23 and 2 after PR 2); `config_api.rs` (`derive_report_json`, destructured with no `..`) and tests; `crates/taiyaku-cli/src/library.rs` (`:934`) and tests; `web/src/config.ts` (`Derived`, and its comment's field count: PR 2's "forty-six fields" becomes forty-seven), `web/src/ScanReport.tsx` (`:410`), `web/tests/ScanReport.test.tsx`, `web/tests/support/derive.ts`, and the four tests that build a typed `Derived`: `web/tests/Config.browser.test.tsx:237`, `RootRow.test.tsx:818`, `RuleEditor.test.tsx:102`, `RemoveRoot.test.tsx:48` (F4); `web/src/scanFeed.ts:514` only if the owner gave O777's words.

- [ ] **Step 1: Tests:** `entry_title` asserts the owner's exact words (Task 1's title test updated); `the_report_counts_chapters_in_entries_and_joined_by_name` on this fixture, matching off: `S - v18.cbz`, `S - v18 c170.5.cbz` (joins volume 18 by name), `S - v19 c180.cbz` (no volume 19: the entry) and two chapter-only files: 3 in entries, 1 by name (F13); defect: `chapters_by_name` counting every `vN cM` file. The wire test names both keys and not `unattached_chapter_dirs`. The CLI prints each line only when non-zero. `ScanReport.test.tsx` renders each label as the owner chose it, drawn and marked `data-zero` at 0 as every other Count is (`ScanReport.tsx:46-66`; the tests at `ScanReport.test.tsx:94`, `:250`, `:702` show the pattern; F12).
- [ ] **Step 2:** Run each: fails. Implement. Run: pass; watch the count test fail with its defect, quoted. Web from `web/`: `./node_modules/.bin/vitest run --project jsdom --reporter=default tests/ScanReport.test.tsx tests/RootRow.test.tsx tests/RuleEditor.test.tsx tests/RemoveRoot.test.tsx`, `tsc`, biome as `scripts/check-all.sh` runs them, and the browser project over `tests/Config.browser.test.tsx` (CI never runs it).
- [ ] **Step 3: Commit:** "The scan report says how many chapters an entry holds and how many joined their volume by name".

### Task 9: `attach-chapters` retired

~120 calls.

**Files:** `proposals.rs` (module doc `:50-66`, `KIND_ATTACH_CHAPTERS`, `ATTACH_CHAPTERS_REFUSAL`, `raise`'s call `:244`, `raise_attach_chapters` `:2775-2818`, `acceptable`'s branch `:653-655`, the comments naming it); `derive.rs` (`unattached_chapter_dirs` deleted; the comment at `:897-899`); `schema/039_chapter_entry.sql` (the `DELETE`) and `schema/tests.rs`; `proposals/tests.rs`; `crates/taiyaku-serve/src/curation/tests.rs`; `crates/taiyaku-cli/src/library.rs:1244`'s doc and `crates/taiyaku-cli/src/library/tests.rs`; `web/src/curation.ts` (`:23`, `:26`, `:327`) and its web tests.

- [ ] **Step 1: Tests:** `raise_opens_no_proposal_for_loose_chapters`; `migration_39_deletes_attach_chapters_proposals` (plant an open and a dismissed one at 038; F18); O114's test re-based on `same-series`, watched failing with `sort_title` moved by the correction. `a_dismissed_proposal_is_not_raised_again_when_its_target_is_null` (`schema/tests.rs:1597-1630`) inserts `attach-chapters` rows after migrating: keep it, give its rows another kind (the index it pins stays), and list it (F17). Deleted with their subject, each named in the report: O77's guard test with its function; the serve curation test of the refusal (`curation/tests.rs:190-219`); the CLI's `proposals_accept_surfaces_the_attach_chapters_refusal_unreworded` (`library/tests.rs:3417`).
- [ ] **Step 2:** Run, implement, run. Every remaining reference: `rg -n 'attach.chapters|ATTACH_CHAPTERS|unattached_chapter' crates web docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md` lists only the schema history (`003_scanner.sql`), migration 039 and its test, the re-kinded schema test's comment if it keeps the name, and docs that record the past.
- [ ] **Step 3:** Rust tests; web: `./node_modules/.bin/vitest run --project jsdom --reporter=default` and the browser project locally, `./node_modules/.bin/vitest run --project browser --reporter=default tests/Proposals.browser.test.tsx tests/markup.browser.test.tsx` (CI never runs it). **Commit:** "attach-chapters is retired: a loose chapter is read in its entry".

### Task 10: Real material: the prediction, then the run

"Checks that prove it": a copy of the test library, served and scanned, against a prediction written first. 5a's Tachidesk copy is 5c-2's. ~100 calls.

- [ ] **Step 1: The prediction, before any build of HEAD runs on it.** From `ls` of `/home/davey/temp/manga-test/Chapters/` and the series' `Volumes/` and `Raw/`, with PR 2's directory rule and the seeded rules: per series, the entry's member count, its first and last members in place order, its title, the One Piece Cover Stories ranges' places (a series of their own under PR 2), which files read a volume and a chapter, and, for a second run with matching off, which of those join a held volume and which go to the entry. Commit nothing; write `EV/real/prediction.md` with a UTC stamp and `sha256sum` it into the ledger.
- [ ] **Step 2: The run.** Stamp a marker; `cp` the same paths into `BIG/real/library/`; release build of HEAD; a store with one library `Manga`, matching on; `library scan`; then serve and read the series pages and the scan report over HTTP (`/api/library/series/{id}`, `/api/library/scans`). Then matching off through the API, `library scan` again, read again.
- [ ] **Step 3: Compare** per series to the prediction; explain every difference in `EV/real/report.md` before going on; a difference that is a defect stops the task for the controller.
- [ ] **Step 4: The live store again:** `cp` the NAS `library.db` and its `-wal` (never open them in place) into the scratchpad; count members with `chapter_source = 'filename'` (a `vN cM` member), `attach-chapters` proposals, and libraries' `match_by_content`. Count the scan entries the rules read as chapter-only too, which become hashed entry members: with BASE's no-walk `library derive` (PR 2's) on a second copy, read its `unattached_chapter_dirs`: 0 means the rules read no scan entry as chapter-only; "no `attach-chapters` proposal" stood in for these only while `raise` ran at every derive, and after PR 2 a chapter in no series raises none (F19). Then, if HEAD's no-walk `library derive` runs on a copy without reaching the NAS paths, run it and record that it writes, rekeys and folds no work; if it would read files, say so and rely on the counts. Delete the copies.
- [ ] **Step 5: Isolation:** `find /home/davey/temp/manga-test -newer <marker>` prints nothing. Delete `BIG/real` (own Bash call, absolute path).

### Task 11: The gate and the mutation sweep

- [ ] **Step 1: Gate:** `env -u TAIYAKU_CORPUS scripts/check-all.sh >| EV/gate.log 2>&1` as the whole command; its exit status is the verdict; quote the `all green` line. Fix the Rust test count in `docs/status.md` if the gate's count check says so (both sites). The browser project locally over every `*.browser.test.tsx` a task touched.
- [ ] **Step 2: Sweep, under the lock:** `flock /run/user/1000/taiyaku-mutants.lock sh -c 'while pgrep -x cargo-mutants >/dev/null; do sleep 30; done; exec scripts/mutants.sh --since BASE' >| EV/mutants.log 2>&1`. Read the verdict and the unviable count; no verdict reads at face value.
- [ ] **Step 3: Triage** each survivor: kill it with a test (watched failing with the mutant applied by hand), or add it to `docs/mutants-baseline.md` with its reason. Commit fixes before sweeping again (the sweep diffs commits). Gate again after the last fix.

### Task 12: The docs

- [ ] **Step 1: `docs/notes.md`**, "Content matching PR 5c-1: the chapter entry (<date>)" after 5b's: what a chapter is to derive and the entry's group, address, order and title; `vN cM` with matching on and off, why the volume's file is always shown, and why its panel offers no pick on a chapter copy; the owner's split (5c-1, 5c-2) and ruling 2 (copies of a chapter wait for 5e); that a chapter in no series now stands alone as a book, where PR 2 counted it as an unattached chapter directory; the fixture move; the prototype and the owner's words; the real-material run against its prediction; the live store's state at deploy; the sweep and the reviews. Figures only where a later reader needs them.
- [ ] **Step 2: `docs/status.md`** by the open-items ritual (count word, "leaving N", rows, bullets, "What remains"): O189 narrowed (`attach-chapters` gone; what is left is a proposal not open or with no target); O777 closed or left open per Task 5; a row for 5c-2 (Tachidesk's layout as a rule kind of its own, and its real-material check; owner, ruling 1); ruling 2 recorded where O340 and the PR 5 rows carry the copy rule (copies of a chapter wait for 5e, every copy shows until then); **a row from O799: a `regex` rule's `chapter` capture does not order the entry** (only a hand or ComicInfo number does, §1; until it is built an admin fixes a misread number by hand per chapter; controller, F9); rows for what the build, sweep and reviews found, from the next number. A paragraph for this PR beside 5b's. Grep each touched O-number across `docs/` and read every hit.
- [ ] **Step 3:** Gate (Task 11 Step 1). **Commit:** "The notes and the status record content matching PR 5c-1".

### Task 13: Whole-branch review and claim check (controller)

- [ ] A reviewer (opus) over `git diff BASE..HEAD`, every commit; the controller tells the owner it ran and what it found. Fix round; review the fixes; grep each fixed finding's shape across the branch.
- [ ] Pre-merge claim check over the notes section, the status rows and the PR body (short; details to chat), again after every correction, scoped to the correction commit and the body.
- [ ] Main's CI deploys every merge to the NAS: flag 7 and Task 10 Step 4 are the evidence that nothing live moves.

---

## 5c-2, outlined (its own plan and session, after 5c-1 merges; owner, ruling 1)

Calls already made, so its planner need not redo them:

- **Tachidesk's layout is a rule kind of its own,** `builtin-tachidesk` (`match_on` `path`, pattern unused), shown in the rule editor's kind list as PR 2's `builtin-series` is (`web/src/rules.ts`, `RuleList.tsx`). Seed it after every rule (largest ordinal plus one); use the next free migration slot when planning 5c-2. It matches `…/mangas/<Source (LANG)>/<Title>/<file>` anywhere under a root and: sets the series to `<Title>` as a capture, so content may move it and rule 4 does not replace it (`series_was_captured` stays true); fills the language from `LANG`, lower-cased, only where no rule and no root default set one; marks the file a chapter whether or not its name gives a number (a new `Resolved` flag the derive predicate reads), so Dandadan's two files are numberless chapters at the entry's end; and leaves unread an entry under `<dir>/thumbnails/` where `<dir>/mangas/` exists (PR 2's `Shape`), counted in the report. A new source or title directory needs no rule.
- **No copies task** (owner, ruling 2): copies of a chapter (§5) wait for 5e, and O779's rule (read a `same_number` pair only while both sides' current places agree) goes with them. Until then Tachidesk's copies of one chapter all show in the entry, one edition per key (ruling 3).
- **Real material with 5a's Tachidesk copy** (`/home/davey/temp/manga-test/Tachidesk/`), prediction first, as Task 10.
- Gate, sweep, docs, review as Tasks 11 to 13.
