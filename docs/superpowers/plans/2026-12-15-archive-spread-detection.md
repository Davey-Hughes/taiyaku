# Archive Spread Detection Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A scan flags the joined spreads of CBZ and CBR editions, and nothing a reader or a person made is lost when a page becomes a spread.

**Architecture:** `taiyaku-read` returns each archive page's drawn size with the count. `taiyaku-library`'s scan stores the spreads in `scan_entry.layout`, which derive already turns into page flags. The slot, alignment and fold code learns that a whole page can become a spread.

**Tech Stack:** Rust (`taiyaku-read`, `taiyaku-core`, `taiyaku-library`, `taiyaku-serve`), SQLite, `imagesize` (already a dependency).

**Spec:** `docs/superpowers/specs/2026-12-15-archive-spread-detection-design.md`

## Global Constraints

- The spread rule is `taiyaku_core::spread_flags`, unchanged, over one file's pages. No scorer or fingerprint version moves.
- No migration and no new dependency.
- A file holding no `spread` flag takes the scan's. One holding some keeps them, moved with the file.
- A second derive over unchanged files takes no write lock (O272).
- Say "directory", never "folder". Comments say why, with no history (`scripts/check-comments.mjs`).
- Commit messages are plain sentences with no prefix and no attribution line.
- Run Rust tests with `--test-threads=8`. Give the worktree its own `CARGO_TARGET_DIR`.
- Apply by hand the defect each new test names and watch it fail before trusting it.
- O-numbers here, O910 and O911, are provisional: check the coordinator's claims before the status edit and at each rebase.

## Review Focus

1. A volume finished on a last page that is wide: it stays finished after the rescan (Task 2).
2. One unreadable page header before a spread: the flag still lands on the spread's own page (Tasks 1 and 3).
3. The share drops while headers are read: the book keeps its page count and stays in the library (Tasks 1 and 3).
4. A pair aligned by hand whose two editions disagree about a spread: the alignment still reads (Task 4).
5. A volume already being read when its flags arrive: the place opens the same page (Tasks 2 and 3).

---

### Task 1: Page sizes with the count

**Files:**
- Modify: `crates/taiyaku-read/src/page_height.rs` (`archive_heights`, `height_of`)
- Modify: `crates/taiyaku-read/src/pages.rs` (`reader_signature` :36, `Counted` :1086, `count_member` :1104)
- Modify: `crates/taiyaku-read/src/lib.rs` (export)
- Test: `crates/taiyaku-read/src/page_height/tests.rs`, `crates/taiyaku-read/src/tests.rs`

**Interfaces:**
- Produces:

```rust
/// Each page's drawn width and height, with the count.
pub enum PageSizes {
    /// Not measured here: a PDF, whose layout holds its boxes.
    InLayout,
    /// One per page, in page order; None where the header does not read.
    Read(Vec<Option<(u32, u32)>>),
    /// The system failed a read, or the file changed under it.
    TryLater(String),
}
pub struct Counted { pub pages: u32, pub layout: Option<MemberLayout>, pub page_sizes: PageSizes }
pub(crate) fn archive_page_sizes(path: &Path) -> Result<Vec<Option<(u32, u32)>>, String>; // page_height.rs
```

- [ ] **Step 1: Write the failing tests**
  - `an_archives_pages_are_sized_as_they_are_drawn`: a zip of `jpeg_page(100, 150)`, `jpeg_page(200, 150)` and `with_exif_orientation(&jpeg_page(150, 100), 6)` gives `Read(vec![Some((100, 150)), Some((200, 150)), Some((100, 150))])` and `pages: 3`.
  - `a_page_whose_header_does_not_read_keeps_its_place`: the same zip with a page of the bytes `b"not an image"` second gives `None` at index 1 and the double at index 2.
  - `a_rar_is_sized_as_its_zip_is` under `cfg(rar)`: for each of `rar_fixtures()` that counts, `Read` holds one entry per page.
  - `a_pdf_gives_no_page_sizes` under `cfg(pdf)`: `InLayout`.
  - `the_archive_signatures_name_the_size_reading`: the zip and RAR signatures end with `:sizes1`, and the PDF and `epub-reflow` ones are the strings they were.
- [ ] **Step 2: Run them and see them fail**

  Run: `cargo test -p taiyaku-read -- --test-threads=8`. Expected: no `PageSizes`.
- [ ] **Step 3: Implement**
  - Turn `height_of` into `size_of(page) -> io::Result<Option<(u32, u32)>>`, swapping the sides where the orientation turns a quarter. `median_page_height` takes the height of what it reads, so its results do not change.
  - A zip entry the reader refuses is `None` at its index, not skipped. A system read error (`says_nothing` false) is an `Err`.
  - `count_member` counts first, as today. An `Err` from the sizes, or a length other than `pages`, is `TryLater` with the cause; the count stands.
- [ ] **Step 4: Run the crate's tests**, with default features and with `--features rar-libarchive,pdf-hayro`. Expected: PASS.
- [ ] **Step 5: Commit** `Read each archive page's size with its count`

### Task 2: A whole page that becomes a spread keeps what stood on it

**Files:**
- Modify: `crates/taiyaku-core/src/sidecar.rs` (`slot_of` :313, `SlotOf`)
- Modify: `crates/taiyaku-library/src/state.rs` (`resolve_position` :607, `resolve_note` :632, `note_resolves`), `follow.rs` :255, `migrate.rs` :595, `finished.rs` :449, `fold.rs` :2549
- Modify: `crates/taiyaku-serve/src/notes.rs` :338, `progress.rs` :157, :189 and :234
- Test: each file's `tests.rs`; `crates/taiyaku-serve/src/library_api/tests.rs`

**Interfaces:**
- Produces:

```rust
pub enum SlotOf {
    Exact(u32),
    /// A whole page that is now a spread: the spread's first slot in reading order.
    Widened(u32),
    /// A half on a page that is no longer a spread: the page's slot.
    PageOnly(u32),
}
impl SlotOf {
    /// Whether a reader who saw all this anchor names has seen slot `end`.
    pub fn reaches(self, end: u32) -> bool; // Exact(s): s == end; Widened(s): s + 1 == end; PageOnly: false
}
```

- [ ] **Step 1: Write the failing tests**
  - Core, `a_whole_page_now_a_spread_is_widened`: of pages 0 to 3 with page 2 a spread, the anchor of whole page 2 is `Widened(2)` in both directions. Update the assertion at `sidecar/tests.rs` :2185 to match.
  - State, `a_note_on_a_page_that_becomes_a_spread_is_not_stale`: slot = the spread's first, `stale` false, region unchanged. `a_position_on_a_page_past_a_new_spread_keeps_its_page`: stored slot 5 on page 5 reads slot 6 once page 2 is flagged.
  - Finished, `a_volume_finished_on_a_page_that_becomes_a_spread_stays_finished`: a `Comic` end on the last page, whole, still approves once that page is flagged; one on the page before it does not.
  - Serve, `a_finished_place_is_sent_with_its_end_after_its_last_page_becomes_a_spread`, and `a_note_sent_on_a_whole_page_now_a_spread_is_saved_on_it`.
- [ ] **Step 2: Run them and see them fail**

  Run: `cargo test -p taiyaku-core -p taiyaku-library -p taiyaku-serve -- --test-threads=8`
- [ ] **Step 3: Implement**
  - `Widened` reads as `Exact` for a note and a position, and as `PageOnly` did for `follow`.
  - The two end checks use `reaches`. Read every caller of `finished::last_slots`: one that compares a stored slot with the end needs the same rule.
  - Leave no wildcard arm over `SlotOf`, so a new variant is a compile error.
- [ ] **Step 4: Run the three crates' tests.** Expected: PASS.
- [ ] **Step 5: Commit** `Keep places, notes and finished marks on a page that becomes a spread`

### Task 3: The scan stores archive spreads and derive writes them

**Files:**
- Modify: `crates/taiyaku-library/src/layout.rs`, `scan.rs` (`resolve` :4026, `Count`, `pages_of`)
- Create: `crates/taiyaku-library/src/derive/spreads.rs`
- Modify: `crates/taiyaku-library/src/derive.rs` (`unchanged` :3316, `write_work` :3751)
- Test: `layout/tests.rs`, `scan/tests.rs`, `derive/tests.rs`

**Interfaces:**
- Consumes: `PageSizes`, `Counted` (Task 1)
- Produces:

```rust
impl Layout { pub(crate) fn of_archive(sizes: &[Option<(u32, u32)>]) -> Self } // right_to_left: false
// derive/spreads.rs
/// The spread pages each edition of `doc` is to hold on `work_id`, by key: each
/// file's held ones, moved with it, else the scan's. Reads only.
pub(super) fn wanted(conn: &Connection, work_id: i64, doc: &Sidecar) -> Result<BTreeMap<String, BTreeSet<u32>>, String>;
/// Whether an edition `work_id` holds has other spread pages than `wanted`. Reads only.
pub(super) fn differ(conn: &Connection, work_id: i64, wanted: &BTreeMap<String, BTreeSet<u32>>) -> Result<bool, String>;
/// Writes `wanted` over the spread flags `work_id` holds and empties `doc`'s on
/// those editions, so the import restores what stands.
pub(super) fn settle(conn: &Connection, work_id: i64, doc: &mut Sidecar) -> Result<(), String>;
```

- [ ] **Step 1: Write the failing tests**
  - Layout, `a_page_with_no_size_moves_no_flag`: sizes `[single, None, double, single]` give `spreads: [2]`.
  - Scan, `a_scan_stores_an_archives_spreads`: a CBZ with a double third stores `{"rtl":false,"spreads":[2]}`, and one with none stores `{"rtl":false,"spreads":[]}`. Update `a_scan_stores_a_pdfs_layout`, whose `c.cbz` is now `{"rtl":false,"spreads":[]}`.
  - Scan, `a_file_whose_sizes_did_not_read_keeps_its_count`: with `TryLater`, `pages` is the count, `layout` and `counted_by` are NULL, and the next scan reads it again.
  - Derive, `an_archives_wide_pages_are_spreads_on_the_scan_that_admits_it`, and the same archive's work still reads `rtl`.
  - Derive, `a_work_scanned_before_archive_spreads_takes_them_once`: a store whose entry has the old signature and no layout, with a place on page 5. After a scan and a derive the flags are there and the place reads page 5. A second derive changes nothing: assert `conn.total_changes()` is the same before and after.
  - Derive, `an_edition_holding_spreads_keeps_them`: held `[4]`, scanned `[2]`, stays `[4]`, and the work counts as unchanged.
  - Derive, `an_edition_that_gains_a_file_flags_it_and_moves_the_rest`: an edition of one part, held `[1]` by hand where its scan says `[2]`, gains a part of 5 pages before it with a spread at 3 and one of 4 pages after it with a spread at 0. Its spreads are the first part's `3`, the held one moved to `6`, and the last part's first page. Removing the first part moves them back.
  - Derive, `a_reorder_of_an_editions_files_moves_their_spreads`: O871's case, parts `pt 1` and `pt 2`, `pt 1` renamed `pt 3`.
- [ ] **Step 2: Run them and see them fail**

  Run: `cargo test -p taiyaku-library -- --test-threads=8`
- [ ] **Step 3: Implement**
  - `of_archive` runs `spread_flags` over the pages with a size and maps each flag back to its page.
  - `Count` gains `again: Option<String>`, the `TryLater` cause. `resolve` then stores no signature and writes the "will try a file again next time" line.
  - `wanted`: name each file by digest and by its occurrence among the edition's files of that digest, as `MemberPage` does. The scan's spreads of one file are the slice of `doc`'s edition spreads over its pages. A held flag past its file's pages is dropped.
  - `unchanged` returns `Ok(None)` when `differ` is true. `write_work` calls `settle` after `drop_flags_off_old_copies` and before the import. Task 4 adds the alignment rule to `wanted`.
  - Correct the comments that say only a PDF has a layout: `layout.rs`, `scan.rs`'s `Count` and `Resolved`, `import.rs`'s `Scope::Scan`, `unchanged`'s doc, `fold::plan_slots`.
- [ ] **Step 4: Run the crate's tests.** Expected: PASS. Judge any other failure against `main` before calling it old.
- [ ] **Step 5: Commit** `Flag the spreads of CBZ and CBR editions at the scan`

### Task 4: Alignments stay readable under new flags

**Files:**
- Modify: `crates/taiyaku-library/src/derive/joins.rs` (`write_alignments` :1026, `alignment_of` :1271), `derive/spreads.rs`, `derive.rs` (`write_work`)
- Modify: `crates/taiyaku-serve/src/volume_match.rs` (`page_runs`' doc only)
- Test: `derive/joins/tests.rs`, `derive/tests.rs`

**Interfaces:**
- Consumes: `wanted`, `settle` (Task 3)
- Produces:

```rust
/// `runs` less each page pair of which one is a spread and the other is not.
pub(super) fn cut_at_spreads(runs: &[(PageRange, PageRange)], from: &BTreeSet<u32>, to: &BTreeSet<u32>) -> Vec<(PageRange, PageRange)>; // joins.rs
/// Cuts each solver's alignment of `work_id` the flags stopped from reading.
pub(super) fn recut(conn: &Connection, work_id: i64) -> Result<(), String>; // spreads.rs
```

- [ ] **Step 1: Write the failing tests**
  - `a_run_is_cut_where_one_side_is_a_spread`: `(0-5, 0-5)` with from `{2}`, to `{}` gives `(0-1, 0-1), (3-5, 3-5)`; with both `{2}` it is unchanged.
  - `a_joined_pairs_alignment_reads_under_the_scans_flags`: two joined editions, a spread at page 2 on one side only. `Sidecar::runs_of` is `Ok`, page 2 is unpaired, and the stored `Quality` equals `Sidecar::quality_of`.
  - `flags_that_would_break_a_hand_alignment_are_withheld`: `spreads_at` is empty for both its editions, the alignment is as it was, a third edition of the work takes its flags, and a second derive changes nothing.
  - `a_documents_solver_alignment_is_cut_and_not_lost`: an imported solver alignment no join wants reads after the scan, and only the pair that disagrees is unpaired.
- [ ] **Step 2: Run them and see them fail**
- [ ] **Step 3: Implement**
  - `wanted`: an alignment that reads now and would not with the flags wanted blocks when it is by hand, holds a hand run (`fold::holds_hand`, made `pub(crate)`), or names a half. Its two editions then take nothing from the scan and keep what they hold, moved with its file. Check again until nothing changes, since withholding one edition's flags can break another pair.
  - `alignment_of` takes both editions' stored spread sets, cuts with `cut_at_spreads`, and counts `slots`, `paired` and `avg_run` in slots, a spread being two.
  - `write_work` calls `recut` after the import. It rewrites through `import::put_solver_alignment`, keeping the stored `solver`.
- [ ] **Step 4: Run the library and serve tests.** Expected: PASS.
- [ ] **Step 5: Commit** `Keep alignments readable where a scan flags a spread`

### Task 5: Folds onto an edition with scanned flags

**Files:**
- Modify: `crates/taiyaku-library/src/fold.rs` (`Resequenced::place` :1040, `reads_the_same` :1564, `plan_slots`' and `plan_alignments`' docs)
- Test: `crates/taiyaku-library/src/fold/tests.rs`

- [ ] **Step 1: Write the failing tests**
  - `a_whole_page_row_lands_on_the_twins_spread`: a place and a note on page 2 of an unflagged work, folded onto a twin with `[2]`, stand on page 2's first slot.
  - `a_half_with_no_half_on_the_twin_still_refuses_the_fold`.
  - `a_hand_alignment_is_carried_where_both_twins_hold_the_same_spread`, and one where a single side does is still left behind and counted, as is one whose counts even out with spreads at different pages.
  - `a_whole_page_note_on_a_flagged_page_moves_from_the_spreads_first_slot`: the case `SlotPlan::resolved` plans through `resolve_note`, which no test covers.
  - Change the two tests that pin the old refusal: the `progress` case of `a_twin_row_or_alignment_the_new_flags_would_move_refuses_the_fold` now folds, and so does the page 2 case of `a_folded_edition_holding_no_flags_does_not_disagree_with_one_that_holds_them`. Their alignment and page 4 assertions stay.
- [ ] **Step 2: Run them and see them fail**

  Run: `cargo test -p taiyaku-library fold -- --test-threads=8`
- [ ] **Step 3: Implement**
  - `place`: a whole page with no whole slot goes to that page's first slot. A half with no such half is still `None`.
  - Replace `reads_the_same` with the page-pair comparison `derive/spreads.rs` makes: an alignment is carried where it reads on the twins and pairs the same pages as it did (and, when the two works read in opposite directions, where every paired slot that already named a half keeps its halves). Share that code rather than writing a second one.
  - `move_edition`: drop the blanket spread-flag refusal and use `plan_slots` (checking `unplaceable` on source and target and `plan.broken` on target, then applying `write_spreads` and `resequence_rows` on target then source before moving positions and notes), matching `absorb`. Update its doc and the two tests that pinned the old spread refusal.
- [ ] **Step 4: Run the whole library crate.** Expected: PASS.
- [ ] **Step 5: Commit** `Carry whole-page places, notes and alignments onto a twin's spreads`

### Task 6: Real material, documents and the gate

**Files:**
- Modify: `docs/status.md`, `docs/notes.md`, `docs/guide/files.md` (the PDF paragraph), `docs/guide/libraries.md` (:240-254)

- [ ] **Step 1: Check `berserk-v01`.** Copy `library.db` to the task's scratch directory, never writing under `manga-test`. With a release build, scan and serve on `127.0.0.1:4399`. Record: `spreads` is `[8, 21, 58, 83, 94, 127, 150, 163, 180]`; at 1440 × 900 in two-page mode page 8 is alone, `wide: true`, across both cells, at `?w=1536`; its neighbours pair with each other or stand alone. Save a screenshot of page 8 and look at it. Confirm `manga-test/library.db` has the same sha256 before and after.
- [ ] **Step 2: Time the recount.** Scan the copy with `main`'s binary, then this one, and record both times. Time this binary's count over 200 zips on the read-only NAS mount.
- [ ] **Step 3: Write the documents.**
  - Status: O910 opened and closed by this PR (archive spreads); O911 open (directories of loose images get no spread flags). Narrow O144, O395 and O871 (a reorder now moves spread flags with their file; credit flags still stay) to what remains. Update both open counts, the closed list and the test figures.
  - Notes: a dated section with the measurements and the reversed rulings.
  - Guides: spreads are judged from page sizes for CBZ, CBR and PDF, and not for a directory of images; a hand-made alignment keeps the flags off.
- [ ] **Step 4: Run the gate** when the coordinator's queue allows and the one-minute load is under 32: `scripts/check-all.sh`, output to a log file, exit status read from the command itself. Expected last line: `all green`, or `all green, except NOT MEASURED:` and its list.
- [ ] **Step 5: Commit**, then run the whole-branch review and the claim check. Show Davey the findings. Do not push or open a PR before Davey says go.
