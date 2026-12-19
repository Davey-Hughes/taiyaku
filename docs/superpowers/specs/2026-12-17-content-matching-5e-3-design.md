# Content matching 5e-3: chapter curation, scorer pass, items between volumes, and unanchored copy links

**Parent spec:** `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md` (5e §5, §6, §9).
**Base commit:** `origin/main` at `fb6f8cfcf` (5e-2 merged, PR #473).
**Delivery:** Two sequential PRs — **`5e-3a`** (scorer pass + admin curation + `/works/:slug`) and **`5e-3b`** (§6 between-volume items + §5 unanchored copy links).

---

## 1. Intent and why

5e-1 placed chapters into volumes by their pages and 5e-2 added directory follow, chapter copies, and ⇄ alignments. Four pieces remain before `Manga/Chapters`, `Manga/Extras`, and `Tachidesk` can join the NAS library:

1. **Usable chapter & copy curation (`O911`):** Putting every chapter and spare inside the `i` popover (`VolumePanel`) crowds the popover on chapter entries and volumes holding placed chapters. Moving all match/copy/chapter curation onto a dedicated `/works/:slug` page keeps `i` fast and focused on quick actions while giving admins room for chapter lines, chapter-copy pick radios, `Split`, `Put in a volume`, and `Undo`.
2. **Admin escape hatches (`O766`, §9):** Admins need `Split` ("not in this volume") to permanently keep a false-positive chapter out of a volume, `Put in a volume` to rescue missed chapters (e.g., 10-leader misses under `O766`, trim/crop misses under `O767`, or misnumbered chapters), `Undo` for both, and chapter-copy pick to override automatic height/page selection among copies of one chapter.
3. **Scorer accuracy & clean ⇄ runs (`O914`, Frieren `c001`):** In 5e-2's real-material check, isolated length-1 stray runs stored in `chapter_match.runs` caused 108 of 530 anchored shown chapters (20.4%) to lose their ⇄ alignment (`O914`). Meanwhile Frieren `c001` matched 38/38 slots monotonically (`1 + 3 + 34`) but scored `34/38 = 0.8947 < 0.90` because `LONG_RUN = 4` dropped the 1- and 3-slot runs split by inserted volume front-matter (`p01–02`, `p05`).
4. **Complete series presentation (§6 & §5):** Extras and chapter ranges that match no volume belong between the volumes they sit beside (with proper cover fallback and Continue ordering), and directories linked only by `same_number` chapter copies with no volume anchor should still converge into one series.

---

## 2. Goals, non-goals, and anti-goals

### Goals
- **`5e-3a`:**
  - Chapter-only run bridging and filtered `chapter_match.runs` storage (`CHAPTER_SCORER_VERSION` 2 → 3; `SCORER_VERSION` stays 2), verified on the 5a corpus for zero false positives; fixes `O914` and Frieren `c001`.
  - Schema migration `048` (rechecked on rebase): split state on `chapter_match` and digest-keyed `chapter_placement` table.
  - `chapter_matches::replaced` split-preservation guard + 5e-1 review M4 fix (`copy_chapter` guard).
  - Admin actions: chapter `Split` / `Undo`, `Put in a volume` / `Undo`, and chapter-copy `pick` / `unpick` (with copy-set-scoped pick clearing).
  - Lean `GET /api/library/works/{slug}` (removing heavy `copies_of`/`matched`/`kept_apart` dumps) + dedicated admin endpoint `GET /api/library/works/{slug}/curation`.
  - Dedicated `/works/:slug` curation page linked from `i` ("Chapters & copies →"); slimmed `i` popover for quick actions only (closes `O911`).
  - Scan report count `"Chapters placed in a volume by hand"` (`chapters_by_hand`) in API, CLI summary, and `ScanReport.tsx`.
  - Reading positions and notes follow chapters across Split, Put in a volume, and Undo (§7).
- **`5e-3b`:**
  - Schema migration `049` (rechecked on rebase): explicit between-volume order columns on `work`.
  - §6 extras and chapter ranges as standalone works between volumes in `SERIES_ORDER`, cover fallback (never chosen as series cover while a volume can), and Continue / `next_volume` progression.
  - Scan report count `"Extras and ranges listed between volumes"` (`between_volumes`) in API, CLI summary, and `ScanReport.tsx`.
  - §5 unanchored `same_number` copy links merging directories into one series with deterministic name selection.

### Non-goals
- `O884` (punctuation-blind series name folding for zero-anchor / matching-off directories) — stays deferred.
- `O888` (sticky automatic chapter placements across paused-directory version bumps) — automatic placements remain current-version-only (`chapter_matches::readable`).
- Exporting `chapter_placement` or `chapter_match.state = 'split'` to `.taiyaku/*.library.json` sidecars — DB-only like `copy_pick` and `content_match.state = 'split'`.
- `O767` (trim/crop framing misses), `O768` (unequal-number copies), `O910` (composed alignments for unanchored copy followers), `O912` (multi-library duplicate chapter copies), `O913` (1-derive lag on host/guest split).
- Splitting `same_number` copy links (only volume-placement splits are in scope; chapter-copy pick radios handle choosing among copies).
- iOS app changes (iOS does not consume curation fields from `/api/library/works/{slug}`; between-volume works carry `volume: null` and order cleanly in existing `SERIES_ORDER` responses).

### Anti-goals
- **Never** re-place a Split chapter into that volume on rescan, re-derive, or `CHAPTER_SCORER_VERSION` / `fingerprint::VERSION` bump.
- **Never** let a chapter-copy pick replace a whole-volume file with a chapter filed as its spare (`curation::pick_copy` must keep refusing that).
- **Never** let picking a copy of one chapter clear an admin's pick on a different chapter in the same edition.
- **Never** break `the_server_scorer_agrees_with_the_frozen_one` or alter `volume_match::score` / `SCORER_VERSION`.
- **Never** encode between-volume items as synthetic fractional `work.volume` values that collide with real half-volumes (`work.volume = 14.5`).
- **Never** let an extra or chapter-range item stand as the series cover while any regular volume can.

---

## 3. Constraints

- **Worktrees:** `/home/davey/projects/taiyaku` currently sits on branch `proposal-processing` (which uses `048_proposal_processing.sql`). Both `5e-3a` and `5e-3b` run in fresh worktrees off `origin/main` (leaving `/home/davey/projects/taiyaku` untouched). Start `5e-3a` at migration `048` and `5e-3b` at `049`; recheck `crates/taiyaku-library/src/schema/` on every rebase in case `proposal-processing` or another lane claims a number first.
- **Live UI prototype:** Prototype `/works/:slug` and the slimmed `i` popover on a live server against a copy of `/home/davey/temp/manga-test` for Davey to inspect before finalizing UI tests (parent spec §9). Never chmod or write through hard links in `/home/davey/temp/manga-test`.
- **5a corpus gate for scorer:** Before finalizing the chapter run-bridging gap bounds, run the candidate chapter scorer against the 5a corpus (`crates/taiyaku-cli/src/match_experiment/`) to confirm Frieren `c001` anchors (`C >= 0.90`) with zero new false positives at `IN_VOLUME_BAR` (`0.90`) or `COPY_BAR` (`0.5667`).
- **Route security:** Every new HTTP route must be registered in all three route tables (`guarded_routes`, `grant_postures`, `narrowing_postures`) as admin-only browser routes where mutating or reading admin curation state.
- **Repo conventions:** Say "directory" (never "folder") in UI text, docs, and code; satisfy `scripts/check-comments.mjs` and `scripts/check-all.sh`; hand-mutate every new test before trusting it.

---

## 4. Approaches considered

1. **Approach 1 (Chosen): Explicit `work` between-volume order columns + lean `/works/{slug}` & dedicated `/works/{slug}/curation` + split into 2 PRs (`5e-3a`, `5e-3b`).**
   - Keeps real half-volumes clean across web/iOS/OPDS, eliminates `O911` at both API and UI layers, keeps PRs reviewable, and lets Davey live-test `/works/:slug`, `Split`, `Put in a volume`, `O914`, and Frieren `c001` in `5e-3a` without waiting on §6.
   - Tradeoff: two gates/rebases instead of one.
2. **Approach 2: Same architecture in a single `5e-3` PR.**
   - Tradeoff: one gate/merge, but a single very large multi-layer diff across scorer, schema, curation API, new web page, `SERIES_ORDER`/`next_volume`, and unanchored copy links.
3. **Approach 3 (Rejected): Synthetic fractional `work.volume` values + reuse `GET /api/library/works/{slug}`.**
   - Tradeoff: fewer SQL columns, but collides with real half-volumes, leaks fake volume numbers to iOS/OPDS/search, and keeps `i` popovers paying for large chapter-entry `copies_of` queries.

---

## 5. Detailed design — PR `5e-3a`

### 5.1 Chapter-only scorer & filtered run storage (`CHAPTER_SCORER_VERSION` 2 → 3)

- `volume_match::score` (`crates/taiyaku-serve/src/volume_match.rs`) and `SCORER_VERSION = 2` remain **completely unchanged** (keeping `the_server_scorer_agrees_with_the_frozen_one` green and avoiding volume re-scoring).
- Add a chapter scoring helper in `crates/taiyaku-serve/src/chapter_match.rs` invoked by `match_pass/chapters.rs::chapter_pair` on the monotone `runs` produced by `taiyaku_core::solve(a, b)`:
  1. **Seed:** Collect all paired runs (`run.b.is_some()`) with `run.a.len() >= LONG_RUN` (`4`). If there are none, accepted runs = empty (`long_paired = 0`, `span_b = 0`, `c = 0.0`).
  2. **Bridge adjacent short runs:** Consider remaining paired runs (`1 <= run.a.len() < LONG_RUN`) in order outward from the accepted set (adjacent before the first accepted run, between two accepted runs, or adjacent after the last accepted run). Absorb a short run only when its slot gap to the adjacent accepted run is tightly bounded on both sides (`gap_a <= MAX_BRIDGE_GAP_A` and `gap_b <= MAX_BRIDGE_GAP_B`, starting from `MAX_BRIDGE_GAP_A = 1`, `MAX_BRIDGE_GAP_B = 4`, calibrated against the 5a corpus so Frieren `c001`'s `1 + 3 + 34` with `p01–02`, `p05` inserted front-matter is absorbed while zero false positives cross `IN_VOLUME_BAR` or `COPY_BAR`) AND absorbing it strictly improves or preserves `C` (preventing a loose boundary run from widening `span_b` and dragging `C` down). Repeat until fixpoint so a chain of short runs adjacent to a long run (like `1` next to `3` next to `34` in Frieren `c001`) bridges cleanly.
  3. **Score & store from accepted runs only:**
     - `long_paired = sum(run.a.len())` over accepted runs.
     - `span_b = last.b.end - first.b.start + 1` over accepted runs.
     - `c = containment_score(long_paired, a_slots, span_b)` (`(long_paired / a_slots) * (long_paired / span_b)`).
     - `runs` passed to `volume_match::page_runs` (stored in `chapter_match.runs`) and `volume_pages` are computed from **accepted runs only** — eliminating isolated length-1 stray runs (`O914`).
- Bump `CHAPTER_SCORER_VERSION` from `2` to `3` in `crates/taiyaku-serve/src/chapter_match.rs`.
- **Automatic placements stay current-version-only** (`chapter_matches::readable` unchanged in version semantics; Davey's Decision 3 = Option 1). Once re-looked-up under version 3, the new `C` and filtered `runs` take effect automatically while `state = 'split'` rows and `chapter_placement` overrides are strictly preserved.

### 5.2 Migration `048` (`048_chapter_curation.sql`)

Recheck `crates/taiyaku-library/src/schema/` on rebase; rename if `048` is already taken.

```sql
-- Split state on chapter_match, mirroring content_match (030_content_matches.sql).
ALTER TABLE chapter_match
  ADD COLUMN state TEXT NOT NULL DEFAULT 'scored' CHECK (state IN ('scored', 'split'));
ALTER TABLE chapter_match
  ADD COLUMN split_by INTEGER REFERENCES user(id) ON DELETE SET NULL;
ALTER TABLE chapter_match
  ADD COLUMN split_at TEXT;
ALTER TABLE chapter_match
  ADD COLUMN split_group INTEGER;

-- Hand placements ("Put in a volume", §9), keyed by chapter digest so renames/moves
-- keep the placement and dormant rows survive temporary volume absence.
CREATE TABLE chapter_placement (
  chapter_sha256 TEXT PRIMARY KEY NOT NULL,
  series_title   TEXT NOT NULL,
  volume         REAL NOT NULL,
  placed_by      INTEGER REFERENCES user(id) ON DELETE SET NULL,
  placed_at      TEXT NOT NULL DEFAULT (datetime('now'))
);
```

*(Builder call: `series_title` stores the normalized/canonical series title as `reconcile_series` / `work` address uses it — i.e., `series.sort_title` — so lookups match `GroupKey.0` directly in `derive` without needing an extra series-id join if a series row is recreated on rescan. Confirm `series_title` matching against `reconcile_series` / `GroupKey` in the plan.)*

### 5.3 `chapter_matches.rs` split persistence & M4 fix

- **`replaced()` (`crates/taiyaku-library/src/chapter_matches.rs`):**
  1. Add `AND state <> 'split'` to **both** `DELETE FROM chapter_match` statements so a version bump or re-lookup never deletes a Split row.
  2. Fix 5e-1 review **M4**: in the second `DELETE`'s retention subquery (`EXISTS (SELECT 1 FROM member m ...)`), add `AND m.copy_chapter IS NOT 1` (or verify exact column name on `member` / `edition` — wait: check whether `copy_chapter` lives on `member` or `edition` during planning!) so placed chapters sitting inside a volume work do not keep stale other-version volume rows alive when the chapter is re-scored.
- **`store()`:** In `ON CONFLICT (chapter, other) DO UPDATE SET ...`, update metrics, `runs`, `volume_first`, `volume_last`, `fingerprint_version`, `scorer_version`, `scored_at`, and **never** overwrite `state`, `split_by`, `split_at`, or `split_group`.
- **`readable()`:** Add `AND p.state <> 'split'` so `derive::placement` never anchors on a split pair.
- **New split helpers in `chapter_matches.rs`:**
  - `splits_for(conn, pair_id) -> Result<Option<Vec<i64>>, String>`: resolves the target `chapter_match` row (must be `kind = 'volume'`), finds the volume work holding `other` and the chapter's copy set (the chapter itself plus any chapters linked by `same_number` copy pairs in the same edition/work), and returns `pair_id` plus every unsplit readable `kind = 'volume'` pair connecting any chapter in that copy set to any member or spare of that volume work. This ensures clicking `Split` on a shown copy-follower (which has no volume pair of its own) splits the underlying anchor pair(s) of its copy set together under one `split_group`.
  - `set_state(conn, ids, state, by, split_group)`: updates `state`, `split_by`, `split_at`, `split_group` (mirroring `matches::set_state`).
  - `split_together(conn, pair_id) -> Result<Vec<i64>, String>`: returns all pair IDs sharing `split_group` (or `[pair_id]` if ungrouped), so `Undo` restores the whole group at once.
  - `kept_apart_for_work(conn, work_id) -> Result<Vec<KeptChapterApart>, String>`: returns split `chapter_match` pairs where either `other` is a member/spare of `work_id` (volume's page) OR `chapter` is a member/spare of `work_id` (chapter entry's or other work's page), grouped by `split_group` with human-readable counterpart label (series + volume, or chapter path/label) for the `"Kept apart"` section on `/works/:slug`.

### 5.4 `Put in a volume` (`chapter_placement`) & `derive::placement`

- New store helpers (`chapter_placements.rs` or in `chapter_matches.rs`): `put(conn, sha256, series_title, volume, by)`, `delete(conn, sha256) -> bool`, `read_all(conn) -> HashMap<String, HandPlacement>`.
- **Derive precedence (`derive::grouped` + `derive::placement::place_chapters`):**
  1. Read `chapter_placements` before `join_by_name` runs in `derive::grouped()` so a hand-placed chapter skips `join_by_name` (preventing a misnumbered matching-off `v01 c005.cbz` from being filed under Vol 1 before `place_chapters` can move it) and reaches `place_chapters` as a loose chapter (parent spec §9: "before pages and numbers"). Hand placements apply in both matching-on and matching-off modes.
  2. Resolve hand placements **before** page anchors in `place_chapters`:
     - Extend `Hands` to read `work.volume_hand` alongside `series_id_hand` so target lookup matches `(series_title, volume)` against both derived `group.volume` and admin-edited `volume_hand` (consistent with `/curation`'s `target_volumes` dropdown).
     - For each loose chapter whose `sha256` is in `chapter_placements`, look up the target single-volume group in `groups` matching `(series_title, volume, through: None, entry: false)`.
     - If the target volume group exists: schedule a `ChapterMove` from the chapter's entry into that volume group under the chapter's own edition key. Hand wins over page anchors, over `join_by_name`, over `state = 'split'` on that volume, and over held-series rules. Cross-series targets are supported (so an admin can rescue a chapter from a mismatched series name).
     - If the target volume group does not currently exist (e.g., deleted or filtered out): leave the chapter to normal placement/entry and keep the `chapter_placement` row dormant in SQLite.
  3. Compute page anchors only for chapters not already hand-placed (and skipping `state = 'split'` pairs via `readable()`).
  4. **Copy followers & directory follow:** Both hand-placed chapters and page-anchored chapters feed `followers` (which already checks `shares_matching`) and `tallies` for directory follow (guarded by shared-library reach between the hand-placed chapter and target volume so a cross-library hand placement does not pull unrelated directories across library boundaries — *our call*).
  5. **Report counts:** Add `pub chapters_by_hand: usize` to `DeriveReport`. Count each hand-placed primary in `chapters_by_hand` (and decrement `chapters_in_entries` once per moved primary; unanchored copies following it count in `chapters_by_pages`) so `chapters_in_entries + chapters_by_pages + chapters_by_hand` remains exact (*our call*).
  6. **⇄ alignments:** Hand-placed chapters write no synthetic ⇄ alignment unless they also have an accepted non-split volume pair (keep `write_chapter_alignments` driven by `Anchored` pairs only, so hand placements never write bogus page runs).
  7. **Reading state (§7):** Verify with tests that reader positions and notes follow a chapter across `Split`, `Put in a volume`, and `Undo` (via existing member-digest fold/follow mechanics).

### 5.5 Chapter-copy pick (`copy_pick` + `pick_copy`)

- **Derive (`derive/placement.rs::pick_chapter_copies`):** Read `copy_pick` digests and apply the admin pick first within each chapter copy set before height (`HEIGHT_MARGIN`), page count, and name order — matching volume `copy_sets::pick_edition`. Mark the winning chapter's `shown_by` as `Pick` (or per-chapter pick indicator on the curation API).
- **Server (`crates/taiyaku-serve/src/curation.rs::pick_copy`):**
  - Keep refusing (`409` / `NoAnswer::Refused`) when `sha256` is a chapter filed as a spare behind a whole-volume file (a volume's own file is always shown over a single chapter).
  - Allow picking `sha256` when the copy set consists solely of chapters (in a chapter entry OR in a volume's chapter edition).
  - **Crucial scoping:** Compute `others` (the digests whose existing `copy_pick` rows are cleared by `copies::put_pick`) for **only that chapter's copy set** (the shown chapter and its spares sharing the same `Place` / `same_number` copy set or byte-identical group), never other unrelated chapters in the same edition!

### 5.6 API endpoints & route tables (`taiyaku-serve`)

- **Lean `GET /api/library/works/{slug}` (`library_api::work`):**
  - Remove `copies`, `set`, `automatic`, `matched`, and `kept_apart` from the popover response (eliminating `O911`'s `copies_of` query cost on every `i` click!).
  - For browser admins (`session::administers`), include lightweight `curation_available: true` (or minimal summary counts if useful, computable cheaply without dumping every chapter) so `VolumePanel` knows to show the `"Chapters & copies →"` link.
- **New `GET /api/library/works/{slug}/curation` (admin-only browser route):**
  - Returns work identity (`slug`, `title`, `series_id`, `series_title`, `volume`, `chapter_entry`, plus `between_*` in `5e-3b`), and:
    - `editions`: each edition of the work with:
      - `key`, `label`, `is_chapter_edition`, `matched` (volume content-match mark if any), `set` / `automatic` (for `each_copy_an_edition` volume sets),
      - For volume editions: `copies` (volume copies with pick radios, `how`, `pair`, `shown_by`, `picked`, plus any chapters filed as volume spares shown read-only with `Split` if placed by pages or `Undo` if placed by hand),
      - For chapter editions (on volumes or chapter entries): `chapters` — one entry per logical chapter (in reading order), holding:
        - `sha256`, `path`, `chapter_label`, `pages`, `height`,
        - `placement`: one of `{ kind: "pages", pair_id, c }`, `{ kind: "hand", series, volume }`, `{ kind: "copy_anchor", pair_id, c }` (shown copy follower whose copy set has a volume anchor — so `Split` targets `pair_id`!), `{ kind: "name" }`,
        - `can_split`: boolean (true when a readable `volume` pair anchors this chapter or its copy set to this volume), `split_pair_id`: `Option<i64>`,
        - `can_undo_hand`: boolean (true when placed by `chapter_placement`),
        - `spares`: list of other copies in this chapter's copy set (each with `sha256`, `path`, `pages`, `height`, `how`, `pair`, `placed`, `picked`, `shown_by`, `can_pick: true` when not behind a volume file),
    - `kept_apart`: unified list of split marks (volume `content_match` splits + chapter `chapter_match` splits) naming the counterpart and its `Undo` target (`kind: "volume" | "chapter"`, `pair_id`, `split_group`, label),
    - `target_volumes`: volumes in this work's series (and series list / selector support for cross-series hand placement) so `"Put in a volume"` can offer a clean dropdown.
- **New admin mutation endpoints** (all registered in `guarded_routes`, `grant_postures`, and `narrowing_postures`, running synchronous `deriving`):
  - `POST /api/library/chapter-matches/{id}/split` → splits `chapter_matches::splits_for(conn, id)` under `split_group = id`, derives, returns `200 {"split": [ids], "derive": <report>}`.
  - `DELETE /api/library/chapter-matches/{id}/split` → restores `chapter_matches::split_together(conn, id)` to `'scored'`, derives, returns `200 {"derive": <report>}`.
  - `PUT /api/library/chapters/{sha256}/placement` with `{"series": "<series_title>", "volume": <number>}` → validates that `sha256` is a known chapter member/spare (`404` if absent) and `(series, volume)` resolves to an existing single volume work (`volume IS NOT NULL AND volume_end IS NULL AND chapter_entry = 0`, matching `volume_hand` as displayed; `404`/`409` if not — *our call*; the row still survives dormantly if the volume disappears on a later scan), upserts `chapter_placement`, derives, returns `200 {"derive": <report>}`.
  - `DELETE /api/library/chapters/{sha256}/placement` → deletes `chapter_placement` (404 if absent), derives, returns `200 {"derive": <report>}`.
- **Scan report (`config_api::derive_report_json`, CLI `derive_summary`, `web/src/ScanReport.tsx`):**
  - Add `chapters_by_hand` (`"Chapters placed in a volume by hand"`).

### 5.7 Web UI (`VolumePanel.tsx`, `/works/:slug`, `Routes.tsx`)

- **`web/src/Routes.tsx`:** Add `/works/:slug` in `PAGE_ROUTES` (inside `<Shell>`), using `useBackTracker` so Back returns to `/series/:id` or `/` smoothly.
- **Slimmed `VolumePanel.tsx` (`i` popover):**
  - Keep quick actions only: Read, Mark read/unread, Download, Change cover, Edit title/volume/series, and (for admins) a `"Chapters & copies →"` link navigating to `/works/:slug`.
  - Remove inline `MatchMarks`, `CopyChoices`, `CopyList`, and split confirmations from `VolumePanel.tsx` (closes `O911`).
- **New `WorkCuration.tsx` (`/works/:slug`):**
  - Header: Back link, series title + work label (e.g. `Volume 1` or `Chapters`).
  - Volume editions section: copy-pick radio group (with `Automatic`), volume content-match mark (`"Matched by content · 0.95"`) + `Split…` inline confirmation, and any chapters filed as volume spares (read-only copy status, with `Split…` or `Undo` if placed).
  - Chapter editions section: ordered list of chapter lines showing chapter label/filename, page count/height, placement badge (`"Placed by its pages · 0.95"`, `"Placed by hand"`, `"Found by its name"`), inline action (`Split…` with confirmation for page-placed chapters, `Undo` for hand-placed chapters, `Put in a volume…` inline volume picker for entry chapters — and also available to move a chapter to another volume), and collapsible/inline copy-pick radios whenever a chapter has spares.
  - Kept apart section: `"kept apart from …"` rows with `Undo` for both volume splits and chapter splits.
- **Live prototype step:** Run against a copy of `/home/davey/temp/manga-test` and have Davey inspect the live `/works/:slug` page and slimmed `i` popover before locking UI tests.

---

## 6. Detailed design — PR `5e-3b`

### 6.1 Migration `049` (`049_between_volume_works.sql`)

Recheck `crates/taiyaku-library/src/schema/` on rebase; rename if `049` is taken.

```sql
-- Ordering metadata for §6 between-volume items (extras and chapter ranges).
-- Regular volumes keep between_volume NULL; chapter entries keep chapter_entry = 1.
ALTER TABLE work ADD COLUMN between_volume REAL;
ALTER TABLE work ADD COLUMN between_side INTEGER CHECK (between_side IN (-1, 1));
ALTER TABLE work ADD COLUMN between_order REAL;
ALTER TABLE work ADD COLUMN between_extra INTEGER NOT NULL DEFAULT 0;
ALTER TABLE work ADD COLUMN between_end REAL;
```

### 6.2 §6 Extras and chapter ranges between volumes

- **Stage order & eligibility:** Runs in `derive` **after** `pick_chapter_copies` (matching-on) and `join_by_name` (matching-off), so linked copies of an extra inside the same `(entry, edition_key)` are already folded into one copy set (shown + spares) and move together without showing the extra twice (*our call*). Any copy set (or unlinked chapter) still in a `chapter_entry` whose current `Place` is:
  - `Place::Numbered { number, extra: true }` (fractional chapter like `100.5`, `0.1`, or extra-marked name like `c065_extra`), OR
  - `Place::Range { first, last }` (chapter range like `c182-228`).
  - `Place::Numberless` is **never** eligible and always remains at the end of the chapter entry.
- **Within-directory anchor lookup (§6):**
  - Scope comparison strictly to chapters sharing the same directory origin (where a Tachidesk title directory `mangas/<source>/<title>` is one directory, all scanlator prefixes together).
  - **Sibling pool (*our call*):** Include all chapters of that directory **except** unplaced eligible extras/ranges (so consecutive unmatched extras like `c100.2` and `c100.5` after `c100` in Vol 14 never block each other; an extra that *was* anchored inside a volume by its pages remains in the pool).
  - **Comparison order (*our call*):** Compare using `chapter_entry::place_order` (`plain < extra < range` at equal number) rather than bare numeric `<`, so `c065_extra` sees `c065` as below it and `c001_extra` sits after Vol 1 rather than before it.
  - **Mixed-status sibling copies (*our call*):** If multiple copies of the same sibling number exist in the same directory and at least one sits in a single volume while another sits in the chapter entry (e.g., an unlinked `O767`/`O768` copy), treat that sibling number as volume-placed (picking the deterministic single volume — highest volume if split across volumes) so an unlinked spare does not trap the extra in the entry.
  - Find the nearest sibling in the pool strictly `< extra_place` (by `place_order`):
    - If that nearest sibling below sits in a single volume `v` (`volume = Some(v), volume_end = None`): anchor this extra/range **after `v`** (`between_volume = v`, `between_side = +1`).
    - If that nearest sibling below sits in the chapter entry (or in a range book): keep this extra/range in the chapter entry at its number's place.
  - If **no** sibling in the pool is `< extra_place`:
    - Find the nearest sibling in the pool strictly `> extra_place`:
      - If that nearest sibling above sits in a single volume `v`: anchor this extra/range **before `v`** (`between_volume = v`, `between_side = -1`, e.g., `0.1` before Volume 1).
      - Otherwise (nearest above is in entry, or no chapter of its directory sits in any volume — e.g., `One Piece - Cover Stories`): keep it in the chapter entry.
  - **Cross-directory / copy-set conflict (*our call*):** Within a folded copy set (shown + spares), if the shown copy has a between-volume anchor, use it; else if any spare in the copy set has one, use the earliest `(between_volume, between_side)` and move the whole copy set together. If two separate editions of the same `(series, place, libraries)` resolve to different `(between_volume, between_side)`, group them into one `Alone::Between` work using the deterministic earliest `(between_volume, between_side)`.
- **Work identity & `held_work` addressing (`Alone::Between`):**
  - Add `Alone::Between { place: Place, libraries: Vec<i64> }` to `derive::Alone`, keyed by `(Some(series), None, None, Some(Alone::Between { place, libraries }))` (keeping reaching-library isolation consistent with `Alone::Chapters` / O837).
  - **Real member `content_key` + `held_work` address lookup (*our call*, matching `chapter_entry`):** Keep `work.content_key` strictly `identity::content_key(&doc)` (member-derived hash) across `import::scanned`, `unchanged`, `Placed::claims`, and `project::sidecar` — never synthetic. Persist `work.entry_libraries` on between-volume works alongside `between_order`, `between_extra`, `between_end` and resolve the existing row in `held_work` by `(series_id, between_volume IS NOT NULL, between_order, between_extra, between_end, entry_libraries)` so re-derives — including an extra shifting from after-v14 to after-v15 — preserve the same `work` row, reading positions, and notes (§7).
  - `between_order`: `number` (for `Numbered`) or `first` (for `Range`); `between_extra`: `1` for `Numbered { extra: true }`, `0` for `Range`; `between_end`: `Some(last)` for `Range`, `None` for `Numbered`.
  - If an extra moves into a volume (e.g., via `Put in a volume` or a new volume arriving) or back to the chapter entry, reading state follows by member digest (§7).
- **`SERIES_ORDER` (`crates/taiyaku-library/src/browse.rs`):**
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
  - Volume 1: `(0, 1.0, 0, NULL, 0, NULL, 0, NULL, id)`
  - Before-v1 Extra `0.1`: `(0, 1.0, -1, 0.1, 1, NULL, 0, NULL, id)` → before Volume 1.
  - After-v1 Extra `7.5`: `(0, 1.0, 1, 7.5, 1, NULL, 0, NULL, id)` → after Volume 1 and before Volume 2.
  - Chapter entry: `(1, ...)` → always last.
- **Cover fallback (`browse::cover_edition`):**
  - Rank `(w.between_volume IS NOT NULL)` after regular volumes (same tier preference as `w.chapter_entry = 1`), so an extra or range never stands as the series cover while any regular volume can supply art.
- **Continue / `next_volume.rs` (§8):**
  - Compare works in a series by the exact `SERIES_ORDER` tuple (every non-entry work — regular volume or between-volume item — participates in `waiting_series` and `first_above`), so Continue advances `v14 → Extra 100.5 → v15 → … → Chapter entry` and picks up an unread before-v1 extra before v1.
- **Scan report:**
  - Add `pub between_volumes: usize` to `DeriveReport` (`"Extras and ranges listed between volumes"` in API, CLI summary, `ScanReport.tsx`), decrementing `chapters_in_entries` once per primary moved into a between-volume work.

### 6.3 §5 Unanchored copies linking two series

- Runs in `derive::placement::place_chapters` **after** anchored `follow_directories` (so any directory with volume anchors — or hand placements — has already followed into its volume series) and **before** `pick_chapter_copies` (so copies that land in the same entry and edition key fold into one shown copy + spare).
- **Graph construction & resolution:**
  - Using `chapter_copy_sets` (readable `same_number` pairs at `>= COPY_BAR`, `>= MIN_SLOTS` per side, equal non-numberless `Place`, sharing a matching-on library), link the directory origins `(root, parent, own)` of loose chapters that share a copy set and currently sit in different series entries.
  - **Admin-held entry guard (*our call*, matching `follow_directories` at `derive/placement.rs:235-250`):** Never move chapters into an admin-held chapter entry (`w.chapter_entry = 1 AND w.series_id_hand IS NOT NULL`), so moved chapters are not poisoned into `hands.entries` and blocked from future volume anchors. Only `held_by_rule` origins act as rule-held magnets.
  - **Volume-bearing series in the component (*our call*):** If origins in the component belong to one volume-bearing series (a series holding volumes or already followed into one), that volume-bearing series wins immediately. If a component touches **two or more** distinct volume-bearing series, tally linked chapters per volume-bearing series — a strict majority wins, and a tie moves nothing (matching `joins::leads`).
  - Otherwise, for each connected component of anchorless origins:
    1. **Rule-held check:** If one or more origins are held by a literal `set_series` rule (`held_by_rule`), check the distinct rule-held series in the component. If there is exactly one, it wins. If two or more origins carry *different* rule-held series, skip the merge (hand/rule wins).
    2. **Name selection:** Otherwise, sum loose-chapter counts per current series name across the component; the series name with the most loose chapters wins. Tie-breaker: lexicographically smallest normalized series name (`reconcile_series` key, deterministic).
    3. **Move:** Move every unheld loose chapter of non-winning origins in the component into `chapter_entry_key(winning_series, reaching_of(root))`, preserving each directory's own reaching library set (O837) and respecting the admin-held entry guard above.

---

## 7. Left to the builder

- Exact `MAX_BRIDGE_GAP_A` / `MAX_BRIDGE_GAP_B` constants after running the 5a corpus calibration (must place Frieren `c001` with zero new false positives at `IN_VOLUME_BAR` or `COPY_BAR`).
- Exact UI layout, CSS styling, and microcopy for `/works/:slug` and `"Chapters & copies →"` (verified with Davey during the live prototype pass on `/home/davey/temp/manga-test`).
- Exact display title formatting for between-volume items (e.g., `Extra 100.5`, `Chapters 182–228`, preserving file subtitle when present).
- Exact internal module layout (e.g., whether `chapter_placement` helpers live in a new `chapter_placements.rs` or inside `chapter_matches.rs`).
- Exact JSON field naming inside the new `/api/library/works/{slug}/curation` response (typed cleanly in `web/src/library.ts` / `workCuration.ts`).
