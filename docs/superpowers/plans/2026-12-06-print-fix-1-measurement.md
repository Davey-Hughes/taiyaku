# Print fix PR 1: the measurement Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Measure three candidate prints against today's on every line already scored, choose one by the design's fixed rule, freeze it with its bars and a written prediction, and run it once on new material, all in the CLI with no product change.

**Architecture:** A `Variant` switch in `taiyaku-cli`'s one print path (`cache::member_pages`, then `fingerprint::variant::describe_pages_as`), with an fp-cache entry name and field per variant. A new test-only module `match_experiment::print_test` builds each line's pairs and truth from the recorded evidence with each line's own classification code, rescores them under one variant per run, applies the bar and choice rules, writes the frozen files, and scores the new material once behind the existing frozen-file guards.

**Tech Stack:** Rust (`taiyaku-cli`, `image`, `rayon`, `serde_json`), `cargo test --release` for the runs, git for the freeze guards, `unrar`, `bsdtar` and `rsync` for staging.

**Spec:** `docs/superpowers/specs/2026-12-06-print-fix-design.md`, sections "The print variants" and "PR 1: the measurement" (owner-approved 2026-12-06). Code map, with file:line for every claim: `/home/davey/projects/taiyaku/.superpowers/sdd/2026-12-06-o776-print-fix/recon.md`; owner rulings: `progress.md` beside it. O767's scratch code is a reference only: `/home/davey/projects/taiyaku/.superpowers/sdd/2026-12-05-o767-prints/evidence/o767.rs.txt`.

Abbreviations: `W` = the worktree `/home/davey/projects/taiyaku/.claude/worktrees/o776-print-fix` (branch `o776-print-fix`); `ME` = `crates/taiyaku-cli/src/match_experiment`; `PT` = `ME/print_test`; `SDD` = `/home/davey/projects/taiyaku/.superpowers/sdd`; `E` = `SDD/2026-12-06-o776-print-fix/evidence`; `M` = `/home/davey/temp/o776-material`. Commands are written with these short forms; give the shell the absolute paths.

## Global Constraints

- **No product change.** Nothing under `crates/taiyaku-serve`, `crates/taiyaku-library`, `crates/taiyaku-core`, `crates/taiyaku-read` (its `test_support` aside, if a fixture helper is needed) or `web/` changes. With `TAIYAKU_MATCH_PRINT` unset, every CLI path prints exactly as today.
- **The variants, from the spec.** Today (the control); A, per-page ink box; B, per-file ink box (sampled pages, per-side median, no `symmetric`); C, strip join only. A and B also carry the strict strip join. Their names on the command line and in files: `today`, `a`, `b`, `c`.
- **2026-12-09: `c` became `c2` (C′)** by the owner's ruling: C was not eligible and was revised once to C′, the tightened strip join (`tight_strip_runs`) with today's flat border, named `c2`; `c` is refused (`docs/notes.md`, "Print fix PR 1: the measurement (2026-12-09)").
- **Strict strip join**, verbatim: "Inside one archive, a run of images of equal width, each as tall as the first except the last, which is shorter, where the first is wider than tall, becomes one page." The ink box is measured after the join.
- **Ink box:** "the rows and columns where at least 1% of pixels are below 128". Constants: `INK_BELOW = 128` (strictly below), `INK_PERCENT = 1` (a line counts when its ink count × 100 ≥ its length), `MIN_INK_BOX = 8` (a box whose last column is at most 8 past its first, or whose last row is at most 8 below its first, is no box, and the page keeps its size), as O767 measured them.
- **B's sample** is `border_sample` over the archive's entries, as the server reads it; a sampled entry inside a strip run measures the joined page, and a joined page sampled twice is measured once. C's flat border uses the same sample and today's `median_border` (with `symmetric`).
- **Today's bars** are read from the committed files, never retyped: volume line V 0.87 (`ME/volume_test/bar.json`), chapter in volume C 0.9 and copy C 0.5666666666666667 (`ME/chapter_test/bars.json`), pack C 0.49565584854631506 (`ME/bars.json`). Every line's recorded gap is 0.15.
- **Bars per line and variant**, from the spec: "if no wrong pair reaches today's bar, the bar stays. Otherwise it is set again the way that line first set it, the highest wrong pair plus the line's recorded gap." Reaches means at or above. A bar set again above 1.0 is no bar, and that line brings no true pair.
- **The choice**, from the spec: a variant is eligible only if, on every line, it brings at least as many true pairs to that line's bar as today's print does; of the eligible, the one that brings more of 5a's chapters to C 0.9 against a volume holding them wins; B wins a tie or a difference under 5 points; C wins only if neither A nor B is eligible; if none is eligible the lane stops before the held-out run and goes back to the owner with the figures. Points are percentage points of the share of 5a's chapters (dev and held out) that have a true chapter-in-volume pair.
- **Sealed material.** Until the freeze commit exists, nobody reads the new material beyond file names (archive entry names included) and image sizes from headers. Copying bytes is not reading them. No print or score of the new material is computed before the freeze, and the held-out run happens once.
- **The NAS is read-only to this lane.** The NFS mount is read-write, so nothing may write through it: a NAS path appears only as the source of `rsync` or `unrar`, or in a listing, never as a destination or a working directory. The owner's RAR, `/mnt/daveynet/nfs/miscellaneous/torrents/qBittorrentVPN/downloads/complete/DLRAW.TO_Jujutsu Kaisen vol 00-24.rar`, is seeding: never moved, renamed or modified. Large outputs go under `M`.
- **The dev library is read-only too.** `/home/davey/temp/manga-test` is the dev runs' library, and it is kept: never offer to delete it. Its `library.db`, `-wal` and `-shm` keep their size and mtime, and `find /home/davey/temp/manga-test -newer <marker>` prints nothing after the runs.
- **Frozen files are never edited:** `ME/bars.json`, `ME/volume_test/bar.json`, `ME/chapter_test/bars.json`, and the tests holding the server's bars to them, stay as they are; PR 2 points those tests at this lane's files. The new frozen files are `PT/bars.json` and `PT/prediction.json`, written by one commit and never touched again.
- **Tests:** `cargo test -p taiyaku-cli --bin taiyaku <filter> -- --test-threads=8`. Measurement runs: `cargo test --release -p taiyaku-cli --bin taiyaku match_experiment::print_test::<test> -- --exact --nocapture` with the `TAIYAKU_MATCH_*` variables, one run at a time. Every long command writes a log under `E/logs/`, started with `>|`, and nothing is piped through `tail`.
- **The gate:** `env -u TAIYAKU_CORPUS NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8 scripts/check-all.sh >| E/logs/gate-<task>.log 2>&1`, run from `W` as its own command. It passes only when that command exits 0 and the log holds the `all green` line (quote it). Adding a test moves the Rust test count `docs/status.md` gives at two sites (`grep -anE '[0-9]{4} tests|of the [0-9]{4}' docs/status.md`): each task that adds tests sets both from the gate's own count.
- **Every fixture-based test is watched failing against the defect it names:** hand-apply the defect, run the test, see it fail on the named assertion, revert, and log each in `E/logs/task<N>-defects.log`. Each task's Step 5 names its defects.
- **Comments say why only** (`scripts/check-comments.mjs` enforces it, with a per-crate share budget in `scripts/comment-budget.json`): the reason, the invariant, what breaks; history and measurements go to `docs/notes.md`. Clippy runs pedantic on this crate.
- **Shell:** zsh with noclobber; `grep` is a function (use `grep -a`), `ls` is exa (use `/usr/bin/ls`), `cd` is zoxide (never `cd`: give tools absolute paths or a working directory). A delete is its own Bash call naming literal absolute paths.
- **Rows:** O804 to O808 are this lane's. O776 and O778 stay open; they close with PR 2. Notes and status cite no branch SHA (describe the commit or give its UTC time).
- **Parallel agents:** each in its own worktree with its own `CARGO_TARGET_DIR`; never `--amend`. Commit only what the step names.

## Review Focus

1. **A misspelt or empty `TAIYAKU_MATCH_PRINT`** (`A`, `ink`, an empty value) is refused before any page is read, never run as today's print. Task 2's `an_unknown_variant_name_is_refused`.
2. **A run pointed at an fp-cache holding entries**, today's or another variant's: no entry is read across variants, and a measurement run refuses a used cache. Task 2's cache tests; Task 5's `print_dev_refuses_a_used_cache`.
3. **A blank page, or one whose ink box is no wider and no taller than 8 px**, under A or B keeps its full size rather than being cropped to a sliver (a lone page number larger than that may be cropped to; the 8-px rule is what the test pins). Task 1's `a_page_without_an_ink_box_wider_and_taller_than_8_keeps_its_size`.
4. **A pair whose shorter side flips under a variant** (the crop or the join changes slot counts) is matched to its recorded row by its two paths, never dropped or counted twice; and a member that prints under today but fails under a variant stops the run, since a missing pair could be the wrong pair a bar stands on. Task 5's `a_pair_whose_short_side_flips_is_matched_to_its_recorded_row` and `a_member_that_fails_to_print_stops_the_run`.
5. **The held-out run started a second time, after an edit to a frozen file, under another variant, after a member's name-derived field changed, or with a pair still waiting for its truth** is refused before any page is read. Task 9's preflight tests.

---

### Task 1: The three prints

**Files:**
- Create: `crates/taiyaku-cli/src/fingerprint/variant.rs`, `crates/taiyaku-cli/src/fingerprint/variant/tests.rs`
- Modify: `crates/taiyaku-cli/src/fingerprint.rs` (declare `pub mod variant;` beside `mod tests;`); `crates/taiyaku-cli/src/fingerprint/tests.rs:489-580` (factor the pinned-fixture comparison into a `pub(crate)` test helper both test files call)
- Modify: `crates/taiyaku-cli/src/cache.rs:20-45` (`CachedPage` gains `entries`)
- Modify: `docs/status.md` (Rust test count, two sites)

**Interfaces:**
- Consumes: `taiyaku_serve::fingerprint::{Border, border_sample, crop, decode_luma, describe_page, flat_border, median_border, LARGE_PAGE_BYTES}`; `crate::fingerprint::{describe_pages, decode_all}`; `taiyaku_read::Page`.
- Produces. PR 2 lifts the chosen variant's functions into `crates/taiyaku-serve/src/fingerprint.rs` unchanged, so they depend on pixels, sizes and `taiyaku_serve::fingerprint` alone:

```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Variant { Today, InkPage, InkFile, JoinOnly }   // today, a, b, c
impl Variant {
    pub const ALL: [Variant; 4];
    pub fn name(self) -> &'static str;                        // "today" | "a" | "b" | "c"
    pub fn from_name(name: &str) -> Result<Variant, String>;  // exact names; Err lists all four
    pub fn chosen(value: Option<&str>) -> Result<Variant, String>; // None -> Today
    pub fn selected() -> Result<Variant, String>;             // chosen(TAIYAKU_MATCH_PRINT)
}
pub const INK_BELOW: u8 = 128;
pub const INK_PERCENT: u32 = 1;
pub const MIN_INK_BOX: u32 = 8;
pub fn strip_runs(sizes: &[(u32, u32)]) -> Vec<std::ops::Range<usize>>;  // joined runs only, len >= 2
pub fn join_strip(parts: &[image::GrayImage]) -> image::GrayImage;      // stacked top to bottom
pub fn ink_border(page: &image::GrayImage) -> Border;                   // Border::default() when no box
pub fn median_ink_border(seen: &[Border]) -> Border;                     // median_border without symmetric
pub fn sampled_pages(entries: usize, runs: &[std::ops::Range<usize>]) -> Vec<usize>; // page indices
pub fn page_size(bytes: &[u8]) -> Result<(u32, u32), String>;          // from the header alone
pub fn describe_pages_as(pages: &[Page], variant: Variant) -> Result<Vec<CachedPage>, String>;
// cache.rs: CachedPage { width, height, hash, halves, entries: u32 }
//   entries = the archive entries the page spans; serde default 1 and not written
//   when 1, so today's cache entries are byte-identical to before.
```

- [ ] **Step 1: Write the failing tests** in `variant/tests.rs`, on flat `GrayImage::from_fn` images and on pages from `taiyaku_read::test_support::print_page` (whose art has about half its pixels below 128, so its ink box is its art box):

```rust
#[test]
fn a_run_of_strips_ending_in_a_shorter_remnant_is_one_page() {
    let (s, r, p) = ((2228, 1500), (2228, 200), (800, 1200));
    assert_eq!(strip_runs(&[s, s, r, p]), vec![0..3]);
    assert_eq!(strip_runs(&[s, r, s, s, r]), vec![0..2, 2..5]);
    assert_eq!(strip_runs(&[(2228, 1500), (2000, 1500), (2000, 200)]), vec![1..3]);
}
#[test]
fn a_run_without_a_shorter_last_image_is_left_alone() {
    let none: Vec<std::ops::Range<usize>> = vec![];
    let s = (2228, 1500);
    assert_eq!(strip_runs(&[s, s, s]), none);                     // Go-Toubun v04's spreads
    assert_eq!(strip_runs(&[s, s, (2228, 1800)]), none);
    assert_eq!(strip_runs(&[(1000, 1500), (1000, 200)]), none);   // first not wider than tall
    assert_eq!(strip_runs(&[(1500, 1500), (1500, 200)]), none);   // square is not wider
}
#[test]
fn a_joined_strip_stacks_its_parts_in_order() {
    // flat parts: 4x3 of 10, 4x3 of 20, 4x1 of 30
    assert_eq!(joined.dimensions(), (4, 7));
    assert_eq!([joined.get_pixel(0, 2).0[0], joined.get_pixel(0, 3).0[0], joined.get_pixel(3, 6).0[0]], [10, 20, 30]);
}
#[test]
fn the_ink_box_is_the_rows_and_columns_with_one_percent_of_pixels_below_128() {
    // 100x100 white with a black block over x 20..80, y 10..90
    assert_eq!(ink_border(&block), Border { left: 20, right: 20, top: 10, bottom: 10 });
    // plus one pixel of 0 at (5, 50): 1 of 100 in column 5 is 1%
    assert_eq!(ink_border(&block_and_dot_0).left, 5);
    // the same pixel at 128 is not ink
    assert_eq!(ink_border(&block_and_dot_128).left, 20);
}
#[test]
fn a_page_without_an_ink_box_wider_and_taller_than_8_keeps_its_size() {
    assert_eq!(ink_border(&white_100x100), Border::default());
    assert_eq!(ink_border(&block_x20_to_29_y10_to_90), Border::default()); // last column 28 = 20 + 8
    assert_eq!(ink_border(&block_x20_to_30_y10_to_90), Border { left: 20, right: 70, top: 10, bottom: 10 });
}
#[test]
fn the_file_ink_box_is_each_sides_median_and_stays_off_centre() {
    let b = |l, r| Border { left: l, right: r, top: 0, bottom: 0 };
    assert_eq!(median_ink_border(&[b(1, 9), b(3, 7), b(5, 5)]), b(3, 7));
    assert_eq!(median_ink_border(&[b(1, 9), b(3, 7)]), b(3, 9)); // the upper middle, as median_border
    assert_eq!(median_ink_border(&[]), Border::default());
}
#[test]
fn a_sampled_entry_inside_a_run_measures_the_joined_page_once() {
    assert_eq!(sampled_pages(26, &[]), border_sample(26).collect::<Vec<_>>());
    assert_eq!(sampled_pages(26, &[1..4]), vec![0, 1, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22]);
    assert_eq!(sampled_pages(24, &[2..5]), vec![0, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20]);
}
```

  And four over whole members, as encoded PNG pages (`fingerprint/tests.rs`'s `encoded` builds them):
  - `todays_print_and_the_join_alone_describe_the_print_fixture_as_pinned`: `describe_pages_as(fixture, Today)` and `describe_pages_as(fixture, JoinOnly)` both equal `PRINT_FIXTURE` through the shared helper. The fixture holds no strip run, so C must change nothing.
  - `a_strip_run_becomes_one_page_under_every_variant_but_today`: entries strip 300x200 (seed 1), strip 300x200 (seed 2), remnant 300x50 (seed 3), then five 200x300 pages, no bars. Today gives 8 pages, each with `entries` 1. A, B and C give 6 pages; the first has `entries` 3 and, under C, size 300x450; the rest have `entries` 1.
  - `ink_page_crops_each_page_to_its_own_box_and_ink_file_crops_every_page_alike`: three 200x300 pages with bars `[10,10,10,10]`, `[30,10,10,10]` and `[50,10,10,10]` (left, right, top, bottom). Widths: A 180, 160, 140; B 160, 160, 160; C and today 140, 140, 140 (the evened-up flat border). Every height is 280.
  - `an_undecodable_page_fails_the_member_under_every_variant`: a member whose second entry `p01.png` is not an image gives an `Err` naming `p01.png` under each of `Variant::ALL`.

- [ ] **Step 2: Run them to see them fail**

  Run: `cargo test -p taiyaku-cli --bin taiyaku fingerprint::variant -- --test-threads=8 >| E/logs/task1-red.log 2>&1`
  Expected: a compile failure naming `variant`.

- [ ] **Step 3: Implement `variant.rs` and `CachedPage::entries`**

  The module doc says why it exists: candidates the measurement chooses between, kept to pure functions so PR 2 can move the chosen one into the server's print. `describe_pages_as(_, Today)` is `describe_pages` itself. For A, B and C it holds no more than one unit's pixels per worker: sizes come from the headers (`page_size`), runs from the sizes, the file border from the sampled pages decoded on their own (as `common_border` decodes its sample), then each unit (one entry, or a run's entries joined) is decoded and described in parallel, and a unit holding an entry at or above `LARGE_PAGE_BYTES` runs alone. A page whose decoded size differs from its header's is an error naming it, since the runs were cut on the header sizes. Every crop goes through `describe_page(page, border)`, with: C, `median_border` of `flat_border` over `sampled_pages`; B, `median_ink_border` of `ink_border` over the same pages; A, each page's own `ink_border`.

- [ ] **Step 4: Run the tests to see them pass**

  Run: as Step 2, to `task1-green.log`. Expected: `test result: ok`, every new test listed.

- [ ] **Step 5: Watch each defect fail, then revert it**

  One at a time: (1) join a run whose last image is not shorter: `a_run_without_a_shorter_last_image_is_left_alone` fails; (2) ink as `<= 128`: the 128-pixel assertion fails; (3) `.symmetric()` in `median_ink_border`: the off-centre test and B's widths fail; (4) sample entries instead of pages: `a_sampled_entry_inside_a_run_measures_the_joined_page_once` fails; (5) C measuring `ink_border` for `flat_border`: the print-fixture test fails.

- [ ] **Step 6: Gate, then set the test count**

  Run the gate to `gate-task1.log`; set both test-count sites in `docs/status.md` from its count, and run it again if they moved. Expected: exit 0 and the `all green` line.

- [ ] **Step 7: Commit**

```bash
git add crates/taiyaku-cli/src/fingerprint.rs crates/taiyaku-cli/src/fingerprint/ crates/taiyaku-cli/src/cache.rs docs/status.md
git commit -m "The three candidate prints, in the CLI only"
```

### Task 2: A cache per variant

**Files:**
- Modify: `crates/taiyaku-cli/src/cache.rs:47-90` (`CachedMember`, `entry_path`, `member_pages`)
- Test: `crates/taiyaku-cli/src/cache/tests.rs`
- Modify: `docs/status.md` (test count)

**Interfaces:**
- Consumes: `variant::{Variant, describe_pages_as}` (Task 1).
- Produces:

```rust
// CachedMember gains print: Option<String>, None for today and Some(name) otherwise;
// serde default and not written when None, so today's entries are byte-identical.
// The file is {digest}.json for today and {digest}.{name}.json otherwise.
pub fn member_pages_as(root: &Path, member: &Path, variant: Variant)
    -> Result<(Vec<CachedPage>, bool), String>;  // reads only an entry whose version, digest and print agree
pub fn member_pages(root: &Path, member: &Path)
    -> Result<(Vec<CachedPage>, bool), String>;  // member_pages_as(root, member, Variant::selected()?)
```
- **2026-12-06: `member_pages` reads no environment variable** by Task 2's ruling: it is today's print, `member_pages_as(root, member, Variant::Today)`, and a caller that prints a variant calls `member_pages_as` itself, so the switch the Architecture line places in `cache::member_pages` is in `member_pages_as` (the lane's SDD ledger, `.superpowers/sdd/2026-12-06-o776-print-fix/sdd-workspace/progress.md`, Task 2).

- [ ] **Step 1: Write the failing tests**, on `member_of_three_pages` as the file's tests do:
  - `a_variant_never_reads_todays_entry`: `member_pages_as(_, _, Today)` writes an entry; `member_pages_as(_, _, InkFile)` reports `false` for cached; today's file is byte-for-byte unchanged, and `{digest}.b.json` now exists.
  - `today_never_reads_a_variants_entry`: the same, the other way round.
  - `an_entry_whose_print_disagrees_with_its_name_is_ignored`: copy `{digest}.b.json` over `{digest}.json`; `member_pages_as(_, _, Today)` decodes again.
  - `todays_entry_is_written_as_before`: today's JSON has no `print` key and no `entries` key, so the recorded caches stay readable.
  - `an_unknown_variant_name_is_refused`: `Variant::chosen(Some("A"))` and `Variant::chosen(Some(""))` are `Err`, the message naming `today, a, b, c`; `Variant::chosen(None)` is `Ok(Variant::Today)`.
- [ ] **Step 2: Run them to see them fail**: `cargo test -p taiyaku-cli --bin taiyaku cache:: -- --test-threads=8 >| E/logs/task2-red.log 2>&1`. Expected: a compile failure on `member_pages_as`.
- [ ] **Step 3: Implement** the signatures above. `CACHE_VERSION` stays 1: the print field, not the version, keeps variants apart, so the recorded caches stay valid for the control.
- [ ] **Step 4: Run them to see them pass**, to `task2-green.log`, with the existing cache and fingerprint tests.
- [ ] **Step 5: Watch each defect fail, then revert it**: (1) drop the `print` comparison on read: `an_entry_whose_print_disagrees_with_its_name_is_ignored` fails; (2) name every variant's file `{digest}.json`: `a_variant_never_reads_todays_entry` fails; (3) take an unknown name as `Today`: `an_unknown_variant_name_is_refused` fails.
- [ ] **Step 6: Gate and test count**, as Task 1 Step 6, to `gate-task2.log`.
- [ ] **Step 7: Commit** `crates/taiyaku-cli/src/cache.rs`, `crates/taiyaku-cli/src/cache/tests.rs` and `docs/status.md`; message "An fp-cache entry per print variant".

### Task 3: The volume and pack lines, from the recorded evidence

**Files:**
- Create: `ME/print_test.rs` (module doc, environment, constants, submodules), `PT/lines.rs`, `PT/tests.rs`
- Modify: `crates/taiyaku-cli/src/match_experiment.rs` (`mod print_test;`); visibility only, no behaviour, where a line's own reader is private: `ME/volume_test/bar.rs` (`read_pr1`, `Pr1Row`), `ME/volume_test/run.rs` (`read_scores`, `PairRow`), `ME/score.rs` (`sub_class`)
- Modify: `docs/status.md` (test count)

**Interfaces:**
- Consumes: `manifest::{Manifest, Member, Adjudication, Kind, label}`; `volume_test::bar::{read_pr1, Pr1Row}`; `volume_test::run::{read_scores, PairRow}`; `volume_test::members::{committed, PairClass, TestMember}`; `score::sub_class`; `features::containment_score`; `rule::{Rule, GAP}`; `refuse_unusable`.
- Produces:

```rust
// print_test.rs
const RECORDED_PR1: &str = "content-matching-evidence";        // dev/ and held-out/ scores.tsv
const RECORDED_O340: &str = "content-matching-o340-evidence";  // scores.tsv
const RECORDED_5A: &str = "content-chapters-test-evidence";    // dev/ and held-out/ scores.tsv
const RECORDED_O767: &str = "2026-12-05-o767-prints/evidence";
fn recorded() -> Option<PathBuf>;  // TAIYAKU_MATCH_RECORDED (SDD), refused unless an absolute directory

// lines.rs
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub(super) enum Line { Volume, ChapterInVolume, Copy, Pack }
impl Line {
    pub(super) const ALL: [Line; 4];
    pub(super) fn name(self) -> &'static str;   // "volume", "chapter-in-volume", "copy", "pack"
    pub(super) fn today_bar(self) -> f64;       // from the three committed bars files
    pub(super) fn bar_setters(self) -> &'static [Source]; // the sources its bar was first set on
}
pub(super) const GAP: f64 = 0.15;
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub(super) enum Source { Pr1Dev, Pr1HeldOut, O340, FiveADev, FiveAHeldOut, O767 }
#[derive(Debug, Clone, PartialEq)]
pub(super) struct Recorded { pub score: f64, pub a_slots: u32, pub b_slots: u32 }
#[derive(Debug, Clone, PartialEq)]
pub(super) struct LinePair {
    pub line: Line, pub source: Source, pub a: String, pub b: String, // paths as recorded
    pub truth: bool, pub kind: String, pub recorded: Recorded,
}
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub(super) struct Reader { pub path: String, pub ltr: bool }
pub(super) fn pr1_pairs(m: &Manifest, dev: &str, held_out: &str) -> Result<Vec<LinePair>, String>;
pub(super) fn o340_pairs(members: &[TestMember], scores: &str, verdicts: &[Adjudication])
    -> Result<Vec<LinePair>, String>;
pub(super) fn family(path: &str) -> &'static str;
pub(super) fn readers(lists: &[Vec<Reader>]) -> Result<Vec<Reader>, String>; // union; a path read both ways is refused
```

  Decisions the code cannot tell the implementer:
  - `bar_setters`: Volume `[Pr1Dev, Pr1HeldOut]` (O340's bar came from both, through `volume_test::bar::derive`); ChapterInVolume and Copy `[FiveADev]`; Pack `[Pr1Dev]`.
  - **PR 1's pairs.** The volume line takes rows of two `Kind::Volume` members whose label agrees with the manifest (the checks `volume_test::bar::derive` makes), with truth from the `volume` cell (positive true, negative wrong, `-` off the line), score V from the integers (`Pr1Row::v`), and kind `sub_class(Rule::Volume, …)`. The pack line takes rows whose `pack` cell is positive or negative, their labels checked the same way, with score C from `long_paired`, `a_slots` and `span_b` (`containment_score`) and kind `pack`. Readers come from `manifest.json`'s members.
  - **O340's pairs**, all on the volume line: `PairClass::True` true; `Wrong` and `DifferentSplit` wrong, except a `Wrong` pair `volume_test/verdicts.json` calls the same, which is true; `Damaged` off the line. Score V from the integers. Kind: `edition_kind` without its series (`raw-en`, `bw-colour`, `bw-collection`), `-` for a wrong pair.
  - **`family`**, the kind of copy a path names, the first rule that applies: a segment `Mangakakalot (EN)` or a file-name prefix `Mangakakalot_` gives `mangakakalot`; a file name whose scanlator prefix (the text before its first `_`) is `Official` or `VIZ Media` gives `official`; `MangaPlus` or `MANGA Plus` gives `mangaplus`; first segment `Raw` gives `raw`; first segment `Volumes` gives `volume`; anything else `scanlation`.

- [ ] **Step 1: Write the failing tests** in `PT/tests.rs`, on small tables in each line's own format (PR 1's header is `volume_test::bar`'s `COLUMNS`, O340's is `volume_test::run`'s `SCORES_COLUMNS`) and a two-series manifest built as `volume_test/tests.rs` builds its own:
  - `pr1_rows_join_the_volume_line_by_their_volume_cell_and_the_pack_line_by_their_pack_cell`: a positive and a negative volume row, a pack-positive row and a chapter-against-volume row give two volume pairs with truths `[true, false]`, one pack pair, and nothing for the chapter row.
  - `a_volume_score_comes_from_the_integers_not_the_printed_cell`: `long_paired` 2 of 3 slots printed as `0.666667` gives `score == 2.0 / 3.0`.
  - `o340_rows_judge_wrong_and_different_split_as_wrong_and_damaged_off_the_line`: one row of each class; a "same" verdict on the `Wrong` row makes it true; the `Damaged` row is absent.
  - `family_names_the_source_of_a_copy`: `Chapters/Sousou no Frieren - Fan Translated/Sousou no Frieren - Fan Translated - c029.cbz` scanlation; `Tachidesk/mangas/Comix (EN)/RuriDragon/Official_Chapter 12.cbz` official; `Tachidesk/mangas/Comix (EN)/RuriDragon/VIZ Media_Chapter 12_ Chapter 12 - Volume 2 (1r0n).cbz` official; `Tachidesk/mangas/Comix (EN)/RuriDragon/MangaPlus_Chapter 12_ Making Something Fun for Everyone.cbz` mangaplus; `Tachidesk/mangas/Mangakakalot (EN)/Sousou No Frieren/Chapter 120.cbz` mangakakalot; `Raw/RuriDragon/DLRAW.NET-Ruri Dragon v01s.cbz` raw; `Volumes/RuriDragon/RuriDragon - v02 (2025).cbz` volume; and an invented `Tachidesk/mangas/Mangakakalot (EN)/X/Official_Chapter 1.cbz` mangakakalot.
  - `todays_bars_are_read_from_the_committed_files`: `today_bar` gives 0.87, 0.9, 0.5666666666666667 and 0.49565584854631506; `GAP` equals `rule::GAP` and the `gap` of the two bars files that record one.
  - `a_member_read_in_two_directions_is_refused`: `readers` over two lists giving one path `ltr` true and false is an `Err` naming it.
- [ ] **Step 2: Run them to see them fail**: `cargo test -p taiyaku-cli --bin taiyaku match_experiment::print_test -- --test-threads=8 >| E/logs/task3-red.log 2>&1`.
- [ ] **Step 3: Implement** `print_test.rs` and `lines.rs` to the interfaces above. The module doc names the spec and says the module reads recorded evidence and new material and decides nothing a product runs.
- [ ] **Step 4: Run them to see them pass**, to `task3-green.log`.
- [ ] **Step 5: Watch each defect fail, then revert it**: (1) the score from the printed V cell; (2) `Damaged` taken as wrong; (3) the owner's "same" ignored; (4) the `Mangakakalot (EN)` rule moved after the scanlator-prefix rule.
- [ ] **Step 6: Gate and test count**, to `gate-task3.log`.
- [ ] **Step 7: Commit** the new files, `match_experiment.rs`, the visibility changes and `docs/status.md`; message "The print measurement's volume and pack lines".

### Task 4: The chapter lines, from 5a and O767

**Files:**
- Modify: `PT/lines.rs`, `PT/tests.rs`
- Create: `PT/o767_pairs.json` (the 23 pairs of `SDD/2026-12-05-o767-prints/evidence/spec.json`, each with its line, truth and recorded base figures)
- Modify: `ME/chapter_test/bars.rs:228-262` (let `classes` serve rows of either split; visibility only), `docs/status.md`

**Interfaces:**
- Consumes: Task 3's `Line`, `Source`, `LinePair`, `Recorded`, `Reader` and `family`; `chapter_test::run::{read_scores, PairRow, read_verdicts}`; `chapter_test::bars::{classes, Class}`; `chapter_test::members::manifest`.
- Produces:

```rust
pub(super) fn five_a_pairs(m: &Manifest, dev: &str, held_out: &str, verdicts: &[Adjudication])
    -> Result<Vec<LinePair>, String>;
pub(super) fn o767_pairs(json: &str) -> Result<Vec<LinePair>, String>;
// o767_pairs.json: [{ "name", "a", "b", "ltr", "line", "truth", "c", "a_slots", "b_slots" }]
```

  Decisions:
  - **5a's pairs**, dev and held out alike: lines 1 and 2's class (`chapter_in_volume_class`, a chapter of at least `MIN_CHAPTER_SLOTS` against a volume) and line 3's (`copy_rule_class`), exactly as `bars::classes` reads them, under every verdict in `chapter_test/verdicts.json`. Positive true, Negative wrong, Unlabelled or none off the line. Score C from the integers (`containment_score(long_paired, a_slots, span_b)`). Kind on chapter in volume: `"{family(chapter)} in {family(volume)}"`; on copy, the two families sorted and joined by `+`.
  - **O767's pairs.** Chapter in volume, true: `c029-v04`, `c120-v13`, `mk120-v13`, `rd12-mp-v02`, `rd12-off-v02`, `rd12-viz-v02`, `go029-v04`. Copy, true: `c120-mk120`, `rd12-mp-off`, `rd12-mp-viz`, `rd12-off-viz`. Chapter in volume, wrong: the nine `N-` pairs of a chapter and a volume. Copy, wrong: `N-c029-c030`, `N-rdmp12-mp14`, `N-rdoff12-off14`. The recorded figures are the `base-member-base` rows of `variants-positive.txt` and `variants-negative.txt` in that evidence directory. A pair 5a's tables also hold is kept once, as 5a's.

- [ ] **Step 1: Write the failing tests**:
  - `five_a_rows_take_the_chapter_rules_classes_under_the_owners_verdicts`: a manifest built as `chapter_test/tests.rs` builds its own (a chapter c001 in v01, volumes v01 and v02, a copy of c001 from a second source, a chapter c002, a chapter of 7 slots) and a dev table in 5a's format. c001 against v01 is true and against v02 wrong on chapter in volume; the 7-slot chapter is off that line; the two c001s are true on copy; c001 against c002 is off copy; an unlabelled pair the owner called the same is true.
  - `held_out_rows_are_classed_as_dev_rows_are`: the same rows held out, with a held-out verdict, give the same truths under `Source::FiveAHeldOut`.
  - `the_o767_pairs_load_on_their_lines`: 23 pairs; chapter in volume 7 true and 9 wrong; copy 4 true and 3 wrong; `rd12-mp-v02`'s recorded C is 0.947368 (to 1e-6) with 19 and 193 slots; `c029-v04`'s is 0.
- [ ] **Step 2: Run them to see them fail** (`task4-red.log`). **Step 3: Implement.** **Step 4: Run them to see them pass** (`task4-green.log`).
- [ ] **Step 5: Watch each defect fail, then revert it**: (1) held-out verdicts dropped; (2) the 8-slot gate dropped; (3) an O767 copy negative put on chapter in volume.
- [ ] **Step 6: Gate and test count** (`gate-task4.log`). **Step 7: Commit**; message "The print measurement's chapter lines".

### Task 5: Rescoring, the slot report and the choice

**Files:**
- Create: `PT/rescore.rs`, `PT/choose.rs`
- Modify: `ME/print_test.rs` (entry points `print_dev` and `print_choice`), `PT/tests.rs`, `docs/status.md`

**Interfaces:**
- Consumes: Tasks 3 and 4's tables and `readers`; `Variant::selected` (Task 1); `lookup::{edition_paths, Print}` and `crate::cached_edition`, the path every line prints through; `features::{oriented, aligned}`; `volume_test::run::cache_is_unused`; `material`, `stamp`.
- Produces:

```rust
#[derive(Debug, Clone, PartialEq)]
pub(super) struct Rescored { pub pair: LinePair, pub score: f64, pub a_slots: u32, pub b_slots: u32 }
pub(super) fn score_pair(line: Line, a: &str, b: &str, prints: &HashMap<String, lookup::Print>)
    -> Result<(f64, u32, u32), String>;  // the score, and a's and b's slots in the order given
pub(super) fn rescore(pairs: &[LinePair], prints: &HashMap<String, lookup::Print>) -> Result<Vec<Rescored>, String>;
pub(super) fn control(rescored: &[Rescored]) -> Vec<String>; // a line per pair whose score (to 6 places) or slots moved
#[derive(Debug, Clone, PartialEq)]
pub(super) struct LineResult {
    pub line: Line, pub bar: Option<f64>, pub reset: bool,
    pub highest_wrong: Option<(String, String, f64)>, pub trues: usize, pub trues_at_bar: usize,
}
pub(super) fn line_result(rescored: &[Rescored], line: Line) -> LineResult;
pub(super) fn highest_wrong<'r>(rescored: &'r [Rescored], line: Line, sources: &[Source]) -> Option<&'r Rescored>;
pub(super) fn chapters_brought(rescored: &[Rescored], at: f64) -> (usize, usize); // 5a chapters at >= at, of those with a true pair
pub(super) const LEAD: f64 = 5.0;  // percentage points
#[derive(Debug, Clone, PartialEq)]
pub(super) enum Choice { Chosen(Variant), NoneEligible }
pub(super) fn choose(results: &BTreeMap<Variant, (Vec<LineResult>, (usize, usize))>) -> Choice;
// Entry points, skipping when TAIYAKU_MATCH_LIBRARY is unset as the others do:
//   print_dev     one variant (TAIYAKU_MATCH_PRINT) into <TAIYAKU_MATCH_EVIDENCE>/<name>/:
//                 fp-cache/, scores.tsv, slots.tsv, and control.txt under today
//   print_choice  reads the four scores.tsv and writes <TAIYAKU_MATCH_EVIDENCE>/choice.txt
```

  Decisions:
  - `score_pair` finds a pair's two prints by path, orients them with `oriented` on (path, slots) and aligns them with `aligned`, as every line's scorer does; the score is V on the volume line and C on the rest. `rescore` runs it over the dev tables, the held-out run over its own pairs. A pair is one unordered pair of paths, and `Rescored`'s slots are the recorded a's and b's whichever side is shorter.
  - `print_dev` refuses, before any page is read, an output directory already holding `scores.tsv`, a used fp-cache (`cache_is_unused`), and a reader whose path is missing under the library. It prints every reader in parallel (as `volume_test::control::fresh_prints` does), refuses any cache hit, and stops naming any member that fails. `scores.tsv` opens with the stamp and the variant, then one row per pair: line, source, a, b, truth, kind, recorded score, score, slots. `slots.tsv` holds each reader's path, pages, entries and slots. Under today it also writes `control.txt`: each source's pair count and its mismatches from `control`, and per line the `highest_wrong` over `bar_setters` beside the pair and score its bars file records (for pack, whose file records only the bar, that pair's score plus `GAP` beside the bar); the test fails on any mismatch or any of the four that differs.
  - `choice.txt` gives, per line and variant, the bar and whether it was kept, the highest wrong pair, and true pairs at the bar against today's; per variant, the 5a count and share; every volume whose slot count differs from today's, with both counts; and the choice, with the clause of the rule that made it.

- [ ] **Step 1: Write the failing tests**:

```rust
#[test] fn a_line_keeps_its_bar_while_its_highest_wrong_pair_is_under_it()
    // volume: wrong 0.8699 -> bar Some(0.87), reset false
#[test] fn a_wrong_pair_at_the_bar_sets_it_again_at_that_pair_plus_the_gap()
    // copy: wrong 0.5666666666666667 -> bar Some(0.5666666666666667 + GAP), reset true;
    // a true pair at 0.70 not counted, one at 0.72 counted
#[test] fn a_bar_set_again_over_one_brings_no_true_pair()
    // chapter in volume: wrong 0.9 -> bar None, trues_at_bar 0
#[test] fn a_variant_is_eligible_only_if_every_line_brings_as_many_true_pairs_as_today()
    // A one short on pack alone -> not chosen; B equal everywhere -> Chosen(InkFile)
#[test] fn b_wins_unless_a_brings_five_points_more_of_5as_chapters()
    // of 1000: A 600, B 551 -> B; A 600, B 550 -> A; equal -> B; B 610, A 600 -> B
#[test] fn c_wins_only_when_neither_a_nor_b_is_eligible()
#[test] fn with_no_variant_eligible_the_lane_stops()            // -> NoneEligible
#[test] fn the_choice_counts_5as_chapters_alone()               // an O767 true pair at 1.0 moves nothing
#[test] fn a_pair_whose_short_side_flips_is_matched_to_its_recorded_row()
#[test] fn the_control_names_a_pair_whose_score_moved()
#[test] fn print_dev_refuses_a_used_cache()
#[test] fn a_member_that_fails_to_print_stops_the_run()
```

  The last two run `print_dev`'s inner function over a scratch library of fixture archives (`taiyaku_read::test_support::cbz_pages`) and a table of two pairs.
- [ ] **Step 2: Run them to see them fail** (`task5-red.log`). **Step 3: Implement.** **Step 4: Run them to see them pass** (`task5-green.log`).
- [ ] **Step 5: Watch each defect fail, then revert it**: (1) "reaches" as `>` instead of `>=`; (2) `LEAD` compared with `>` (the 5.0 case); (3) the choice count taking every source; (4) pairs matched as ordered (a, b).
- [ ] **Step 6: Gate and test count** (`gate-task5.log`). **Step 7: Commit**; message "Rescore every scored line under one print, and choose".

### Task 6: The dev runs

Operational: no code, and the evidence stays outside the repository.

**Files:** none in the repository. Writes `E/dev/` and `E/logs/`; updates `SDD/2026-12-06-o776-print-fix/progress.md`.

**Interfaces:**
- Consumes: `print_dev` and `print_choice` (Task 5).
- Produces: `E/dev/{today,a,b,c}/scores.tsv`, `E/dev/today/control.txt` and `E/dev/choice.txt`, which Task 10's freeze reads.

Every run, from `W`: `TAIYAKU_MATCH_LIBRARY=/home/davey/temp/manga-test TAIYAKU_MATCH_EVIDENCE=E/dev TAIYAKU_MATCH_RECORDED=SDD TAIYAKU_MATCH_PRINT=<name> cargo test --release -p taiyaku-cli --bin taiyaku match_experiment::print_test::print_dev -- --exact --nocapture >| E/logs/print-dev-<name>.log 2>&1`, one at a time.

- [ ] **Step 1: Preconditions.** The tree is clean at Task 5's commit. Create `E/dev` and `E/logs`. Write `stat` of `/home/davey/temp/manga-test/library.db` and its `-wal` and `-shm` to `E/logs/isolation-before.txt`, and `touch E/logs/isolation-marker`.
- [ ] **Step 2: The control.** Run with `today`. Expected: exit 0; `control.txt` gives 0 mismatches for every source, and each bar's recorded pair reproduced: volume 0.72 (`[Oshi no Ko] - Fan Translated` v10 against v12), chapter in volume 0.75 (Go-Toubun fan c068.5 against Raw v03), copy 0.4166666666666667 (Kaguya-sama v5 c50.5 against Go-Toubun fan c050.5), and pack, whose highest wrong pair plus 0.15 gives 0.49565584854631506. **A mismatch stops the lane here**: report it to the controller; no variant runs on an instrument that does not reproduce.
- [ ] **Step 3: A, B and C**, in that order, each to its own log. Expected: exit 0, and a `scores.tsv` with as many rows as today's.
- [ ] **Step 4: Isolation.** `stat` again into `isolation-after.txt` (sizes and mtimes equal), and `find /home/davey/temp/manga-test -newer E/logs/isolation-marker` prints nothing.
- [ ] **Step 5: The choice.** Run `print_choice` (the same variables, no `TAIYAKU_MATCH_PRINT`) to `print-choice.log`. **If no variant is eligible, stop**: the controller takes `choice.txt`'s per-line figures to the owner, and nothing after this task runs until the owner rules. Otherwise the controller tells the owner the choice and its figures in a few lines (the rule was fixed before the runs, so the freeze needs no ruling) and records it in `progress.md`.

### Task 7: The new material, by name

**Files:**
- Create: `PT/held_out.rs`
- Modify: `ME/print_test.rs` (entry points `draft_print_members`, `print_truth_by_names`, `print_strip_check`), `PT/tests.rs`, `docs/status.md`

**Interfaces:**
- Consumes: `Line` and `family` (Task 3); `variant::{page_size, strip_runs}` (Task 1); `lookup::edition_paths`; `taiyaku_read::read_edition`.
- Produces:

```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub(super) enum NewKind { Volume, Raw, Chapter, Omnibus }
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct NewMember {
    pub path: String, pub series: String, pub kind: NewKind,
    pub number: Option<String>,   // as named: "00", "054", "1"
    pub part: Option<u32>,        // a chapter cut into parts
    pub family: String, pub ltr: bool,
    pub holds: Vec<String>,       // an omnibus's singles, by path, from the titles in the names
    // the truth, which Task 11 may fill after the freeze:
    pub in_volume: Option<String>, pub after_volumes: bool, pub truth: Option<String>,
    pub holds_truth: Option<Vec<String>>, // an omnibus's singles from its contents pages (Initial D), set in Task 11
}
pub(super) struct DirRow { pub dir: &'static str, pub series: &'static str, pub kind: NewKind, pub ltr: bool }
pub(super) const ROWS: &[DirRow];               // filled in Task 8, from the names
pub(super) const PARTNERS: &[(&str, &str)];     // a series judged wrong against another's
#[derive(Debug, Clone, PartialEq)]
pub(super) struct HeldPair {
    pub line: Line, pub a: String, pub b: String, pub truth: Option<bool>, // None: awaits its truth
    pub kind: String, pub built_in: Option<&'static str>,
}
pub(super) fn draft(paths: &[String]) -> (Vec<NewMember>, Vec<String>); // and the names it could not read
pub(super) fn chapters_in_page_names(entries: &[String]) -> Vec<String>; // "c069 (v14)" -> "069"
pub(super) fn held_pairs(members: &[NewMember]) -> Result<Vec<HeldPair>, String>;
pub(super) fn name_digest(members: &[NewMember]) -> String; // sha256 of every field but the four truth fields
// the members live in PT/members.json
```

  The pair rules, with the spec's built-in wrong pairs named per line:
  - **Volume:** each raw volume against the English volume of its number (true) and of each neighbouring number (wrong, `"neighbour"`); raw v00 against English v00 (Jujutsu Kaisen 0) and v01. Kind `raw-en`. The same rule holds for every raw series staged (Jujutsu Kaisen; Kimetsu no Yaiba and the Square Enix Kusuriya if they arrived). The Shogakukan Kusuriya raws (`nazotokitecho`), a different drawing of the same story, are wrong against the Square Enix English volume of their number and its neighbours (`"other adaptation"`, kind `raw-en`). English volumes of partner series, every volume of one against every volume of the other, are wrong (`"spin-off"`, kind `en-en`): Kimetsu Gakuen against Kimetsu no Yaiba; Goblin Slayer, Year One and Gaiden 2 against one another.
  - **Chapter in volume:** each chapter, whole or part, against every English volume of its series and of its partner's (wrong, `"partner"`). True only against its `in_volume`; wrong against the rest, and against every volume where `after_volumes` (`"newer than any volume"`: Akane-banashi 228 to 232, Kusuriya 70 to 80); `None` while its truth is unset. Kind `"{family} in volume"`.
  - **Copy:** whole chapters of one number. Same series: true, kind the two families sorted and joined by `+`. Partner series: wrong, `"partner"` (Jujutsu Kaisen 0's 1 to 4 against the main series', Year One against Goblin Slayer, Maomao's Notes against the Square Enix Kusuriya). Any other series: wrong, `"same number, other series"`. Parts stay off the copy line: a part is neither a copy of its chapter nor a wrong pair.
  - **Pack:** each Legendary Edition omnibus against each Zelda single: true only where `holds` lists it (neither `is_omnibus_name` nor numbering is used), else wrong (`"other game"`). Kind `pack`. Each of Initial D's 11 omnibus volumes against each of its 48 singles: true only where `holds_truth` lists it, else wrong (`"not inside"`); `None` while `holds_truth` is unset (the names carry no range).
  - `PARTNERS`: Jujutsu Kaisen 0 to Jujutsu Kaisen; Year One to Goblin Slayer; Gaiden 2 to Goblin Slayer and to Year One; Kimetsu Gakuen to Kimetsu no Yaiba; Maomao's Notes (chapters and Shogakukan raws) to Kusuriya (Square Enix). The series keys are fixed in Task 8 with `ROWS`.
  - `print_strip_check` reads each archive's entries through `read_edition` and takes only `page_size` of each, decoding nothing, then `strip_runs`; it writes one row per archive (path, entries, runs, pages after the join) to `<TAIYAKU_MATCH_EVIDENCE>/strips.tsv`, with a count per family. `print_truth_by_names` lists each English volume's entry names alone and sets `in_volume` and `truth: "name"` for each chapter its page names carry.

- [ ] **Step 1: Write the failing tests**, on synthetic members:
  - `a_raw_volume_is_true_against_its_number_and_wrong_against_its_neighbours`: raws v00 to v02 and English v00 to v03: raw v01 against v00 wrong, v01 true, v02 wrong; no pair of raw v01 and v03.
  - `a_chapter_is_true_only_in_the_volume_its_truth_names`; `a_chapter_newer_than_any_volume_is_wrong_against_all`; `a_partner_series_chapter_is_wrong_against_the_other_series_volumes` (built_in `"partner"`).
  - `a_chapter_without_truth_leaves_its_pairs_waiting`: truth `None`.
  - `copies_pair_whole_chapters_of_one_number`: an official c1 and a scanlation c1 true (`official+scanlation`); Jujutsu Kaisen 0 c1 against Jujutsu Kaisen c1 wrong (`"partner"`); Kimetsu c1 against Jujutsu Kaisen c1 wrong; part 1 of c1 in no copy pair.
  - `an_omnibus_holds_only_the_singles_its_truth_lists`: Legendary v03 holding singles v03 and v09: both true, single v04 wrong.
  - `an_omnibus_without_its_contents_waits_for_its_truth`: an Initial D omnibus with `holds_truth` `None`: every pair's truth `None`.
  - `a_spin_off_volume_is_wrong_against_every_main_volume`: Kimetsu Gakuen v01 and v02 against Kimetsu v01 to v03: six wrong pairs, built_in `"spin-off"`.
  - `an_other_adaptation_raw_is_wrong_against_its_number`: a Shogakukan raw v02 against Square Enix English v01 to v03: three wrong pairs, built_in `"other adaptation"`.
  - `chapters_in_page_names_reads_the_kusuriya_form`: entries `c069 (v14) - p001.jpg`, `c069 (v14) - p002.jpg` and `c070 (v14) - p000.jpg` give `["069", "070"]`.
  - `the_name_digest_ignores_truth_and_nothing_else`: a change to `in_volume` keeps the digest; a change to `path`, `kind` or `holds` moves it.
  - `the_strip_check_counts_a_strip_archive`: a fixture cbz of two 300x200 strips and a 300x50 remnant gives a row of 3 entries, 1 run and 1 page.
- [ ] **Step 2: Run them to see them fail** (`task7-red.log`). **Step 3: Implement**, with `ROWS` empty for now. **Step 4: Run them to see them pass** (`task7-green.log`).
- [ ] **Step 5: Watch each defect fail, then revert it**: (1) neighbours two away included; (2) parts paired on the copy line; (3) `holds` ignored in favour of numbers; (4) `in_volume` taken into the name digest.
- [ ] **Step 6: Gate and test count** (`gate-task7.log`). **Step 7: Commit**; message "The print measurement's new material, by name".

### Task 8: Stage the new material

Operational, ending in one data commit. Only names and image sizes are read.

**Files:**
- Modify: `PT/held_out.rs` (`ROWS`, and the series keys in `PARTNERS`)
- Create: `PT/members.json`
- Writes: `M/library/`, `M/raw-extract/`, `E/staging/`

**Interfaces:**
- Consumes: Task 7's entry points.
- Produces: `PT/members.json` (truth only where page names give it), and the held-out library `M/library`, laid out as the NAS's `Manga/` (`Chapters/Tachidesk/mangas/<source>/<manga>/…`, `Volumes/<series>/…`) plus `Raw/Jujutsu Kaisen/`.

- [ ] **Step 1: The downloads are done.** Count the chapter files, by name, under `/mnt/daveynet/nfs/media 1/Manga/Chapters/Tachidesk/mangas/`'s `Comick (Unoriginal) (ALL)` and `MangaDex (EN)`, title by title, against the `progress.md` lists (432, then 68 more). Short: stop and tell the controller (Suwayomi may still be fetching).
- [ ] **Step 2: The RAR, before.** Write `stat` and `sha256sum` of the RAR to `E/staging/rar-before.txt`.
- [ ] **Step 3: Copy the chapters**, each title's directory with `rsync -a '<NAS directory>/' 'M/library/Chapters/Tachidesk/mangas/<source>/<manga>/'`, logged to `E/staging/copy.log`. Never `--delete` or `--remove-source-files`.
- [ ] **Step 4: Copy the volumes.** List `/mnt/daveynet/nfs/media 1/Manga/Volumes/`'s directory names, and copy each that holds the English volumes of a downloaded series (Jujutsu Kaisen and Jujutsu Kaisen 0, Akane-banashi, Kimetsu no Yaiba, Goblin Slayer and Year One, the Square Enix Kusuriya and Maomao's Notes, where present), the partner series' volumes (`Kimetsu no Yaiba - Kimetsu Gakuen!`, `Goblin Slayer Gaiden 2 - Tsubanari no Daikatana`), Initial D's two directories (`Inisharu Di`, `Inisharu Di (Omnibus Edition)`) and both Zelda directories, `The Legend of Zelda` and `The Legend of Zelda (Legendary Edition)`. A directory whose series is not plain from its name goes to the owner, one at a time.
- [ ] **Step 5: The raws.** `unrar x -o- '<the RAR>' 'M/raw-extract/'`; then pack each of the 25 folders, its entries in natural order, as a stored zip: `bsdtar --format zip --options zip:compression=store -cf 'M/library/Raw/Jujutsu Kaisen/Jujutsu Kaisen - vNN (raw).cbz' -C '<folder>' <its files>`. Each archive's entry count equals its folder's file count (`bsdtar -tf`). Further raws the owner put in the same `complete` folder by now (Kimetsu no Yaiba; Kusuriya, both versions: see `progress.md`) are staged the same way under `M/library/Raw/<series>/`, a multi-volume bundle split into one `.cbz` per volume, each source archive's `stat` and `sha256sum` recorded before and after like the RAR's. A raw that has not arrived is left out, and `E/staging/absent.txt` says which.
- [ ] **Step 6: The RAR, after.** `stat` and `sha256sum` again into `rar-after.txt`: size, mtime and digest equal `rar-before.txt`'s, or stop and tell the controller.
- [ ] **Step 7: Members by name.** Fill `ROWS` from the directory names and run `draft_print_members` (library `M/library`, evidence `E/staging`). Each unread name, and each scanlator prefix that `family` files under `scanlation` but that may be a publisher, goes to the owner one at a time. Zelda's `holds` come from the game titles in the file names (Legendary v03 holds single v03, Majora's Mask, and v09, A Link to the Past).
- [ ] **Step 8: Truth from page names, and the strip check.** Run `print_truth_by_names`, then `print_strip_check` to `E/staging/strips.tsv`. Expected: the Mangakakalot archives show strict runs, and `strips.tsv` says how many per family.
- [ ] **Step 9: Gate** (`gate-task8.log`), then **commit** `PT/held_out.rs` and `PT/members.json` alone; message "The print measurement's held-out members, by name".

### Task 9: The freeze writer and the one held-out run

**Files:**
- Create: `PT/freeze.rs`
- Modify: `PT/held_out.rs` (preflight, run, report, rejudge), `ME/print_test.rs` (entry points `freeze_print_bars`, `print_held_out_waiting`, `score_print_held_out`, `rejudge_print_held_out`), `PT/tests.rs`, `docs/status.md`

**Interfaces:**
- Consumes: Task 5's `line_result`, `choose`, `rescore`, `score_pair` and `Rescored`; Task 7's `NewMember`, `held_pairs` and `name_digest`; `held_out::{frozen_file, one_commit}`; `volume_test::run::{git_facts, GitFacts, no_code_since_the_freeze, all_committed, cache_is_unused}`; `manifest::Adjudication`.
- Produces:

```rust
// PT/bars.json
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)] #[serde(deny_unknown_fields)]
pub(super) struct FrozenPrint {
    pub print: String, pub gap: f64,
    pub lines: BTreeMap<String, FrozenLine>,          // by Line::name
    pub dev_scores_sha256: BTreeMap<String, String>,  // by variant name
    pub members_sha256: String,                       // name_digest at the freeze
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)] #[serde(deny_unknown_fields)]
pub(super) struct FrozenLine { pub bar: f64, pub kept: bool, pub highest_wrong: Option<(String, String, f64)> }
// PT/prediction.json
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)] #[serde(deny_unknown_fields)]
pub(super) struct Prediction { pub print: String, pub lines: BTreeMap<String, PredictedLine> }
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)] #[serde(deny_unknown_fields)]
pub(super) struct PredictedLine {
    pub wrong_at_bar: u32,                 // 0 on every line
    pub shares: BTreeMap<String, Share>,   // by kind, from dev under the chosen variant
    pub built_in: Vec<String>,             // the built-in wrong pairs the line judges, in words
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)] #[serde(deny_unknown_fields)]
pub(super) struct Share { pub at_bar: usize, pub of: usize }
pub(super) fn frozen_texts(dev: &BTreeMap<Variant, String>, members: &[NewMember]) -> Result<(String, String), String>;
pub(super) fn preflight(bars: &GitFacts, prediction: &GitFacts, compiled: (&str, &str), variant: Variant,
                        members: &[NewMember], out: &Path) -> Result<String, String>; // the provenance lines
#[derive(Debug, Clone, PartialEq)]
pub(super) struct HeldScored { pub pair: HeldPair, pub score: f64, pub a_slots: u32, pub b_slots: u32 }
pub(super) fn report_text(stamp: &str, frozen: &FrozenPrint, prediction: &Prediction,
                          scored: &[HeldScored], verdicts: &[Adjudication]) -> (String, bool); // true: passes
```

  Decisions:
  - `freeze_print_bars` recomputes the choice from `E/dev/*/scores.tsv` (it must agree with `choice.txt`), refuses `NoneEligible`, refuses if either file exists, and writes both. A kind with no dev pair gets no share: the held-out report gives its figures unpredicted.
  - `preflight` refuses, before any page is read: either file other than HEAD's (`frozen_file`); either touched by other than one commit (`one_commit`), or the two by different commits; code since the freeze (`no_code_since_the_freeze`, allowing `PT/members.json` and `PT/verdicts.json`); uncommitted changes (`all_committed`); a `TAIYAKU_MATCH_PRINT` other than `print`; a `name_digest` other than `members_sha256`; any pair whose truth is `None`, naming the chapters; an output directory holding `scores.tsv`, since the run happens once; and a used fp-cache.
  - The report gives, per line: the frozen bar; each wrong pair at or above it, named; the highest score of each built-in wrong family; true pairs at the bar by kind beside the predicted share; and the outcome. It passes only with no wrong pair at or above its bar on any line. A wrong pair at the bar that the owner, shown its pages, calls the same book (its truth was wrong) is relabelled through `PT/verdicts.json` and reported as such, as O340 and 5a did; nothing else moves a bar or a pair.
  - `print_held_out_waiting` lists the pairs whose truth is unset; `rejudge_print_held_out` rewrites `report.txt` from the saved scores and verdicts. Neither reads a page.

- [ ] **Step 1: Write the failing tests**: `the_frozen_files_are_what_the_dev_scores_derive` (fixture dev tables for the four variants give the expected `print`, bars and shares); one refusal test per `preflight` clause, with `GitFacts` built by hand as `volume_test/tests.rs` builds them: `an_edited_frozen_file_is_refused`, `a_frozen_file_touched_twice_is_refused`, `bars_and_prediction_from_different_commits_are_refused`, `code_after_the_freeze_is_refused_but_truth_and_verdicts_are_not`, `another_variant_is_refused`, `a_changed_member_name_is_refused`, `a_pair_waiting_for_its_truth_is_refused`, `a_second_run_is_refused`; and, on `report_text`, `a_wrong_pair_at_the_bar_fails_the_line_unless_the_owner_calls_it_the_same`.
- [ ] **Step 2: Run them to see them fail** (`task9-red.log`). **Step 3: Implement.** **Step 4: Run them to see them pass** (`task9-green.log`).
- [ ] **Step 5: Watch each defect fail, then revert it**: (1) `one_commit` skipped; (2) the variant check skipped; (3) waiting pairs let through; (4) the name digest left unchecked; (5) a wrong pair exactly at the bar passed.
- [ ] **Step 6: Gate and test count** (`gate-task9.log`). **Step 7: Commit**; message "Freeze the chosen print, and score the new material once".

### Task 10: The freeze

**Files:**
- Create: `PT/bars.json` and `PT/prediction.json`, in this commit alone

**Interfaces:**
- Consumes: `freeze_print_bars` (Task 9); `E/dev/` (Task 6).
- Produces: the freeze commit, the only commit that ever touches the two files.

- [ ] **Step 1: Preconditions.** Task 9 is reviewed; the tree is clean; Task 6 chose a variant.
- [ ] **Step 2: Write the files.** Run `freeze_print_bars` (library `/home/davey/temp/manga-test`, evidence `E/dev`, `TAIYAKU_MATCH_RECORDED=SDD`) to `E/logs/freeze.log`. Read both files: `print` names the chosen variant, each line's bar agrees with `choice.txt`, every line predicts 0 wrong pairs at its bar, and every line lists the built-in wrong pairs it judges.
- [ ] **Step 3: Commit them alone**: `git add` exactly the two files; message "Freeze the print, its bars and the prediction (print fix PR 1)". `git show --stat HEAD` lists those two files and nothing else.
- [ ] **Step 4: Record** the freeze commit's UTC time in `progress.md` (its SHA in no doc). From here, and not before, the new material may be opened.

### Task 11: Truth from the contents pages

**Files:**
- Modify: `PT/members.json` (`in_volume`, `after_volumes`, `truth` and `holds_truth` only)

**Interfaces:**
- Consumes: `print_held_out_waiting` (Task 9).
- Produces: a members file with no pair waiting for its truth.

- [ ] **Step 1: List what waits**: run `print_held_out_waiting` to `E/logs/waiting-before.log`.
- [ ] **Step 2: Transcribe.** Set each Initial D omnibus's `holds_truth` from its contents pages (or page names, where they carry the volumes). For each series with chapters waiting, open its English volumes' contents pages and set each chapter's `in_volume` (with `truth: "contents:<archive>#<entry>"`), or `after_volumes` where no volume holds it. Compute no print and no score of the material while doing it.
- [ ] **Step 3: The owner rules each ambiguous case, one at a time**, with its evidence beside it: the contents page and the chapter's first pages, as files under `M/rulings/<n>/`, side by side. Ambiguous means: numbering that differs between sources, a chapter split across volumes, an extra or a `.5` chapter, a contents page missing or unreadable, a part whose chapter straddles two volumes. Never bundle cases. Record each answer as `truth: "owner:<YYYY-MM-DD>"` and as a line in `progress.md`.
- [ ] **Step 4: Nothing waits**: `print_held_out_waiting` prints no pair (`waiting-after.log`).
- [ ] **Step 5: Commit** `PT/members.json` alone; message "The print measurement's held-out truth".

### Task 12: The held-out run, once

**Files:** only `PT/verdicts.json`, if the owner relabels. Writes `E/held-out/`.

**Interfaces:**
- Consumes: `score_print_held_out` and `rejudge_print_held_out` (Task 9); Task 10's frozen files; Task 11's truth.
- Produces: `E/held-out/scores.tsv` and `E/held-out/report.txt`, the figures Task 13 writes up.

- [ ] **Step 1: Preconditions.** The tree is clean; Task 11 is committed; `touch M/library-marker`.
- [ ] **Step 2: Run it once**: `TAIYAKU_MATCH_LIBRARY=M/library TAIYAKU_MATCH_EVIDENCE=E/held-out TAIYAKU_MATCH_RECORDED=SDD TAIYAKU_MATCH_PRINT=<chosen> cargo test --release -p taiyaku-cli --bin taiyaku match_experiment::print_test::score_print_held_out -- --exact --nocapture >| E/logs/held-out.log 2>&1`. Never run it again, whatever it says.
- [ ] **Step 3: Read the report.** Pass: no wrong pair at or above its bar on any line. The shares are reported against the prediction, not judged.
- [ ] **Step 4: On a fail**, each wrong pair at its bar goes to the owner one at a time, its pages beside it. Only an answer that the pair is the same book (its truth was wrong) relabels it: add it to `PT/verdicts.json`, commit that file alone, and run `rejudge_print_held_out`. A fail that stands stops the lane before any product change, and the controller goes back to the owner with the figures.
- [ ] **Step 5: Isolation.** `find M/library -newer M/library-marker` prints nothing.

### Task 13: The docs

**Files:**
- Modify: `docs/notes.md` (a new section at the end), `docs/status.md`

**Interfaces:**
- Consumes: `E/dev/choice.txt`, `E/dev/today/control.txt`, `E/staging/strips.tsv`, `E/held-out/report.txt`, the frozen files, and `progress.md`'s rulings.
- Produces: the text the claim check verifies.

- [ ] **Step 1: `notes.md`**, a section "## Print fix PR 1: the measurement (<date>)": the variants as built (the rules, the constants, B's sample); the control and what it reproduced; per line and variant, the bar kept or set again, the highest wrong pair and the true pairs at the bar, from `choice.txt`; the volumes whose slot counts moved; the choice and the clause that made it; the freeze (its UTC time) and the prediction; the new material, how it was staged and what the strip check found; where the truth came from, with each owner ruling; the held-out result against the prediction; and what PR 2 takes from it. Each figure is copied from the evidence file named beside it.
- [ ] **Step 2: `status.md`.** A paragraph for this PR where the latest PRs' paragraphs sit (after "The PR that closes O364 and opens O790"), saying it measured the print and that O776 and O778 stay open for PR 2. For each defect or open question PR 1 finds that PR 2 does not settle, a row from O804 upward (never past O808; ask the controller for more), in the table's shape, `| O804 | [ ] | **lead.** body | symbols | where it was found |`, with exactly six unescaped `|` per row, and its bullet below the paragraph. Then the open-items count word, the closed sentence's "leaving" figure and the "What remains" line, swept as the open-items ritual says (`grep -c '^| O[0-9]' docs/status.md`, `grep -an -A1 '^What remains:' docs/status.md`). No annotation on O776 or O778.
- [ ] **Step 3: Gate** (`gate-task13.log`). **Step 4: Commit** both files; message "Notes and status for print fix PR 1".

### Task 14: Whole-branch review, the claim check and the PR

**Files:** fixes only, as the review and the check find them.

**Interfaces:**
- Consumes: the whole branch, `origin/main..HEAD`. If `origin/main` has moved: `git rebase origin/main`, then a range-diff, a check that the tree is otherwise unchanged and the gate; never a merge of main.
- Produces: a reviewed branch and a short PR body.

- [ ] **Step 1: Whole-branch review.** A fresh reviewer on the most capable model reads the whole `origin/main..HEAD` diff, every commit, with the spec and this plan, and checks in particular: today's print is untouched with the variable unset; no product crate changed; the freeze commit touches only its two files, and nothing read the new material before it; every test was watched failing against its defect (the `task<N>-defects.log` files). Fix what it finds in new commits, grep each fixed finding's shape across the branch, and review the fixes.
- [ ] **Step 2: The claim check.** Check every figure and factual claim in the notes section, the status paragraph and rows, and the PR body against its evidence file; correct or delete each that does not hold, then check again, scoped to the correction commit and the PR body.
- [ ] **Step 3: Gate** (`gate-final.log`), quoting its `all green` line.
- [ ] **Step 4: The PR.** Tell the controller that the review ran and what it found. A title of at most 65 characters (such as "Print fix PR 1: the measurement"); a short body, one line per paragraph: what was measured, the choice, the held-out outcome, and that O776 and O778 close with PR 2. Details go to the chat. Push, open it through the gitea MCP, and once CI is green merge it with `forge-merge --dry-run <N>` then `forge-merge --yes <N>`, as the coordinator rule allows. Bring `progress.md` and the handoff up to date.
