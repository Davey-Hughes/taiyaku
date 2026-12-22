# Content matching pack cuts, part A: implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build the pack lookup and the seam finder as pure functions, develop them on Kaguya-sama's and Oshi no Ko's raw packs, pre-register a prediction for Kobayashi-san's seven packs, and run the finder on them once.

**Architecture:** Three pure pieces, split by where part B will call them. `taiyaku_serve::pack_match` holds the lookup and the stretch search, which score slots; `taiyaku_library::pack_cut` decides a cut from stretches, so derive can call it in part B without the serve crate; `taiyaku_library::matches::PACK_BAR` is the frozen bar. A `#[cfg(test)]` harness in `taiyaku-cli`'s `match_experiment::pack_test` reads a scanned copy's store read-only and runs them, in the way of `print_test`. No server behaviour changes: part A needs no migration (part B takes the next free migration number when it starts), no server path calls the new code, and its one server edit moves `match_pass::listed`'s participant step into a function the harness shares (Task 2).

**Tech Stack:** Rust (taiyaku-library, taiyaku-serve, taiyaku-cli), rusqlite, the existing `taiyaku_core::solve` scorer.

**Spec:** `docs/superpowers/specs/2026-11-22-content-matching-pack-cuts-design.md` (§3, §4, Checks 1, 3 and 4, Lanes part A, Owner's calls 2026-12-20).

## Global Constraints

- The bar: `PACK_BAR = 0.49565584854631506` (`crates/taiyaku-cli/src/match_experiment/print_test/bars.json`, line `pack`). "A stretch at the bar counts": compare with `>=`.
- C is exactly PR 1's: `volume_match::score`'s `c`, shorter side first, long runs of at least `LONG_RUN` = 4 slots (`crates/taiyaku-serve/src/volume_match.rs:24`). No bridging: 5b's `chapter_match::score_chapter` is not used.
- `LEADERS` = 3 leaders per volume of a pack's range (`volume_match.rs:203`; O392).
- Prints are read from a store at `taiyaku_serve::fingerprint::VERSION` (2) with outcome `whole`, and a file whose blob does not decode, or holds a page with no print, takes no part, as in `match_pass::prints_of`.
- Each side's slots are in its own work's reading direction (`Participant::reading`).
- **The held-out conditions (owner, 2026-12-20).** No one on the lane opens the rows already recorded for Kobayashi's seven packs. The prediction comes only from the directory listing and the file counts. The prediction commit lists the files that already hold their figures. The finder runs on them once, with no change after. **Searches (pre-flight F5):** until Task 10's run, no content search (`rg -n`, `grep`, an editor's find) names `Kobayashi`, `Meidoragon`, `Maid Drago` or a held-out pack, anywhere: file-name lists only (`rg -l`, `fd`). Committed files hold these packs' rows (`docs/notes.md`, `match_experiment/chapter_test/`), so `docs/notes.md` gets new text only at its end, and `chapter_test/{names.tsv, verdicts.json, members.json, control_pairs.json}` stay closed. An agent that sees a Kobayashi figure says so at once; Task 9 lists it, and it writes no prediction.
- The seven held-out packs are every range-named directory in `Raw/Kobayashi-san Chi no Meidoragon/` of the test library: `DQRIM.TO_Kobayashi-san Maid Drago v01-03`, `v04-06`, `v07-09`, `v10-11`, `v12-13s`, `DQRIM.TO_Kobayashi-san_Maid_Drago_v01-07A` and `_v08-14A`. `Volumes/Kobayashi-san Chi no Meidoragon/` (the English volumes) is not held out.
- The 29 dev packs are the range-named members of `Raw/Kaguya-sama wa Kokurasetai - Tensai-tachi no Ren'ai Zunosen/` (24) and `Raw/[Oshi no Ko]/` (5), every one `split: dev, kind: pack` in `match_experiment/manifest.json`.
- Build into the worktree's own target: `CARGO_TARGET_DIR=<worktree>/target`; throttle tests with `--test-threads=8`. Claim green only on whole crates (`cargo test -p <crate>`).
- Comments say why, never history (`scripts/check-comments.mjs`). Say "directory", never "folder". Commits are plain sentences, never `--amend`, no AI credit lines.
- Before trusting a new test, apply the defect it names by hand and watch it fail (`docs/ci.md`, "Hand-mutation, and the two ways it lies").
- Paths used below: **W** the worktree; **S** `~/.local/state/agents/taiyaku/content-packs/scratch/store` (the copy, the store and the binary, disk-backed scratch); **E** `~/.local/state/agents/taiyaku/content-packs/evidence/part-a` (retained evidence). Neither is in the repository.

## Review Focus

1. **A volume printed twice inside one pack** (Kaguya `v05-08` holds v08 twice): two pieces of volume 8, not an overlap refusal. Pinned in Task 1 and Task 2.
2. **The unaligned tail of a volume left beside its stretch**: a re-look on a segment shorter than the volume orients the segment first, and its C can clear the bar on a fragment. A re-look scores only segments at least as long as the volume. Pinned in Task 2.
3. **A stretch that opens on a spread half, or ends on a joined strip page**: a seam falls on a page's first archive entry and a stretch ends on its page's last one, so no page is split between two pieces. Pinned in Task 2.
4. **A stretch numbered outside the range, or between two of its numbers** (a v13 stretch inside Kaguya `v09-12`, or a 10.5): the pack stays whole, never a piece of an odd number. Pinned in Task 1.
5. **A held-out row reached by accident**: a store, a recorded score file or a listing that names a Kobayashi pack is refused by path before any print or score in it is parsed. Pinned in Task 4 and Task 7.

---

### Task 1: The cut decision and the frozen bar

**Held-out (pre-flight F5):** Kobayashi names are searched by file name only (`rg -l`, `fd`), never by content; an agent that sees a Kobayashi figure reports it at once and writes no prediction.

**Files:**
- Create: `crates/taiyaku-library/src/pack_cut.rs`, `crates/taiyaku-library/src/pack_cut/tests.rs`
- Modify: `crates/taiyaku-library/src/lib.rs` (`pub mod pack_cut;` beside `pub mod matches;`, :45), `crates/taiyaku-library/src/matches.rs` (`PACK_BAR` beside `BAR`, :19)
- Test: `crates/taiyaku-cli/src/match_experiment/volume_test/tests.rs` (beside `the_server_bar_is_the_frozen_bar`, :776)

**Interfaces:**
- Produces:
  - `pub const PACK_BAR: f64 = 0.49565584854631506;` in `taiyaku_library::matches`.
  - `pub struct Stretch { pub volume: f64, pub partner: String, pub c: f64, pub first: u32, pub last: u32 }`: one candidate's stretch of a pack, `first..=last` in the pack's pages (archive entries, from 0). A stretch below the bar is carried only so a refusal can name the best C.
  - `pub struct Piece { pub volume: f64, pub first: u32, pub pages: u32, pub partners: Vec<String>, pub c: f64 }`.
  - `pub enum Whole { NoStretch { volume: f64, best_c: Option<f64> }, OutsideRange { volume: f64, partner: String }, Overlap { first: f64, second: f64 } }`.
  - `pub enum Cut { Pieces(Vec<Piece>), Whole(Whole) }` (all four derive `Debug, Clone, PartialEq`).
  - `pub fn cut(range: (f64, f64), pages: u32, stretches: &[Stretch]) -> Cut`.

`cut`'s rule, in this order (spec §4):
1. Keep the stretches with `c >= PACK_BAR`.
2. The range's numbers are the integers n with `range.0 <= n <= range.1`. The first kept stretch, by `first`, whose volume is not one of them gives `Whole::OutsideRange`.
3. Kept stretches of one volume that share a page merge: the union of their pages, every partner (sorted, deduplicated), the highest c.
4. The lowest range number with no kept stretch gives `Whole::NoStretch`, `best_c` the highest c among that volume's stretches below the bar, or `None`.
5. Two merged stretches of different volumes that share a page give `Whole::Overlap` (the earlier one's volume first).
6. Otherwise, pieces in order of `first`: piece i opens at its stretch's `first`, the first piece at page 0, and each runs to the page before the next piece, the last to `pages - 1`. A volume with two disjoint stretches gives two pieces of that volume.

- [ ] **Step 1: Write the failing tests** in `pack_cut/tests.rs` (a helper `stretch(volume, c, first, last)` with partner `format!("v{volume}")`; the merge test names its partners itself):
  - `three_volumes_in_their_own_stretches_cut_at_each_stretch_start`: range (1, 3), pages 300, stretches v1 5..=98 c 0.9, v2 104..=200 c 0.8, v3 203..=295 c 0.7 → pieces (volume, first, pages) (1, 0, 104), (2, 104, 99), (3, 203, 97).
  - `a_stretch_at_the_bar_counts`: v2's c is exactly `PACK_BAR` → cut.
  - `a_volume_with_no_stretch_names_its_best_c`: v2 only at c 0.4 and 0.3 → `Whole::NoStretch { volume: 2.0, best_c: Some(0.4) }`; with no v2 stretch at all, `best_c: None`.
  - `a_stretch_outside_the_range_keeps_the_pack_whole`: v4 at 0.9 in range (1, 3) → `OutsideRange { volume: 4.0, .. }`; v2.5 at 0.9 likewise.
  - `two_volumes_sharing_a_page_keep_the_pack_whole`: range (1, 2), pages 300, v1 0..=110, v2 110..=200 → `Overlap { first: 1.0, second: 2.0 }` (range (1, 2), because with a range number left without a stretch rule 4 answers before rule 5).
  - `one_volumes_overlapping_stretches_merge`: v1 and v3 as in the first test, v2 from partners "en" 100..=190 and "raw" 104..=200, set explicitly rather than by the helper → one piece of v2, partners ["en", "raw"], c the higher.
  - `a_volume_printed_twice_gives_two_pieces`: range (5, 8) shaped as Kaguya `v05-08`, v5 to v7 each in a stretch of its own and v8 at 600..=790 and 800..=990 → five pieces, the last two of volume 8.
- [ ] **Step 2: Write the bar test** `the_server_pack_bar_is_the_frozen_bar` in `volume_test/tests.rs`: `taiyaku_library::matches::PACK_BAR.to_bits() == frozen_print().bar("pack").to_bits()`, as `the_server_bar_is_the_frozen_bar` does for the volume line (`frozen_print` and its `bar`, `print_test/freeze.rs:39`, `:46`).
- [ ] **Step 3: Run them to see them fail**: `cargo test -p taiyaku-library pack_cut -- --test-threads=8` and `cargo test -p taiyaku-cli --bin taiyaku the_server_pack_bar -- --test-threads=8`. Expected: compile errors naming `pack_cut` and `PACK_BAR`.
- [ ] **Step 4: Implement** `PACK_BAR` (its doc names the print fix PR 1 pack line and the test that holds it) and `cut` with the types above.
- [ ] **Step 5: Run the whole crates**: `cargo test -p taiyaku-library -- --test-threads=8` and `cargo test -p taiyaku-cli -- --test-threads=8` pass; `cargo clippy -p taiyaku-library --lib -- -D warnings` is clean.
- [ ] **Step 6: Hand-mutate**: `>=` to `>` fails `a_stretch_at_the_bar_counts`; skipping the merge fails `one_volumes_overlapping_stretches_merge`; treating every in-range number as a range number fails the 2.5 case. Restore each.
- [ ] **Step 7: Commit**: "Add the pack cut decision and the frozen pack bar".

### Task 2: The pack lookup and the stretch search

**Held-out (pre-flight F5):** Kobayashi names are searched by file name only (`rg -l`, `fd`), never by content; an agent that sees a Kobayashi figure reports it at once and writes no prediction.

**Files:**
- Create: `crates/taiyaku-serve/src/pack_match.rs`, `crates/taiyaku-serve/src/pack_match/tests.rs`
- Modify: `crates/taiyaku-serve/src/lib.rs` (`pub mod pack_match;` beside `pub mod volume_match;`, :70); `crates/taiyaku-serve/src/match_pass.rs` (pre-flight F13: the participant step of `listed`, :499-514, which reads a `Participant` through `prints_of` (:624), `volume_match::slots` and `entries_in` (:644) into its `Entry`, slot table and page count, moves into one `pub(crate)` function that `listed` and `pack_match::listed` both call; `listed` still records each file's set itself; behaviour unchanged)

**Interfaces:**
- Consumes: `volume_match::{Entry, Slots, score, votes, LEADERS, LONG_RUN}`, `chapter_match::volume_pages` (`chapter_match.rs:212`), `taiyaku_library::matches::{Participant, PACK_BAR}`, `taiyaku_library::pack_cut::Stretch`.
- Produces:
  - `pub struct Listing { pub entries: Vec<Entry>, pub tables: Vec<Vec<Slot>>, pub pages: Vec<u32> }`, parallel by index.
  - `pub fn listed(participants: Vec<Participant>) -> Listing`: each participant through `match_pass`'s shared participant step (Files), so the harness lists a file exactly as the pass does; a file `prints_of` refuses is left out.
  - `pub struct Side<'a> { pub key: &'a str, pub hashes: &'a [PageHash], pub table: &'a [Slot], pub entries: u32 }` and `impl Listing { pub fn side(&self, at: usize) -> Side<'_> }`.
  - `pub fn pack_leaders(entries: &[Entry], pack: usize) -> Vec<usize>`.
  - `pub fn stretches(volume: f64, candidate: Side<'_>, pack: Side<'_>) -> Vec<Stretch>`.

`pack_leaders` (spec §3): empty unless `entries[pack].volume_end` is set. Candidates are the other entries with no `volume_end`, a volume, and a library shared with the pack; they are ranked by `votes(&pack.slots, candidates)` (most first), then the pack's series, then key, as `volume_match::leaders` ranks (:232-246), and a candidate with no vote is not offered. Kept: for each integer of the pack's range, the first `LEADERS` ranked candidates of that volume; and the first `LEADERS` ranked candidates whose volume is no integer of the range, so a stretch outside the range can be found. Returned in rank order.

`stretches` (spec §4, "looks again in unclaimed pages" and "Each copy scored alone"):

```
look(segment of pack slots, first_look):
    if segment is shorter than LONG_RUN slots: stop
    if not first_look and segment is shorter than the candidate's slots: stop
    copy = best_copy(segment)
    if first_look or copy.c >= PACK_BAR: push Stretch { volume, partner: candidate.key, c: copy.c, first: copy.first, last: copy.last }
    if copy.c >= PACK_BAR and copy has a long run:
        look(the segment's slots before copy's first long pack slot, false)
        look(the segment's slots after copy's last long pack slot, false)

scored_in(range of pack slots):
    scored = score((candidate.key, candidate slots), (pack.key, pack slots in range))
    pack_is_a = scored.swapped
    long = scored.runs with b set and a.len() >= LONG_RUN, the pack's side of each (run.a when pack_is_a, else run.b) shifted to the whole pack
    (first, last) = volume_pages(long, pack_is_a, (pack.table, pack.entries)), or (0, 0) with no long run
    give (scored.c, long, first, last)

best_copy(segment):
    whole = scored_in(segment)
    split whole's paired runs (long or not), in order, into copies: a run starts a new copy where its implied start (its first pack slot less its first candidate slot) is at least half the candidate's slots after that of the copy's first run (Task 6's dev run)
    with fewer than two copies: give whole
    each copy's window: from its first run's implied start to its last run's implied start plus the candidate's slots, clipped to the segment
    keep the copy with more of the look's paired slots than any other, and each copy with at least a quarter of them; leave out a window under half the candidate's slots, cut short by the segment's edge or by pages the pack lacks (the code review); with none, give whole
    give the scored_in(window) of highest c among them, the earlier window on a tie
```

Start with the whole pack as the segment and `first_look` true; return the stretches sorted by `first`. The first look's stretch is pushed whatever its c, so a pack kept whole can name its best C; a re-look pushes only a stretch at or above the bar.

**Changed in the dev phase (2026-12-20, before the freeze).** The first version scored each segment once. `solve` aligns the whole of both sides with a linear gap penalty, so a candidate the pack holds twice scores the same split across both copies as paired with one, and float rounding picked a split: for v8, 30 pages, v8 the look's long runs were candidate slots 0..15 → pack 0..15 and 16..39 → 86..109, C 0.36, and the re-looks before and after them saw neither copy. `best_copy` scores each implied copy alone. It places copies by every paired run, not only the long ones, because `solve` can leave one copy a run of a page or two: in the `v07-08` fixture below it pairs v8's first two pages with the first copy and the rest with the second, and placing copies by long runs alone opens the second copy's piece two pages late, its cover in the piece before. The reprinted-tail rule now reads: a part of a volume printed again beside a whole copy gives no stretch, because its window scores below the whole copy's and the pages left beside the whole copy are fewer than the volume's, which a re-look does not score. The spec's builder's option, moving a seam back to a subdirectory boundary, is not built: the held-out measures the content-only path.

- [ ] **Step 1: Write the failing tests** in `pack_match/tests.rs`. Copy the helpers `hashes`, `portrait`, `portraits`, `entry` and `ranged` from `volume_match/tests.rs` (:10-61, :223, :348); they are private there.
  - `a_pack_keeps_three_leaders_for_each_volume_of_its_range`: a pack 1..=3 whose slots are three volumes' hashes, four voted candidates numbered 1, 2 and 3 each → 3 kept for each number.
  - `a_pack_offers_the_best_three_outside_its_range_too`: five voted candidates numbered 4 to 8 → the three with most votes kept.
  - `a_pack_is_offered_no_pack_no_unvoted_file_and_nothing_outside_its_libraries`.
  - `a_volume_inside_a_pack_gives_its_stretch_in_pack_pages`: pack = 5 noise pages, then v1 (100), then v2 (100); candidate v2's hashes → one stretch, first 105, last 204, `c == score(...).c`.
  - `a_volume_printed_twice_gives_two_stretches` (separated copies): pack = v8 (40), 30 noise pages, v8 → stretches (0, 39) and (70, 109), each at or above the bar.
  - `back_to_back_copies_give_two_stretches`: pack = v8, v8 → (0, 39) and (40, 79).
  - `a_pack_holding_a_volume_twice_cuts_a_piece_for_each_copy`: a `v07-08` pack = v7, v8, 10 noise pages, v8 (40 pages each); v7's and v8's stretches through `pack_cut::cut` → pieces (7, 0, 40), (8, 40, 50), (8, 90, 40) as (volume, first, pages).
  - `a_volumes_unaligned_tail_is_no_second_stretch`: pack = 5 noise pages, v3 (40) whole, 6 noise pages, then v3's last 20 pages again → one stretch, (5, 44) at C 1, where the straddling look alone gives (5, 70).
  - `a_second_copy_as_long_as_its_volume_is_found_with_the_pack_first`: pack = v8, then v8 from its fifth page and 4 noise pages, the pack's key ordered before the candidate's, so the equal-length re-look's `score` puts the pack's segment first → (0, 39) and (40, 75): the second opens at the second copy's first entry, where the pack's side of its runs is slots 0..35 of the segment and the candidate's 4..39.
  - `a_stretch_ending_on_a_joined_page_ends_on_its_last_entry`: the stretch's last page is a print with `entries: 3` → `last` is that page's first entry + 2.
  - `a_stretch_opening_on_a_spread_half_opens_at_the_spreads_entry` (a landscape print with halves, built as `volume_match/tests.rs:81-87` does).
  - `a_pack_shorter_than_its_volume_reads_the_stretch_on_the_packs_side`.
  - `a_candidate_below_the_bar_gives_one_stretch_carrying_its_c`.
  - `listed_reads_a_participant_as_the_volume_pass_does`: a `Participant` with `fingerprint::encode`d portraits gives the entry, table and page count the shared participant step gives; one whose blob does not decode is left out.
- [ ] **Step 2: Run them to see them fail**: `cargo test -p taiyaku-serve pack_match -- --test-threads=8`. Expected: compile errors naming `pack_match`.
- [ ] **Step 3: Implement** `listed`, `Side`, `pack_leaders` and `stretches` as above, and move `match_pass::listed`'s participant step into the shared function; the module doc names its callers, the CLI harness (part A) and part B's match pass (spec §3), and says derive calls `pack_cut` instead, since `taiyaku-library` cannot depend on `taiyaku-serve` (pre-flight F14).
- [ ] **Step 4: Run the whole crate**: `cargo test -p taiyaku-serve -- --test-threads=8` passes, `match_pass`'s own tests among them unchanged; `cargo clippy -p taiyaku-serve --lib -- -D warnings` is clean.
- [ ] **Step 5: Hand-mutate**: dropping the segment-length guard fails the unaligned-tail test; mapping `last` with the slot's own page rather than `volume_pages` fails the joined-page test; mapping `first` by slot index rather than through `volume_pages` fails the spread-half test (its fixture puts slot and entry numbers apart); shifting `run.b` though the pack is side a fails the equal-length re-look test; keeping 3 leaders in all fails the first test; never splitting a look into copies fails the back-to-back, separated-copies and `v07-08` tests; placing copies by long runs alone fails the `v07-08` test; splitting only at a whole volume's step rather than half fails the unaligned-tail test; taking the last window rather than the highest C fails the unaligned-tail test. Restore each.
- [ ] **Step 6: Commit**: "Add the pack lookup and stretch search".

### Task 3: The dev store

**Held-out (pre-flight F5):** Kobayashi names are searched by file name only (`rg -l`, `fd`), never by content; an agent that sees a Kobayashi figure reports it at once and writes no prediction.

No code. A scanned copy of the test library without Kobayashi's raw directory, so no dev run can read a held-out print. The recipe is 5e's real-material check (`~/.local/state/agents/taiyaku/content-matching-5e/evidence/real/report.md`, "Method and commands").

- [ ] **Step 1: Build**: check the free space under S first (5e's copy of four directories took 26.7 GB); `cargo build --release -p taiyaku-cli` at the branch's HEAD; copy `target/release/taiyaku` to `S/bin/taiyaku-<short hash>`.
- [ ] **Step 2: Copy** `~/temp/manga-test/Volumes` and `Raw` to `S/library/`, archives hard-linked (`cp -l`), every other file copied (`cp -p`), leaving out `Raw/Kobayashi-san Chi no Meidoragon`. Check file counts per directory against the source, and that `S/library/Raw/Kobayashi-san Chi no Meidoragon` does not exist. Never chmod or write through the copy.
- [ ] **Step 3: Store**: with `--db S/store/library.db`, `library scan --add S/library/Volumes --library Manga --no-derive`, then the same with `--add S/library/Raw` (`--add` takes one path and refuses a second; pre-flight F15); then `sqlite3 S/store/library.db` with `UPDATE root SET edition_key` to `volumes` and `raw`, as 5e's step 4 did; then `library scan` to derive. `match_by_content` stays 1 on `Manga`.
- [ ] **Step 4: Fingerprint**: serve the store on a free 127.0.0.1 port in the background (API only), until every member has a `fingerprint` row at version 2 or a recorded unreadable outcome and the match pass's derive has finished; stop the server by the PID you started.
- [ ] **Step 5: Record** in `E/dev-store.md`: each command, its UTC start, the binary's commit, member and fingerprint counts, and the SQL count of members under `Raw/Kobayashi-san Chi no Meidoragon/`, which must be 0.

### Task 4: The harness's store reader and Checks 1

**Held-out (pre-flight F5):** Kobayashi names are searched by file name only (`rg -l`, `fd`), never by content; an agent that sees a Kobayashi figure reports it at once and writes no prediction. The c2 scores file holds the seven packs' rows; its format is given below, so nobody opens it.

**Files:**
- Create: `crates/taiyaku-cli/src/match_experiment/pack_test.rs`, `crates/taiyaku-cli/src/match_experiment/pack_test/tests.rs`
- Modify: `crates/taiyaku-cli/src/match_experiment.rs` (`mod pack_test;` in the list at :61-71); `crates/taiyaku-cli/src/match_experiment/print_test.rs` (`mod rescore;` becomes `pub(in crate::match_experiment) mod rescore;`) and `print_test/rescore.rs` (`read_head` and `SCORES_COLUMNS` become `pub(in crate::match_experiment)`), visibility only

**Interfaces:**
- Consumes: Task 2's `listed` and `Listing`; `taiyaku_library::matches::participants(conn, taiyaku_serve::fingerprint::VERSION)` (`matches.rs:156`); the `material`/`refuse_unusable`/`stamp` pattern in `match_experiment.rs:86-140`; `print_test::rescore::{read_head, SCORES_COLUMNS}`.
- Produces:
  - `const HELD_OUT_DIR: &str = "Kobayashi-san Chi no Meidoragon";` and `fn held_out(root: &Path, member_path: &str) -> bool`: true only for a member under that directory of the root named `Raw`.
  - `fn open_store(path: &Path) -> rusqlite::Connection`: read-only flags and `PRAGMA query_only = 1`, as `Library::open_read` opens (`crates/taiyaku-library/src/lib.rs:747`).
  - `fn store_paths(conn) -> Vec<(String /* sha256 */, PathBuf /* root */, String /* member path */)>`.
  - `fn listing(conn: &rusqlite::Connection) -> Listing`: `participants` through Task 2's `listed`, refusing nothing; only Task 7 calls it directly.
  - `fn dev_listing(conn) -> Listing`: panics, naming only a count, when `store_paths` holds any held-out member, before `participants` reads a print; then `listing`.
  - `fn recorded_pack_rows(text: &str) -> Result<(Vec<(String, String, f64)>, usize), String>`: the `line == "pack"` rows of print fix PR 1's c2 `scores.tsv` as (a, b, score), and the count of rows left out because a or b is under `Raw/Kobayashi-san Chi no Meidoragon/`; a row is left out on its paths alone, before its score is parsed. Its head is read by `rescore::read_head` with `SCORES_COLUMNS`, and refused unless the print is `c2` (pre-flight F9). The file's format, so nobody opens it: a `# print_dev ...` stamp line, `# print c2`, then the columns `line\tsource\ta\tb\ttruth\tkind\trecorded\tscore\trecorded_a_slots\trecorded_b_slots\ta_slots\tb_slots`. `score` (column 8) is the C′ re-score this check compares; `recorded` (column 7) is the version-1 score and is never compared. `a` and `b` are library-relative paths (`Raw/...`).

- [ ] **Step 1: Write the failing tests** (CI, no material):
  - `a_held_out_path_is_refused_by_name`: Raw root and `Kobayashi-san Chi no Meidoragon/DQRIM.TO_Kobayashi-san Maid Drago v10-11` → true; the same member under a `Volumes` root → false; a Kaguya pack under Raw → false.
  - `a_held_out_row_is_left_out_before_its_score_is_read`: a fixture opening as the real file does (a stamp line, `# print c2`, the full column line), one dev pack row, and one row naming a Kobayashi pack whose score cell is `not a number` → one row back, a count of 1, no error; the same rows under another print's line are refused.
  - `a_store_holding_a_held_out_member_is_refused`: the refusal `dev_listing` makes, over a path list, as a pure function it calls.
- [ ] **Step 2: Run them to see them fail**: `cargo test -p taiyaku-cli --bin taiyaku match_experiment::pack_test -- --test-threads=8`.
- [ ] **Step 3: Implement** the items above.
- [ ] **Step 4: Write** `pack_c_is_the_recorded_c`, skipped unless `TAIYAKU_PACK_STORE` (the store's `library.db`), `TAIYAKU_PACK_RECORDED` (print fix PR 1's `.superpowers/sdd/2026-12-06-o776-print-fix/evidence/dev/c2/scores.tsv` in the main checkout) and `TAIYAKU_MATCH_EVIDENCE` are set, each refused unless absolute and existing: the store and the scores file as files, the evidence as a directory (`refuse_unusable` checks directories only, so the two files get a check of their own; pre-flight F9). For each recorded pack row whose two files are participants in the dev store, read through `dev_listing` (a row's path meets a store member as its root directory's name, `/`, and the root-relative `member.path`), `volume_match::score`'s `c` over their sides equals the row's `score` (column 8) to six decimals (`|c - score| < 5e-7`). It writes `E/checks1.tsv` (a, b, recorded, server) for compared rows only, prints the compared, absent and held-out counts, and asserts that more than 0 were compared and none differ.
- [ ] **Step 5: Run it on the dev store**: `TAIYAKU_PACK_STORE=S/store/library.db TAIYAKU_PACK_RECORDED=<c2 scores.tsv> TAIYAKU_MATCH_EVIDENCE=E cargo test --release -p taiyaku-cli --bin taiyaku match_experiment::pack_test::pack_c_is_the_recorded_c -- --exact --nocapture >| E/logs/checks1.log 2>&1`. Expected: pass. A difference is not loosened: stop and report it with the pair (O857's cap, #406, and wide spreads at scan, #487, both landed after print fix PR 1 and are the first suspects).
- [ ] **Step 6: Run the whole crate** (`cargo test -p taiyaku-cli -- --test-threads=8`), hand-mutate (parse the score before the path check and see the not-a-number fixture fail), and commit: "Read a scanned store's packs in the match experiment and check their C".

### Task 5: The truth and the dev prediction

**Held-out (pre-flight F5):** Kobayashi names are searched by file name only (`rg -l`, `fd`), never by content; an agent that sees a Kobayashi figure reports it at once and writes no prediction. The manifest's Kobayashi members are left out by path, never printed.

**Files:**
- Modify: `crates/taiyaku-cli/src/match_experiment/pack_test.rs`, `pack_test/tests.rs`
- Create: `crates/taiyaku-cli/src/match_experiment/pack_test/dev_truth.json`, `pack_test/dev_prediction.json`

**Interfaces:**
- Produces:
  - `struct Part { name: String, volume: Option<f64>, first: u32, pages: u32 }`, `struct Truth { path: String, range: (f64, f64), pages: u32, parts: Vec<Part> }` (serde).
  - `fn truth_of(library: &Path, pack: &str) -> Truth`: the pack's pages from `taiyaku_read::member_page_names` (`crates/taiyaku-read/src/pages.rs:636`; names only, in the server's page order), grouped by first path component: each subdirectory's first page and count, its volume from `taiyaku_read::volume_number_marked` (None where it reads none), the range from `volume_range_marked` on the pack's name. It decodes no image. A page directly under the pack, in no subdirectory, falls in one part named `""` with volume `None` (no dev pack has one).
  - `struct Predicted { path: String, outcome: String /* "cut" | "whole" */, why: String, pieces: Vec<(f64, u32, u32)> /* volume, first page, last page */ }`: a piece's last page is the page before the next piece's first, the last piece's `pages - 1`; reported, not judged (spec Checks 4: where each stretch starts and ends; pre-flight F16).
  - Test `draft_pack_truth`, skipped unless `TAIYAKU_MATCH_LIBRARY` and `TAIYAKU_PACK_DRAFT` are set; it reads them through `material()`, so `TAIYAKU_MATCH_EVIDENCE` must be set too (pre-flight F10). `TAIYAKU_PACK_DRAFT=dev` lists the 29 dev packs, chosen by directory: the manifest's `split: dev, kind: pack` members under Kaguya's and Oshi no Ko's `Raw/` directories (the manifest's dev packs number 36, Kobayashi's seven among them), refusing any path under `HELD_OUT_DIR`; it writes `dev_truth.json` beside the test with `File::create_new`. `=held-out` lists the seven held-out packs and writes `held-out-truth.json` into the evidence directory with `File::create_new`: not the source tree, since the prediction carries the truth (Task 9), and not `held-out/`, which the run requires empty.

- [ ] **Step 1: Write the failing tests**: `a_packs_truth_groups_its_pages_by_subdirectory` (a temp directory pack with subdirectories `第1巻` (3 images), `第2巻` (2) → parts (1, 0, 3), (2, 3, 2)); `the_dev_truth_lists_every_dev_pack_once` and `the_dev_prediction_names_each_dev_pack_once` (29 paths, 24 under Kaguya's directory and 5 under Oshi no Ko's, no path under `HELD_OUT_DIR`). The two list tests read the JSON from the source directory at run time, as `print_test.rs:271-277` reads its files, so the crate builds before Steps 3 and 4 write them (pre-flight F7).
- [ ] **Step 2: Run, see them fail, implement** `truth_of` and `draft_pack_truth`, and see the first test pass.
- [ ] **Step 3: Draft the dev truth**: `TAIYAKU_MATCH_LIBRARY=~/temp/manga-test TAIYAKU_MATCH_EVIDENCE=E TAIYAKU_PACK_DRAFT=dev cargo test -p taiyaku-cli --bin taiyaku match_experiment::pack_test::draft_pack_truth -- --exact --nocapture`. Fill a part's `volume` by hand only where its name reads none, and say so in the commit message.
- [ ] **Step 4: Write the dev prediction** by hand, one entry per dev pack, from the truth and the names only: cut or whole and why, and for a cut each piece's volume, first page and last page (spec Checks 3; §5's colour packs stay whole only by derive's filing, which part A does not run, so here they are predicted on their seams).
- [ ] **Step 5: Run the whole crate and commit** both files with the code: "Write the truth and the prediction for the dev packs".

### Task 6: The dev run and the seam tolerance

**Held-out (pre-flight F5):** Kobayashi names are searched by file name only (`rg -l`, `fd`), never by content; an agent that sees a Kobayashi figure reports it at once and writes no prediction. `docs/notes.md` gets the new section at its end only, and is not searched or read for Kobayashi.

**Files:**
- Modify: `crates/taiyaku-cli/src/match_experiment/pack_test.rs`; `pack_cut.rs` and `pack_match.rs` only by a fix with its own failing test first
- Modify: `docs/notes.md` (a new section at the end, "Content matching pack cuts, part A: the seam finder (2026-12-..)")

**Interfaces:**
- Consumes: Tasks 1, 2, 4 and 5.
- Produces: `fn find(listing: &Listing, pack: usize) -> (Vec<Stretch>, Cut)` (pack_leaders, then stretches for each leader, then cut over them all), which Task 7 calls unchanged; `fn right_pieces(truth: &Truth, cut: &Cut, tolerance: u32) -> Vec<Verdict>` with `enum Verdict { Right, WrongVolume, PastTolerance { by: u32 } }`. **Pairing (pre-flight F3):** each piece of a cut pairs with a truth part of its volume by largest page overlap, one to one: every (piece, part) of one volume whose pages overlap is taken in order of overlap, largest first (ties: the earlier piece, then the earlier part), and paired where neither is paired yet. A paired piece is `Right` when `|piece.first - part.first| <= tolerance`, else `PastTolerance { by }` with `by` that distance; an unpaired piece is `WrongVolume`. So a volume printed twice matches both copies, and a piece holding only a volume's second copy pairs with that copy. The pairing does not read the tolerance, so `offsets.tsv` and T use it too.

- [ ] **Step 1: Write** `pack_dev` (`TAIYAKU_PACK_STORE` and `TAIYAKU_MATCH_EVIDENCE`, refused as Task 4 refuses them): `dev_listing`, then `find` for every dev pack in `dev_truth.json`. It writes `E/dev/stretches.tsv` (pack, candidate path, volume, c, first, last), `E/dev/seams.tsv` (pack, outcome, why, pieces), `E/dev/compare.tsv` (outcome and each piece against the prediction) and `E/dev/offsets.tsv` (each paired piece, its first page against its part's). A dev pack that is no participant is listed by name, never skipped silently. Unit-test `right_pieces` on fixtures first: right, wrong volume, past tolerance, a volume printed twice, and a volume printed twice whose first copy has no piece of its own (its pages fall in the piece before), where the second copy's piece is `Right`.
- [ ] **Step 2: Run it**: `TAIYAKU_PACK_STORE=S/store/library.db TAIYAKU_MATCH_EVIDENCE=E cargo test --release -p taiyaku-cli --bin taiyaku match_experiment::pack_test::pack_dev -- --exact --nocapture >| E/logs/pack-dev-<n>.log 2>&1`.
- [ ] **Step 3: Explain** each difference from the prediction, in outcome or in seam, and each gap of more than 10 pages in no stretch, in the notes section, from `stretches.tsv` and the truth. A finder fix gets a failing unit test first, and the whole dev set runs again after it. After three rounds of fixes, stop and report to the controller rather than tune further.
- [ ] **Step 3b: Check the copy split** (Task 2's provisional value): for each dev stretch whose look split into copies, and each look that did not, record in the notes section the largest implied-start step inside one copy and the smallest between two; a step inside a copy at or above half the candidate's slots, or between copies below it, is a finder fault, fixed as Step 3 fixes one.
- [ ] **Step 4: Set the tolerance** T: the largest `|piece.first - part.first|` over the dev pieces paired with a part (the pairing above), in whole pages, leaving out only a piece the notes explain as a finder fault still unfixed. Record it, the run's log name and its commit in the notes.
- [ ] **Step 5: Run the whole crates and commit**: "Run the seam finder on the dev packs".

### Task 7: The held-out run's code

**Held-out (pre-flight F5):** Kobayashi names are searched by file name only (`rg -l`, `fd`), never by content; an agent that sees a Kobayashi figure reports it at once and writes no prediction.

Written, tested and committed before the prediction, since nothing under `crates/` may change after it.

**Files:**
- Create: `crates/taiyaku-cli/src/match_experiment/pack_test/held_out.rs` (declared from `pack_test.rs`, so its test's path is `match_experiment::pack_test::held_out::pack_held_out`)
- Modify: `crates/taiyaku-cli/src/match_experiment/print_test.rs` (`mod held_out;` becomes `pub(in crate::match_experiment) mod held_out;`) and `print_test/held_out.rs` (`reserve` becomes `pub(in crate::match_experiment)`), visibility only (pre-flight F13)

**Interfaces:**
- Consumes: Task 6's `find` and `right_pieces`; `held_out::{frozen_file, one_commit, provenance_of}` (`match_experiment/held_out.rs:66`, `:89`, `:116`); `volume_test::run::{git_facts, no_code_since_the_freeze, all_committed}` (`volume_test/run.rs:245`, `:348`, `:370`); print fix PR 1's `reserve` itself (`print_test/held_out.rs:1030`, which writes its `RUN_FILE`, `run.txt`), called, not copied; `matches::participants`.
- Produces: the prediction file's shape, `pack_test/held_out_prediction.json`: `{ tolerance: u32, criterion: String, exposed: Vec<String>, packs: Vec<{ truth: Truth, predicted: Predicted }> }`; and `fn judge(prediction, results) -> (bool /* pass */, String /* report */)`.

**The pass criterion**, which `judge` applies and the prediction file states in words: the run passes when every piece of every pack the finder cuts is right by `right_pieces` at the frozen tolerance, and the finder cuts at least one of the seven packs. A pack kept whole is no failure (the spec's anti-goal accepts a pack left whole); each pack's outcome against the predicted one is reported but does not decide the run.

- [ ] **Step 1: Write the failing tests** on fixtures (a temporary git repository, as the volume test's `git_facts` tests build one):
  - `the_held_out_run_refuses_a_prediction_not_committed`, `..._a_prediction_in_two_commits`, `..._code_changed_since_the_prediction`, `..._a_dirty_tree`, `..._outputs_already_written`.
  - `the_held_out_run_refuses_a_store_missing_a_held_out_pack_before_reserving`: checked from `store_paths` and the fingerprint rows' outcome and version, with no print decoded, and before `run.txt` exists.
  - `the_held_out_run_refuses_a_held_out_pack_that_takes_no_part_before_reserving` (pre-flight F2): each of the seven must be among `matches::participants`' digests with `volume_end` set; `participants` reads each blob as bytes and decodes none.
  - `a_wrong_volume_fails_the_run`, `a_seam_past_the_tolerance_fails_the_run`, `no_cut_at_all_fails_the_run`, `right_cuts_and_whole_packs_pass`.
- [ ] **Step 2: Implement** `pack_held_out` in this order, every refusal a panic that names its reason: `TAIYAKU_PACK_STORE` and `TAIYAKU_MATCH_EVIDENCE`, refused as Task 4 refuses them; the prediction read from the source directory at run time, as `print_test.rs:271-277` reads its files (it does not exist when this code is built; pre-flight F7), committed in exactly one commit (`one_commit` over `git_facts`' `touching`) and equal to the committed text (`frozen_file` over `git_facts`' `committed`); no commit since it touching `crates/`, `Cargo.toml` or `Cargo.lock`; a clean tree; no output in `E/held-out/`; the store holding all seven packs with whole prints at version 2 (paths and rows only), each of them a participant with `volume_end` set (pre-flight F2); then print fix PR 1's `reserve` of `E/held-out/run.txt` (`create_new`) with the stamp and `provenance_of` the prediction; only then the listing (the store's whole listing, held-out files included) and `find` for the seven packs. It writes `stretches.tsv`, `seams.tsv` and `report.txt` (each pack's verdict, then PASS or FAIL), and `results.sha256` last.
- [ ] **Step 3: Run the whole crate, hand-mutate** (remove the code-since check and see its test fail, then restore), **prove Task 10's filter** (`cargo test --release -p taiyaku-cli --bin taiyaku match_experiment::pack_test::held_out::pack_held_out -- --exact` with its variables unset says `1 passed`, the test skipping; pre-flight F1) **and commit**: "Add the pack cuts held-out run".

### Task 8: The code is final

**Held-out (pre-flight F5):** Kobayashi names are searched by file name only (`rg -l`, `fd`), never by content; an agent that sees a Kobayashi figure reports it at once and writes no prediction. This holds for the reviewer and for whoever reads the mutation sweep.

Every gate that could change code runs now, because after Task 9 nothing under `crates/` changes.

- [ ] **Step 1: The full gate**, `scripts/check-all.sh` (through the lane's gate wrapper where the controller gives one), log to `E/logs/gate-code.log`; quote its last line.
- [ ] **Step 2: The mutation sweep**, `scripts/mutants.sh --since origin/main`, under `flock /run/user/1000/taiyaku-mutants.lock`, after `pgrep -x cargo-mutants` finds none. Each survivor in `pack_cut`, `pack_match` or `pack_test` gets a test, or a line saying why it is equivalent.
- [ ] **Step 3: Whole-branch review** of `git diff origin/main...HEAD` by a fresh reviewer, its findings fixed as new commits, then the gate again. This review checks the code before the freeze; SDD's final whole-branch review runs after Task 11 (pre-flight F17).
- [ ] **Step 3b: Re-measure if the finder moved** (pre-flight F4): if a fix from Step 2 or Step 3 changes what `pack_cut::cut`, `pack_match::{pack_leaders, stretches}`, `find` or `right_pieces` return, run Task 6 Step 2 again on the dev store (it still holds no held-out file), set T again by Task 6 Step 4's rule, and record both runs and the new T in the notes section, before Task 9.
- [ ] **Step 4: Commit** any fixes; the controller checks the tree is the one the gate passed.

### Task 9: The prediction (the freeze)

**Held-out (pre-flight F5):** Kobayashi names are searched by file name only (`rg -l`, `fd`), never by content; an agent that sees a Kobayashi figure reports it at once and writes no prediction.

**Gating step.** Before it, no task has opened a held-out row: the dev store has no held-out file (Task 3), the dev run refuses one (Task 4), and Checks 1 leaves held-out rows out before their scores (Task 4). Whoever writes this prediction opens none of the files the refresh's pre-check names (`~/.local/state/agents/taiyaku/content-packs/refresh-summary.md`, "Pre-check"), and an agent that saw a Kobayashi figure writes no part of it (pre-flight F5).

**Files:**
- Create: `crates/taiyaku-cli/src/match_experiment/pack_test/held_out_prediction.json`, which carries each pack's truth; the draft's `E/held-out-truth.json` is not committed, so one truth is committed (pre-flight F20)
- Modify: `docs/notes.md` (the part A section gains "Pre-registered before the held-out run")

- [ ] **Step 1: Draft the truth** from the listing only: `TAIYAKU_MATCH_LIBRARY=~/temp/manga-test TAIYAKU_MATCH_EVIDENCE=E TAIYAKU_PACK_DRAFT=held-out cargo test -p taiyaku-cli --bin taiyaku match_experiment::pack_test::draft_pack_truth -- --exact --nocapture`. It reads names and counts; nothing else of the seven packs is opened. Fill a part's `volume` by hand only where its subdirectory's name reads none, from the listing alone, and list each fill in the commit message (pre-flight F8); a part left `None` makes any piece of it `WrongVolume`.
- [ ] **Step 2: Write the prediction** from that truth and the names: each pack's outcome and why, and each predicted piece's volume, first page and last page; `tolerance` from Task 6; `criterion` in Task 7's words; `exposed`, the pre-check's list of files that already hold the seven packs' figures, path by path, and, by role, every agent on the lane that saw a Kobayashi figure, with the files it saw (pre-flight F5).
- [ ] **Step 3: Write the notes subsection**: the prediction in brief, the criterion, T and where it came from, the exposed files, and the owner's three conditions.
- [ ] **Step 4: Commit both in one commit**: "Pre-register the pack cuts held-out prediction". Record its hash and `git log -1 --format=%ct` in `E/held-out-order.md`.

### Task 10: The one held-out run

**Held-out (pre-flight F5):** Kobayashi names are searched by file name only (`rg -l`, `fd`), never by content; an agent that sees a Kobayashi figure reports it at once and writes no prediction. The search rule lasts until Step 2's run.

**Gating step.** The prediction commit exists and nothing under `crates/` has changed since; the run is made once, and nothing in the finder changes after it.

- [ ] **Step 1: Add the held-out directory** to the copy after the freeze commit: `Raw/Kobayashi-san Chi no Meidoragon` as Task 3 copied the rest; `library scan`; serve until its files are fingerprinted and the match pass's derive has finished; stop the server by its PID. Record each UTC time in `E/held-out-order.md`.
- [ ] **Step 1b: Gating: each number has a file of the packs' own series.** With the server stopped, list the single volumes of the series that take part, by path alone, for each whole number of each pack's range. The code cannot be the check: it accepts a single volume of that number from any series in the library, and the one library holds many, so with the series' own files missing the run would be spent on packs kept whole. The query reads the conditions of `matches::participants` and no print, score or stretch, and it names its directory in a path, so it is no content search. It counts a library's own directories only, which is every one here: neither root lies inside the other.

  ```bash
  sqlite3 -readonly -box S/store/library.db <<'SQL' >| E/logs/held-out-files.txt
  WITH RECURSIVE
  series(raw, english) AS (VALUES ('Kobayashi-san Chi no Meidoragon', 'Kobayashi-san Chi no Meidoragon')),
  file AS (
    SELECT m.id, m.edition_id, w.volume, w.volume_end, m.path,
           f.outcome = 'whole' AND f.version = 2 AND w.volume IS NOT NULL
             AND w.chapter_entry = 0 AND m.copy_chapter IS NOT 1
             AND (SELECT count(*) FROM member o WHERE o.edition_id = m.edition_id) = 1 AS takes_part,
           CASE WHEN instr(m.path, '/Raw/' || raw || '/') THEN 'raw' ELSE 'english' END AS side,
           replace(m.path, rtrim(m.path, replace(m.path, '/', '')), '') AS name
      FROM series
      JOIN member m ON instr(m.path, '/Raw/' || raw || '/') OR instr(m.path, '/Volumes/' || english || '/')
      JOIN edition e ON e.id = m.edition_id
      JOIN work w ON w.id = e.work_id
      LEFT JOIN fingerprint f ON f.sha256 = m.sha256),
  reached AS (
    SELECT mr.member_id, lr.library_id
      FROM member_root mr
      JOIN library_root lr ON lr.root_id = mr.root_id
      JOIN library l ON l.id = lr.library_id AND l.match_by_content),
  number(pack, pack_name, n, last) AS (
    SELECT id, name, ceil(volume), volume_end FROM file
     WHERE takes_part AND side = 'raw' AND volume_end IS NOT NULL
    UNION ALL SELECT pack, pack_name, n + 1, last FROM number WHERE n < last),
  offered AS (
    SELECT DISTINCT number.pack, n, file.id, side, name
      FROM number
      JOIN file ON takes_part AND volume_end IS NULL AND volume = n
      JOIN reached p ON p.member_id = number.pack
      JOIN reached o ON o.member_id = file.id AND o.library_id = p.library_id)
  SELECT pack_name AS pack, CAST(number.n AS INTEGER) AS number,
         count(*) FILTER (WHERE side = 'english') AS english,
         count(*) FILTER (WHERE side = 'raw') AS raw,
         CASE count(offered.id) WHEN 0 THEN 'NONE: do not run' ELSE group_concat(name, ' | ') END AS files
    FROM number LEFT JOIN offered ON offered.pack = number.pack AND offered.n = number.n
   GROUP BY number.pack, number.n ORDER BY pack_name, number.n;
  SQL
  ```

  - **Stop, and do not run Step 2, if** a row says `NONE: do not run`, or the rows are not of seven packs. Nothing is reserved yet, so the store may be put right (never `crates/`) and the query made again; what cannot be put right goes to the owner.
  - By name each number from 1 to 14 has an English volume and a raw single, so a 0 under `english` or `raw` is a file the store does not use. If the cause is the store's or the query's (not copied, not scanned, no whole print, a name misspelt), put it right and query again. It may run only where the file takes no part by the library's own rules, such as two raw files that share an edition, and `E/held-out-order.md` says which. If one side is 0 for every number of a pack, stop and ask the owner. Look first at v08 beside v08b and v13 beside v13b, since two raw files that share an edition both take no part. To see what each file is, end the query with `SELECT side, name, volume, volume_end, takes_part FROM file ORDER BY volume, side;` in place of its last `SELECT`; a spare copy is not a member, so it is in `spare` and not there.
  - Tried on the dev store as it stands, with the `VALUES` line naming a dev series: Kaguya (an apostrophe in a name is doubled) gives 125 rows of 24 packs, v27 and v28 with no raw, and Oshi no Ko 15 rows of 4 packs, v06 and v07 with no raw. With Kaguya's English directory misnamed, v27 and v28 read `NONE: do not run`.
- [ ] **Step 2: Run it once**: `TAIYAKU_PACK_STORE=S/store/library.db TAIYAKU_MATCH_EVIDENCE=E cargo test --release -p taiyaku-cli --bin taiyaku match_experiment::pack_test::held_out::pack_held_out -- --exact --nocapture >| E/logs/pack-held-out.log 2>&1`. A refusal before `run.txt` is reserved may be fixed outside `crates/` (the store, the environment) and the run made again; once `run.txt` exists, never run it again. Afterwards check that the log says `1 passed` and that `E/held-out/run.txt` and `report.txt` exist: a command that ran nothing reserved nothing, wrote no result, and may be made again (pre-flight F1).
- [ ] **Step 3: Record the result as it came** in the notes: PASS or FAIL, each pack's outcome and pieces against the truth, and the proof of order (prediction commit time, then the copy and scan times, then `run.txt`'s stamp). Commit the notes alone: "Record the pack cuts held-out run".
- [ ] **Step 4: On FAIL**, the result stands as recorded: packs stay whole, part B does not start, and the result goes to the owner. Task 11 still runs and part A goes to its PR (owner's call 5: part A merges whatever the result; pre-flight F11).
- [ ] **Step 5: The copy**: once the run is recorded, ask the owner before deleting `S/library` (its archives are hard links into the test library) and `S/store`; keep E. Never write through the copy meanwhile (pre-flight F22).

### Task 11: Status, and the PR's last checks

**Files:**
- Modify: `docs/status.md` (O340's row, :2052; a new O937 row; the open counts and the total opening the Open items section; "What remains: the N open items"; the Rust test count `scripts/status-test-count.mjs` checks; a paragraph for this PR with its O340 and O937 bullets)

- [ ] **Step 1: Narrow O340's row** (pre-flight F12): append a `*Narrowed on 2026-12-.., and left open. ...*` paragraph, as its five earlier narrowings do, stating the rulings (2026-11-22: cuts automatic with Split to undo; the held-out on Kobayashi's seven packs; 2026-12-20: the owner's five calls), part A's result and the notes section that holds it, and that part B closes the row on a pass. Earlier paragraphs stay as written; whether the bold head's "the owner has still to rule on pack cuts" changes is the controller's call.
- [ ] **Step 2: Open O937** with its row and its bullet: when pack cuts ship, a piece takes no chapter placement and stands between volumes as its range book did (owner, 2026-12-20), so chapters paired with a cut pack stay where they stand; what remains is placing them by the piece that holds their pages, O902's chapters among them. Add a paragraph for this PR shaped as 5e-2's (`status.md:9217-9228`: what the PR narrows and opens, "Their bullets follow.", then `- **O340 — narrowed.**` and `- **O937 — opened.**`). Move the counts (memory's open-items ritual: six pipes per row, grep the bare number).
- [ ] **Step 3: The gate again** (docs only since Task 8) and its last line quoted; then check each claim this branch adds to `status.md` and the notes against the code or the run it cites.
- [ ] **Step 4: Commit**: "Record part A of pack cuts in the open items".
- [ ] **Step 5: SDD's final review** (pre-flight F17): a whole-branch review of `git diff origin/main...HEAD` after Step 4, before the PR. Nothing under `crates/` changes after Task 9, so a code finding becomes a follow-up (an O-row or a line in the PR description), never an edit; prose and status findings are fixed as new commits, and the gate runs again after them. The PR is the controller's; its title ends without "(closes O340)", since part B closes it.
