# Content matching 5e-3b Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ship `5e-3b` — §6 between-volume extras and chapter ranges (migration `052`, explicit `work` order columns, `SERIES_ORDER`, cover fallback, Continue / `next_volume`, `between_volumes` scan report count, curation guards) and §5 unanchored `same_number` copy links merging directories into one series.

**Architecture:** Add migration `052_between_volume_works.sql` (`SCHEMA_VERSION = 52`) with five explicit `between_*` columns and partial address index on `work`, keeping `work.volume` `NULL` so real half-volumes (`volume = 14.5`) never collide. In `derive::placement::place_chapters`, insert §5 unanchored copy-series merging between `follow_directories` and `pick_chapter_copies`, and §6 between-volume splitting after `pick_chapter_copies` / `file_joined` / `place_spare_chapters`, creating `Alone::Between` works addressed by `(series_id, between_volume IS NOT NULL, between_order, between_extra, between_end, entry_libraries)` with real member-derived `content_key`. Update `browse::SERIES_ORDER`, `browse::cover_edition`, `next_volume`, `copies` / `curation` guards, and the `between_volumes` report count across server, CLI, and web.

**Tech Stack:** Rust (`taiyaku-library`, `taiyaku-serve`, `taiyaku-cli`, SQLite via `rusqlite`, `axum`), TypeScript/React (`web/` with Vite, Vitest node/jsdom/Playwright browser).

**Spec:** `docs/superpowers/specs/2026-12-17-content-matching-5e-3-design.md` (§2, §6, §7) and parent spec `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md` (§5, §6, §7, §8, §9).

---

## Global Constraints

- Worktree: `~/projects/taiyaku/.worktrees/content-matching-5e-3b` on branch `content-matching-5e-3b` off `origin/main` (`d90a60837`); leave `~/projects/taiyaku` untouched.
- Migration number: `052_between_volume_works.sql` (`SCHEMA_VERSION = 52`); recheck `crates/taiyaku-library/src/schema/` on any rebase.
- No synthetic `work.volume` values and no synthetic `work.content_key`: between-volume works keep `work.volume = NULL`, `work.chapter_entry = 0`, and member-derived `identity::content_key(&doc)`.
- Cover invariant: an extra or chapter-range work must never stand as the series cover while any regular volume can supply art.
- Matching-off support: §6 between-volume placement runs in both matching-on and matching-off libraries (`join_by_name` chapters in single volumes act as volume-placed siblings).
- Never chmod or write through hard links in `~/temp/manga-test`; keep NAS directories out of the NAS library until `5e-3b` merges.
- Repo conventions (`AGENTS.md`): say "directory" (never "folder") in UI text, docs, and new code; satisfy `scripts/check-comments.mjs` (no history markers in added comments); hand-mutate every new test before trusting it; send long test/gate output to logs under `~/.local/state/agents/taiyaku/content-matching-5e/scratch/5e-3b/`.
- No AI/assistant attribution lines or coauthor trailers in commits, PRs, comments, or docs.

---

## Review Focus

1. **Real half-volume vs between-volume ordering (`v14`, `Extra 100.5` after `v14`, `v14.5`, `v15`):** `COALESCE(w.volume, w.between_volume)` with `COALESCE(w.between_side, 0)` must sort `v14 (14, 0) < Extra 100.5 (14, +1) < v14.5 (14.5, 0) < v15 (15, 0)` in `SERIES_ORDER` and `next_volume`, and a before-v1 extra `(1, -1)` must never beat Vol 1 as series cover. *(Task 4)*
2. **Same-number extra and consecutive unmatched extras (`c065`, `c065_extra`; `c100`, `c100.2`, `c100.5`):** Comparing by `place_position` (`plain < extra < range`) puts `c065` strictly below `c065_extra` (anchoring `c065_extra` after Vol 7), and excluding unplaced eligible extras/ranges from the sibling pool prevents `c100.2` from trapping `c100.5` in the chapter entry — while a volume-anchored extra stays in the pool and a volume-placed sibling filed as a spare still counts. *(Task 3)*
3. **Between-volume row identity, anchor shift, and §7 reading state:** When an extra shifts from after-v14 to after-v15 (or moves entry → between-volume → volume → entry), `held_work` must preserve the same `work` row by `(series_id, between_volume IS NOT NULL, between_order, between_extra, between_end, entry_libraries)` without stealing an entry or standalone work row, reading positions/notes must follow, and a second derive must write nothing. *(Task 3)*
4. **Curation badges & hand-placement guards on between-volume works:** `/works/:slug` on a between-volume work must NOT badge its chapters `"Found by its name"`, must still allow `PUT /api/library/chapters/{sha256}/placement` and chapter-copy `pick`, and must exclude between-volume works (even with `volume_hand` edited) from `target_volumes` and `validate_target_volume`. *(Task 5)*
5. **Unanchored copy-link guardrails:** Merging anchorless directories via `same_number` copy links must never pull chapters out of or push chapters into an admin-held entry (`series_id_hand IS NOT NULL`), must respect `held_by_rule` conflicts (2+ distinct rule-held series skip merge) and two-volume-series majority/tie rules, and must preserve each directory's own reaching library set (O837). *(Task 2)*

---

## File Structure

- **Schema & chapter-entry helpers (`Task 1`):**
  - Create: `crates/taiyaku-library/src/schema/052_between_volume_works.sql`
  - Modify: `crates/taiyaku-library/src/schema.rs`, `crates/taiyaku-library/src/schema/tests.rs`, `crates/taiyaku-library/src/chapter_entry.rs`, `crates/taiyaku-library/src/chapter_entry/tests.rs`
- **§5 Unanchored copy-series merge (`Task 2`):**
  - Modify: `crates/taiyaku-library/src/derive/placement.rs`, `crates/taiyaku-library/src/derive/placement/tests.rs`
- **§6 Between-volume derive, identity, slugs, and reading state (`Task 3`):**
  - Create: `crates/taiyaku-library/src/derive/between_tests.rs`
  - Modify: `crates/taiyaku-library/src/derive.rs`, `crates/taiyaku-library/src/derive/placement.rs`, `crates/taiyaku-library/src/derive/fill.rs`, `crates/taiyaku-library/src/import.rs`, `crates/taiyaku-library/src/derive/tests.rs`
- **Browse order, cover fallback, and Continue (`Task 4`):**
  - Modify: `crates/taiyaku-library/src/browse.rs`, `crates/taiyaku-library/src/next_volume.rs`, `crates/taiyaku-library/src/browse/tests.rs`, `crates/taiyaku-library/src/next_volume/tests.rs`
- **Curation guards, API, CLI, and Web report (`Task 5`):**
  - Modify: `crates/taiyaku-library/src/copies.rs`, `crates/taiyaku-library/src/copies/tests.rs`, `crates/taiyaku-serve/src/curation.rs`, `crates/taiyaku-serve/src/curation/tests.rs`, `crates/taiyaku-serve/src/library_api.rs`, `crates/taiyaku-serve/src/library_api/tests.rs`, `crates/taiyaku-serve/src/config_api.rs`, `crates/taiyaku-serve/src/config_api/tests.rs`, `crates/taiyaku-cli/src/library.rs`, `crates/taiyaku-cli/src/library/tests.rs`, `web/src/config.ts`, `web/src/ScanReport.tsx`, `web/src/workCuration.ts`, `web/tests/ScanReport.test.tsx`, `web/tests/support/derive.ts`, `web/tests/RemoveRoot.test.tsx`, `web/tests/RootRow.test.tsx`, `web/tests/RuleEditor.test.tsx`, `web/tests/Config.browser.test.tsx`, `web/tests/workCuration.test.ts`
- **Type-to-filter target volume combobox (`Task 6`, requested by owner):**
  - Modify: `web/src/workCuration.ts`, `web/src/WorkCuration.tsx`, `web/src/styles/library.css`, `web/tests/workCuration.test.ts`, `web/tests/WorkCuration.test.tsx`, `web/tests/WorkCuration.browser.test.tsx`
- **Live verification & close-out (`Task 7`):**
  - Modify: `docs/status.md`, `docs/notes.md`, `docs/guide/libraries.md` (if needed)
  - Evidence (out of repo): `~/.local/state/agents/taiyaku/content-matching-5e/evidence/5e-3b/live-verification.md`

---

### Task 1: Migration `052_between_volume_works.sql` and `chapter_entry` helpers

**Files:**
- Create: `crates/taiyaku-library/src/schema/052_between_volume_works.sql`
- Modify: `crates/taiyaku-library/src/schema.rs:32,55-112`
- Modify: `crates/taiyaku-library/src/schema/tests.rs:6390-6480`
- Modify: `crates/taiyaku-library/src/chapter_entry.rs:69-118`
- Modify: `crates/taiyaku-library/src/chapter_entry/tests.rs`

**Interfaces:**
- Consumes: `chapter_entry::Place`, `schema::MIGRATIONS`.
- Produces:
  - `schema::SCHEMA_VERSION: u32 = 52` with columns on `work`:
    - `between_volume REAL`
    - `between_side INTEGER CHECK (between_side IN (-1, 1))`
    - `between_order REAL`
    - `between_extra INTEGER NOT NULL DEFAULT 0`
    - `between_end REAL`
    - Partial index `work_between_address ON work (series_id, between_order, between_extra, between_end, entry_libraries) WHERE between_volume IS NOT NULL`
  - `pub(crate) fn place_position(place: &Place) -> Option<(f64, u8)>` in `chapter_entry.rs` (`Numbered { number, extra } => Some((number, u8::from(extra)))`, `Range { first, .. } => Some((first, 2))`, `Numberless => None`).
  - `pub(crate) fn between_title(place: &Place) -> Option<String>` in `chapter_entry.rs` (`Numbered { number, extra: true } => Some(format!("Extra {number}"))`, `Range { first, last } => Some(format!("Chapters {first}–{last}"))`, otherwise `None`).

- [ ] **Step 1: Write failing schema and `chapter_entry` tests**
  In `crates/taiyaku-library/src/schema/tests.rs`:
  - `migration_52_adds_between_volume_columns_and_address_index`: migrate a connection to v51 (`migrate_with(&conn, &MIGRATIONS[..51])`), insert an existing `work` row, run `migrate_with(&conn, &MIGRATIONS[..52])`, and assert:
    - `version(&conn) == Ok(52)`.
    - `columns_of(&conn, "work")` includes `between_volume`, `between_side`, `between_order`, `between_extra`, `between_end`.
    - The pre-existing work row survives with `(None, None, None, 0, None)`.
    - Updating `between_side` to `-1`, `1`, and `NULL` succeeds; updating `between_side` to `0` or `2` fails with a CHECK constraint error.
    - `sqlite_master` contains index `work_between_address` on table `work`.
  In `crates/taiyaku-library/src/chapter_entry/tests.rs`:
  - `place_position_orders_plain_before_extra_before_range_at_equal_number`: asserts `place_position(&Place::Numbered { number: 65.0, extra: false }) == Some((65.0, 0))`, `place_position(&Place::Numbered { number: 65.0, extra: true }) == Some((65.0, 1))`, `place_position(&Place::Range { first: 65.0, last: 70.0 }) == Some((65.0, 2))`, and `place_position(&Place::Numberless) == None`.
  - `between_title_formats_extras_and_ranges_and_rejects_plain_or_numberless`: asserts `between_title(&Place::Numbered { number: 100.5, extra: true }) == Some("Extra 100.5".into())`, `between_title(&Place::Numbered { number: 65.0, extra: true }) == Some("Extra 65".into())`, `between_title(&Place::Range { first: 182.0, last: 228.0 }) == Some("Chapters 182–228".into())`, `between_title(&Place::Numbered { number: 65.0, extra: false }) == None`, and `between_title(&Place::Numberless) == None`.

- [ ] **Step 2: Run tests to verify they fail**
  Run: `cargo test -p taiyaku-library migration_52 place_position_orders between_title_formats`
  Expected: FAIL (compile error on missing `MIGRATIONS[..52]` / `place_position` / `between_title`).

- [ ] **Step 3: Implement migration `052_between_volume_works.sql`, register in `schema.rs`, and add `chapter_entry` helpers**
  - Create `crates/taiyaku-library/src/schema/052_between_volume_works.sql` with the five `ALTER TABLE work ADD COLUMN` statements and `CREATE INDEX work_between_address`.
  - Bump `SCHEMA_VERSION` to `52` and append `Migration::Sql(include_str!("schema/052_between_volume_works.sql"))` to `MIGRATIONS` in `crates/taiyaku-library/src/schema.rs`.
  - Promote `position` in `crates/taiyaku-library/src/chapter_entry.rs` to `pub(crate) fn place_position` (reused by `place_order`) and add `pub(crate) fn between_title`.

- [ ] **Step 4: Hand-mutate and verify tests pass**
  - Temporarily relax the `CHECK` constraint or flip `extra` rank in `place_position` to confirm the new tests catch the defect, then restore.
  - Run: `cargo test -p taiyaku-library schema::tests chapter_entry::tests`
  - Expected: PASS.

- [ ] **Step 5: Commit**
  ```bash
  git add crates/taiyaku-library/src/schema/052_between_volume_works.sql \
          crates/taiyaku-library/src/schema.rs \
          crates/taiyaku-library/src/schema/tests.rs \
          crates/taiyaku-library/src/chapter_entry.rs \
          crates/taiyaku-library/src/chapter_entry/tests.rs
  git commit -m "Add migration 052 for between-volume works and chapter place helpers"
  ```

---

### Task 2: §5 Unanchored `same_number` copy links merging two series

**Files:**
- Modify: `crates/taiyaku-library/src/derive/placement.rs:185-320`
- Test: `crates/taiyaku-library/src/derive/placement/tests.rs`

**Interfaces:**
- Consumes: `chapter_copy_sets`, `joins::origin`, `joins::leads`, `stands_in`, `kept_by_hand`, `Hands`, `chapter_entry_key`, `reaching_of`, `move_into`.
- Produces in `crates/taiyaku-library/src/derive/placement.rs`:
  - `fn held_entry_addresses(conn: &Connection) -> Result<HashSet<(String, Option<String>)>, String>` (extracted from `follow_directories` and shared with `merge_unanchored_copy_series`).
  - `fn merge_unanchored_copy_series(conn: &Connection, groups: &mut BTreeMap<GroupKey, Group>, sets: &HashMap<&str, usize>, setup: &Setup, hands: &Hands) -> Result<(), String>` called in `place_chapters` immediately after `follow_directories` and before `pick_chapter_copies`.

**Algorithm (`merge_unanchored_copy_series`):**
1. Collect `volume_bearing: HashSet<String>`: for every group in `groups` with `!group.entry && group.volume.is_some()`, insert `stands_in(key, group, hands)`.
2. Walk every loose chapter currently in `groups` (`group.entry`):
   - Origin node key: `Origin = (i64, String, Option<String>)` = `(chapter.root_id, parent_of(&chapter.rel_path), entry.0.clone())` (exact `joins::origin` tuple, owned).
   - Skip `kept_by_hand(group, hands)` entries from moving; record per-origin metadata: `series: Option<String>`, `loose_count: usize`, `has_rule_hold: bool` (any chapter in that origin with `chapter.held_by_rule`), and `set_members: Vec<(usize, String)>` (`(copy_set_id, sha256)` for chapters whose `sha256` is in `sets` — exclude chapters in `kept_by_hand` entries from acting as magnets so an admin-held entry never pulls another series into itself).
3. Build an undirected origin adjacency graph: whenever two distinct origins share a `copy_set_id`, add an edge between them and record that each chapter in that shared `copy_set_id` is cross-origin linked.
4. For each connected component of origins (`component.len() >= 2` and holding `>= 2` distinct `Some(series)`):
   - Collect distinct `vol_series` among component origins whose `series` is in `volume_bearing`:
     - If `vol_series.len() == 1`: `winner = vol_series[0]`.
     - If `vol_series.len() >= 2`: tally cross-origin linked chapters per `series` in `vol_series`; apply strict-majority rule (matching `joins::leads`: unique highest count wins; tie skips the component).
   - Else (`vol_series.is_empty()`):
     - Collect distinct `rule_series` among component origins with `has_rule_hold`:
       - If `rule_series.len() == 1`: `winner = rule_series[0]`.
       - If `rule_series.len() >= 2`: skip the component.
     - Else (`rule_series.is_empty()`): sum `loose_count` per `series` across component origins; pick highest count, breaking ties by lexicographically smallest `series` (`a.cmp(b)`).
   - Queue every unheld loose chapter (`!kept_by_hand(group, hands) && !chapter.held_by_rule && !hands.series.contains_key(&chapter.sha256)`) in non-winning origins of the component to move to `chapter_entry_key(winner, reaching_of(&setup.reaching, chapter.root_id).to_vec())`.
5. If any moves are queued, load `held_addresses = held_entry_addresses(conn)?` once, and execute each move, skipping any destination where `held_addresses.contains(&(winner, address))` or `groups.get(&at).is_some_and(|g| kept_by_hand(g, hands))`, creating the destination `Group` if absent and calling `move_into`.

- [ ] **Step 1: Write failing tests in `crates/taiyaku-library/src/derive/placement/tests.rs`**
  - `unanchored_copy_link_merges_two_series_into_larger_loose_count_and_folds_copy`: Dir A (`Series Alpha`, 3 chapters `c001..c003`) and Dir B (`Series Beta`, 1 chapter `c001` linked to A's `c001` via `Kind::SameNumber` at `>= COPY_BAR`, no volumes). Assert all chapters land in `Series Alpha`'s chapter entry and `c001` folds into 1 shown member + 1 spare; `chapters_in_entries` stays accurate; second derive writes nothing.
  - `unanchored_copy_link_tie_breaks_lexicographically_by_series_name`: Dir A (`Zeta Series`, 2 chapters) and Dir B (`Alpha Series`, 2 chapters) linked by `c001` copy. Assert `Alpha Series` wins deterministically.
  - `unanchored_copy_link_prefers_single_volume_bearing_series_over_larger_loose_count`: `Small Vol Series` has Vol 1 + 1 loose chapter `c050`, while `Big Loose Series` has 5 loose chapters `c050..c054` linked on `c050`. Assert `Big Loose Series` merges into `Small Vol Series`.
  - `unanchored_copy_link_two_volume_bearing_series_uses_strict_majority_and_skips_tie`: Two volume-bearing series linked through anchorless copy component: (a) 2 linked chapters on Series A vs 1 on Series B merges into Series A; (b) 1 vs 1 tie moves nothing.
  - `unanchored_copy_link_respects_rule_hold_and_skips_conflicting_rule_holds`: (a) Unique `held_by_rule` series wins even with fewer loose chapters; (b) two origins carrying different `held_by_rule` series skip the merge.
  - `unanchored_copy_link_refuses_admin_held_source_and_destination_entries`: (a) Chapters in a `series_id_hand` entry never move; (b) unheld chapters refuse to move into a destination chapter entry with `series_id_hand IS NOT NULL`.
  - `unanchored_copy_link_preserves_reaching_library_sets_per_directory`: Two directories in different library sets (Lib 1 vs Lib 1+2) sharing a matching-on library merge into the same winning series while landing in their respective `entry_libraries` entries (`"1"` vs `"1,2"`).

- [ ] **Step 2: Run tests to verify they fail**
  Run: `cargo test -p taiyaku-library unanchored_copy_link_`
  Expected: FAIL (series remain separate).

- [ ] **Step 3: Implement `held_entry_addresses` and `merge_unanchored_copy_series` in `crates/taiyaku-library/src/derive/placement.rs`**
  Wire `merge_unanchored_copy_series` between `follow_directories` and `pick_chapter_copies` in `place_chapters`.

- [ ] **Step 4: Hand-mutate and verify tests pass**
  - Temporarily invert the tie-breaker or remove the admin-held entry check to verify the tests fail, then restore.
  - Run: `cargo test -p taiyaku-library derive::placement::tests`
  - Expected: PASS.

- [ ] **Step 5: Commit**
  ```bash
  git add crates/taiyaku-library/src/derive/placement.rs \
          crates/taiyaku-library/src/derive/placement/tests.rs
  git commit -m "Merge unanchored series linked by same-number chapter copies"
  ```

---

### Task 3: §6 Between-volume works in `derive`, identity (`held_work`), slugs, and reading state

**Files:**
- Create: `crates/taiyaku-library/src/derive/between_tests.rs`
- Modify: `crates/taiyaku-library/src/derive.rs` (`DeriveReport`, `Alone`, `Group`, `Placed`, `unchanged`, `write_work`, `held_work`, `renumbered_epub`, `waits_for`, `title_of`)
- Modify: `crates/taiyaku-library/src/derive/placement.rs` (`split_between_volumes`, called after `place_spare_chapters`)
- Modify: `crates/taiyaku-library/src/derive/fill.rs:300-355`
- Modify: `crates/taiyaku-library/src/import.rs:625-758`
- Modify: `crates/taiyaku-library/src/derive/tests.rs` (declare `mod between_tests;` and update `DeriveReport` destructuring/fixtures if any)

**Interfaces:**
- Consumes: `chapter_entry::{place_position, between_title, address, Place}`, migration `052` columns on `work`.
- Produces:
  - In `crates/taiyaku-library/src/derive.rs`:
    - `DeriveReport::between_volumes: usize` (counts each primary moved out of a chapter entry into a between-volume work, decrementing `chapters_in_entries` 1-for-1).
    - `struct Between { volume: f64, side: i8, order: f64, extra: bool, end: Option<f64> }` on `Group::between: Option<Between>`.
    - `Alone::Between { order: u64, extra: bool, end: Option<u64>, libraries: Vec<i64> }` (with `canonical_bits(f64)` normalizing `-0.0` → `0.0`), `fn between_key(...) -> GroupKey`, `fn is_between(&GroupKey) -> bool`.
    - `Placed::betweens: BTreeMap<(String, u64, bool, Option<u64>, Option<String>), GroupKey>` + `between_at` + `left_to_its_between_address`.
    - `held_work`: between-volume address lookup `WHERE series_id IS ?1 AND between_volume IS NOT NULL AND between_order IS ?2 AND between_extra = ?3 AND between_end IS ?4 AND entry_libraries IS ?5`, plus `AND (?6 OR work.between_volume IS NULL)` on both path-fallback queries (and `AND between_volume IS NULL` on volume probe and `renumbered_epub`).
    - `unchanged`: selects & compares `between_volume, between_side, between_order, between_extra, between_end` and checks `title_derived` when `group.between.is_some()`.
    - `write_work`: writes `between_volume`, `between_side`, `between_order`, `between_extra`, `between_end`, triggers `retitled` when `group.between.is_some()`, and retitles in `UPDATE work` if a row stops being a between-volume work (`between_volume IS NOT NULL AND ?between_volume IS NULL`).
    - `title_of`: for `group.between`, returns `chapter_entry::between_title(...)` (`Extra {number}` or `Chapters {first}–{last}`).
  - In `crates/taiyaku-library/src/import.rs`:
    - `mint_slug_with_end` takes `between: &str` (`"between_volume IS NOT NULL"` in `mint_slug`, `"0"` in `mint_slug_before_ranges`); `slug_base` adds `between: bool` and emits `slug_token(&format!("{series} {title}"))` for `(Some(series), None)` when `between && !slug_token(series).is_empty()`.
  - In `crates/taiyaku-library/src/derive/placement.rs`:
    - `fn split_between_volumes(groups: &mut BTreeMap<GroupKey, Group>, setup: &Setup, hands: &Hands, report: &mut DeriveReport)` called right after `place_spare_chapters`.
  - In `crates/taiyaku-library/src/derive/fill.rs`:
    - `early_writes` skips any `group` with `group.between.is_some()` when `waiting.keys` contains its series' chapter entry key (so unhashed sibling chapters cannot cause premature between-volume emission in `Mode::Early`).

**Algorithm (`split_between_volumes`):**
1. Build sibling pool `pool: HashMap<(i64, String, String), BTreeMap<(u64, u8), SiblingStatus>>` keyed by `(root_id, parent_of(&rel_path), current_series)` where `current_series = stands_in(key, group, hands)`:
   - Walk every shown `Candidate` AND every `spare.candidate` in `candidate.spares` across all groups in `groups`.
   - Resolve `place = candidate.place.or_else(|| candidate.chapter.map(|n| Place::Numbered { number: n, extra: n.fract() != 0.0 }))`. Skip non-chapters (`None`) and `Place::Numberless`.
   - Exclude unplaced eligible extras/ranges: if `group.entry` and `matches!(place, Place::Numbered { extra: true, .. } | Place::Range { .. })`, skip.
   - Determine status: if `!group.entry && group.between.is_none() && group.through.is_none()`, and `effective_volume(group, hands)` is `Some(v)`, status is `SiblingStatus::Volume(v)`; else `SiblingStatus::NotSingleVolume`.
   - Collapse mixed-status siblings at the same `(canonical_bits(pos.0), pos.1)`: `Volume(v)` beats `NotSingleVolume`, and `Volume(v1)` vs `Volume(v2)` keeps `v1.max(v2)` (`total_cmp`).
2. For each origin, sort its collapsed `(f64, u8, SiblingStatus)` entries by `(num.total_cmp, rank.cmp)`. Helper `anchor_for(origin, extra_pos) -> Option<(f64, i8)>`:
   - Find last entry with `(num, rank) < extra_pos`: if `Volume(v)` → `Some((v, 1))`, else `None`.
   - If none `< extra_pos`, find first entry with `(num, rank) > extra_pos`: if `Volume(v)` → `Some((v, -1))`, else `None`.
3. Collect eligible moves from every `group.entry`:
   - For each `(edition_key, chapters)` and each `chapter` whose `chapter.place` is `Some(place @ (Place::Numbered { extra: true, .. } | Place::Range { .. }))`:
     - Compute `extra_pos = place_position(&place)`.
     - Check `anchor_for(shown_origin, extra_pos)`; if `None`, check each `spare.candidate` in `chapter.spares` in its own origin and pick the deterministic earliest `(v, side)` by `v.total_cmp(&v2).then(side.cmp(&side2))`.
     - If `Some((between_volume, between_side))`, queue move of `(entry_key, edition_key, sha256, root_id, place, between_volume, between_side)`.
4. Execute moves:
   - Destination key: `between_key(series, order, extra, end, reaching_of(&setup.reaching, root_id).to_vec())`, `entry_address = (!libraries.is_empty()).then(|| chapter_entry::address(libraries))`.
   - Insert or merge into `groups`: if a second edition of the same `(series, place, libraries)` resolves to a different `(between_volume, between_side)`, update `dest.between` to keep the deterministic earliest `(volume, side)`.
   - Call `move_into(groups, &sha256, &entry_key, &dest_key, &edition_key)` (which carries all `copies` and `spares` together), decrement `report.chapters_in_entries` by 1, increment `report.between_volumes` by 1.

- [ ] **Step 1: Write failing tests in `crates/taiyaku-library/src/derive/between_tests.rs`**
  - `extra_after_volume_becomes_standalone_between_volume_work`: Vol 14 holds `c100` (anchored), directory has unmatched `c100.5` → `Extra 100.5` work (`volume: None`, `chapter_entry: false`, `between_volume: Some(14.0)`, `between_side: Some(1)`, `between_order: Some(100.5)`, `between_extra: true`, `between_end: None`), slug `series-extra-100-5`, `report.between_volumes == 1`, `report.chapters_in_entries` decremented by 1; second derive writes nothing (`unchanged`).
  - `extra_before_first_volume_anchors_with_negative_side`: `c000.1` with `c001` in Vol 1 and no sibling below → `between_volume: Some(1.0)`, `between_side: Some(-1)`, `between_order: Some(0.1)`.
  - `same_number_extra_and_consecutive_unmatched_extras_anchor_after_sibling`: (a) `c065` in Vol 7 + unmatched `c065_extra` → `c065_extra` anchors after Vol 7 (`side = 1`); (b) `c100` in Vol 14 + unmatched `c100.2` and `c100.5` → both anchor after Vol 14 (neither blocks the other).
  - `chapter_range_anchors_by_first_number_and_stays_in_entry_when_no_volume_siblings`: (a) `c181` in Vol 20 + unmatched `c182-228` → `Chapters 182–228` with `between_volume: Some(20.0)`, `between_side: Some(1)`, `between_order: Some(182.0)`, `between_extra: false`, `between_end: Some(228.0)`; (b) One Piece Cover Stories shape (`c182-228` in a directory with no chapters in any volume) stays in chapter entry (`between_volumes == 0`).
  - `numberless_chapter_and_entry_anchored_extra_stay_in_chapter_entry`: (a) `Place::Numberless` stays at end of chapter entry; (b) extra whose nearest sibling below sits in the chapter entry (or in a range book `v01-03`) stays in the chapter entry.
  - `sibling_pool_respects_directory_isolation_titletree_title_pooling_and_mixed_copies`: (a) Two separate directories for the same series do not cross-anchor each other's extras; (b) two translator prefixes inside one Titletree `mangas/Source/Title/` directory share one pool; (c) mixed-status sibling copies (one copy of `c100` in Vol 14, one unlinked copy in entry, or sibling filed as spare in Vol 14) still treat `c100` as volume-placed.
  - `folded_extra_copy_set_moves_together_and_cross_edition_picks_earliest_anchor`: (a) Two linked copies of `c100.5` under one edition key fold into shown + spare and move together as one between-volume work; (b) two editions (`en` after v14, `jp` after v15) of `c100.5` merge into one `Alone::Between` work at `(14.0, +1)`.
  - `matching_off_join_by_name_siblings_anchor_between_volume_extras`: With matching off, `v01 c001.cbz` joins Vol 1 by name and `c001.5.cbz` in the same directory becomes `Extra 1.5` after Vol 1.
  - `between_volume_work_keeps_row_id_and_reading_state_across_shift_and_volume_arrival`: (a) Reader position + note on `Extra 100.5` survive when `Extra 100.5` shifts from after-v14 to after-v15 (same `work.id`, same `slug`, real member `content_key`); (b) reader position + note follow when `Extra 100.5` moves entry → between-volume → volume (via `Put in a volume` or page anchor) → back to entry, and `read_through_volumes` marks `Extra 100.5` read when a reader had already read past it in the entry.

- [ ] **Step 2: Run tests to verify they fail**
  Run: `cargo test -p taiyaku-library derive::tests::between_tests`
  Expected: FAIL (compile error on missing `between_volumes` / `Alone::Between`).

- [ ] **Step 3: Implement §6 between-volume works across `derive.rs`, `derive/placement.rs`, `derive/fill.rs`, and `import.rs`**
  - Update `DeriveReport`, `Alone`, `Group`, `Placed`, `held_work`, `renumbered_epub`, `unchanged`, `write_work`, `waits_for`, `title_of` in `derive.rs`.
  - Implement `split_between_volumes` in `derive/placement.rs`.
  - Update `early_writes` in `derive/fill.rs`.
  - Update `mint_slug` / `mint_slug_before_ranges` / `mint_slug_with_end` / `slug_base` in `import.rs`.
  - Add `between_volumes: _,` to `crates/taiyaku-serve/src/config_api.rs`'s exhaustive `DeriveReport` destructure (replaced with full JSON output in Task 5) so `cargo check --workspace` stays green on every commit.

- [ ] **Step 4: Hand-mutate and verify tests pass**
  - Temporarily swap `between_side = -1` / `1`, or include unplaced extras in the sibling pool, or omit `between_volume` from `unchanged`, watch the corresponding test fail, then restore.
  - Run: `cargo test -p taiyaku-library derive::`
  - Expected: PASS.

- [ ] **Step 5: Commit**
  ```bash
  git add crates/taiyaku-library/src/derive.rs \
          crates/taiyaku-library/src/derive/placement.rs \
          crates/taiyaku-library/src/derive/fill.rs \
          crates/taiyaku-library/src/import.rs \
          crates/taiyaku-library/src/derive/tests.rs \
          crates/taiyaku-library/src/derive/between_tests.rs
  git commit -m "List unplaced extras and chapter ranges between volumes in derive"
  ```

---

### Task 4: `SERIES_ORDER`, cover fallback (`cover_edition`), and Continue (`next_volume.rs`)

**Files:**
- Modify: `crates/taiyaku-library/src/browse.rs:731-759,1832-1833`
- Modify: `crates/taiyaku-library/src/next_volume.rs:82-284`
- Test: `crates/taiyaku-library/src/browse/tests.rs`
- Test: `crates/taiyaku-library/src/next_volume/tests.rs`

**Interfaces:**
- Consumes: migration `052` columns on `work` (`between_volume`, `between_side`, `between_order`, `between_extra`, `between_end`).
- Produces:
  - `browse::SERIES_ORDER`:
    ```sql
    w.chapter_entry,
    COALESCE(w.volume, w.between_volume),
    COALESCE(w.between_side, 0),
    w.between_order,
    w.between_extra,
    w.between_end,
    w.volume_end IS NOT NULL,
    w.volume_end,
    w.id
    ```
  - `browse::cover_edition`: inserts `(w.chapter_entry = 1 OR w.between_volume IS NOT NULL)` before `{SERIES_ORDER}` in `ORDER BY`.
  - `next_volume.rs`: internal `SeriesPos` tuple matching `SERIES_ORDER`:
    - Regular volume `(v, volume_end)`: start position `(v, 0, None, false, None)` and furthest/end position `(volume_end.unwrap_or(v), 0, None, false, None)`.
    - Between-volume work `(bv, bs, bo, be, bend)`: position `(bv, bs, bo, be, bend)`.
    - `waiting_series` selects `w.between_volume, w.between_side, w.between_order, w.between_extra, w.between_end` and tracks `furthest: Option<(i64, SeriesPos)>` over every non-entry work with `volume.is_some() || between_volume.is_some()` (`>=` over `SERIES_ORDER` rows).
    - `first_above` widens `WHERE` to `(w.chapter_entry = 1 OR w.volume IS NOT NULL OR w.between_volume IS NOT NULL)` and qualifies a non-entry row when its start `SeriesPos > at.furthest` (strictly greater, using `total_cmp` on `f64` fields and `None < Some` matching SQLite NULL-first ordering).

- [ ] **Step 1: Write failing tests in `browse/tests.rs` and `next_volume/tests.rs`**
  In `crates/taiyaku-library/src/browse/tests.rs`:
  - `one_series_orders_between_volume_extras_and_ranges_around_real_half_volumes`: Plant in one series: before-v1 `Extra 0.1`, `Vol 1`, after-v1 `Extra 7.5`, after-v1 `Chapters 8–10`, `Vol 1.5` (real half-volume), `Vol 2`, and `Chapter entry`. Assert `one_series` returns them in exact order `[Extra 0.1, Vol 1, Extra 7.5, Chapters 8–10, Vol 1.5, Vol 2, Chapter entry]`.
  - `series_cover_never_picks_before_v1_or_between_volume_extra_while_volume_can`: Series with before-v1 `Extra 0.1` (`between_side = -1`) and `Vol 1`: assert `series` card cover is `Vol 1`'s edition (not `Extra 0.1`), and when `Vol 1` is missing/hidden from grant, `Extra 0.1` falls back as cover.
  In `crates/taiyaku-library/src/next_volume/tests.rs`:
  - `continue_advances_volume_to_between_volume_extra_to_next_volume_to_entry`: Finish `v14` → offers `Extra 100.5` (after v14); finish `Extra 100.5` → offers `v15`; finish `v15` → offers `Chapter entry`.
  - `continue_advances_from_before_v1_extra_to_second_before_v1_extra_and_v1`: Finish `Extra 0.1` (before v1) → offers `Extra 0.2` (before v1); finish `Extra 0.2` → offers `v1`.
  - `continue_range_volume_skips_interior_extras_and_offers_extra_after_range_end`: Finish `v01–03` → skips after-v1 and after-v2 extras, offers after-v3 extra (`between_volume = 3, between_side = 1`), then `v4`.
  - `continue_ignores_between_volume_extra_before_furthest_read`: Finish `v2` with unread `Extra 0.1` (before v1) and unread `Extra 7.5` (after v1) → does not regress to either; offers `v3`.

- [ ] **Step 2: Run tests to verify they fail**
  Run: `cargo test -p taiyaku-library one_series_orders_between series_cover_never_picks_before_v1 continue_advances_volume_to_between continue_advances_from_before_v1 continue_range_volume_skips_interior continue_ignores_between_volume`
  Expected: FAIL.

- [ ] **Step 3: Implement `SERIES_ORDER`, `cover_edition`, and `next_volume.rs` changes**
  - Update `SERIES_ORDER` and `cover_edition` in `crates/taiyaku-library/src/browse.rs`.
  - Implement `SeriesPos` and update `waiting_series` and `first_above` in `crates/taiyaku-library/src/next_volume.rs`.

- [ ] **Step 4: Hand-mutate and verify tests pass**
  - Temporarily drop `(w.chapter_entry = 1 OR w.between_volume IS NOT NULL)` from `cover_edition` or drop `between_side` from `SeriesPos` to verify tests catch each defect, then restore.
  - Run: `cargo test -p taiyaku-library browse::tests next_volume::tests`
  - Expected: PASS.

- [ ] **Step 5: Commit**
  ```bash
  git add crates/taiyaku-library/src/browse.rs \
          crates/taiyaku-library/src/next_volume.rs \
          crates/taiyaku-library/src/browse/tests.rs \
          crates/taiyaku-library/src/next_volume/tests.rs
  git commit -m "Order between-volume works in series listings, cover fallback, and Continue"
  ```

---

### Task 5: Curation guards, `/curation` `between_*` fields, and `between_volumes` report count across Server, CLI, and Web

**Files:**
- Modify: `crates/taiyaku-library/src/copies.rs:1135-1180,1275-1310,1449-1472,1550-1806`
- Modify: `crates/taiyaku-library/src/copies/tests.rs`
- Modify: `crates/taiyaku-serve/src/curation.rs:1181-1265`
- Modify: `crates/taiyaku-serve/src/curation/tests.rs`
- Modify: `crates/taiyaku-serve/src/library_api.rs:553-651`
- Modify: `crates/taiyaku-serve/src/library_api/tests.rs`
- Modify: `crates/taiyaku-serve/src/config_api.rs:1549-1669`
- Modify: `crates/taiyaku-serve/src/config_api/tests.rs:2660-2728`
- Modify: `crates/taiyaku-cli/src/library.rs:930-1015`
- Modify: `crates/taiyaku-cli/src/library/tests.rs:1872-1912`
- Modify: `web/src/config.ts:277-310`, `web/src/ScanReport.tsx:430-455`, `web/src/workCuration.ts:144-160`
- Modify: `web/tests/ScanReport.test.tsx`, `web/tests/support/derive.ts`, `web/tests/RemoveRoot.test.tsx`, `web/tests/RootRow.test.tsx`, `web/tests/RuleEditor.test.tsx`, `web/tests/Config.browser.test.tsx`, `web/tests/workCuration.test.ts`

**Interfaces:**
- Consumes: `DeriveReport::between_volumes` (Task 3), migration `052` columns (Task 1).
- Produces:
  - `copies::WorkCuration` adds `pub between_volume: Option<f64>`, `pub between_side: Option<i8>`, `pub between_order: Option<f64>`, `pub between_extra: bool`, `pub between_end: Option<f64>` (serialized in `library_api::work_curation_json` and typed on `WorkCuration` in `web/src/workCuration.ts`).
  - `copies::resolve_chapter_placement`: returns `None` when `chapter_entry || between_volume.is_some()` (never falsely badging a between-volume work's chapter as `"Found by its name"`).
  - `copies::is_chapter_behind_volume`: returns `Ok(false)` when `snapshot.chapter_entry || snapshot.between_volume.is_some()`.
  - `copies::target_volumes` and `curation::validate_target_volume`: add `AND w.between_volume IS NULL` so an admin-edited `volume_hand` on a between-volume work never turns it into a `Put in a volume` target.
  - `curation::known_chapter`: accepts `OR w.between_volume IS NOT NULL` alongside `m.copy_chapter = 1 OR w.chapter_entry = 1`.
  - `config_api::derive_report_json`: includes `"between_volumes": between_volumes`.
  - `taiyaku-cli` `derive_summary`: prints `"{between_volumes} between-volume"` (or matching phrasing alongside `chapters_by_hand`) when `between_volumes > 0`.
  - `web/src/ScanReport.tsx`: `<Count field="between_volumes" label="Extras and ranges listed between volumes" n={derive.between_volumes} />` right below `chapters_in_entries` (or alongside the chapter counts).

- [ ] **Step 1: Write failing Rust and web tests**
  - `crates/taiyaku-library/src/copies/tests.rs`:
    - `curation_of_between_volume_work_omits_name_placement_and_excludes_from_target_volumes`: Between-volume work (even with `volume_hand = 14.0` set) returns `placement == None` on its chapter(s), exposes `between_volume == Some(14.0)` and `between_side == Some(1)`, allows chapter-copy `can_pick` on spares, and is absent from `target_volumes`.
  - `crates/taiyaku-serve/src/curation/tests.rs`:
    - `put_chapter_placement_accepts_between_volume_chapter_and_rejects_between_volume_target`: `PUT /api/library/chapters/{sha256}/placement` succeeds when `{sha256}` is in a between-volume work and targets a regular volume, and returns `404`/`409` when targeting a between-volume work (even with `volume_hand` set).
  - `crates/taiyaku-serve/src/library_api/tests.rs`:
    - `work_curation_emits_between_volume_fields_and_null_placement`: asserts `GET /api/library/works/{slug}/curation` includes `between_volume`, `between_side`, `between_order`, `between_extra`, `between_end` and `placement: null`.
  - `crates/taiyaku-serve/src/config_api/tests.rs` & `crates/taiyaku-cli/src/library/tests.rs`:
    - Assert `between_volumes` is serialized in `derive_report_json` and reported by `derive_summary` when non-zero (and omitted when zero).
  - `web/tests/ScanReport.test.tsx`:
    - Add `between_volumes` to fixture, update `[data-field]` count `68 -> 69`, assert label `"Extras and ranges listed between volumes"` appears in the chapter rows block.

- [ ] **Step 2: Run tests to verify they fail**
  Run:
  - `cargo test -p taiyaku-library copies::tests::curation_of_between`
  - `cargo test -p taiyaku-serve curation::tests::put_chapter_placement_accepts_between library_api::tests::work_curation_emits_between config_api::tests`
  - `cargo test -p taiyaku-cli library::tests`
  - `pnpm -C web test:jsdom -- tests/ScanReport.test.tsx`
  Expected: FAIL.

- [ ] **Step 3: Implement guards, JSON fields, CLI summary, and Web report**
  - Update `copies.rs`, `curation.rs`, `library_api.rs`, `config_api.rs`, `taiyaku-cli/src/library.rs`.
  - Update `web/src/config.ts`, `web/src/ScanReport.tsx`, `web/src/workCuration.ts`, and all 6 web test fixtures (`ScanReport.test.tsx`, `support/derive.ts`, `RemoveRoot.test.tsx`, `RootRow.test.tsx`, `RuleEditor.test.tsx`, `Config.browser.test.tsx`, `workCuration.test.ts`).

- [ ] **Step 4: Hand-mutate and verify tests pass**
  - Temporarily remove `|| between_volume.is_some()` from `resolve_chapter_placement` and `AND w.between_volume IS NULL` from `validate_target_volume`, watch the new tests fail, then restore.
  - Run: `cargo test --workspace` and `pnpm -C web test:coverage` (logging to scratch).
  - Expected: PASS.

- [ ] **Step 5: Commit**
  ```bash
  git add crates/taiyaku-library/src/copies.rs \
          crates/taiyaku-library/src/copies/tests.rs \
          crates/taiyaku-serve/src/curation.rs \
          crates/taiyaku-serve/src/curation/tests.rs \
          crates/taiyaku-serve/src/library_api.rs \
          crates/taiyaku-serve/src/library_api/tests.rs \
          crates/taiyaku-serve/src/config_api.rs \
          crates/taiyaku-serve/src/config_api/tests.rs \
          crates/taiyaku-cli/src/library.rs \
          crates/taiyaku-cli/src/library/tests.rs \
          web/src/config.ts web/src/ScanReport.tsx web/src/workCuration.ts \
          web/tests/ScanReport.test.tsx web/tests/support/derive.ts \
          web/tests/RemoveRoot.test.tsx web/tests/RootRow.test.tsx \
          web/tests/RuleEditor.test.tsx web/tests/Config.browser.test.tsx \
          web/tests/workCuration.test.ts
  git commit -m "Guard between-volume works in curation and report between_volumes"
  ```

---

### Task 6: Type-to-filter combobox for `Put in a volume…` target volume picker

**Files:**
- Modify: `web/src/workCuration.ts`
- Modify: `web/src/WorkCuration.tsx:405-420,1135-1455`
- Modify: `web/src/styles/library.css`
- Modify: `web/tests/workCuration.test.ts`
- Modify: `web/tests/WorkCuration.test.tsx`
- Modify: `web/tests/WorkCuration.browser.test.tsx`

**Interfaces:**
- Consumes: `TargetVolume`, `volumeTag` in `web/src/workCuration.ts`; `putChapterPlacement` in `web/src/WorkCuration.tsx`.
- Produces in `web/src/workCuration.ts`:
  - `export function targetVolumeOptionLabel(target: TargetVolume): string`: returns `target.same_series ? \`${volumeTag(target.volume)} — ${target.title}\` : \`${target.series_label} · ${volumeTag(target.volume)} — ${target.title}\``.
  - `export function filterTargetVolumes(targets: TargetVolume[], query: string): TargetVolume[]`: trims `query`; empty query returns `targets`; otherwise splits on whitespace into lowercase tokens and keeps targets where every token appears in the lowercase concatenation of `series_label`, `series`, `volumeTag(volume)`, `String(volume)`, and `title`.
- Produces in `web/src/WorkCuration.tsx`:
  - Accessible ARIA combobox (`input[role="combobox"]`, `aria-autocomplete="list"`, `aria-expanded`, `aria-controls`, `aria-activedescendant`) paired with a grouped `role="listbox"` (`Same series` / `data.series?.title` group first, then `Other series`) and `role="option"` rows, replacing the native `<select>` inside `.placement-picker`.
  - Typing filters live and clears `targetSlug` until an option is chosen; clicking or pressing `Enter` on the active option sets `targetSlug`, fills the input with `targetVolumeOptionLabel(target)`, and closes the listbox; `ArrowDown`/`ArrowUp`/`Home`/`End` navigate visible options; `Escape` closes the open listbox or cancels the picker when already closed; empty filter shows `"No matching volumes"`.

- [ ] **Step 1: Write failing unit and UI tests**
  - In `web/tests/workCuration.test.ts`:
    - `filterTargetVolumes` matches empty query (all targets in original order), multi-token case-insensitive queries across series + volume (`"frieren 3"`, `"v03"`), title substrings, and returns `[]` on mismatch.
    - `targetVolumeOptionLabel` formats same-series vs other-series targets.
  - In `web/tests/WorkCuration.test.tsx`:
    - Update existing `Put in a volume…` tests to interact with the `Target volume` combobox (`role="combobox"` + `role="option"`).
    - Add tests verifying live typing filters same-series and other-series options, `"No matching volumes"` renders on no match and keeps `Put in volume` disabled, `ArrowDown` + `Enter` selects the highlighted option, and `Escape` closes the listbox without losing state.
  - In `web/tests/WorkCuration.browser.test.tsx`:
    - Update existing placement picker assertions for the combobox and verify real-browser keyboard navigation + click selection + visual layout.

- [ ] **Step 2: Run tests to verify they fail**
  Run: `pnpm -C web test:node -- tests/workCuration.test.ts && pnpm -C web test:jsdom -- tests/WorkCuration.test.tsx`
  Expected: FAIL.

- [ ] **Step 3: Implement `filterTargetVolumes`, `targetVolumeOptionLabel`, the combobox in `WorkCuration.tsx`, and styles in `library.css`**
  - Add pure helpers in `web/src/workCuration.ts`.
  - Replace the `<select>` in `web/src/WorkCuration.tsx` with the grouped ARIA combobox (keeping `Put in volume` and `Cancel` buttons, busy-hold, and focus restoration intact).
  - Add clean themed styles in `web/src/styles/library.css`.

- [ ] **Step 4: Hand-mutate and verify tests pass**
  - Temporarily break multi-token filtering (check only the first token) or skip clearing `targetSlug` on typing, watch tests fail, then restore.
  - Run: `pnpm -C web test:node -- tests/workCuration.test.ts && pnpm -C web test:jsdom -- tests/WorkCuration.test.tsx && pnpm -C web test:browser -- tests/WorkCuration.browser.test.tsx` (logging browser output to scratch).
  - Expected: PASS.

- [ ] **Step 5: Commit**
  ```bash
  git add web/src/workCuration.ts web/src/WorkCuration.tsx web/src/styles/library.css \
          web/tests/workCuration.test.ts web/tests/WorkCuration.test.tsx \
          web/tests/WorkCuration.browser.test.tsx
  git commit -m "Add type-to-filter combobox for Put in a volume target picker"
  ```

---

### Task 7: Live verification on disposable copy of `manga-test`, docs, full gate, mutants, and whole-branch review

**Files:**
- Modify: `docs/status.md`, `docs/notes.md`, `docs/guide/libraries.md` (if needed for between-volume items and `between_volumes` report line)
- Retain evidence (out of repo): `~/.local/state/agents/taiyaku/content-matching-5e/evidence/5e-3b/live-verification.md` and `mutants-triage.md`

- [ ] **Step 1: Write pre-run prediction and run live verification on a disposable copy of `~/temp/manga-test`**
  - Hard-link copy `~/temp/manga-test` into `~/.local/state/agents/taiyaku/content-matching-5e/scratch/5e-3b/live/library` (never chmod or write through hard links).
  - Write pre-run prediction per parent spec "Checks that prove it": per-series expected between-volume extras/ranges, expected placement of the 19 One Piece Cover Stories ranges (chapter entry, since no chapters of their directory sit in volumes), expected unanchored copy-series merges (if any present), and expected `between_volumes` count.
  - Scan, match, derive, and serve against the copy; inspect DB rows, `/api/library/series/{id}` order, series cover choices, `/api/library/works/{slug}/curation` on a between-volume work, Continue (`next_volume`), and second-derive idempotence (`unchanged`). Explain every difference from prediction and record measurements in `evidence/5e-3b/live-verification.md`.

- [ ] **Step 2: Update `docs/notes.md`, `docs/status.md`, and `docs/guide/libraries.md`**
  - Add a dated `docs/notes.md` section `"Content matching PR 5e-3b: between-volume items and unanchored copy links (2026-12-18)"` recording the live verification results and test/mutant counts.
  - Add the `5e-3b` delivery paragraph in `docs/status.md` (after `5e-3a`), update Rust and web test counts (recounted from actual runs), and verify every prose claim against code/measurements.
  - Update `docs/guide/libraries.md` scan report list if it enumerates chapter report counts.

- [ ] **Step 3: Run full local gate `scripts/check-all.sh` and `scripts/mutants.sh --since main`**
  - Run `scripts/check-all.sh` into scratch log and verify exact last line (`all green` or `all green, except NOT MEASURED: ...`).
  - Run `scripts/mutants.sh --since main` (one sweep at a time), triage every survivor into `evidence/5e-3b/mutants-triage.md`, kill every behavioral gap, and re-run `scripts/check-all.sh`.

- [ ] **Step 4: Run full-branch code review**
  - Dispatch independent review subagent(s) over `origin/main..HEAD` checking Rust derive/SQLite/browse/next_volume, server curation/API, web UI/tests, and doc prose claims.
  - Fix any findings, re-verify with `scripts/check-all.sh`, and commit.
