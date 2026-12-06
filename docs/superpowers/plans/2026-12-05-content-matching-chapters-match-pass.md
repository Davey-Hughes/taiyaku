# Content matching PR 5b: chapters in the match pass. Implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Loose chapters take part in the match pass beside volumes: each chapter looks up the volumes its pages vote for, is scored with C against them and against the chapters of its number, and its pairs from a floor up are stored in tables of their own that nothing reads yet.

**Architecture:** The server's scorer gains C beside V (one solve serves both), held equal to the CLI's by the existing agreement test. `taiyaku-library` gains a chapter store (migration 037: `chapter_match`, `chapter_lookup`) and lists loose chapters through derive's own walk. `match_pass` lists chapters beside volumes, looks each due chapter up over volume files only, and adds two chapters of one number as candidates; volume lookups, `content_match` and every derive stay as they are.

**Tech Stack:** Rust (`taiyaku-read`, `taiyaku-library`, `taiyaku-serve`, `taiyaku-cli`'s tests), SQLite through rusqlite. No web change.

**Spec:** `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md` (on main; §3, Delivery item 2, "Checks that prove it", "Left to the builder"), with PR 3's `2026-11-19-content-matching-volume-joins-design.md` §1 to §3 for the pass's shape and the copies design `2026-11-22-content-matching-copies-design.md`. 5a's result: `docs/notes.md`, "Content matching PR 5a: the chapters test (2026-12-02)", "The result"; rows O765 to O769. The O767 investigation: `.superpowers/sdd/2026-12-05-o767-prints/report.md` ("In short", "Line 5, rebuilt", "Candidate fixes").

## Where this runs

- Worktree `/home/davey/projects/taiyaku/.claude/worktrees/content-chapters-5b`, branch `content-chapters-5b`, stacked on `content-copies` (PR 4's copies lane, unmerged). After copies merges: `git rebase --onto origin/main <copies tip in this branch> content-chapters-5b`, then range-diff, tree check and gate (memory "rebase, never merge main"). Never `--amend`; never push from a task.
- Ledger: `.superpowers/sdd/2026-12-05-content-chapters-5b/progress.md` (main checkout). Evidence: `/home/davey/projects/taiyaku/.superpowers/sdd/content-chapters-5b-evidence/` (call it EV). Large outputs (release builds, the library copy, scratch stores): `/home/davey/temp/content-chapters-5b/` (call it BIG).
- Cargo: the worktree's own `target/`, `--test-threads=8` (and `NEXTEST_TEST_THREADS=8` for the gate). Run commands with `git -C` or an absolute cwd; `cd` is zoxide here.
- Agents on opus. An implementer who finds an instruction here wrong reports it rather than repairing it.

## Pre-flight: flags for the controller

1. **The worktree lacks 5a.** It sits on `content-copies` as of the plan, whose base is main's #349; main's #350 to #354 are missing, among them #352 (5a): `match_experiment/chapter_test/` (bars.json, name.rs, names.tsv, judge.rs), the PR 5 design itself, and status rows O765 to O769. Tasks 1 to 3 and 11 need them. And `content-copies` has since moved two commits on, touching `derive.rs`, `state.rs` and `copy_sets.rs`. "Before Task 1" below restacks; which way is the controller's call.
2. **The chapter reading moves into the product in 5b, not 5c.** 5a's design says "5c ports the reading". 5b needs it now: copy candidates are two chapters of one number, and the copy bar was frozen over 5a's number check (`name::same_number`), not main's `chapter_number`, which reads `c182-228` as 182 and `C4 Scans_Ch. 12` as 4. Task 2 ports it, held equal to the harness over every name in `names.tsv`; 5c then uses it for §1.
3. **Versions are acted on for chapters only.** `030_content_matches.sql` records `match_lookup`'s versions "and not acted on: nothing is scored again". This plan makes a chapter due again, and its pairs stale, under another print or chapter scorer version, and leaves volumes as they are. So the coming print fix (`fingerprint::VERSION` 2) re-scores every chapter pair but no volume pair: the print fix's own lane has to make `content_match` due again. Task 11 files that lane as O776 with this in it.
4. **The feed says "Matching volumes"** (`web/src/scanFeed.ts`) while its count now includes chapters. UI words wait for the owner (O400's precedent), so 5b changes no string and Task 11 files O777.
5. **O766's close criterion.** The brief says O766 is answered if Task 1's measurement holds. This plan reads "holds" as: at the leader count Task 1 settles on, no chapter whose own volume reaches the chapter-in-volume bar loses that volume from its leaders, on dev or held out. P2 can still miss 90% through chapters the prints cannot anchor (Frieren; O767). If anchors are lost, O766 is narrowed, not closed, and Task 1 stops for a ruling.
6. **Closed rows read for the behaviour this changes** (memory "pre-flight must read closed decisions"); no conflict found:
   - O77 [x] pins `unattached_chapter_dirs`'s chapter-only guard with `only_a_directory_resolving_a_chapter_and_no_volume_is_asked_about`. Task 4 makes that function and the new chapter lister one walk, and re-runs O77's three hand mutations against it.
   - O320 [x] (a paused directory is frozen): `matches::reach` ignores pauses ("a pause never undoes a join"), so a paused directory's loose chapters keep taking part on the prints they have, as its volumes do.
   - PR 3's §1 says "Chapters make no work, so they never take part": true still of `content_match` and joins. Chapters take part only in the new store.
   - Open rows touched: O392 is about volume pairs, and the re-check (Task 8) is the design's "O392 narrows for chapters", with the row left alone; O397 gains the chapters' prints (Task 11 extends its text); O401's one-per-digest rule holds for chapters too (Task 4).

## Calls this plan makes

- **Storage:** two tables of their own (DDL below), not `content_match`. Derive reads `content_match` and joins two files from V at `matches::BAR`, and two copies of one chapter reach V 1.0, as do the Bisque Doll extras c023.5 and c055.5 (the PR 5 design, §3); in `content_match` they would join the day 5c makes chapters members. The owner's 2026-11-16 ruling keeps matches in a table of their own.
- **The floor is C 0.3, for both kinds.** On 5a's dev own-volume pairs, true pairs number 3,089 at C ≥ 0.2 and 3,052 at C ≥ 0.3, while pairs labelled not inside fall from 942 to 64 (held out: 305 and 303 true, 92 and 10 not inside; `scores.tsv`'s own labels, before the owner's verdicts). Among pairs of one number, wrong pairs at C ≥ 0.3 are 1 on dev and 2 held out. So 0.3 keeps nearly every true pair the scorer finds at all, as PR 3's V floor of 0.6 does for volumes, and sits under both frozen bars (0.5667, 0.9) with room for suggestions. Reproduce: the classes of columns 4 to 6 and C (column 11) of EV-5a's `dev/scores.tsv` and `held-out/scores.tsv` (`.superpowers/sdd/content-chapters-test-evidence/`), counted at each threshold; Task 11 checks the figures again before the notes carry them.
- **A chapter finds its same-number twins by number within the library, not by votes.** The copy rule passes no pair of two numbers, so pairs of one number lose nothing the rule could accept, and they are exactly 5a's "chapter against chapter: one number" family, whose wrong pairs set the copy bar. Votes would miss copies whose pages a twin or a crop takes, and would cost a second brute-force vote. Series names are not used (the design: Tachidesk's `Spy X Family` is not `Spy × Family` until placed). 5a's held-out run scored 6,755 such pairs.
- **The chapter asks, over volume files only** (owner, 2026-12-05). Its leaders are counted from votes for volume files (single volumes and range books alike, 5a's `volume_kind`), so a twin chapter takes no vote; ties go to a volume whose number is the chapter's volume hint (§1: a hint "ranks lookup candidates"), then the smaller digest. A volume's own lookup never sees a chapter. The count of leaders, `CHAPTER_LEADERS`, is the one Task 1 settles on.
- **The re-check.** A chapter's mark records a digest of the volume files sharing a library with it when it was looked up. A chapter no volume anchors is due again when that digest changes: a volume arrived (or left) in a library it shares. This needs no write when a volume is stored, survives a stop at any point, and does not depend on lookup order.
- **Anchor, for the re-check:** a current-version `volume` pair at C ≥ 0.9 with a volume file taking part beside it, for a chapter of 8 slots or more (§4 step 5: a shorter chapter never anchors, so it is re-checked at every new volume).
- **Rows of files that leave are kept,** as `content_match`'s are (O580): a file back under the same versions is not scored again. A chapter's rows under other versions are deleted when it is next looked up. 5e, which adds Split to chapter pairs, must keep a split row out of that deletion; Task 11 says so in the notes.
- **Reading direction:** a loose chapter's slots are built right to left, derive's direction for every work (`derive.rs`'s sidecar `reading: Direction::RightToLeft`).
- **Chapter pairs start no derive.** Only `content_match` pairs at `matches::BAR` count towards the pass's derive, as today.

## Storage: migration 037

New file `crates/taiyaku-library/src/schema/037_chapter_matches.sql`; its comments follow the repo's (why only).

```sql
-- One row per chapter pair the match pass scored with C (PR 5 design §3),
-- apart from content_match, whose pairs derive joins by V: nothing reads
-- these until 5e. A 'volume' row names a chapter and a volume file; a
-- 'same_number' row two chapters reading one number, the smaller digest
-- first. runs go from the chapter's pages to the other's (whole pages);
-- volume_first and volume_last are the volume's pages its long runs span.
-- A row counts as scored only under the versions it was scored with.
CREATE TABLE chapter_match (
  id                  INTEGER PRIMARY KEY,
  kind                TEXT NOT NULL CHECK (kind IN ('volume', 'same_number')),
  chapter             TEXT NOT NULL,
  other               TEXT NOT NULL,
  c                   REAL NOT NULL,
  long_paired         INTEGER NOT NULL,
  span                INTEGER NOT NULL,   -- slots of C's longer side the long runs span
  chapter_slots       INTEGER NOT NULL,
  other_slots         INTEGER NOT NULL,
  chapter_pages       INTEGER NOT NULL,
  other_pages         INTEGER NOT NULL,
  floor               REAL,               -- the calibration floor, where accepted
  runs                TEXT NOT NULL,      -- JSON [[chapter_start, chapter_end, other_start, other_end], ...]
  volume_first        INTEGER,
  volume_last         INTEGER,
  fingerprint_version INTEGER NOT NULL,
  scorer_version      INTEGER NOT NULL,
  scored_at           TEXT NOT NULL DEFAULT (datetime('now')),
  CHECK (kind = 'volume' OR (chapter < other AND volume_first IS NULL)),
  CHECK ((volume_first IS NULL) = (volume_last IS NULL)),
  UNIQUE (chapter, other)
);
CREATE INDEX chapter_match_by_other ON chapter_match (other);
-- Each chapter the match pass has looked up, with what the lookup read: the
-- name's reading its candidates of one number came from, a digest of the
-- volume files sharing a library with it, and the versions. sha256 says NOT
-- NULL because SQLite lets a primary key that is not an INTEGER hold NULL.
CREATE TABLE chapter_lookup (
  sha256              TEXT PRIMARY KEY NOT NULL,
  reading             TEXT,
  volumes             TEXT NOT NULL,
  fingerprint_version INTEGER NOT NULL,
  scorer_version      INTEGER NOT NULL,
  looked_at           TEXT NOT NULL DEFAULT (datetime('now'))
);
```

A `same_number` row at or above `COPY_BAR`, of two chapters of 8 slots or more, is a copy (§5); 5e reads it so. 5b stores from the floor and classes nothing.

**What changes a stored chapter's standing**, each held by a Task 8 test:

| Event | Mark | Pairs |
| --- | --- | --- |
| Rescan, nothing changed | kept, not due | kept |
| Rename or move, same bytes, same number read | kept, not due | kept (keyed by digest) |
| Rename to another number (`c012` to `c013`) | due: `reading` differs | kept; new candidates of 13 scored |
| New bytes at a path | a new digest, due | the old digest's rows kept, inert |
| Leaves every library with matching on, or a rule makes it a member | forgotten | kept |
| A volume arrives or leaves in a library it shares | due if unanchored | kept; new leaders scored |
| Print re-read under another `fingerprint::VERSION` (the print fix) | due | re-scored on its lookup; rows of other versions naming it deleted in that lookup's transaction |
| `CHAPTER_SCORER_VERSION` raised (C, the chapter vote, `CHAPTER_LEADERS` or the number check changed) | due | as for a print |

**The due rule** (this is where it first exists; Task 8 builds it):

```
due(ch) = mark(ch) is None
       || mark.fingerprint_version != fingerprint::VERSION
       || mark.scorer_version != CHAPTER_SCORER_VERSION
       || mark.reading != ch.name.text()
       || (!anchored(ch) && mark.volumes != volumes_seen(ch))
anchored(ch)     = ch.slots >= MIN_SLOTS && some current-version 'volume' row
                   naming ch has c >= IN_VOLUME_BAR and its other is a volume
                   entry of this listing sharing a library with ch
volumes_seen(ch) = lowercase hex SHA-256 over the sorted digests, each
                   followed by '\n', of the listing's volume entries whose
                   libraries meet ch's
```

## Global Constraints

- 5a's frozen bars, never edited: chapter-in-volume 0.9, copy `0.5666666666666667` (`chapter_test/bars.json`); chapters under 8 slots (`rule::MIN_CHAPTER_SLOTS`) never anchor. Product constants are held equal by test, bit for bit.
- C is PR 1's: `(long_paired / a_slots) * (long_paired / span_b)`, long runs of at least `LONG_RUN` 4, the shorter side as A (`match_experiment/features.rs`).
- **5b applies nothing**: no derive and no route reads `chapter_match` or `chapter_lookup`; `content_match`, `match_lookup` and every volume's leaders and pairs are what they would be without chapters.
- Migration 037: main ends at 033, copies adds 034 to 036, no other local branch adds one (checked 2026-12-05).
- Web chapters the prints miss stay unmatched; nothing in 5b tries to recover them (owner, 2026-12-05).
- Comments hold the why only (project CLAUDE.md); "directory", never "folder", in new product code and docs.
- O-numbers claimed: O776 to O780. O776 and O777 are named above; the rest go to what the build, the sweep and the reviews open. Release the unused in the ledger.
- Every test named for a rule is watched failing with its defect applied by hand, and the failure quoted in the task report, before it counts.

## Review Focus

1. **One digest at two paths whose names read different numbers.** The chapter takes part once, read from its first path by root id then path, and a second pass looks nothing up. Task 4 test `one_digest_at_two_paths_takes_part_once_read_from_its_first_path`.
2. **A chapter that is a directory of images** (`Format::Dir`) takes part as an archive does. Task 4 test `a_chapter_directory_of_images_takes_part`.
3. **A chapter with no informative slot** (blank or solid pages) is looked up once, marked, stores nothing, and is due again only when a volume arrives. Task 8 test `a_chapter_with_no_informative_slot_is_looked_up_once`.
4. **A chapter's lookup while a rule save holds the job lock** waits, then stores its pairs and mark in one transaction. Task 8 test `a_chapters_lookup_is_stored_once_the_job_lock_is_free`.
5. **A `Vol.N Ch.M` file**, which the rules give a volume, is a member of volume N's work until 5c, so it is no chapter here: no chapter mark, no chapter pair. Task 4 test `a_file_naming_a_volume_and_a_chapter_is_no_loose_chapter`.

---

## Files

| File | What changes |
| --- | --- |
| `crates/taiyaku-read/src/chapter_name.rs` (new) and `lib.rs` | 5a's chapter reading, ported |
| `crates/taiyaku-serve/src/volume_match.rs` | `Scored` gains `span_b` and `c` |
| `crates/taiyaku-serve/src/chapter_match.rs` (new, `mod` in `lib.rs`) | chapter leaders, volume pages covered, volumes seen, versions |
| `crates/taiyaku-serve/src/match_pass.rs`, `match_pass/chapters.rs` (new), `match_pass/chapter_tests.rs` (new) | chapters in the listing and their lookups |
| `crates/taiyaku-library/src/chapter_matches.rs` (new, `pub mod`) and its tests | constants, participants, marks, store |
| `crates/taiyaku-library/src/derive.rs` | `loose_chapters`, one walk with `unattached_chapter_dirs` |
| `crates/taiyaku-library/src/schema/037_chapter_matches.sql`, `schema.rs`, `schema/tests.rs` | migration |
| `crates/taiyaku-cli/src/match_experiment/tests.rs` | C in the agreement test |
| `crates/taiyaku-cli/src/match_experiment/chapter_test.rs`, `chapter_test/volume_only.rs` (new), `chapter_test/tests.rs` | Task 1's run; bars and reading held equal |
| `docs/notes.md`, `docs/status.md` | Task 11 |

---

## Before Task 1: bring 5a into the branch

The branch holds `content-copies` as of the plan plus this plan's commit. One of, as the controller rules (flag 1):

- **A (preferred):** the copies lane rebases `content-copies` onto `origin/main` (it must before it merges), then `git -C <worktree> rebase --onto content-copies <copies as of the plan> content-chapters-5b`.
- **B:** a local base `git -C <worktree> branch content-copies-on-main content-copies`, `git -C <worktree> rebase --onto origin/main $(git merge-base content-copies origin/main) content-copies-on-main` (resolve, gate it), then rebase this branch onto it as in A.

- [ ] Check: `git -C <worktree> merge-base --is-ancestor 2a2534956 HEAD` exits 0; `crates/taiyaku-cli/src/match_experiment/chapter_test/bars.json` and `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md` exist; `git log --oneline <copies tip>..HEAD` is this plan's commit alone.
- [ ] `cargo test --workspace --no-run` builds. Record the copies tip used (call it BASE) in the ledger; every later "since BASE" means it.

---

### Task 1: Line 5 with votes for volume files only

The owner's 2026-12-05 fix is inferred, not run; this measures it before anything is built on it. Diagnostic and disclosed: the leader count is chosen after reading held-out figures, so it is no bar.

**Files:**
- Create: `crates/taiyaku-cli/src/match_experiment/chapter_test/volume_only.rs`
- Modify: `chapter_test.rs` (declare the module and its test), visibility only in 5a's `judge.rs`/`run.rs`/`pairs.rs` where needed (no behaviour change: the frozen-bars tests must pass unchanged)

**Interfaces:**
- Produces: `EV/line5/report.txt`, and in the ledger the settled K, which Task 6 writes as `CHAPTER_LEADERS`.

- [ ] **Step 1: Copy the cache.** `mkdir -p EV/line5 && cp -a .superpowers/sdd/content-chapters-test-evidence/fp-cache EV/line5/fp-cache` (40 MB). 5a's own cache is never handed to code that writes. Stamp a marker file first; Step 5 proves nothing under 5a's evidence is newer.
- [ ] **Step 2: Write `chapter_lookup_volume_only`**, a test in `chapter_test.rs` that skips when `TAIYAKU_MATCH_LIBRARY` is unset, as its neighbours do, with `TAIYAKU_MATCH_EVIDENCE=EV/line5` and the 5a evidence directory in `TAIYAKU_MATCH_5A_EVIDENCE`. Per split, as 5a indexed (dev: dev members only; held out: every member):
  1. Print members with `lookup::print_all` on the copied cache; fail unless every member is answered from it (nothing fingerprinted). Call no 5a function that writes into an evidence directory (`run::score`, `put`).
  2. **Control:** rank each chapter query (`pairs::chapter_kind`) as 5a did: `lookup::votes` over an index of every member, filtered to `volume_kind`. P2 at 3 leaders over line 5's population (5a's `asks`: inside a held volume, 8 slots or more), a hit being a leader the truth or an owner's verdict puts the chapter in (`manifest::label` `ChapterIn` or `verdict_on`), must equal 5a's report exactly: dev 838 of 884, held out 124 of 347, and every series row of `held-out/report.txt`'s line 5. Stop on any difference.
  3. **Volume-only:** the same, with the index holding `volume_kind` members' slots alone. P2 at K = 1 to 10.
  4. **Anchors lost at K:** of line 5's population, the chapters with a truth-holding volume at C ≥ 0.9 (5a's `scores.tsv` rows; "anchorable"), those with no such volume among their first K leaders. A leader pair 5a never scored is aligned now from the copied cache with `features::aligned`; report how many were.
  5. Settled K = the smallest K ≤ 10 at which anchors lost on dev and on held out each equal their value at K = 10.
- [ ] **Step 3: Run it** in a release-profile build (`CARGO_TARGET_DIR=BIG/target-opt`, `CARGO_PROFILE_TEST_OPT_LEVEL=3`), dev then held out, each into a log under `EV/line5/` whose first line names the command and HEAD.
- [ ] **Step 4: Report** to `EV/line5/report.txt`: per series and split, 5a's P2; volume-only P2 at 3 and at the settled K; anchorable; lost at the settled K; then the K table, totals, and the settled K. If anchors lost at the settled K is not 0, list each (chapter, its volume, that volume's rank) and **stop before Task 6** for the controller (flag 5).
- [ ] **Step 5: Isolation.** `find .superpowers/sdd/content-chapters-test-evidence -newer <marker>` prints nothing; `diff -r` of the two caches shows no difference.
- [ ] **Step 6: Commit** the module and test: "The chapters test measures line 5 with each chapter's votes counted for volume files only".

### Task 2: The chapter reading in the product

**Files:**
- Create: `crates/taiyaku-read/src/chapter_name.rs` and its tests, as the crate keeps them; modify `crates/taiyaku-read/src/lib.rs` (`pub use`)
- Test: `crates/taiyaku-cli/src/match_experiment/chapter_test/tests.rs`

**Interfaces:**
- Produces: `pub struct ChapterName { pub number: Option<f64>, pub extra: bool, pub range: Option<(f64, f64)>, pub volume_hint: Option<u32> }` (Debug, Clone, Copy, PartialEq); `pub fn read_chapter_name(file_name: &str) -> ChapterName`; `pub fn same_chapter_number(a: &ChapterName, b: &ChapterName) -> bool`; `impl ChapterName { pub fn text(&self) -> Option<String> }` (5a's `chapter_text`: `"12"`, `"65_extra"`, `"182-228"`, or `None`).

A copy of `chapter_test/name.rs`'s `read_name`, `same_number` and `chapter_text` with the `manifest.rs` helpers they use (`stem`, `without_parens`, `starts_token`, `ends_token`, `digits_end`). Copied, not moved: the harness's code is what the bars were frozen with, as `volume_match.rs`'s header says of V.

- [ ] **Step 1: Write the failing product tests**, each on names where right and wrong differ: `a_scanlator_named_c4_is_no_chapter_marker` (`C4 Scans_Ch. 12.cbz` reads 12); `a_chapter_range_reads_no_number` (`S - c182-228.cbz`: number None, range (182, 228)); `extra_joined_to_the_number_marks_it` (`c065_extra`: 65, extra; `c065`: not); `a_fraction_is_an_extra` (`c100.5`); `the_volume_marker_hints_on_either_side` (`Chapter 8 - Volume 2`: 8, hint 2; `Vol.18 Ch.170.5`: 170.5, hint 18); `digits_in_parentheses_are_no_number` (`S (2020).cbz`: None); `one_number_with_and_without_extra_are_two_chapters` and `a_range_or_numberless_chapter_shares_no_number` (`same_chapter_number` false).
- [ ] **Step 2: Write the equality tests in the CLI.** `the_product_reads_every_name_as_the_frozen_reader`: for every path in `names.tsv` (its first column; `bars.rs`'s `NAMES_TSV`), the last path part read both ways agrees on each field (f64s by bits) and on `text`/`chapter_text`; assert the list held ranges, extras and hints (so the test is not vacuous). `the_product_number_check_is_the_frozen_one`: `same_chapter_number` equals `same_number` over every pair of `names.tsv` names either reader gives one number, grouped by number so the count stays small, plus Step 1's names pairwise.
- [ ] **Step 3: Run** `cargo test -p taiyaku-read chapter_name -- --test-threads=8` and `cargo test -p taiyaku-cli --bin taiyaku match_experiment::chapter_test::tests::the_product -- --test-threads=8`: FAIL (not defined).
- [ ] **Step 4: Implement**, run both again: PASS.
- [ ] **Step 5: Watch each fail with its defect** applied by hand and reverted: a range read as its first number; `extra` ignored by `same_chapter_number`; tokens matched in any case (`C4` becomes chapter 4). Quote each failure.
- [ ] **Step 6: Commit**: "The server reads a chapter's number, extra mark, range and volume hint from its name as the chapters test did".

### Task 3: C in the server's scorer, and the frozen chapter bars

**Files:**
- Modify: `crates/taiyaku-serve/src/volume_match.rs` (`Scored`, `score`)
- Create: `crates/taiyaku-library/src/chapter_matches.rs` (constants only here; `pub mod` in `lib.rs`)
- Test: `crates/taiyaku-cli/src/match_experiment/tests.rs`, `chapter_test/tests.rs`

**Interfaces:**
- Produces: `Scored { ..., pub span_b: u32, pub c: f64 }`, from the same solve as V: `span_b` is B's slots from the first long run's start to the last one's end inclusive, 0 with no long run (`features::long_runs`), and `c` is `features::containment_score`. `chapter_matches::{IN_VOLUME_BAR: f64 = 0.9, COPY_BAR: f64 = 0.566_666_666_666_666_7, FLOOR: f64 = 0.3, MIN_SLOTS: u32 = 8}`.

- [ ] **Step 1: Extend `the_server_scorer_agrees_with_the_frozen_one`**: assert `scored.span_b == features.span_b` and `scored.c.to_bits() == features.containment.to_bits()` for every pair. Add two fixtures to `agreement_pairs()`: "a chapter with a gap" (16 slots, two long runs into B with B's noise between, so `span_b > long_paired`) and "a short run before the long ones" (a 3-slot run early in B, then two long runs: the span counts long runs only). Add counters: pairs with `c != v` > 0, pairs with `span_b > long_paired` > 0, and the second fixture's span shorter than every run's span.
- [ ] **Step 2: `the_server_chapter_bars_are_the_frozen_ones`** in `chapter_test/tests.rs`: parse `include_str!("bars.json")` as `bars::Frozen`; `IN_VOLUME_BAR` and `COPY_BAR` equal `chapter_in_volume` and `copy` by bits; `MIN_SLOTS == rule::MIN_CHAPTER_SLOTS`.
- [ ] **Step 3: Run** `cargo test -p taiyaku-cli --bin taiyaku the_server_ -- --test-threads=8`: FAIL (fields and constants missing).
- [ ] **Step 4: Implement**; run again: PASS, with every existing `volume_match` and `match_pass` test still passing (`cargo test -p taiyaku-serve -- --test-threads=8`).
- [ ] **Step 5: Watch it fail**: `span_b` taken over every run (the short-run fixture fails); C divided by `b_slots` instead of `span_b`; `COPY_BAR` written 0.5667. Quote each.
- [ ] **Step 6: Commit**: "The server's scorer gives C beside V, held equal to the chapters test's, and states its frozen chapter bars".

### Task 4: Loose chapters, listed as derive walks them

**Files:**
- Modify: `crates/taiyaku-library/src/derive.rs` (beside `unattached_chapter_dirs`, `claimed_units`), `chapter_matches.rs`
- Test: `crates/taiyaku-library/src/derive/tests.rs`, `chapter_matches/tests.rs`

**Interfaces:**
- Produces: `derive::Loose { pub root_id: i64, pub rel_path: String, pub series: String, pub sha256: Option<String> }` and `pub(crate) fn derive::loose_chapters(conn: &Connection) -> Result<Vec<Loose>, String>`: every admitted entry `chapter_only` and not `nested_in_claim`, by root then path. `unattached_chapter_dirs` becomes a map over it, so one walk answers both.
- Produces: `chapter_matches::Chapter { pub sha256: String, pub prints: Vec<u8>, pub root_id: i64, pub rel_path: String, pub libraries: BTreeSet<i64>, pub name: taiyaku_read::ChapterName }` and `pub fn chapters(conn: &Connection, fingerprint_version: u32) -> Result<Vec<Chapter>, String>`: each loose chapter with a digest, a `whole` fingerprint of that version, and a library with matching on reaching its root (`matches::reach`); one per digest, the first by root id then path; ordered by digest; `name` read from the path's last part.

- [ ] **Step 1: Failing tests.** In `derive/tests.rs`: `loose_chapters_are_the_chapter_only_entries_no_claim_holds`, on O77's five-directory fixture plus a chapter directory inside a volume directory (`S - v01/c001/`): exactly the two chapter-only entries, with series. In `chapter_matches/tests.rs`: `a_chapter_takes_part_only_whole_at_the_version_and_reached` (a partial row, an old version, a library with matching off: none take part; the control: one that does); Review Focus 1, 2 and 5's tests named above (one digest at two paths named c012 and c013: one chapter, reading 12, from the first path; a directory of images; `S - v03 c012.cbz` beside a held v03: no chapter).
- [ ] **Step 2: Run** `cargo test -p taiyaku-library loose_chapter chapter_matches -- --test-threads=8`: FAIL.
- [ ] **Step 3: Implement.** The test-only digest of a loose chapter is recorded as the fingerprint pass records one (`fingerprints::record_digest`), since no derive hashes a chapter.
- [ ] **Step 4: Run** the crate (`cargo test -p taiyaku-library -- --test-threads=8`): PASS.
- [ ] **Step 5: Watch it fail**: O77's three hand mutations of the guard in the shared walk (`&&` to `||`, each half dropped) each fail both O77's test and the new one; `chapters` without the version filter; one per path instead of per digest. Quote each.
- [ ] **Step 6: Commit**: "The store lists each loose chapter a library with matching on reaches, by derive's own walk".

### Task 5: The chapter store

**Files:**
- Create: `crates/taiyaku-library/src/schema/037_chapter_matches.sql` (DDL above); modify `schema.rs` (the list ends with 036), `chapter_matches.rs`
- Test: `crates/taiyaku-library/src/schema/tests.rs`, `chapter_matches/tests.rs`

**Interfaces:**
- Produces: `pub enum Kind { Volume, SameNumber }` (`as_str`: `"volume"`, `"same_number"`); `pub struct NewChapterPair { pub kind: Kind, pub chapter: String, pub other: String, pub c: f64, pub long_paired: u32, pub span: u32, pub chapter_slots: u32, pub other_slots: u32, pub chapter_pages: u32, pub other_pages: u32, pub floor: Option<f32>, pub runs: Vec<(PageRange, PageRange)>, pub volume_pages: Option<(u32, u32)> }` (runs from the chapter's pages); `pub struct ChapterPair { pub id: i64, pub new: NewChapterPair, pub fingerprint_version: u32, pub scorer_version: u32 }`; `pub struct ChapterMark { pub reading: Option<String>, pub volumes: String, pub fingerprint_version: u32, pub scorer_version: u32 }`.
- `pub fn store(conn, looked_up: &str, pairs: &[NewChapterPair], mark: &ChapterMark) -> Result<(), String>`: one transaction: refuse (write nothing) any pair under `FLOOR`; turn a `SameNumber` pair to put the smaller digest first; delete rows naming `looked_up` on either side under versions other than the mark's; upsert each pair under the mark's versions (`ON CONFLICT (chapter, other) DO UPDATE` every figure); upsert the mark.
- `pub fn current(conn, fingerprint_version: u32, scorer_version: u32) -> Result<Vec<(Kind, String, String, f64)>, String>` (kind, chapter, other, c of the rows under those versions); `pub fn pairs(conn) -> Result<Vec<ChapterPair>, String>`; `pub fn marks(conn) -> Result<HashMap<String, ChapterMark>, String>`; `pub fn forget(conn, digests: &[String]) -> Result<(), String>` (marks only, one transaction).

- [ ] **Step 1: Failing tests.** Schema: `migration_37_adds_the_chapter_store` (a store at 036 migrates; a `same_number` row with `chapter > other`, one with a `volume_first`, and a half range are refused; a second row of one pair is refused). Store: `a_pair_under_the_floor_stores_nothing` (with a good pair beside it, neither written, no mark); `a_pair_at_exactly_the_floor_is_stored`; `a_lookup_replaces_its_chapters_rows_of_other_versions` (rows naming it on either side under old versions go, a current row of two other chapters stays, a re-found pair is updated in place); `a_same_number_pair_is_kept_smaller_digest_first` (runs turned with it); `forgetting_a_chapter_keeps_its_pairs`.
- [ ] **Step 2: Run** `cargo test -p taiyaku-library chapter_matches migration_37 -- --test-threads=8`: FAIL.
- [ ] **Step 3: Implement**; Step 4: run the crate: PASS.
- [ ] **Step 5: Watch it fail**: the floor check as `>`; the stale delete scoped to `chapter` alone (not `other`); the delete without a version filter. Quote each.
- [ ] **Step 6: Commit**: "Migration 37 stores chapter pairs and the chapters looked up, apart from the pairs derive reads".

### Task 6: The chapter lookup's parts

**Files:**
- Create: `crates/taiyaku-serve/src/chapter_match.rs` and `chapter_match/tests.rs`; declare `mod chapter_match;` in `lib.rs`

**Interfaces:**
- Consumes: `volume_match::{Entry, hamming, informative}`; K from Task 1.
- Produces: `pub const CHAPTER_SCORER_VERSION: u32 = 1` (raised when C, the chapter vote, `CHAPTER_LEADERS` or the number check changes); `pub const CHAPTER_LEADERS: usize = <K>`; `pub struct ChapterEntry { pub key: String, pub slots: Vec<PageHash>, pub libraries: BTreeSet<i64>, pub volume_hint: Option<f64> }` (the name's hint as f64, to compare with `Entry::volume`); `pub fn leaders(volumes: &[Entry], chapter: &ChapterEntry) -> Vec<usize>` (each informative slot votes for the volume entry, of any shape, sharing a library, holding its nearest informative slot, a distance tie to the earlier entry then position; by votes, then a volume equal to the hint, then the smaller digest; at most `CHAPTER_LEADERS`; a volume with no vote is never a leader); `pub fn volume_pages(runs: &[Run], volume_is_a: bool, table: &[Slot]) -> Option<(u32, u32)>` (the volume side's first and last page a long run pairs); `pub fn volumes_seen(volumes: &[Entry], libraries: &BTreeSet<i64>) -> String` (the due rule's digest).

- [ ] **Step 1: Failing unit tests**: `a_chapter_is_offered_volumes_of_every_shape_it_shares_a_library_with` (a range book and a single volume lead; an identical volume in a library not shared never does); `a_vote_tie_goes_to_the_hinted_volume_then_the_smaller_digest` (the hinted volume's digest the larger); `leaders_stop_at_chapter_leaders` (K+1 volumes with votes); `volume_pages_name_pages_not_slots` (a spread before the run, so slot and page numbers differ by one; and the volume as A); `volumes_seen_reads_only_volumes_sharing_a_library` (a volume in another library leaves it unchanged; one in a shared library changes it; order of entries does not).
- [ ] **Step 2: Run** `cargo test -p taiyaku-serve chapter_match -- --test-threads=8`: FAIL. **Step 3: Implement.** **Step 4:** PASS.
- [ ] **Step 5: Watch it fail**: the libraries filter dropped; the hint ignored; `volume_pages` returning slot indices. Quote each.
- [ ] **Step 6: Commit**: "A chapter's leaders are counted from votes for volume files alone".

### Task 7: Chapters in the pass

**Files:**
- Modify: `crates/taiyaku-serve/src/match_pass.rs` (`Listing`, `listed`, `coordinate`, `Looking`); create `match_pass/chapters.rs` (the chapters' listing and lookup) and `match_pass/chapter_tests.rs`; make the helpers it reuses in `match_pass/tests.rs` `pub(super)`
- Modify: `scanned_with_prints` in `match_pass/tests.rs`: an entry derive left without a digest (a loose chapter) gets one recorded as the fingerprint pass records it, then its prints

**Interfaces:**
- Consumes: Tasks 2 to 6.
- Produces: in a listing, chapters beside volumes: `chapter_matches::chapters`, their slots (right to left), pages, names, and `scored` from `chapter_matches::current`. The listing is looked up when volumes or chapters are due (in this task every unmarked chapter is due; Task 8 adds the rest of the due rule). Volumes are looked up and their sets closed first, then chapters on the same workers; the job's count covers both. A chapter's lookup: its leaders' pairs, then the chapters sharing a library with it for which `same_chapter_number` holds; each pair not in `scored` is scored with `volume_match::score` and kept from `FLOOR`; then `chapter_matches::store` once the job lock is free, with the mark: `reading = name.text()`, `volumes = chapter_match::volumes_seen(..)` and the two versions. `after_lookup` and `after_scoring` are asked for chapters too. No chapter pair adds to `at_bar`.

- [ ] **Step 1: Failing tests** in `chapter_tests.rs`, each on scanned fixtures where right and wrong differ:
  1. `a_chapters_twin_does_not_take_its_volumes_votes`: Official and VIZ `c012` with identical prints in two directories, volume v02 holding them 4 bits off, three decoys. `volume` pairs (c012, v02) for both chapters at C ≥ `IN_VOLUME_BAR` and a `same_number` pair of the two at C ≥ `COPY_BAR`. Defect: index chapters and filter afterwards, as 5a did.
  2. `only_chapters_of_one_number_are_scored_against_each_other`: identical pages in each pair of two directories; `c012`/`c012` stored; `c023.5`/`c055.5`, `c010-012`/`c010`, `c065_extra`/`c065` never scored (`after_scoring`); `C4 Scans_Ch. 12` scored with `c012`; another series' `c012` with other pages scored and not stored. Defects: "both have a number"; main's `chapter_number`.
  3. `a_chapter_is_offered_no_file_of_a_library_it_does_not_share`: its volume in Comics (matching on), the chapter in Manga; no pair. Defect: the libraries filter dropped.
  4. `a_chapter_pair_at_the_floor_is_stored_and_one_under_it_is_not`: one chapter at C exactly `FLOOR` (for instance 12 of 20 chapter slots in two runs of 6 spanning 24 volume slots: 0.6 × 0.5, checked by the stored c's bits; if the solver pairs another way, choose another shape scoring exactly 0.3 and say so) and one at 11 of 20 over 23. Defect: `>` for `>=`.
  5. `a_chapter_pair_names_the_volume_pages_the_chapter_covers`: a 60-page volume with a spread at page 10, the chapter its pages 30 to 49: `volume_first` 30, `volume_last` 49, runs (0..19) to (30..49) in pages. Defect: slots for pages.
  6. `chapter_pairs_join_nothing_and_start_no_derive`: a chapter at C 1.0 in its volume and a copy: rows stored, the derive hook never asked, `work`, `edition`, `member` and `content_match` identical before and after, and a derive after writes nothing (`a_second_derive_writes_nothing`). Defect: chapter pairs counted into `at_bar`.
  7. `chapters_take_no_vote_from_a_volumes_partner`: raw volume A, its translation B 4 bits off, three chapters each holding a third of A's pages exactly: (A, B) stored at V ≥ `matches::BAR` as without them, and `content_match` names no chapter. Defect: chapters appended to the volume entries.
- [ ] **Step 2: Run** `cargo test -p taiyaku-serve match_pass::chapter_tests -- --test-threads=8`: FAIL.
- [ ] **Step 3: Implement.** **Step 4:** run `cargo test -p taiyaku-serve -- --test-threads=8`: PASS, every existing `match_pass` test unchanged.
- [ ] **Step 5: Watch each fail** with the defect named in it. Quote each.
- [ ] **Step 6: Commit**: "The match pass looks each loose chapter up among the volumes and the chapters of its number, and stores its pairs from C 0.3 for nothing to read yet".

### Task 8: When a chapter is due again

**Files:**
- Modify: `match_pass/chapters.rs` (the due rule above; forgetting absent chapters' marks as `forgotten` forgets volumes', waiting for the job lock, and listing nothing if that fails)
- Test: `match_pass/chapter_tests.rs`

**Interfaces:**
- Consumes: `chapter_match::volumes_seen`, `chapter_matches::{marks, current, forget, IN_VOLUME_BAR, MIN_SLOTS}`.
- Produces: the due rule over the marks Task 7 writes.

- [ ] **Step 1: Failing tests**:
  1. `a_new_volume_re_checks_the_chapters_no_volume_anchors`: pass 1 with volume W and a decoy; chapters X (its volume V not yet taking part), Y (12 slots inside W), Z (6 slots inside W). Pass 2 once V takes part (its prints planted late is enough): the digests looked up are exactly V, X and Z, and (X, V) is stored. Defects, each failing it: the "unanchored" clause dropped (Y looked up); `volumes` left out of the rule (X not); `MIN_SLOTS` left out of `anchored` (Z not).
  2. `a_volume_in_a_library_the_chapter_does_not_share_re_checks_nothing`.
  3. `a_rename_to_another_number_looks_the_chapter_up_again`: `c012` renamed `c013` (same bytes) beside another directory's `c013`: due, the pair of 13 stored; a move keeping the number: not due. Defect: `reading` left out.
  4. `a_chapter_scored_under_another_version_is_looked_up_again`: a planted mark and pairs under `CHAPTER_SCORER_VERSION` + 1 (and, separately, `fingerprint::VERSION` + 1): looked up, re-found pairs rewritten under the current versions, a stale pair not re-found gone. Defect: versions left out.
  5. `a_pass_with_nothing_changed_looks_no_chapter_up_and_writes_nothing` (as `a_pass_with_nothing_changed_looks_nothing_up_and_writes_nothing`, by `changes()`).
  6. `a_chapter_leaving_the_library_is_forgotten_and_its_pairs_kept`: matching switched off then on: the mark goes and its pairs stay; on again, it is looked up and none of its current pairs is scored again.
  7. `a_cancelled_pass_resumes_without_looking_a_chapter_up_twice` (as the volumes' cancel test).
  8. Review Focus 3 and 4's tests, named above.
- [ ] **Step 2: Run** `cargo test -p taiyaku-serve match_pass::chapter_tests -- --test-threads=8`: FAIL. **Step 3: Implement.** **Step 4:** the crate: PASS.
- [ ] **Step 5: Watch each fail** with its defect. Quote each.
- [ ] **Step 6: Commit**: "A chapter no volume anchors is looked up again when a volume arrives in a library it shares, and any chapter whose name, print or scorer changed is too".

### Task 9: What the pass costs on the test library

The design asks for the pass's time and resident memory on the test library, from a release build; a cap does not bound resident memory, so peak and 30 s after (memory "a cap does not bound resident memory"). Follow PR 3's run (`docs/notes.md`, "Content matching PR 3: volume joins (2026-11-19)", "The server's memory across the match pass") and the isolation recipe of memory "verifying against real material".

- [ ] **Step 1: The material.** Stamp a marker. Copy (`cp`, never `ln`; ext4 has no reflink) from `/home/davey/temp/manga-test` into `BIG/library/`, keeping relative paths: every path in `chapter_test/names.tsv` under `Chapters/` and `Tachidesk/` (2,449, about 25 GB by `du -sb` on 2026-12-05) and every `Volumes/` and `Raw/` path there of a series one of those chapters belongs to (the manifests' `series`). Record count and bytes. Never open `manga-test/library.db`.
- [ ] **Step 2: Builds.** BASE in a detached scratch worktree `BIG/base` (`git worktree add --detach`), `CARGO_TARGET_DIR=BIG/target-base`; HEAD with `CARGO_TARGET_DIR=BIG/target-5b`; `cargo build --release -p taiyaku-cli` each.
- [ ] **Step 3: The store.** With BASE's binary: `library scan --add <dir> --no-derive --db BIG/store/library.db` per top directory, an edition key per root (`UPDATE root SET edition_key`), `library scan` to derive, an admin and a key for the feed.
- [ ] **Step 4: Run BASE** (`serve --db` in a background task, not `nohup`): the startup scan, the fingerprint pass, then the match pass. Poll `/api/library/scans` every 0.5 s; when the match job first shows, `echo 5 > /proc/<pid>/clear_refs` and stamp; at its end stamp and read `VmHWM`; `VmRSS` 30 s later. Stop by PID (`ss -lptn`). Copy the store to `BIG/store-5b/`.
- [ ] **Step 5: Run HEAD** on `BIG/store-5b`: migration 037; the startup scan's job ends, the fingerprint pass finds nothing due and goes idle, which starts the match pass, and it looks up every chapter (if no match job shows within a minute, press Scan on one directory through the API). The same readings. Then count: loose chapters with whole prints, chapters looked up (equal, or explain), `chapter_match` rows by kind, and `volume` rows at C ≥ 0.9 (a count, not a verdict). `content_match` and `match_lookup` row counts unchanged from the copied store.
- [ ] **Step 6: Isolation.** `find /home/davey/temp/manga-test -newer <marker>` prints nothing.
- [ ] **Step 7: Report** to `EV/measure/report.txt` (first line names the commands and HEAD): BASE's volume pass and HEAD's chapter pass, each with files looked up, wall time, `VmHWM` at the end and `VmRSS` 30 s later. Then remove `BIG/library`, the stores and the scratch worktree (`git worktree remove`), each delete its own Bash call naming absolute paths.

### Task 10: The gate and the mutation sweep

- [ ] **Step 1: Gate:** `env -u TAIYAKU_CORPUS scripts/check-all.sh >| EV/gate.log 2>&1` as the whole command; its exit status is the verdict; quote the `all green` line. Fix the Rust test count in `docs/status.md` if the gate's count check says so (both sites).
- [ ] **Step 2: Sweep, under the lock:** `flock /run/user/1000/taiyaku-mutants.lock sh -c 'while pgrep -x cargo-mutants >/dev/null; do sleep 30; done; exec scripts/mutants.sh --since BASE' >| EV/mutants.log 2>&1`. Read the verdict and the unviable count; no verdict reads at face value.
- [ ] **Step 3: Triage** each survivor: kill it with a test (watched failing with the mutant applied by hand), or add it to `docs/mutants-baseline.md` with its reason. Commit fixes before sweeping again (the sweep diffs commits). Gate again after the last fix.

### Task 11: The docs

- [ ] **Step 1: `docs/notes.md`**, a section "Content matching PR 5b: chapters in the match pass (<date>)" after 5a's: what takes part and how a chapter asks; Task 1's lookup with its disclosure (K chosen after reading held-out figures; the control reproduced 5a), a per-series table beside 5a's, and the K; why the prints miss, from the O767 investigation's "In short", "Line 5, rebuilt" and "Candidate fixes" (the report is gitignored evidence: what it found goes here, attributed); the store, the floor and its reproduction, the table of what changes a chapter's standing, and 5e's Split caution; Task 9's costs; the sweep and the reviews. Figures only where a later reader needs them.
- [ ] **Step 2: `docs/status.md`**, by the open-items ritual (count word, "leaving N", rows, bullets, "What remains"): O776, the print fix as its own lane (strict strip join and per-page ink box, raising `fingerprint::VERSION`; the frozen bars were set on today's print, so a rule needs a new measurement first; `content_match` is not scored again at a version bump, so the lane must make it due as 5b does for chapters); O777, the feed's "Matching volumes" counting chapters; O778 to O780 as found. O766 closed or narrowed by flag 5's criterion; O767 narrowed by the investigation, pointing at O776; O397's text extended to the chapters' prints. A paragraph for this PR beside 5a's, opening its rows, with their bullets. The crate table's `taiyaku-serve` and `taiyaku-library` lines name the chapter store and C. Then grep each touched O-number across `docs/` and read every hit.
- [ ] **Step 3:** Gate (Task 10 Step 1). Commit: "The notes and the status record content matching PR 5b".

### Task 12: Whole-branch review and claim check (controller)

- [ ] A reviewer (opus) over `git diff BASE..HEAD`, every commit; the controller tells the owner it ran and what it found. Fix round; review the fixes, and grep each fixed finding's shape across the branch.
- [ ] Pre-merge claim check over the notes section, the status rows and the PR body (short; details to chat), again after every correction, scoped to the correction commit and the body.
- [ ] After copies merges: rebase onto `origin/main`, range-diff, tree check, gate; the PR body names the base change.
