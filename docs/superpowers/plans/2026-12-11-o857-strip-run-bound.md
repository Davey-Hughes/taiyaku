# O857: bound a strip run's memory — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A strip run joins only up to 2^26 pixels, and a run that does join holds the large-page lock by what it decodes to, from before its first part decodes until its join is described.

**Architecture:** The cap is one more clause in `fingerprint::tight_strip_runs`'s closure, so the server's read and the CLI's C′ print keep agreeing and the CLI's loose rule (A, B) keeps no cap. `LargePages` gains a hold that lasts across calls and lets its own thread through, so a run can hold the lock across its streamed parts while each part's decode still goes through `run`. The re-sample and the second walk take that hold at a run's decoded size; the CLI partitions a run's unit by the same measure.

**Tech Stack:** Rust (`taiyaku-serve`, `taiyaku-cli`, `taiyaku-read`'s `test_support`), `cargo nextest`, `scripts/check-all.sh`, `scripts/mutants.sh`.

**Spec:** the O857 row and its bullet in `docs/status.md`; the owner's rulings of 2026-12-12 ~02:23Z, `S/rulings.md`; the origin, print fix PR 2's whole-branch review, Minor 1 (`/home/davey/.local/state/agents/taiyaku/o776-print-fix/pr2-sdd/final-review.md` lines 29-38). Executors read the rulings before Task 1.

Abbreviations: `W` = `/home/davey/projects/taiyaku/.claude/worktrees/o857-strip-run-bound` (branch `o857-strip-run-bound`); `S` = `/home/davey/.local/state/agents/taiyaku/o857-strip-run-bound`; `F` = `crates/taiyaku-serve/src/fingerprint.rs`, `FT` its `fingerprint/tests.rs`; `R` = `crates/taiyaku-serve/src/fingerprint_pass/read.rs`, `RT` its `read/tests.rs`; `V` = `crates/taiyaku-cli/src/fingerprint/variant.rs`, `VT` its `variant/tests.rs`. Give the shell absolute paths.

## Calls this plan makes (for the controller before dispatch)

1. **The lock's size is `strip_run_bytes`: twice a run's pixels**, a byte a pixel in greyscale for its parts and again for the joined page. The sizes are the first walk's decoded dimensions (`Walk::sizes`): the server reads no header, and the second walk already ends `Gone` on a part of another size (`sized_as_first`). The encoded floor is kept per step rather than folded into the hold's size, because the second walk streams and cannot know a later part's encoded size before the first part decodes: with the hold under the threshold, each part's decode and the join keep today's lock by encoded size (`run`, `with_joined`), and the parts held between them total under half the threshold. So no run locks less often than on main.
2. **`LargePages` is made reentrant on the thread that holds it** (a `holder: Mutex<Option<ThreadId>>` beside the lock). That is what makes a self-deadlock impossible rather than avoided by convention: a run's parts keep calling `large.run`, and `with_joined` too, and inside a hold they pass straight through.
3. **The CLI gets the same measure (Task 4).** `describe_at` decodes and joins runs for every print the CLI makes (`describe_pages`, `cache.rs`) and partitions units by their largest encoded page: the server's shape. It holds a whole edition's encoded bytes anyway and runs on the owner's machine, and the cap already bounds a C′ unit at 2^27 decoded bytes, so it is not needed for safety; it is cheap and keeps `LargePages`'s "the CLI keeps the same rule" true. The partition only orders work and its results are sorted back, so no print changes, A's and B's included.
4. **The VERSION reason is scoped to what was measured.** "Within 4x" holds for runs C′ joins: the largest is 14,259,200 px, 4.7x under the cap. The largest run of any rule, H×H v26's 54,269,544 px, is 1.24x under it, but it is a loose-rule false join that C′ refuses. The census is the 3,140 development members, not the NAS library. The docs say exactly that.
5. **The re-sample does not hold a run's parts to the first walk's sizes** (the second walk does). A file rewritten at the same stamp between the walks can decode a part at another size there before the stamp check ends the read, as on main. Left as it is (Review Focus 5).

## Global Constraints

- **Cap:** `fingerprint::STRIP_RUN_PIXELS: u64 = 1 << 26` (67,108,864). A run joins only while the sum of its parts' width × height, summed in `u64`, saturating, is at most the cap; at it, it joins, and one pixel over, it does not. The clause lives in `tight_strip_runs`'s closure alone: `runs_joining` and the CLI's `variant::strip_runs` (A, B) are unchanged.
- **Over the cap:** the closure refuses the run, so each entry is a page of its own and the scan goes on after the band's repeats, as for any refused run. No split, no refusal of the file, no new outcome.
- **`fingerprint::VERSION` stays 2.**
- **The lock:** a run takes `LargePages::hold(strip_run_bytes(run's sizes))` before its first part decodes, in the re-sample and in the second walk, and drops it once the joined page is described, before the next `between` ask. `hold` and `run` let the holding thread through; another thread waits.
- **Tests:** run whole projects, never one test file: `NEXTEST_TEST_THREADS=8 cargo nextest run -p taiyaku-serve -p taiyaku-cli --all-features >| S/scratch/<task>-<step>.log 2>&1` as its own command; read its exit status and its summary with `grep -a -E 'Summary|FAIL|TIMEOUT|SIGSEGV'`, never `tail` on the run itself.
- **Watched red:** every new test fails against the defect it names. Hand-apply the defect, run the whole projects, see the named assertion fail, restore (`git diff` shows only the task's work), and log each in `S/sdd/logs/task<N>-defects.log`. A test that passes with its defect applied is rewritten until it fails. Assert per element; mutate each boundary both ways.
- **Comments say why only** (the reason, the invariant, what breaks); no history, no measurement; a comment may name O857 or a notes section. `scripts/check-comments.mjs` and `scripts/comment-budget.json` hold the shares.
- **Clippy pedantic** becomes blocking with the next lint PR (`too_many_lines` stays allowed): no pedantic site on a line this branch adds.
- **Docs:** no branch SHA; no resident-memory bound claimed (glibc arenas keep freed memory): state the cap and the lock as what is allocated and when. Every figure is a claim the claim check verifies, so write few.
- **New open rows:** do not pick a number; ask the controller (O870 on are free through the coordinator).
- **No dependency change, no `cargo update`.**
- **Git:** rebase onto `origin/main`, never merge it; never `--amend`, never bare `git stash`; commit only the files the step names; do not push.
- **Shell:** zsh with noclobber (start a log with `>|`), `grep` is a function (`grep -a`), `cd` is zoxide (absolute paths, `git -C`); a delete is its own call naming literal absolute paths.

## Review Focus

1. **Two runs in one file, one straight after the other**, each take and let go their own hold, and print as at the default threshold: Task 3's `a_run_whose_parts_each_take_the_lock_does_not_wait_for_itself` reads `STRIP_FIXTURE` at a threshold of 1.
2. **A read stopped in the middle of a run** lets the lock go and leaves no holder: Task 3's `a_run_stopped_mid_way_lets_the_lock_go`.
3. **A panic inside a held run** (a decoder bug, caught by the pass's `catch_unwind`) leaves its thread no holder, so its next large page waits like any other: Task 2's case (d).
4. **A run whose decoded bytes are under the threshold but one part's encoded size is over it** locks that part's decode and its join as on main: Task 3's adapted `a_run_holding_a_large_entry_is_joined_under_the_lock`.
5. **A file rewritten at the same stamp between the walks** so a run's part decodes at another size: the second walk still ends `Gone` (`a_page_of_another_size_ends_the_second_walk`, unchanged), and the re-sample's exposure is main's. No new test; the reviewer confirms. Also not observable by any hook here: that the re-sample's hold starts before its first part decodes rather than at its join; the second walk's test sees that order, and the reviewer reads it in `sample`.

## Pre-flight (done while planning)

Closed rows and docs grepped for strip run, join, `LargePages`, large page, `tight_strip_runs`, encoded size, `with_joined`. None is reversed:
- **O776** (closed, print fix PR 2): ships C′ at VERSION 2. The cap changes what C′ joins only past 2^26 px, which no run C′ joins on the measured material comes near; the owner keeps VERSION 2.
- **O686, O344** (closed): a folder page's hash goes through `LargePages::run` by its size. Reentrancy adds no nesting there; their tests stay as they are.
- **O638** (closed): a file stored unreadable after `schedule::CUT_READS` deaths is retried by the next build. That is the VERSION ruling's reason, cited, not changed.
- **The print fix spec's "One page in memory"**, as corrected on 2026-12-11, and **notes.md's "A run's join is held as a large page is."** (PR 2's section) state the old lock rule. Task 5 adds dated corrections and leaves them otherwise as written.
- Open rows **O804 and O805** name `tight_strip_runs`; their runs are two or three entries, far under the cap. Unchanged.

---

### Task 1: The cap in `tight_strip_runs`, and the run's decoded size

**Files:**
- Modify: `F`: `VERSION`'s doc; `tight_strip_runs` and its doc; new `STRIP_RUN_PIXELS`, a private `run_pixels`, and `strip_run_bytes`, beside `tight_strip_runs`.
- Test: `FT`, after the `tight_strip_runs` cases (~:150-262); `RT`, after `a_file_with_a_run_is_walked_again_under_join`; `VT`, after `a_and_b_keep_the_rule_they_were_measured_with`.

**Interfaces:**
- Produces: `pub const STRIP_RUN_PIXELS: u64`; `pub fn strip_run_bytes(run: &[(u32, u32)]) -> usize`: twice the run's pixels as `run_pixels` sums them, `usize::MAX` where that does not fit.

- [ ] **Step 1: Write the failing tests.** In `FT`:
  - `a_run_joins_at_the_pixel_cap_and_not_a_pixel_over`: `STRIP_RUN_PIXELS == 67_108_864`; `[(4096, 2000); 8]` then `(4096, 384)` gives `vec![0..9]` (4096 × 16,384 = 2^26); `[(1613, 1600); 26]` then `(1613, 5)` gives none (1613 × 41,605 = 2^26 + 1); `[(1613, 1600); 25]` then `(1613, 5)` gives `vec![0..26]`, so only the cap refuses the one before.
  - `a_run_far_over_the_cap_leaves_each_entry_a_page_and_the_scan_goes_on`: `[(100, 50); 20_000]`, `(100, 10)`, `(96, 128)`, `[(2228, 1500); 2]`, `(2228, 200)` gives `vec![20_002..20_005]`.
  - `a_runs_pixels_are_summed_past_u32`: `[(65_536, 65_535); 2]`, `(65_536, 100)` gives none (8,596,357,120 px; summed in `u32` with wrapping it comes to 6,422,528, under the cap).
  - `a_runs_decoded_bytes_are_twice_its_pixels`: `strip_run_bytes` of the at-cap run is `1 << 27`; of `[(400, 200), (400, 200), (400, 80)]` is `384_000`; of `[(u32::MAX, u32::MAX); 3]` is `usize::MAX`.

  In `RT`, `a_run_over_the_pixel_cap_is_read_a_page_an_entry`: 128 entries `jpeg_page(1024, 512)` named `p000.jpg`… then `p128.jpg` = `jpeg_page(1024, 64)`, 2^26 + 65,536 px in all, planted as a cbz. Sanity first: `tight_strip_runs` of `[(1024, 512); 127]` then `(1024, 64)` is `vec![0..128]`, so the shape joins under the cap. Read it with `read`, recording every `between` ask. Assert `(row.outcome, row.pages) == (Outcome::Whole, 129)`; the decoded prints' entries are `vec![Some(1); 129]`; no ask is in `Phase::Join`. Write the test's wall time (debug build) into the task report.

  In `VT`, `the_measured_rule_keeps_no_cap`: for `[(100, 50); 20_000]` then `(100, 10)`, `strip_runs` gives `vec![0..20_001]` and `tight_strip_runs` gives none.

- [ ] **Step 2: Run the whole projects** (Global Constraints' command). Expected: no build, naming `STRIP_RUN_PIXELS` and `strip_run_bytes`.
- [ ] **Step 3: Implement.** `run_pixels(run: &[(u32, u32)]) -> u64` sums `u64::from(width) * u64::from(height)` with `saturating_add`. `tight_strip_runs`'s closure adds `run_pixels(&sizes[run.clone()]) <= STRIP_RUN_PIXELS`. `strip_run_bytes` doubles `run_pixels` saturating and converts with `usize::try_from(..).unwrap_or(usize::MAX)`. Docs: `STRIP_RUN_PIXELS` says why it exists (a run's parts and its joined page are held at once; O857); `tight_strip_runs` gains one sentence for the cap; `strip_run_bytes` says what it counts and that the lock reads it; `VERSION` says why the cap kept 2, pointing at notes.md's "O857: a strip run's bound (2026-12-11)" (Task 5 writes it).
- [ ] **Step 4: Run the whole projects.** Expected: exit 0, every test passes.
- [ ] **Step 5: Watch each test fail against its defect**, restoring after each: the pixel clause removed (main's rule): far-over, past-u32, one-over and the read test fail; `<` for `<=`: at-cap fails; the cap at `STRIP_RUN_PIXELS + 1`: one-over fails; the sum taken in `u32` with `wrapping_add`: past-u32 fails; the clause moved into `runs_joining`: `the_measured_rule_keeps_no_cap` fails; `strip_run_bytes` at once the pixels: its test fails.
- [ ] **Step 6: Commit** `F`, `FT`, `RT`, `VT`: "Cap a strip run at 2^26 pixels (O857)".

### Task 2: `LargePages` holds across calls and lets its own thread through

**Files:**
- Modify: `R`: `LargePages` (its doc, a `holder` field, `new`, `run`), a new `hold` and `Held`.
- Test: `RT`, after `a_panic_under_the_lock_leaves_it_open`.

**Interfaces:**
- Produces: `pub(crate) fn hold(&self, size: usize) -> Held<'_>`; `#[must_use] pub(crate) struct Held<'a>`, dropping it lets the lock go. `run(size, f)` keeps its signature and is `f` under `hold(size)`.

- [ ] **Step 1: Write the failing test** `a_hold_lets_its_own_thread_through_and_no_other`, threshold 1000, each wait bounded (`recv_timeout` of 10 s, or a 10 s deadline on a waiter count):
  - (a) on a spawned thread, `run(1000, || run(1000, || 7))` inside `hold(1000)` sends 7 back in time;
  - (b) while thread T holds `hold(1000)`, thread U's `run(1000, ..)` is counted waiting (`counting`) and its closure has not run after 300 ms; once T drops the hold, U's closure runs;
  - (c) while T holds `hold(999)`, U's `run(1000, ..)` returns without waiting;
  - (d) on T, a panic inside `hold(1000)` caught with `catch_unwind`; then, with the test thread holding `pages.lock`, T's next `run(1000, ..)` is counted waiting, and returns once the test lets go.
- [ ] **Step 2: Run the whole projects.** Expected: no build, naming `hold`.
- [ ] **Step 3: Implement.** `holder: Mutex<Option<std::thread::ThreadId>>`. `hold` returns a `Held` holding nothing when `size` is under the threshold or `holder` is this thread; otherwise it counts itself waiting (test builds), takes `lock` (a poisoned lock taken as `run` takes it now), uncounts, and sets `holder`. `Held`'s `Drop` clears `holder` when it holds the guard, before the guard goes. `run` becomes `f` under `hold`. `LargePages`'s doc says the holding thread passes through and why (a strip run holds it across its parts, which decode through `run`).
- [ ] **Step 4: Run the whole projects.** Expected: exit 0; `large_pages_run_one_at_a_time` and the other lock tests unchanged and passing.
- [ ] **Step 5: Watch it fail against each defect**, restoring after each: no holder check (a: times out); a check that skips the lock while any thread holds it (b fails); `>` for `>=` in `hold` (b fails) and the lock taken at every size (c fails); `holder` left set on drop (d fails).
- [ ] **Step 6: Commit** `R`, `RT`: "Let the large-page lock's holder through its own runs (O857)".

### Task 3: The read holds a run's lock by what it decodes to

**Files:**
- Modify: `R`: `sample` (a new `sizes: &[(u32, u32)]` after `pages`: the first walk's, empty for the first sample, whose pages are single entries; its run branch under `large.run(fingerprint::strip_run_bytes(&sizes[entries.clone()]), ..)` around the parts' reads, decodes and `with_joined`); `read_unit` (passes `&[]`); `joined` (passes `&first.sizes`); `walk_joined` (a `held: Option<Held<'_>>` beside `parts`: set to `large.hold(strip_run_bytes(&first.sizes[unit.clone()]))` at a run's first entry before that part decodes, and set to `None` once the run's print is pushed, before the `between` ask after it); the docs of `with_joined` (its lock is now the encoded floor under a run's hold), `walk_joined` and `LargePages` (a strip run's parts and join, by decoded bytes). `F`: `LARGE_PAGE_BYTES`'s doc, which names only encoded sizes.
- Test: `RT`, beside `a_run_holding_a_large_entry_is_joined_under_the_lock`.

**Interfaces:**
- Consumes: `fingerprint::strip_run_bytes` (Task 1); `LargePages::hold`, `Held` (Task 2).

- [ ] **Step 1: Write the failing tests.** A helper builds the five-entry file the existing run test uses (`print_page`: 96×128, 400×200, 400×200, 400×80, 96×128, the run p01-p03), and the tests assert `strip_run_bytes(&[(400, 200), (400, 200), (400, 80)]) == 384_000` and every entry's encoded size under a quarter of it. The re-sample asks `Phase::Join` for pages 0, 1, 2, then the second walk for entries 0 to 4.
  - `a_run_of_small_parts_holds_the_lock_from_its_first_part_through_its_join`: for `(threshold, held)` in `[(384_000, true), (384_001, false)]`, `between` sends each ask and, in `Phase::Join`, waits for the test's go; before each go the test records `matches!(large.lock.try_lock(), Err(TryLockError::WouldBlock))`. The eight `Join` asks, in order, are `[(0, false), (1, false), (2, false), (0, false), (1, false), (2, held), (3, held), (4, false)]`; the read is stored.
  - `a_sampled_run_of_small_parts_waits_for_the_lock`: threshold 384,000, counting waiters. At the first `(Phase::Join, 1)` ask, the re-sample's, the test takes `large.lock` and lets the read go: the count reaches 1 within 10 s and nothing more is asked for 300 ms; the test lets go and the read is stored.
  - `a_run_whose_parts_each_take_the_lock_does_not_wait_for_itself`: at threshold 1, the five-entry file and `strip_fixture_cbz`'s file are each read on a `std::thread::spawn`ed thread, the result sent back and taken with `recv_timeout(30 s)`: the first's entries are `[Some(1), Some(3), Some(1)]`; the fixture's prints equal its read at `LARGE_PAGE_BYTES`.
  - `a_run_stopped_mid_way_lets_the_lock_go`: threshold 384,000; `between` returns false at the second walk's `(Phase::Join, 3)`; the read is `Read::Stopped`, then `large.lock.try_lock()` is `Ok` and a second read of the same file at the same `LargePages` is stored.
  - Adapt `a_run_holding_a_large_entry_is_joined_under_the_lock` to the floor: p02's bytes padded with zeros after its PNG end to 384,001 (it still decodes 400×200: assert it), threshold 384,001, so the run's 384,000 decoded bytes take no hold. At the second walk's `(Phase::Join, 2)` and again at `(Phase::Join, 3)` the test takes the lock with `try_lock`, expecting `Ok` ("a run under the threshold holds no lock"), where it now calls `lock`, which would hang behind a hold, and lets the read go: p02's decode, then the join, are each counted waiting, and nothing is asked about the next entry until the test lets go. Its doc says why it stands: a part's encoded size still locks that part's decode and the join.
- [ ] **Step 2: Run the whole projects.** Expected: the first two new tests fail (the lock is never held; the count stays 0); the stop test, the threshold-1 test and the adapted test pass on Task 2's code.
- [ ] **Step 3: Implement** the Files list above.
- [ ] **Step 4: Run the whole projects.** Expected: exit 0, including every existing strip and lock test in `RT` and `fingerprint_pass::tests`.
- [ ] **Step 5: Watch each test fail against its defect**, restoring after each: the holds removed (main's read: the first two fail); the hold sized by the largest part's encoded size (the first two fail); the hold at once the pixels (the first fails at 384,000) and at three times (at 384,001); the hold dropped after the `between` ask (the first fails at its last ask); in `walk_joined`, the hold taken only around the join (the first fails at `(2, held)`); the run's parts decoded directly instead of through `run` (the adapted test fails at entry 2); `with_joined`'s `large.run` removed (the adapted test fails at entry 3); Task 2's holder check removed (the threshold-1 test times out); the hold leaked with `std::mem::forget` instead of dropped (the stop test fails).
- [ ] **Step 6: Commit** `R`, `RT`, `F`: "Hold a strip run's lock by what it decodes to (O857)".

### Task 4: The CLI partitions a run's unit by the same measure

**Files:**
- Modify: `V`: `describe_at`'s `largest` becomes `unit_bytes` per unit; `describe_pages_as`'s doc (which unit goes alone). `R`: `LargePages`'s sentence on the CLI, made true of `describe_at`.
- Test: `VT`, after `a_large_unit_keeps_its_place_in_reading_order`.

**Interfaces:**
- Consumes: `taiyaku_serve::fingerprint::strip_run_bytes` (Task 1).
- Produces: `fn unit_bytes(pages: &[Page], sizes: &[(u32, u32)], unit: &Range<usize>) -> usize`: the unit's largest encoded page, and for a unit of more than one entry at least `strip_run_bytes` of its sizes.

- [ ] **Step 1: Write the failing test** `a_unit_is_sized_by_its_largest_page_and_a_run_by_what_it_decodes_to`, on `page(..)`s 300×200, then a run of 300×200, 300×200, 300×60, with their `page_size`s: unit `0..1` is `pages[0].bytes.len()`, which is under 120,000, its pixels doubled, so a single page sized by its pixels fails; unit `1..4` is `strip_run_bytes(&sizes[1..4])`, 276,000, over each part's encoded size; with `pages[2]` padded with zeros to 300,000, unit `1..4` is 300,000.
- [ ] **Step 2: Run the whole projects.** Expected: no build, naming `unit_bytes`.
- [ ] **Step 3: Implement** `unit_bytes` and use it for `partition_at`'s input.
- [ ] **Step 4: Run the whole projects.** Expected: exit 0; `a_large_unit_keeps_its_place_in_reading_order` and the pinned-fixture tests unchanged.
- [ ] **Step 5: Watch it fail**: the largest encoded page only (main's rule) fails the run's case; no floor of the encoded size fails the padded case; doubled pixels for a single page too fails the single case.
- [ ] **Step 6: Commit** `V`, `VT`, `R`: "Partition the CLI's strip runs by what they decode to (O857)".

### Task 5: Docs: close O857, and the two ride-alongs

**Files:** `docs/status.md`, `docs/notes.md`, `docs/superpowers/specs/2026-12-06-print-fix-design.md`. No code.

- [ ] **Step 1: Check the ride-alongs against the code** before writing them, and put what was found in the report. O398: `match_pass`'s `coordinate` derives (`derive_aside`) once a listing's lookups stored a pair at the bar (`at_bar`), and `listed` gives no listing where nothing is due. O392: `match_pass`'s `forgotten` (through `matches::forget`) is the only thing that deletes a mark, a file's that no longer takes part; a range book whose end changes keeps its mark, which `listed` reads as not holding for its new shape (`Under`'s range), so the book is due again. Reasoning: `/home/davey/.local/state/agents/taiyaku/o776-print-fix/pr2-sdd/claim-check-5.md`, pass 7 and its concerns.
- [ ] **Step 2: notes.md**, a section at the end, `## O857: a strip run's bound (2026-12-11)`:
  - what ships: the cap and where it lives; an over-cap run read a page an entry; the hold by twice the pixels, from before the first part's decode to the joined page's description, and the encoded floor; the holder passing through; the CLI's partition; A and B unchanged;
  - why `VERSION` stays 2: the owner's ruling of 2026-12-12 ~02:23Z, with Call 4's figures and their scope, sourced to `/home/davey/.local/state/agents/taiyaku/o776-print-fix/c-prime-census-runs.tsv` and `c-prime-census-report.md` (435 runs over 3,140 development members); O638's mark is per build, so a file that died this way is read again by the next deploy;
  - each test and the defect it was watched failing against (`S/sdd/logs/task*-defects.log`), and the over-cap read's debug-build time;
  - what is not claimed: a resident-memory bound.
  
  In "Print fix PR 2: the server change (2026-12-11)", after the bullet "A run's join is held as a large page is.", an italic mark that O857 has since capped a run and holds its lock by what it decodes to, pointing at the new section; the bullet itself as written.
- [ ] **Step 3: The spec.** Under "One page in memory", after its correction of 2026-12-11, a second dated correction (2026-12-11, O857): a run joins only up to 2^26 px, and holds the lock by what it decodes to.
- [ ] **Step 4: status.md**, the five-part close (memory: "Open items ritual"):
  1. the O857 row `[x]`, "**Closed 2026-12-11 by its own PR: …**", then `*As filed:*` and the row's text as it stands; its site column names symbols that exist (`fingerprint::tight_strip_runs`, `fingerprint::STRIP_RUN_PIXELS`, `fingerprint::strip_run_bytes`; `fingerprint_pass::read`'s `LargePages::hold`, `sample`, `walk_joined`; the CLI's `variant::unit_bytes`);
  2. no narrowing annotation (it closes whole);
  3. O857's bullet under print fix PR 2's paragraph rewritten to "Closed." with what was done, as O686's is, and a short paragraph for this PR at the end of that log, before "## What comes next", saying it closes O857 (whose bullet says how) and corrects O398's and O392's text;
  4. the Rust test count at both sites (`grep -anE '[0-9]{4} tests|of the [0-9]{4}' docs/status.md`), from a whole-workspace `cargo nextest run --workspace --all-features` (its JUnit) checked by `node scripts/status-test-count.mjs target/nextest/default/junit.xml docs/status.md`;
  5. the closed sentence rebuilt from the table (O857 in order, three hundred and ninety-four, leaving two hundred and forty-two) and "What remains" (`grep -n -A1 '^What remains:'`; its count word wraps).
  
  Then the ride-alongs: O398's two line citations become the symbols Step 1 confirmed; O392's italic note's last sentence says what Step 1 found. Then the ritual's sweep: the row and closed counts, every table row exactly six `|`, and every hit of the bare `O857` across `docs/` and `web/src/` read.
- [ ] **Step 5: Run** `node scripts/check-comments.mjs` and the test-count check; both pass.
- [ ] **Step 6: Commit** the three docs: "Close O857 in the docs, and correct O398 and O392".

### Task 6: Rebase, mutation sweep, gate

- [ ] **Step 1:** `git -C W fetch origin`; if `origin/main` moved, `git -C W rebase origin/main`, then `git range-diff` and a check that the tree differs from the new base only by this branch's work; a test-count conflict is settled by Task 5 Step 4's count.
- [ ] **Step 2: The sweep.** Wait until `pgrep -x cargo-mutants` prints nothing, then `flock /run/user/1000/taiyaku-mutants.lock scripts/mutants.sh --since origin/main >| S/scratch/mutants.log 2>&1`. Read the unviable count before any verdict. A survivor not in `docs/mutants-baseline.md` goes back to the task owning its code for a test, unless the controller rules it equivalent. Add the sweep's result to the notes section (Task 5 Step 2) and commit it.
- [ ] **Step 3:** give the worktree `web/node_modules`: `cp -a` from a checkout whose `web/pnpm-lock.yaml` is the same (`cmp`), never a symlink, or `pnpm install --frozen-lockfile` in `W/web`.
- [ ] **Step 4: The gate**, as its own command, never piped through `tail`: `env -u TAIYAKU_CORPUS NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8 scripts/check-all.sh >| S/scratch/gate.log 2>&1`. Passes on exit 0 and `all green` (or `all green, except NOT MEASURED:` naming the corpus checks only); quote the line and the exit status.
- [ ] **Step 5: Pedantic.** `cargo clippy --workspace --all-targets --all-features --message-format=json -- -W clippy::pedantic -A clippy::too_many_lines` into `node scripts/pedantic-sites.mjs`: no site falls on a line `git diff -U0 origin/main` adds.
- [ ] **Step 6:** report the gate line, the sweep's counts, and the commits on the branch. Do not push.
