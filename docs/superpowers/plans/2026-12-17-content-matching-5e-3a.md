# Content matching 5e-3a Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ship `5e-3a` — chapter-only run bridging and filtered run storage (`CHAPTER_SCORER_VERSION` 2 → 3, fixing Frieren `c001` and `O914`), migration `048` (`chapter_match` splits + `chapter_placement`), admin actions (`Split`, `Put in a volume`, `Undo`, chapter-copy pick), lean `GET /api/library/works/{slug}`, dedicated `GET /api/library/works/{slug}/curation`, and the `/works/:slug` web page linked from the slimmed `i` popover (closing `O911`).

**Architecture:** Keep `volume_match::score` and `SCORER_VERSION = 2` untouched, adding a chapter-only run-bridging and run-filtering pass in `chapter_match.rs` (`CHAPTER_SCORER_VERSION = 3`). Add split state to `chapter_match` (preserved across re-scores and version bumps) and a digest-keyed `chapter_placement` table in migration `048`, integrated ahead of `join_by_name` and page anchors in `derive`. Strip heavy copy/match dumps from `GET /api/library/works/{slug}` and serve all volume and chapter curation from `GET /api/library/works/{slug}/curation` rendered on `/works/:slug`.

**Tech Stack:** Rust (`taiyaku-library`, `taiyaku-serve`, `taiyaku-cli`, SQLite via `rusqlite`, `axum`), TypeScript/React (`web/` with Vite, Vitest node/jsdom/Playwright browser).

**Spec:** `docs/superpowers/specs/2026-12-17-content-matching-5e-3-design.md` (and parent spec `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md`).

---

## Global Constraints

- Worktree: `/home/davey/projects/taiyaku/.worktrees/content-matching-5e-3a` on branch `content-matching-5e-3a` (branched off `origin/main` `5df0a57de`; leave `/home/davey/projects/taiyaku` untouched on `proposal-processing`).
- Migration number: `048_chapter_curation.sql` (`SCHEMA_VERSION = 48`); recheck `crates/taiyaku-library/src/schema/` on rebase in case another lane claims `048` first.
- Scorer coupling: `volume_match::score` and `SCORER_VERSION = 2` stay unchanged; `the_server_scorer_agrees_with_the_frozen_one` and `the_server_chapter_bars_are_the_frozen_ones` in `taiyaku-cli` stay green.
- 5a corpus calibration: verify the chapter bridging gap bounds against `/home/davey/temp/manga-test` via `match_experiment` (`TAIYAKU_MATCH_LIBRARY=/home/davey/temp/manga-test`) before locking Task 1 so Frieren `c001` reaches `C >= 0.90` with zero new false positives at `IN_VOLUME_BAR` (`0.90`) or `COPY_BAR` (`0.5667`). Never chmod or write through hard links in `/home/davey/temp/manga-test`.
- Security tables: every new HTTP route must be registered in all three tables in `crates/taiyaku-serve/src/routes.rs` (`guarded_routes`, `grant_postures`, `narrowing_postures`) in matching order.
- UI prototype gate (parent spec §9): prototype `/works/:slug` and the slimmed `i` popover on a live server against a copy of `/home/davey/temp/manga-test` for Davey's inspection after Task 5, before locking UI tests in Tasks 6a–6b.
- Repo conventions (`AGENTS.md`): say "directory" (never "folder") in UI text, docs, and new code; no history markers in added code comments (`scripts/check-comments.mjs`); hand-mutate every new test against the defect it names before trusting it; send long test output to scratch logs under `/home/davey/.local/state/agents/taiyaku/content-matching-5e/scratch/5e-3a/`.
- No AI/assistant attribution lines or coauthor trailers in commits, PRs, comments, or docs.

---

## Review Focus

1. **Version bump after a chapter Split:** Admin splits chapter X from Vol 1, then `CHAPTER_SCORER_VERSION` bumps (or a re-lookup stores new scores) — `chapter_matches::replaced()` and `store()` must preserve `state = 'split'`, `split_by`, `split_at`, `split_group` so X never re-enters Vol 1. *(Task 2)*
2. **Splitting a shown copy-follower:** Copy A anchors in Vol 1 (`Kind::Volume`), Copy B follows A via `Kind::SameNumber` and wins on height so B is shown; admin splits B from Vol 1 — `splits_for` must split A's volume anchor pair(s) under one `split_group`, returning both A and B to the entry, and one `Undo` restores them together. *(Task 2, Task 4b)*
3. **Chapter-copy pick isolation & whole-volume guard:** Picking a copy of Chapter 5 in an edition holding Chapters 4 and 5 must NOT clear an existing `copy_pick` on Chapter 4; trying to pick a chapter filed as a spare behind a whole-volume file must still return `409`. *(Task 3, Task 4b)*
4. **`Put in a volume` over `join_by_name` and `volume_hand` + §7 reading state:** A misnumbered `v01 c005.cbz` in a matching-off library hand-placed into Vol 2 (or into a volume renumbered via `volume_hand`) must skip `join_by_name`, land in Vol 2, and keep reader positions and notes across Put and Undo. *(Task 3)*
5. **Stray length-1 match vs front-matter split in chapter scoring:** An isolated length-1 blank/credits match outside the chapter's story run must be excluded from `chapter_match.runs` (`O914`), while a front-matter-split chapter (`1 + 3 + 34 = 38/38`, Frieren `c001`) bridges tightly and crosses `0.90` without altering `volume_match::score`. *(Task 1)*

---

## File Structure

- **Scorer (`Task 1`):**
  - Modify: `crates/taiyaku-serve/src/chapter_match.rs`, `crates/taiyaku-serve/src/chapter_match/tests.rs`, `crates/taiyaku-serve/src/match_pass/chapters.rs`, `crates/taiyaku-serve/src/match_pass/chapter_tests.rs`.
- **Schema & library store (`Task 2`):**
  - Create: `crates/taiyaku-library/src/schema/048_chapter_curation.sql`, `crates/taiyaku-library/src/chapter_placements.rs`.
  - Modify: `crates/taiyaku-library/src/schema.rs`, `crates/taiyaku-library/src/schema/tests.rs`, `crates/taiyaku-library/src/lib.rs`, `crates/taiyaku-library/src/chapter_matches.rs`.
- **Derive & CLI report (`Task 3`):**
  - Modify: `crates/taiyaku-library/src/derive.rs`, `crates/taiyaku-library/src/derive/placement.rs`, `crates/taiyaku-library/src/derive/copy_sets.rs`, `crates/taiyaku-library/src/derive/placement/tests.rs`, `crates/taiyaku-serve/src/config_api.rs`, `crates/taiyaku-cli/src/library.rs`, `crates/taiyaku-cli/src/library/tests.rs`.
- **Server read & curation API (`Task 4a` & `Task 4b`):**
  - Modify: `crates/taiyaku-library/src/copies.rs`, `crates/taiyaku-serve/src/library_api.rs`, `crates/taiyaku-serve/src/curation.rs`, `crates/taiyaku-serve/src/routes.rs`, `crates/taiyaku-serve/src/library_api/tests.rs`, `crates/taiyaku-serve/src/curation/tests.rs`, `crates/taiyaku-serve/src/auth/tests.rs`, `crates/taiyaku-serve/src/routes/tests.rs`.
- **Web UI & tests (`Task 5`, `Task 6a`, `Task 6b`):**
  - Create: `web/src/workCuration.ts`, `web/src/WorkCuration.tsx`, `web/tests/workCuration.test.ts`, `web/tests/WorkCuration.test.tsx`, `web/tests/WorkCuration.browser.test.tsx`.
  - Modify: `web/src/Routes.tsx`, `web/src/back.ts`, `web/src/library.ts`, `web/src/matches.ts`, `web/src/volumePanel.ts`, `web/src/VolumePanel.tsx`, `web/src/config.ts`, `web/src/ScanReport.tsx`, `web/src/styles/library.css`, `web/tests/matches.test.ts`, `web/tests/ScanReport.test.tsx`, `web/tests/support/derive.ts`, `web/tests/VolumePanel.test.tsx`, `web/tests/Series.test.tsx`, `web/tests/Series.panel.browser.test.tsx`, `web/tests/Library.test.tsx`, `web/tests/Library.continue.panel.*.browser.test.tsx`, `web/tests/styles/library.css.test.ts`.
- **Close-out (`Task 7`):**
  - Modify: `docs/status.md`, `docs/notes.md`, relevant `docs/guide/` pages.

---

### Task 1: Chapter-only run bridging, filtered run storage, and 5a corpus calibration (`CHAPTER_SCORER_VERSION` 2 → 3)

**Files:**
- Modify: `crates/taiyaku-serve/src/chapter_match.rs:1-116`
- Modify: `crates/taiyaku-serve/src/chapter_match/tests.rs`
- Modify: `crates/taiyaku-serve/src/match_pass/chapters.rs:288-368`
- Modify: `crates/taiyaku-serve/src/match_pass/chapter_tests.rs`

**Interfaces:**
- Consumes: `volume_match::{LONG_RUN, Scored, page_runs}`, `taiyaku_core::Run`.
- Produces in `crates/taiyaku-serve/src/chapter_match.rs`:
  - `pub const CHAPTER_SCORER_VERSION: u32 = 3;`
  - `pub const MAX_BRIDGE_GAP_A: u32` and `pub const MAX_BRIDGE_GAP_B: u32` (calibrated in Step 1 against `/home/davey/temp/manga-test`; initial target `(1, 4)`).
  - `pub struct ChapterScored { pub c: f64, pub long_paired: u32, pub span_b: u32, pub runs: Vec<Run> }`
  - `pub fn score_chapter(scored: &volume_match::Scored) -> ChapterScored`
  - `pub fn volume_pages(runs: &[Run], volume_is_a: bool, (table, entries): (&[Slot], u32)) -> Option<(u32, u32)>` — operates on the already-accepted `runs` returned by `score_chapter` (or keeps `>= 1` paired runs from accepted set so bridged short runs at the start/end of a chapter like Frieren `c001`'s `p00` are included in `volume_first..=volume_last`).

**Bridging algorithm (`score_chapter`):**
1. Extract paired runs `paired: Vec<Run>` where `run.b.is_some()` (already monotone from `solve()`).
2. Seed `accepted: Vec<bool>` with `run.a.len() >= LONG_RUN`. If none are true, return `ChapterScored { c: 0.0, long_paired: 0, span_b: 0, runs: Vec::new() }`.
3. Loop to fixpoint: inspect every unaccepted paired run `r` that is immediately adjacent in `paired` to an accepted run (or lies strictly between two accepted runs):
   - Measure slot gaps to the nearest accepted neighbor on the side it bridges from:
     - For a run `r` before an accepted run `next`: `gap_a = next.a.start - r.a.end - 1`, `gap_b = next.b.start - r.b.end - 1` (using `saturating_sub(1)`).
     - For a run `r` after an accepted run `prev`: `gap_a = r.a.start - prev.a.end - 1`, `gap_b = r.b.start - prev.b.end - 1`.
     - For a run strictly between accepted runs: it already sits inside `[first_b, last_b]`, so check `min(gap_to_prev, gap_to_next)` within `(MAX_BRIDGE_GAP_A, MAX_BRIDGE_GAP_B)` (Wait: an interior short run never widens `span_b` and only increases `long_paired` — requiring its gap on at least one side `<= (MAX_BRIDGE_GAP_A, MAX_BRIDGE_GAP_B)` still rejects isolated 1-page blank-page hits in the middle of a huge gap!).
   - Compute candidate `c_next = containment(long_paired + r.a.len(), scored.a_slots, span_b_with_r)`.
   - Accept `r` iff `(gap_a <= MAX_BRIDGE_GAP_A && gap_b <= MAX_BRIDGE_GAP_B) && c_next >= current_c`.
4. Return `ChapterScored` containing only the accepted runs, with `long_paired`, `span_b`, and `c` computed from those accepted runs.

- [ ] **Step 1: Calibrate `(MAX_BRIDGE_GAP_A, MAX_BRIDGE_GAP_B)` on the 5a corpus**
  Inspect 5a's recorded prints/corpus (`crates/taiyaku-cli/src/match_experiment/` and `/home/davey/temp/manga-test`) using a one-off scratch test or temporary check in scratch dir (do NOT commit throwaway scripts) comparing current `volume_match::score` vs candidate `score_chapter` across the 5a chapter pairs (dev + held-out) AND Frieren `c001` vs `v01`. Confirm:
  - Frieren `c001` crosses `>= IN_VOLUME_BAR` (`0.90`).
  - Zero negative/false-positive pairs cross `IN_VOLUME_BAR` (`0.90`) or `COPY_BAR` (`0.5667`).
  - Record exact numbers (pair counts, Frieren `c001` before/after `C` and runs, any other rescued true positives, false-positive count = 0) in `/home/davey/.local/state/agents/taiyaku/content-matching-5e/scratch/5e-3a/task1-5a-calibration.txt` for Task 7's `docs/notes.md`.

- [ ] **Step 2: Write failing unit & integration tests**
  In `crates/taiyaku-serve/src/chapter_match/tests.rs`:
  - `score_chapter_bridges_tight_front_matter_runs_like_frieren_c001`: 38-slot chapter matching monotonic runs `1` (vol 0..=0), `3` (vol 3..=5, 2 inserted vol pages), `34` (vol 7..=40, 1 inserted vol page): raw `volume_match::score` gives `34/38 = 0.8947 < 0.90`, while `score_chapter` accepts all 3 runs (`long_paired = 38`, `span_b = 41`, `c = (38/38)*(38/41) = 0.9268 >= 0.90`).
  - `score_chapter_drops_isolated_length_one_stray_runs`: 20-slot chapter with a 18-slot long run + isolated length-1 stray match 50 slots away in volume: `score_chapter` drops the stray run from `runs`, `long_paired == 18`, `span_b == 18`.
  - `score_chapter_refuses_short_run_past_gap_bound`: short run with `gap_b = MAX_BRIDGE_GAP_B + 1` is not bridged.
  - `score_chapter_refuses_outer_short_run_that_lowers_c`: outer short run within gap bound whose gap widens `span_b` enough to lower `c` is rejected.
  - `score_chapter_returns_zero_without_a_long_run`: only short runs (`1 + 3 + 3`) returns `c == 0.0` and empty `runs`.
  In `crates/taiyaku-serve/src/match_pass/chapter_tests.rs`:
  - `a_length_one_stray_match_is_omitted_from_stored_chapter_runs` (O914): fixture chapter with 16 story pages matching volume pages 20..=35 plus 1 stray page matching volume page 80: stored `chapter_match.runs` contains ONLY `(0..=15, 20..=35)` and omits the length-1 stray page.
  - `a_front_matter_split_chapter_bridges_and_anchors`: fixture chapter split `1 + 3 + 34` by inserted volume pages stores `c >= IN_VOLUME_BAR` and all 3 bridged runs in `chapter_match.runs` with `volume_pages` covering the bridged first page.

- [ ] **Step 3: Run tests to verify they fail**
  Run: `cargo test -p taiyaku-serve chapter_match::tests match_pass::chapter_tests::a_length_one_stray`
  Expected: FAIL (compile error / missing `score_chapter`).

- [ ] **Step 4: Implement `score_chapter`, bump `CHAPTER_SCORER_VERSION = 3`, wire `match_pass/chapters.rs`**
  - Implement `score_chapter` in `crates/taiyaku-serve/src/chapter_match.rs`, bump `CHAPTER_SCORER_VERSION` from `2` to `3`.
  - Update `chapter_match::volume_pages` so it maps accepted runs (when passed `chapter_scored.runs` from `chapter_pair`; keep existing `volume_pages` unit tests accurate — either have `volume_pages` take accepted runs or add a doc-clear contract and update `volume_pages_name_pages_not_slots` if `volume_pages` itself no longer re-filters `< LONG_RUN`).
  - In `crates/taiyaku-serve/src/match_pass/chapters.rs:312-367`, call `let chapter_scored = chapter_match::score_chapter(&scored);`, check `chapter_scored.c < FLOOR`, pass `&chapter_scored.runs` to `volume_match::page_runs` and `chapter_match::volume_pages`, and store `chapter_scored.c`, `chapter_scored.long_paired`, `chapter_scored.span_b`.
  - Leave `volume_match::score` and `SCORER_VERSION = 2` untouched.

- [ ] **Step 5: Run tests + frozen CLI check**
  Run:
  - `cargo test -p taiyaku-serve chapter_match match_pass::chapter_tests`
  - `cargo test -p taiyaku-cli the_server_scorer_agrees_with_the_frozen_one the_server_chapter_bars_are_the_frozen_ones`
  Expected: all PASS.

- [ ] **Step 6: Hand-mutate defects and verify tests fail**
  Mutate each one at a time, run tests, confirm red, revert:
  1. Pass `&scored.runs` instead of `&chapter_scored.runs` to `page_runs` in `chapters.rs`.
  2. Disable fixpoint loop in `score_chapter` (single pass only — fails `1 + 3 + 34`).
  3. Drop `c_next >= current_c` guard in `score_chapter`.
  4. Drop `MAX_BRIDGE_GAP_B` check.

- [ ] **Step 7: Commit**
  `git commit -m "Bridge tight chapter runs and omit stray runs from chapter_match"`

---

### Task 2: Migration `048_chapter_curation.sql`, `chapter_matches` split persistence + M4 fix, and `chapter_placements` store

**Files:**
- Create: `crates/taiyaku-library/src/schema/048_chapter_curation.sql`
- Create: `crates/taiyaku-library/src/chapter_placements.rs`
- Modify: `crates/taiyaku-library/src/lib.rs` (export `pub mod chapter_placements;`)
- Modify: `crates/taiyaku-library/src/schema.rs:32,55-108`
- Modify: `crates/taiyaku-library/src/schema/tests.rs:1903-1910,6290+`
- Modify: `crates/taiyaku-library/src/chapter_matches.rs:272-620`

**Interfaces:**
- Consumes: `crate::matches::State`, `crate::Nested`, `crate::one_snapshot`.
- Produces:
  - Migration `048_chapter_curation.sql` (`SCHEMA_VERSION = 48`):
    ```sql
    ALTER TABLE chapter_match
      ADD COLUMN state TEXT NOT NULL DEFAULT 'scored' CHECK (state IN ('scored', 'split'));
    ALTER TABLE chapter_match
      ADD COLUMN split_by INTEGER REFERENCES user(id) ON DELETE SET NULL;
    ALTER TABLE chapter_match
      ADD COLUMN split_at TEXT;
    ALTER TABLE chapter_match
      ADD COLUMN split_group INTEGER;

    CREATE TABLE chapter_placement (
      chapter_sha256 TEXT PRIMARY KEY NOT NULL,
      series_title   TEXT NOT NULL,
      volume         REAL NOT NULL,
      placed_by      INTEGER REFERENCES user(id) ON DELETE SET NULL,
      placed_at      TEXT NOT NULL DEFAULT (datetime('now'))
    );
    ```
  - In `crates/taiyaku-library/src/chapter_matches.rs`:
    - `replaced()`: both `DELETE` queries add `AND state <> 'split'`; second `DELETE`'s retention subquery adds `AND m.copy_chapter IS NOT 1` (5e-1 M4).
    - `store()`: `ON CONFLICT (chapter, other) DO UPDATE` updates metrics/runs/versions/scored_at only, preserving `state`, `split_by`, `split_at`, `split_group`.
    - `readable()`: adds `AND p.state <> 'split'`.
    - `pub fn splits_for(conn: &Connection, id: i64) -> Result<Option<Vec<i64>>, String>` — resolves `id` (must be `kind = 'volume'`), finds all unsplit readable `kind = 'volume'` pairs connecting any chapter in `id`'s chapter copy set (same `Place` linked via readable `same_number` pairs or byte-identical copies in the same work/edition) to any member or spare of the volume work holding `other`; returns `Some([id, others...])` sorted (with `id` first so `split_group = id`), or `None` if `id` is absent or not `kind = 'volume'`.
    - `pub fn set_state(conn: &Connection, ids: &[i64], state: crate::matches::State, by: Option<i64>) -> Result<usize, String>` — mirrors `matches::set_state`.
    - `pub fn split_together(conn: &Connection, id: i64) -> Result<Vec<i64>, String>` — mirrors `matches::split_together`.
    - `pub struct KeptChapterApart { pub id: i64, pub split: i64, pub chapter_sha256: String, pub chapter_path: Option<String>, pub series: String, pub volume: Option<f64>, pub volume_end: Option<f64>, pub slug: String, pub is_volume_side: bool }`
    - `pub fn kept_apart_for_work(conn: &Connection, work_id: i64) -> Result<Vec<KeptChapterApart>, String>` — returns split `kind = 'volume'` rows where either `other` is a member/spare of `work_id` (`is_volume_side = true`, counterpart is the chapter) OR `chapter` is a member/spare of `work_id` (`is_volume_side = false`, counterpart is the volume work).
  - In `crates/taiyaku-library/src/chapter_placements.rs`:
    - `pub struct HandPlacement { pub chapter_sha256: String, pub series_title: String, pub volume: f64 }`
    - `pub fn put(conn: &Connection, sha256: &str, series_title: &str, volume: f64, by: Option<i64>) -> Result<(), String>`
    - `pub fn delete(conn: &Connection, sha256: &str) -> Result<bool, String>`
    - `pub fn read_all(conn: &Connection) -> Result<HashMap<String, HandPlacement>, String>`
    - `pub fn for_work(conn: &Connection, work_id: i64) -> Result<HashMap<String, HandPlacement>, String>`

- [ ] **Step 1: Write failing tests**
  - In `schema/tests.rs`: update version test to `48` and add `migration_48_adds_chapter_split_columns_and_placement_table` (migrating 47 → 48 with existing `chapter_match` rows, checking default `state = 'scored'` and `chapter_placement` insert + `ON DELETE SET NULL` for `split_by` / `placed_by`).
  - In `chapter_matches.rs` tests:
    - `a_split_chapter_pair_survives_rescore_and_version_bump` *(Review Focus 1)*: store v2 pair, split it, re-run `store()` with v3 (both including and omitting the volume in `volumes`): row remains `state = 'split'` with `split_by`/`split_at`/`split_group` intact, and `readable()` excludes it.
    - `replaced_drops_other_version_row_whose_other_is_a_placed_chapter` *(M4)*: volume work has member with `copy_chapter = 1`; other-version `kind = 'volume'` row pointing at it is deleted on re-lookup under new version.
    - `splits_for_collects_copy_set_anchors_into_one_split_group` *(Review Focus 2)*: Copy A anchored in Vol 1 (`p1`), Copy B linked to A via `same_number` and also anchored in Vol 1 (`p2`), plus Vol 1 spare copy (`p3`): `splits_for(conn, p1)` returns `[p1, p2, p3]`; `set_state(..., Split, ...)` sets `split_group = p1` on all; `split_together(conn, p2)` returns all three; `set_state(..., Scored, None)` restores all.
    - `kept_apart_for_work_reports_split_on_both_volume_and_chapter_works`.
  - In `chapter_placements.rs` tests:
    - `put_overwrites_target_delete_returns_presence_and_read_all_lists_rows`.

- [ ] **Step 2: Run tests to verify red**
  Run: `cargo test -p taiyaku-library schema::tests chapter_matches chapter_placements`
  Expected: FAIL.

- [ ] **Step 3: Implement migration `048`, `chapter_matches` split/M4 logic, and `chapter_placements`**

- [ ] **Step 4: Run tests to verify green**
  Run: `cargo test -p taiyaku-library schema::tests chapter_matches chapter_placements`
  Expected: all PASS.

- [ ] **Step 5: Hand-mutate defects and verify tests fail**
  Mutate one at a time, confirm red, revert:
  1. Remove `AND state <> 'split'` from first `DELETE` in `replaced()`.
  2. Remove `AND state <> 'split'` from second `DELETE` in `replaced()`.
  3. Overwrite `state = 'scored'` in `store()` `ON CONFLICT DO UPDATE`.
  4. Remove `AND m.copy_chapter IS NOT 1` in `replaced()` (M4).
  5. Remove `AND p.state <> 'split'` from `readable()`.

- [ ] **Step 6: Commit**
  `git commit -m "Add migration 048 with chapter splits, M4 guard, and chapter_placement"`

---

### Task 3: `Put in a volume`, Split, chapter-copy pick, and `chapters_by_hand` in `derive` & CLI

**Files:**
- Modify: `crates/taiyaku-library/src/derive.rs:187-210,1454-1462,2859-3065`
- Modify: `crates/taiyaku-library/src/derive/placement.rs:73-177,279-440,614-753`
- Modify: `crates/taiyaku-library/src/derive/copy_sets.rs:998-1030`
- Modify: `crates/taiyaku-library/src/derive/placement/tests.rs`
- Modify: `crates/taiyaku-serve/src/config_api.rs:1549-1667`
- Modify: `crates/taiyaku-cli/src/library.rs:974-1015`
- Modify: `crates/taiyaku-cli/src/library/tests.rs:1872-1901`

**Interfaces:**
- Consumes: `chapter_placements::read_all`, `chapter_matches::readable` (already excludes split), `copy_sets::Reading::unlinked` / `Facts.pick`.
- Produces:
  - `DeriveReport.chapters_by_hand: usize` (serialized as `"chapters_by_hand"` in `config_api::derive_report_json`, formatted as `", {} chapters placed in a volume by hand"` in `derive_summary` when nonzero).
  - `derive::place()` reads `chapter_placements::read_all(conn)` and skips `join_by_name` for any primary whose `sha256` has a `HandPlacement` (so it stays loose and reaches `place_chapters` in both matching-on and matching-off modes).
  - `placement::Hands` additionally loads `volumes: HashMap<String, f64>` from `work.volume_hand IS NOT NULL` (`e.joined_by IS NULL`), enabling target resolution of `(series_title, volume)` against both derived `group.volume` and `volume_hand`.
  - `placement::place_chapters` resolves `HandPlacement` moves before `anchors`:
    - Matches target single-volume group (`!group.entry && group.through.is_none()` with standing series == `series_title` and effective volume == `volume`).
    - Moves chapter under its own edition key, winning over `state = 'split'`, page anchors, `join_by_name`, and held-series rules; stays dormant if target volume absent.
    - Increments `report.chapters_by_hand` (decrementing `report.chapters_in_entries`) per hand-placed primary.
    - Feeds `followers` (unanchored `same_number` copies follow hand-placed chapters into the volume) and `tallies` (for `follow_directories`, guarded by shared-library reach between the chapter and target volume).
    - Writes no synthetic ⇄ alignment unless an `Anchored` pair also exists.
  - `copy_sets::chapter_copy_order` consults `facts[copy].pick` first (highest `copy_pick.id` wins, bypassing `waits_on_a_pause` height hold) and passes `picks_apply = true` to `waits_on_height`.

- [ ] **Step 1: Write failing tests**
  In `crates/taiyaku-library/src/derive/placement/tests.rs`:
  - `hand_placement_puts_a_chapter_in_its_target_volume_and_counts_by_hand`: unanchored chapter placed into Vol 1 via `chapter_placements::put`; `report.chapters_by_hand == 1`, `report.chapters_in_entries == 0`, chapter in Vol 1 under its own key.
  - `hand_placement_overrides_join_by_name_and_works_with_matching_off` *(Review Focus 4)*: matching-off `S - v01 c005.cbz` hand-placed into `(S, 2.0)` lands in Vol 2, not Vol 1.
  - `hand_placement_matches_admin_volume_hand_and_cross_series_target` *(Review Focus 4)*: volume renumbered via `volume_hand` in another series receives hand-placed chapter.
  - `hand_placement_wins_over_split_and_stays_dormant_when_volume_absent`: chapter split from Vol 1 then hand-placed into Vol 1 lands in Vol 1; if Vol 1 disappears, chapter falls back to entry without error while row stays in DB.
  - `hand_placement_pulls_copy_followers_and_follows_directory_only_when_sharing_a_library`: unanchored `same_number` copy follows hand-placed chapter; directory follow fires when sharing a library, does not cross into an unshared library.
  - `split_returns_anchored_chapter_and_copy_follower_to_entry_and_reading_state_follows` *(Review Focus 2 & 4, §7)*: set reading position + note on placed chapter, Split → chapter & follower return to entry with position + note intact; Put in a volume → position + note follow into target volume; Undo → position + note follow back.
  - `chapter_copy_pick_overrides_height_for_that_chapter_alone` *(Review Focus 3)*: edition has c004 (2 copies) and c005 (2 copies); picking shorter copy of c005 shows it without changing c004's shown copy or clearing c004's pick.
  In `crates/taiyaku-cli/src/library/tests.rs`:
  - Extend `derive_summary_prints_each_chapter_count_only_when_nonzero` to assert `chapters_by_hand`.

- [ ] **Step 2: Run tests to verify red**
  Run: `cargo test -p taiyaku-library derive::placement::tests && cargo test -p taiyaku-cli derive_summary`
  Expected: FAIL.

- [ ] **Step 3: Implement `derive.rs`, `derive/placement.rs`, `derive/copy_sets.rs`, `config_api.rs`, `taiyaku-cli/src/library.rs`**

- [ ] **Step 4: Run tests to verify green**
  Run: `cargo test -p taiyaku-library && cargo test -p taiyaku-cli derive_summary`
  Expected: all PASS.

- [ ] **Step 5: Hand-mutate defects and verify tests fail**
  Mutate one at a time, confirm red, revert:
  1. Remove `chapter_placements` skip before `join_by_name`.
  2. Ignore `volume_hand` in target lookup.
  3. Drop shared-library guard on hand-placement directory follow tally.
  4. Revert `picks_apply = false` / drop `picked` check in `chapter_copy_order`.

- [ ] **Step 6: Commit**
  `git commit -m "Apply hand chapter placements and chapter copy picks in derive"`

---

### Task 4a: Lean `GET /api/library/works/{slug}` and new `GET /api/library/works/{slug}/curation`

**Files:**
- Modify: `crates/taiyaku-library/src/copies.rs` (add curation-focused helpers: per-chapter copy grouping with placement provenance — `pages`, `hand`, `copy_anchor`, `name` — `split_pair_id`, `can_pick` distinguishing chapter-only copy sets from chapters behind volume files, and `target_volumes` query)
- Modify: `crates/taiyaku-serve/src/library_api.rs:434-618`
- Modify: `crates/taiyaku-serve/src/routes.rs:2790,3227,3739` (register `GET /api/library/works/{slug}/curation` in all three security tables as admin-only browser route)
- Modify: `crates/taiyaku-serve/src/library_api/tests.rs:3634-4823`

**Interfaces:**
- Consumes: `chapter_matches::kept_apart_for_work`, `chapter_placements::for_work`, `matches::marks`, `copies::{copies_of, sets_of, automatic_of}`.
- Produces:
  - `GET /api/library/works/{slug}`: omits `copies`, `set`, `automatic`, `matched`, and `kept_apart` for all callers (closing `O911` at the API layer). For browser admins (`session::administers`), includes `"curation": true` (and keeps `custom_cover`).
  - `GET /api/library/works/{slug}/curation` (admin-only browser session; 403 for readers, 401 anonymous, 404 unknown/hidden work):
    ```json
    {
      "slug": "...",
      "title": "...",
      "volume": 1.0,
      "volume_end": null,
      "chapter_entry": false,
      "series": { "id": 1, "title": "..." },
      "editions": [
        {
          "key": "raw",
          "label": "raw",
          "is_chapter_edition": false,
          "matched": { "id": 12, "score": 0.96 },
          "set": null,
          "automatic": "sha...",
          "copies": [ /* volume copies + read-only volume-spare chapters with split_pair_id / hand */ ],
          "chapters": [
            {
              "sha256": "...",
              "path": "...",
              "chapter_label": "c001",
              "pages": 38,
              "height": 1600,
              "picked": false,
              "shown_by": "height",
              "placement": { "kind": "pages", "pair_id": 42, "c": 0.95 },
              "can_split": true,
              "split_pair_id": 42,
              "can_undo_hand": false,
              "spares": [
                {
                  "sha256": "...",
                  "path": "...",
                  "pages": 38,
                  "height": 1400,
                  "how": "name",
                  "pair": null,
                  "placed": { "id": 43, "c": 0.88 },
                  "picked": false,
                  "can_pick": true
                }
              ]
            }
          ]
        }
      ],
      "kept_apart": [
        { "kind": "volume", "id": 12, "split": 12, "series": "...", "volume": 1.0, "volume_end": null, "slug": "..." },
        { "kind": "chapter", "id": 42, "split": 42, "chapter_sha256": "...", "chapter_path": "...", "series": "...", "volume": 1.0, "slug": "...", "is_volume_side": true }
      ],
      "target_volumes": [
        { "series": "...", "volume": 1.0, "title": "...", "slug": "...", "same_series": true }
      ]
    }
    ```
    Note: `placement.kind` is one of `"pages"` (`pair_id`, `c`), `"copy_anchor"` (`pair_id`, `c` — shown copy follower whose copy set anchors in this volume, so `can_split = true`, `split_pair_id = pair_id`), `"hand"` (`series`, `volume`, `can_undo_hand = true`), or `"name"`.

- [ ] **Step 1: Write failing tests**
  - In `crates/taiyaku-serve/src/library_api/tests.rs`:
    - Update existing `mod content_matches`, `mod spares`, `mod copies` tests to assert that `GET /api/library/works/{slug}` NEVER emits `copies`, `matched`, `kept_apart`, `set`, or `automatic` (and emits `curation: true` for admins, omitted for readers), and move the detailed assertions to `GET /api/library/works/{slug}/curation`.
    - Add tests on `/api/library/works/{slug}/curation`:
      - `curation_refuses_a_reader_with_403`
      - `curation_lists_chapter_lines_with_pages_hand_and_copy_anchor_provenance`
      - `curation_groups_chapter_spares_under_their_shown_chapter_with_can_pick_true`
      - `curation_marks_chapter_spare_behind_volume_file_with_can_pick_false`
      - `curation_lists_chapter_kept_apart_on_both_volume_and_entry_works`
      - `curation_lists_single_volume_targets_reflecting_volume_hand`

- [ ] **Step 2: Run tests to verify red**
  Run: `cargo test -p taiyaku-serve library_api::tests auth::tests routes::tests`
  Expected: FAIL.

- [ ] **Step 3: Implement curation queries in `copies.rs`, `library_api::work_curation`, slim `library_api::work`, and register in `routes.rs` (all 3 tables)**

- [ ] **Step 4: Run tests to verify green**
  Run: `cargo test -p taiyaku-serve library_api::tests auth::tests routes::tests`
  Expected: all PASS.

- [ ] **Step 5: Hand-mutate defects and verify tests fail**
  Mutate one at a time, confirm red, revert:
  1. Re-enable `with_copies` on `GET /api/library/works/{slug}`.
  2. Omit admin guard on `work_curation`.
  3. Set `can_pick: true` on a chapter spare behind a volume file.
  4. Omit `copy_anchor` resolution for shown copy-follower.

- [ ] **Step 6: Commit**
  `git commit -m "Move work match and copy payloads to admin /works/{slug}/curation"`

---

### Task 4b: Admin mutation endpoints (chapter Split/Undo, Put in a volume/Undo, scoped chapter-copy pick)

**Files:**
- Modify: `crates/taiyaku-library/src/copies.rs` (add `chapter_copy_set_others(conn, work_id, key, sha256)` and `is_chapter_behind_volume(conn, work_id, key, sha256)`)
- Modify: `crates/taiyaku-serve/src/curation.rs:689-920`
- Modify: `crates/taiyaku-serve/src/routes.rs:2838-2855,3289-3315,3760-3770`
- Modify: `crates/taiyaku-serve/src/curation/tests.rs`

**Interfaces:**
- Consumes: `chapter_matches::{splits_for, set_state, split_together}`, `chapter_placements::{put, delete}`, `copies::{put_pick, drop_pick}`, `curation::deriving`.
- Produces (all admin-only browser routes registered in `guarded_routes`, `grant_postures`, `narrowing_postures`):
  - `POST /api/library/chapter-matches/{id}/split` → splits `chapter_matches::splits_for(conn, id)` under `split_group = id`, derives synchronously via `deriving`, returns `200 {"split": [ids], "derive": <report>}` (`404` if `id` absent or not `kind = 'volume'`).
  - `DELETE /api/library/chapter-matches/{id}/split` → restores `chapter_matches::split_together(conn, id)` to `State::Scored`, derives synchronously, returns `200 {"derive": <report>}` (`404` if not split).
  - `PUT /api/library/chapters/{sha256}/placement` with body `{"series": "<series_title>", "volume": <f64>}` → validates `sha256` is a known chapter (`member`/`spare` with `copy_chapter = 1` or in a `chapter_entry`, else `404`), validates `(series, volume)` resolves to an existing single volume (`volume IS NOT NULL AND volume_end IS NULL AND chapter_entry = 0`, honoring `volume_hand`, else `404`/`409`), calls `chapter_placements::put`, derives synchronously, returns `200 {"derive": <report>}`.
  - `DELETE /api/library/chapters/{sha256}/placement` → calls `chapter_placements::delete` (`404` if none), derives synchronously, returns `200 {"derive": <report>}`.
  - `POST /api/library/copies/{sha256}/pick`:
    - If `copies::is_chapter_behind_volume(conn, work_id, &edition, &sha256)?`: keep returning `409 NoAnswer::Refused` (whole-volume file always shown over a single chapter).
    - If `copies::holds_chapter(conn, work_id, &edition, &sha256)?` (chapter-only copy set): compute `others = copies::chapter_copy_set_others(conn, work_id, &edition, &sha256)?` (strictly the other copies of *that* chapter's copy set, NOT other chapters in the edition) and call `copies::put_pick(conn, &sha256, Some(by), &others)` + synchronous derive.

- [ ] **Step 1: Write failing tests**
  In `crates/taiyaku-serve/src/curation/tests.rs`:
  - Add all 4 new endpoints to `every_curation_route_refuses_a_reader` (L438) and `no_curation_route_stalls_the_runtime` (L1801).
  - `splitting_a_chapter_match_returns_chapter_and_copy_follower_to_entry_and_undo_replaces_them` *(Review Focus 2)*
  - `putting_a_chapter_in_a_volume_derives_at_once_and_undo_returns_it`
  - `putting_a_chapter_in_a_nonexistent_or_range_volume_refuses_with_404_or_409`
  - `picking_a_chapter_copy_shows_it_without_clearing_another_chapters_pick` *(Review Focus 3)*
  - Update / verify existing chapter-over-volume refusal test in `curation/tests.rs:4365-4524` still returns `409` when picking a chapter filed as a spare behind a volume file *(Review Focus 3)*.

- [ ] **Step 2: Run tests to verify red**
  Run: `cargo test -p taiyaku-serve curation::tests auth::tests routes::tests`
  Expected: FAIL.

- [ ] **Step 3: Implement `copies.rs` helpers, `curation.rs` handlers, and `routes.rs` registrations (all 3 tables)**

- [ ] **Step 4: Run tests to verify green**
  Run: `cargo test -p taiyaku-serve curation::tests auth::tests routes::tests`
  Expected: all PASS.

- [ ] **Step 5: Hand-mutate defects and verify tests fail**
  Mutate one at a time, confirm red, revert:
  1. Pass whole-edition `others` instead of `chapter_copy_set_others` in `pick_copy`.
  2. Allow `is_chapter_behind_volume` in `pick_copy`.
  3. Skip target-volume validation in `put_chapter_placement`.
  4. Split only `[id]` instead of `splits_for(conn, id)`.

- [ ] **Step 6: Commit**
  `git commit -m "Add chapter split, hand placement, and scoped chapter copy pick routes"`

---

### Task 5: Web client, slimmed `VolumePanel`, `/works/:slug` page (`WorkCuration.tsx`), `ScanReport` count, and live prototype

**Files:**
- Create: `web/src/workCuration.ts`
- Create: `web/src/WorkCuration.tsx`
- Modify: `web/src/Routes.tsx:142-221`
- Modify: `web/src/back.ts:87-150`
- Modify: `web/src/library.ts:19-215`
- Modify: `web/src/matches.ts:1-45`
- Modify: `web/src/volumePanel.ts`
- Modify: `web/src/VolumePanel.tsx`
- Modify: `web/src/config.ts:264-280`
- Modify: `web/src/ScanReport.tsx:432-446`
- Modify: `web/src/styles/library.css`
- Create: `web/tests/workCuration.test.ts`
- Modify: `web/tests/matches.test.ts`, `web/tests/ScanReport.test.tsx`, `web/tests/support/derive.ts`

**Interfaces:**
- Consumes: Task 4a's `/api/library/works/{slug}` (lean) + `/api/library/works/{slug}/curation`, Task 4b's `/api/library/chapter-matches/{id}/split` + `/api/library/chapters/{sha256}/placement` + `/api/library/copies/{sha256}/pick`, Task 3's `chapters_by_hand` in `Derived`.
- Produces:
  - Route `/works/:slug` inside `PAGE_ROUTES` (`<Shell>`) rendering `<WorkCuration />`, with `useBackTracker` returning to `/series/:id` or `/`.
  - `VolumePanel` (`i` popover): quick actions only (Read, Mark read/unread, Download, Change cover, Edit title/volume/series) + for admins when `detail.curation` is true, a `"Chapters & copies →"` link to `/works/${encodeURIComponent(slug)}`. All inline `MatchMarks`, `CopyChoices`, `CopyList`, and split confirmations removed (closes `O911`).
  - `WorkCuration.tsx` (`/works/:slug`):
    - Header: Back link, series title + work label.
    - Volume editions: copy-pick radio group (`Automatic` + copies), `"Matched by content · 0.95"` + `Split…` inline confirmation, and read-only volume-spare chapters (with `Split…` / `Undo` when placed).
    - Chapter editions: ordered chapter lines showing chapter label/path, page count & height, placement badge (`"Placed by its pages · 0.95"`, `"Placed by hand"`, `"Found by its name"`), inline action (`Split…` with confirmation for `can_split`, `Undo` for `can_undo_hand`, `Put in a volume…` target volume picker), and inline chapter-copy pick radios (`Automatic` + copies) whenever a chapter has spares with `can_pick`.
    - Kept apart: `"kept apart from …"` rows with `Undo` for both `kind: "volume"` and `kind: "chapter"`.
    - Refusals / busy errors rendered cleanly via `<Refusal>` pattern.
  - `ScanReport.tsx`: adds `<Count label="Chapters placed in a volume by hand" value={derived.chapters_by_hand} />` beside `chapters_by_pages`.

- [ ] **Step 1: Write failing unit tests (`matches.test.ts`, `workCuration.test.ts`, `ScanReport.test.tsx`)**
  - Test `splitChapterMatch`, `undoChapterSplit`, `putChapterPlacement`, `deleteChapterPlacement`, `fetchWorkCuration` endpoints and error handling.
  - Test `ScanReport` renders `"Chapters placed in a volume by hand"` when `chapters_by_hand > 0` and omits when `0`.

- [ ] **Step 2: Run unit tests to verify red**
  Run: `pnpm -C web test -- matches.test.ts workCuration.test.ts` and `pnpm -C web vitest run --project jsdom tests/ScanReport.test.tsx`
  Expected: FAIL.

- [ ] **Step 3: Implement `library.ts`, `matches.ts`, `workCuration.ts`, `WorkCuration.tsx`, `Routes.tsx`, `back.ts`, slimmed `VolumePanel.tsx`/`volumePanel.ts`, `config.ts`, `ScanReport.tsx`, `library.css`**

- [ ] **Step 4: Run typecheck, unit tests, `ScanReport.test.tsx`, and `pnpm -C web build`**
  Run: `pnpm -C web test -- matches.test.ts workCuration.test.ts`, `pnpm -C web vitest run --project jsdom tests/ScanReport.test.tsx`, `pnpm -C web build`
  Expected: PASS and clean production build.

- [ ] **Step 5: Commit**
  `git commit -m "Add /works/:slug curation page, slim VolumePanel, and report by-hand count"`

- [ ] **Step 6: Live prototype checkpoint (parent spec §9)**
  Build release/dev server + `web/dist`, run against a disposable copy of `/home/davey/temp/manga-test` in `/home/davey/.local/state/agents/taiyaku/content-matching-5e/scratch/5e-3a/live/`, run a match pass (verifying `CHAPTER_SCORER_VERSION = 3`, Frieren `c001`, and `O914`), and ask Davey to inspect `/works/:slug` and the slimmed `i` popover live before locking UI tests in Tasks 6a–6b.

---

### Task 6a: Migrate existing `VolumePanel` jsdom, browser, and CSS tests to slimmed popover

**Files:**
- Modify: `web/tests/VolumePanel.test.tsx`
- Modify: `web/tests/Series.test.tsx`
- Modify: `web/tests/Series.panel.browser.test.tsx`
- Modify: `web/tests/Library.test.tsx`
- Modify: `web/tests/Library.continue.panel.browser.test.tsx`
- Modify: `web/tests/Library.continue.panel.follow.browser.test.tsx`
- Modify: `web/tests/Library.continue.panel.keys.browser.test.tsx`
- Modify: `web/tests/Library.continue.panel.scrollbars.browser.test.tsx`
- Modify: `web/tests/styles/library.css.test.ts`

**Interfaces:**
- Consumes: Task 5's slimmed `VolumePanel.tsx` and lean `WorkDetail` (`curation?: boolean`).
- Produces: Clean jsdom, browser, and CSS test suites where `VolumePanel` tests assert quick actions + `"Chapters & copies →"` admin link (hidden from readers) and no inline `MatchMarks`/`CopyChoices` rendering. Record an inventory of every volume-curation test case moved out of `Series.test.tsx` / `Series.panel.browser.test.tsx` / `Library.test.tsx` so Task 6b verifies 100% parity on `WorkCuration`.

- [ ] **Step 1: Update `VolumePanel` / `Series` / `Library` / CSS tests for the slimmed popover**
  - Replace inline match-mark/copy assertions inside `VolumePanel` with assertions that:
    - Admins see `"Chapters & copies →"` linking to `/works/:slug`.
    - Readers do not see the curation link.
    - No inline copy radios or split controls render inside `.tile-panel`.
  - Write the moved-coverage checklist to `/home/davey/.local/state/agents/taiyaku/content-matching-5e/scratch/5e-3a/moved-panel-cases.md` for Task 6b.

- [ ] **Step 2: Run full web test suite (node, jsdom, browser)**
  Run: `pnpm -C web test:coverage` and Playwright browser tests (`pnpm -C web vitest run --project browser`).
  Expected: all PASS.

- [ ] **Step 3: Commit**
  `git commit -m "Update VolumePanel and panel browser tests for slimmed popover"`

---

### Task 6b: Comprehensive `WorkCuration` jsdom & Playwright browser tests

**Files:**
- Create: `web/tests/WorkCuration.test.tsx`
- Create: `web/tests/WorkCuration.browser.test.tsx`

**Interfaces:**
- Consumes: Task 5's `WorkCuration.tsx` & `workCuration.ts`, plus `/home/davey/.local/state/agents/taiyaku/content-matching-5e/scratch/5e-3a/moved-panel-cases.md` from Task 6a.
- Produces: Full jsdom + Playwright browser test coverage for `/works/:slug` covering:
  1. All migrated volume curation behaviors (volume copy radios + `Automatic`, `each_copy_an_edition` sets, volume `Matched by content · 0.95` + `Split…` confirmation + `Kept apart` `Undo`, busy/409 refusal banner).
  2. Chapter lines (`"Placed by its pages · 0.95"`, `"Placed by hand"`, `"Found by its name"`, shown copy-follower with `copy_anchor` split).
  3. Chapter `Split…` inline confirmation → `POST /api/library/chapter-matches/{id}/split` → refetch; `Kept apart` chapter row `Undo` → `DELETE /api/library/chapter-matches/{id}/split`.
  4. `Put in a volume…` target picker → `PUT /api/library/chapters/{sha256}/placement` → refetch; `"Placed by hand"` `Undo` → `DELETE /api/library/chapters/{sha256}/placement`.
  5. Chapter-copy pick radios (`can_pick: true`) → `POST/DELETE /api/library/copies/{sha256}/pick`; read-only rendering when `can_pick: false` (chapter behind volume file).
  6. Back navigation from `/works/:slug` to `/series/:id` and `/` (and direct URL open fallback).
  7. Browser layout & interactive flow test in `WorkCuration.browser.test.tsx`.

- [ ] **Step 1: Write `WorkCuration.test.tsx` and `WorkCuration.browser.test.tsx`**

- [ ] **Step 2: Run node, jsdom coverage, and Playwright browser tests**
  Run: `pnpm -C web test:coverage` and `pnpm -C web vitest run --project browser tests/WorkCuration.browser.test.tsx`
  Expected: all PASS, coverage thresholds green.

- [ ] **Step 3: Hand-mutate defects and verify tests fail**
  Mutate one at a time in `WorkCuration.tsx`, confirm red, revert:
  1. Skip confirmation on chapter `Split…` (call `splitChapterMatch` immediately).
  2. Enable pick radio when `can_pick` is false.
  3. Wire chapter `Kept apart` `Undo` to volume `undoSplit` instead of `undoChapterSplit`.
  4. Omit `chapters_by_hand` row in `ScanReport.tsx`.

- [ ] **Step 4: Commit**
  `git commit -m "Add jsdom and browser tests for /works/:slug curation page"`

---

### Task 7: Real-material verification, docs (`status.md`, `notes.md`, guides), mutation sweep, whole-branch review, and full gate

**Files:**
- Modify: `docs/status.md` (close `O911` and `O914`; update `O766` noting `Put in a volume` is built; update open counts and exact measured Rust + web test counts)
- Modify: `docs/notes.md` (record 5a corpus calibration, `CHAPTER_SCORER_VERSION = 3` real-material run on `/home/davey/temp/manga-test`: Frieren `c001` anchored, `O914` 108 drops resolved, live Split / Put in a volume / Undo / chapter-copy pick check)
- Modify: relevant `docs/guide/*.md` describing volume/chapter curation if it mentions the `i` panel's copy/split UI

- [ ] **Step 1: Real-material check on a copy of `/home/davey/temp/manga-test`**
  Verify Frieren `c001` anchors automatically under `CHAPTER_SCORER_VERSION = 3`, `O914`'s 108 length-1 stray-run drops disappear from `unwritten_alignments`, and live Split / Put in a volume / Undo / chapter-copy pick all behave cleanly. Retain summary evidence in `/home/davey/.local/state/agents/taiyaku/content-matching-5e/evidence/5e-3a/`.

- [ ] **Step 2: Update `docs/status.md`, `docs/notes.md`, and any affected guide**
  Verify every claim, count, and test name against measured output (including `scripts/status-test-count.mjs` and `scripts/check-comments.mjs`). Commit.

- [ ] **Step 3: Run mutation sweep (`scripts/mutants.sh --since main`)**
  Inspect survivors, kill any real gaps, commit fixes.

- [ ] **Step 4: Run full gate (`scripts/check-all.sh`)**
  Send full log to `/home/davey/.local/state/agents/taiyaku/content-matching-5e/scratch/5e-3a/gate.log`, verify exit 0, quote exact last line.

- [ ] **Step 5: Run whole-branch review subagent**
  Compare `origin/main...HEAD` across every commit, fix any real findings, re-verify gate, and present findings to Davey before opening the PR (title ≤65 chars, no AI attribution).
